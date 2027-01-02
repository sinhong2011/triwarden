import Foundation
import VaultwardenAPI

/// The original columns stay in place even when the destination changes.
struct DuplicateReview: Identifiable {
    typealias Field = ImportComparison.Field
    let id = UUID()
    let left: VaultItem
    let right: VaultItem
    let generation: Int
    let sessionID: ObjectIdentifier

    init?(_ first: VaultItem, _ second: VaultItem, generation: Int, session: AnyObject) {
        guard DuplicateMerge(keeper: first, other: second) != nil else { return nil }
        left = first
        right = second
        self.generation = generation
        sessionID = ObjectIdentifier(session)
    }

    var defaultRight: Bool {
        let hasPassword = left.password?.isEmpty == false
        if hasPassword != (right.password?.isEmpty == false) { return !hasPassword }
        return (right.revised ?? .distantPast) > (left.revised ?? .distantPast)
    }

    func plan(keepRight: Bool) -> DuplicateMerge? {
        DuplicateMerge(keeper: keepRight ? right : left, other: keepRight ? left : right)
    }

    func current(in items: [VaultItem]) -> Bool {
        guard let pair = VaultTargets([left.reference, right.reference]).resolve(in: items, inTrash: false)
        else { return false }
        return DuplicateMerge.unchanged(left, pair[0]) && DuplicateMerge.unchanged(right, pair[1])
    }

    /// Compare the resulting rules with the sites each credential came from.
    /// Moving a password can expand AutoFill even without editing any URL.
    static func expandsAutoFill(_ plan: DuplicateMerge) -> Bool {
        guard plan.blockers.isEmpty, plan.differences.contains(.websites) else { return false }
        return expandsAutoFill(keeper: plan.keeper, other: plan.other, edit: plan.edit)
    }

    static func expandsAutoFill(keeper: VaultItem, other: VaultItem, edit: CipherEdit) -> Bool {
        let result = resultSites(keeper: keeper, edit: edit)
        let sites = zip(result.websites, ImportComparison.Site.saved(result)).filter { result.uriMatches[$0.0] != .never }
        func expands(_ source: VaultItem) -> Bool {
            let known = Set(ImportComparison.Site.saved(source))
            return sites.contains { !known.contains($0.1) }
        }
        let passwordSource = edit.password == nil ? keeper : other
        let codeSource = edit.totp == nil ? keeper : other
        return (passwordSource.password?.isEmpty == false && expands(passwordSource)) ||
            (codeSource.hasTOTP && expands(codeSource))
    }

    static func resultSites(keeper: VaultItem, edit: CipherEdit) -> VaultItem {
        var result = keeper
        if let sites = edit.uris {
            result.uri = sites.first
            result.uris = sites
            result.uriMatches = edit.uriMatches ?? [:]
        }
        return result
    }

    static func folderLabel(_ item: VaultItem) -> String {
        guard item.folderId != nil else { return String(localized: "No Folder") }
        guard let name = item.folderName, !name.isEmpty else { return String(localized: "Unavailable") }
        return name
    }

    /// Show where AutoFill applies without exposing paths, query tokens,
    /// embedded credentials or the text of matching expressions.
    static func sitePreview(_ item: VaultItem) -> String {
        item.websites.map { site in
            let rule = item.uriMatches[site] ?? .domain
            guard rule != .regularExpression, let url = VaultItem.websiteURL(site),
                  let host = url.host(), !host.isEmpty else { return URIMatch.title(rule) + " · ••••" }
            let details = url.path.isEmpty && url.query == nil && url.fragment == nil ? "" : "/…"
            let address = host + (url.port.map { ":\($0)" } ?? "") + details
            return rule == .domain ? address : URIMatch.title(rule) + " · " + address
        }.joined(separator: "\n")
    }

    /// Never display the setup key, previous passwords or custom field values.
    /// Unrevealed values must stay out of both Text and the accessibility tree.
    func values(for field: Field, revealing: Field?) -> (String, String)? {
        guard revealing == field else { return nil }
        switch field {
        case .password: return (left.password ?? "", right.password ?? "")
        case .notes: return (left.notes ?? "", right.notes ?? "")
        case .websites:
            func websites(_ item: VaultItem) -> String {
                ImportComparison.Site.saved(item).map(\.description).joined(separator: "\n")
            }
            return (websites(left), websites(right))
        default: return nil
        }
    }
}

extension DuplicateReview {
    enum Pick: Hashable { case left, right, both }

    /// Only decisions go into SwiftUI state. In particular, switching which
    /// item gets updated must not reverse a decision already made on a row.
    struct Draft: Equatable {
        var updateRight: Bool
        var choices: [Field: Pick] = [:]
    }

