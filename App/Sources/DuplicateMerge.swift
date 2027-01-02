import Foundation
import VaultwardenAPI

/// A proposal for two reviewed logins. Only the chosen login can be edited.
/// The other stays intact, even when its data is copied into the keeper.
struct DuplicateMerge {
    enum Choice: Hashable { case keeper, other, both }

    enum Blocker: Hashable {
        case passkey, attachment, code, missingPassword, collections, customFields, websiteRules
    }

    let keeper: VaultItem
    let other: VaultItem
    let differences: [ImportComparison.Field]
    let blockers: [Blocker]
    let edit: CipherEdit

    private typealias Contents = ImportComparison.Contents
    private typealias Exact = ImportComparison.Exact

    init?(keeper: VaultItem, other: VaultItem, choices: [ImportComparison.Field: Choice] = [:]) {
        guard !keeper.id.isEmpty, !other.id.isEmpty, keeper.id != other.id,
              !keeper.accountId.isEmpty, keeper.accountId == other.accountId,
              keeper.organizationId == other.organizationId,
              keeper.isDuplicateCandidate, other.isDuplicateCandidate,
              let key = WatchtowerReport.duplicateKey(keeper), key == WatchtowerReport.duplicateKey(other) else { return nil }
        self.keeper = keeper
        self.other = other

        // Unlike an import, both sides have real folder and collection IDs.
        let left = Contents(keeper, compareFolder: false)
        let right = Contents(other, compareFolder: false)
        var changed = right.differences(from: left)
        if keeper.folderId != other.folderId { changed.append(.folder) }
        if right.unreadableCode && !changed.contains(.totp) { changed.append(.totp) }
        if right.sites != left.sites && !changed.contains(.websites) { changed.append(.websites) }
        differences = changed

        var reasons: [Blocker] = []
        if left.hasPasskey || right.hasPasskey { reasons.append(.passkey) }
        if !keeper.attachments.isEmpty || !other.attachments.isEmpty { reasons.append(.attachment) }
        if Set(keeper.collectionIds) != Set(other.collectionIds) { reasons.append(.collections) }
        // A linked field's target isn't represented by its display value.
        if right.unverifiedDetails || (!right.custom.isEmpty && left.custom != right.custom) {
            reasons.append(.customFields)
        }
        var patch = CipherEdit()
        if choices[.name] == .other, left.title != right.title { patch.name = other.name }
        if choices[.username] == .other, left.username != right.username { patch.username = other.username }
        if choices[.folder] == .other, keeper.folderId != other.folderId { patch.folderId = .some(other.folderId) }
        let favorite = choices[.favorite] ?? .both
        if favorite == .other, keeper.favorite != other.favorite { patch.favorite = other.favorite }
        if favorite == .both, other.favorite && !keeper.favorite { patch.favorite = true }

        let takePassword = choices[.password] == .other
        let selected = takePassword ? right.password : left.password
        if selected.text.isEmpty && left.password != right.password {
            reasons.append(.missingPassword)
        } else if takePassword && left.password != right.password {
            patch.password = other.password
        }

        // These protections apply to every combination of field choices.
        if !Self.readableCode(keeper) || !Self.readableCode(other)
            || (keeper.hasTOTP && other.hasTOTP && keeper.totp != other.totp) {
            reasons.append(.code)
        } else if !keeper.hasTOTP && other.hasTOTP {
            patch.totp = other.totpSecret // retain the full setup link and all its parameters
        }
        if other.reprompt && !keeper.reprompt { patch.reprompt = true }

        switch choices[.notes] ?? .both {
        case .keeper: break
        case .other: if left.notes != right.notes { patch.notes = other.notes ?? "" }
        case .both: patch.notes = Self.combinedNotes(keeper.notes, other.notes)
        }
        switch choices[.websites] ?? .both {
        case .keeper: break
        case .other:
            if left.sites != right.sites {
                patch.uris = other.websites
                patch.uriMatches = other.uriMatches
            }
        case .both:
            if !Self.combineWebsites(keeper, other, into: &patch) { reasons.append(.websiteRules) }
        }
        // CipherEditor trims every URI when replacing the list.
        if let sites = patch.uris, sites.contains(where: { $0 != $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
            reasons.append(.websiteRules)
        }
        blockers = reasons
        edit = reasons.isEmpty ? patch : CipherEdit()
    }

    static func readableCode(_ item: VaultItem) -> Bool {
        guard !item.hasUnreadableTOTP else { return false }
        guard let raw = item.totpSecret, !raw.isEmpty else { return !item.hasTOTP }
        guard let input = CodeSetupInput(raw) else { return false }
        return input.totp == item.totp
    }

    static func combineWebsites(_ keeper: VaultItem, _ other: VaultItem, into edit: inout CipherEdit) -> Bool {
        var sites = keeper.websites
        var seen = Set(sites.map { Exact($0) })
        let original = Set(sites)
        var rules = keeper.uriMatches
        for site in other.websites {
            // The editor stores rules by Swift String. Even byte-distinct paths
            // that normalize to the same key cannot have two different rules.
            if original.contains(site), (rules[site] ?? .domain) != (other.uriMatches[site] ?? .domain) { return false }
            if seen.insert(Exact(site)).inserted {
                sites.append(site)
                rules[site] = other.uriMatches[site]
            }
        }
        if sites.count != keeper.websites.count {
            edit.uris = sites
            edit.uriMatches = rules
        }
        return true
    }

    /// A second comparison after keeping both items must not append the
    /// same notes again. Match a whole block, without normalizing user text.
    static func combinedNotes(_ first: String?, _ second: String?) -> String? {
        guard let second, !second.isEmpty else { return nil }
        guard let first, !first.isEmpty else { return second }
        func includes(_ text: String, _ block: String) -> Bool {
            ("\n\n" + text + "\n\n").range(of: "\n\n" + block + "\n\n", options: .literal) != nil
        }
        if includes(first, second) { return nil }
        if includes(second, first) { return second }
        return first + "\n\n" + second
    }

    /// A successful PUT alone isn't proof of a merge. Check what the vault
    /// actually returned, including the selected password and match rules.
    func verifies(_ saved: VaultItem) -> Bool {
        blockers.isEmpty && Self.matches(keeper, saved, applying: edit)
    }

    static func unchanged(_ a: VaultItem, _ b: VaultItem) -> Bool {
        a.revised == b.revised && a.folderName == b.folderName && matches(a, b, applying: CipherEdit())
    }

    /// Ignore derived UI values (reuse count, random custom-field UUIDs,
    /// folder labels). Check content even when the server has no revision.
    static func matches(_ before: VaultItem, _ after: VaultItem, applying edit: CipherEdit) -> Bool {
        let host = if let sites = edit.uris { sites.first.flatMap { URL(string: $0)?.host() } } else { before.host }
        guard before.id == after.id, before.accountId == after.accountId, before.kind == after.kind,
              before.organizationId == after.organizationId, Set(before.collectionIds) == Set(after.collectionIds),
              (edit.folderId ?? before.folderId) == after.folderId, host == after.host,
              before.isDeleted == after.isDeleted, before.deleted == after.deleted, before.archived == after.archived,
              before.created == after.created,
              before.attachments == after.attachments, before.passkeys == after.passkeys,
              before.hasPasskey == after.hasPasskey, before.hasUnreadableTOTP == after.hasUnreadableTOTP,
              (before.totp ?? (edit.totp.flatMap { CodeSetupInput($0)?.totp })) == after.totp else { return false }

        var expected = before
        if let name = edit.name { expected.name = name }
        if let username = edit.username { expected.username = username }
        if let sites = edit.uris { expected.uris = sites; expected.uri = sites.first }
        if let rules = edit.uriMatches { expected.uriMatches = rules }
        if let fields = edit.customFields { expected.customFields = fields }
        for (key, value) in edit.properties { expected.properties[key] = value.isEmpty ? nil : value }
        if edit.password != nil, let old = before.password, !old.isEmpty {
            // Both cipher formats record the prior password with the same
            // timestamp as the change, keeping the five newest entries.
            guard let changed = after.passwordRevised else { return false }
            expected.passwordHistory = [.init(password: old, date: changed)] + Array(before.passwordHistory.prefix(4))
        } else if before.passwordRevised != after.passwordRevised {
            return false
        }
        let original = Contents(expected, compareFolder: false)
        let actual = Contents(after, compareFolder: false)
        return original.title == actual.title && original.username == actual.username
            && Exact(edit.password ?? before.password) == actual.password
            && original.sites == actual.sites && original.history == actual.history
            && original.custom == actual.custom && original.key == actual.key && original.properties == actual.properties
            && Exact(edit.notes ?? before.notes) == actual.notes && Exact(edit.totp ?? before.totpSecret) == actual.totp
            && (edit.favorite ?? before.favorite) == actual.favorite && (edit.reprompt ?? before.reprompt) == actual.reprompt
    }
}