    var initial: Draft {
        // A custom field must survive on its original item. Prefer that ID
        // when only one side has fields, independently of the password choice.
        let withFields = left.customFields.isEmpty != right.customFields.isEmpty
        return Draft(updateRight: withFields ? !right.customFields.isEmpty : defaultRight)
    }

    struct Proposal {
        let plan: DuplicateMerge
        let fields: [Field]
        let picks: [Field: Pick]
        let conflicts: [Field]
        let canCombineSites: Bool

        var knownFolders: Bool {
            !fields.contains(.folder) || [plan.keeper, plan.other].allSatisfy {
                $0.folderId == nil || $0.folderName?.isEmpty == false
            }
        }
        var unresolved: [Field] { conflicts.filter { picks[$0] == nil } }
        var ready: DuplicateMerge? { knownFolders && unresolved.isEmpty && plan.blockers.isEmpty ? plan : nil }
        var replacesPassword: Bool { plan.edit.password != nil && plan.keeper.password?.isEmpty == false }

        func canChoose(_ field: Field) -> Bool {
            switch field {
            case .password: return conflicts.contains(.password)
            case .notes: return plan.keeper.notes?.isEmpty == false && plan.other.notes?.isEmpty == false
            case .name, .username, .folder, .favorite, .websites: return true
            default: return false
            }
        }
        func canCombine(_ field: Field) -> Bool {
            field == .notes || (field == .websites && canCombineSites)
        }

        /// The center column previews the very edit sent to the server.
        /// Hidden fields return no secret text to the view at all.
        func result(for field: Field, revealing: Field?) -> String? {
            guard plan.blockers.isEmpty, !unresolved.contains(field) else { return nil }
            let base = plan.keeper, edit = plan.edit
            switch field {
            case .name: return edit.name ?? base.name
            case .username: return edit.username ?? base.username ?? ""
            case .folder: return DuplicateReview.folderLabel(edit.folderId == nil ? base : plan.other)
            case .password: return revealing == field ? edit.password ?? base.password : nil
            case .notes: return revealing == field ? edit.notes ?? base.notes ?? "" : nil
            case .websites:
                let result = DuplicateReview.resultSites(keeper: base, edit: edit)
                if revealing == field { return ImportComparison.Site.saved(result).map(\.description).joined(separator: "\n") }
                return DuplicateReview.sitePreview(result)
            case .favorite: return (edit.favorite ?? base.favorite) ? String(localized: "Yes") : String(localized: "No")
            case .reprompt: return (edit.reprompt ?? base.reprompt) ? String(localized: "On") : String(localized: "Off")
            case .totp: return base.hasTOTP || edit.totp != nil ? String(localized: "Saved") : String(localized: "Not set")
            case .history: return String(replacesPassword ? min(5, base.passwordHistory.count + 1) : base.passwordHistory.count)
            case .customFields: return String(base.customFields.count)
            default: return nil
            }
        }
    }

    func proposal(_ draft: Draft) -> Proposal? {
        guard let base = plan(keepRight: draft.updateRight) else { return nil }
        let canCombineSites = !base.blockers.contains(.websiteRules)
        let order: [Field] = [.name, .username, .password, .totp, .websites, .notes, .folder, .favorite,
                              .reprompt, .history, .customFields, .passkey, .details]
        let fields = order.filter { base.differences.contains($0) }
        var picks = [Field: Pick]()
        var conflicts = [Field]()
        var choices = [Field: DuplicateMerge.Choice]()
        let preferred: Pick = defaultRight ? .right : .left
        for field in fields {
            let pick: Pick?
            switch field {
            case .password where left.password?.isEmpty != false: pick = .right
            case .password where right.password?.isEmpty != false: pick = .left
            case .notes where left.notes?.isEmpty != false: pick = .right
            case .notes where right.notes?.isEmpty != false: pick = .left
            case .password, .username:
                conflicts.append(field)
                pick = draft.choices[field]
            case .websites where !canCombineSites:
                conflicts.append(field)
                pick = draft.choices[field]
            case .name, .folder: pick = draft.choices[field] ?? preferred
            case .favorite: pick = draft.choices[field] ?? (left.favorite ? .left : .right)
            case .notes, .websites: pick = draft.choices[field] ?? .both
            default: continue // Protected settings are never user-overridable.
            }
            if pick == .both && field != .notes && !(field == .websites && canCombineSites) { return nil }
            picks[field] = pick
            switch pick {
            case .both: choices[field] = .both
            case .left: choices[field] = draft.updateRight ? .other : .keeper
            case .right: choices[field] = draft.updateRight ? .keeper : .other
            case nil: choices[field] = .keeper // Preview the other rows. Saving is disabled.
            }
        }
        guard let plan = DuplicateMerge(keeper: base.keeper, other: base.other, choices: choices) else { return nil }
        return Proposal(plan: plan, fields: fields, picks: picks, conflicts: conflicts, canCombineSites: canCombineSites)
    }
}
