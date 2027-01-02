import Foundation
import TriCrypto
import VaultwardenAPI

/// A short-lived projection of one file row onto a saved item. Only field
/// choices, never this projection or the edit, belong in import selection state.
struct ImportMerge {
    typealias Field = ImportComparison.Field
    typealias Pick = DuplicateReview.Pick
    private typealias Contents = ImportComparison.Contents

    let saved: VaultItem
    private let file: VaultItem
    private let fileHistoryCount: Int
    private let fileFolderLabel: String
    let fields: [Field]
    let picks: [Field: Pick]
    private let selectable: Set<Field>
    private let combinable: Set<Field>
    let edit: CipherEdit
    let destinationFolder: Grouping?

    var unresolved: [Field] { fields.filter { picks[$0] == nil } }
    var ready: Bool { unresolved.isEmpty }
    var hasChanges: Bool { edit != CipherEdit() }
    var replacesPassword: Bool { edit.password != nil && saved.password?.isEmpty == false }
    var expandsAutoFill: Bool {
        fields.contains(.websites) && DuplicateReview.expandsAutoFill(keeper: saved, other: file, edit: edit)
    }
    func canChoose(_ field: Field) -> Bool { selectable.contains(field) }
    func canCombine(_ field: Field) -> Bool { combinable.contains(field) }

    init?(saved: VaultItem, incoming: ImportedItem, fields: [Field], folders: [String],
          availableFolders: [Grouping], choices: [Field: Pick]) {
        guard !saved.id.isEmpty, !saved.accountId.isEmpty, !saved.isDeleted, !saved.isArchived,
              saved.isSupported, saved.kind != .sshKey, saved.attachments.isEmpty,
              !saved.hasPasskey, saved.passkeys.isEmpty, DuplicateMerge.readableCode(saved),
              ImportComparison.isMatch(saved, incoming), !fields.isEmpty,
              let file = Self.project(incoming, folders: folders, kind: saved.kind),
              !saved.hasTOTP || !file.hasTOTP || saved.totp == file.totp else { return nil }

        let differences = Contents(incoming, folders: folders).differences(from: Contents(saved))
        guard Set(differences) == Set(fields), differences.count == fields.count,
              choices.keys.allSatisfy(fields.contains) else { return nil }
        self.saved = saved
        self.file = file
        fileHistoryCount = (incoming.json["passwordHistory"] as? [Any])?.count ?? 0
        var paths = incoming.folderIndices.map { index in
            folders.indices.contains(index) ? folders[index] : String(localized: "Unavailable")
        }
        if incoming.missingFolders { paths.append(String(localized: "Unavailable")) }
        fileFolderLabel = paths.isEmpty ? String(localized: "No Folder") : paths.joined(separator: "\n")
        self.fields = fields
        let folder = Self.matchFolder(file, saved: saved, in: availableFolders)

        var result = CipherEdit()
        var selected = [Field: Pick]()
        var selectable = Set<Field>()
        var combinable = Set<Field>()
        for field in fields {
            func choose(_ fallback: Pick? = nil, both: Bool = false) -> Pick? {
                selectable.insert(field)
                if both { combinable.insert(field) }
                return choices[field] ?? fallback
            }

            // An absent value in an export isn't an instruction to erase one.
            // Protected metadata and sharing scope always stay with the vault.
            let pick: Pick?
            switch field {
            case .name:
                pick = choose(.left)
                if pick == .right { result.name = file.name }
            case .username:
                pick = choose()
                if pick == .right { result.username = file.username }
            case .password:
                if file.password?.isEmpty != false { pick = .left }
                else if saved.password?.isEmpty != false { pick = .right }
                else { pick = choose() }
                if pick == .right { result.password = file.password }
            case .totp:
                pick = saved.hasTOTP ? .left : .right
                if pick == .right { result.totp = file.totpSecret }
            case .notes:
                if file.notes?.isEmpty != false { pick = .left }
                else if saved.notes?.isEmpty != false { pick = .right }
                else { pick = choose(.both, both: true) }
                if pick == .right { result.notes = file.notes }
                if pick == .both { result.notes = DuplicateMerge.combinedNotes(saved.notes, file.notes) }
            case .websites:
                var combined = CipherEdit()
                if file.websites.isEmpty {
                    pick = .left
                } else if DuplicateMerge.combineWebsites(saved, file, into: &combined) {
                    pick = choose(.both, both: true)
                } else {
                    pick = choose() // The same address has incompatible matching rules.
                }
                if pick == .right {
                    result.uris = file.websites
                    result.uriMatches = file.uriMatches
                } else if pick == .both {
                    result.uris = combined.uris
                    result.uriMatches = combined.uriMatches
                }
            case .favorite:
                pick = choose(saved.favorite ? .left : .right)
                if pick == .right { result.favorite = file.favorite }
            case .folder:
                pick = folder == nil ? .left : choose(.left)
                if pick == .right { result.folderId = folder?.id }
            case .reprompt:
                pick = saved.reprompt ? .left : .right
                if pick == .right { result.reprompt = true }
            case .apiKey:
                // Update the existing hidden slot only. In particular, never
                // change a tool's service, environment variable or other fields.
                if let key = file.apiKeyField, !key.value.isEmpty, saved.isAPIKey,
                   let index = saved.customFields.firstIndex(where: { $0.name == APIKeyTemplate.keyField }),
                   !saved.customFields.contains(where: { $0.kind == .linked }) {
                    pick = choose()
                    if pick == .right {
                        var fields = saved.customFields
                        fields[index].value = key.value
                        result.customFields = fields
                    }
                } else { pick = .left }
            case .property(let key):
                if let value = file.properties[key], !value.isEmpty, Self.supports(key, on: saved) {
                    pick = choose()
                    if pick == .right { result.properties[key] = value }
                } else { pick = .left }
            case .customFields, .history, .details:
                pick = .left
            case .passkey: return nil
            }
            guard choices[field] == nil || (selectable.contains(field) && (pick != .both || combinable.contains(field)))
            else { return nil }
            selected[field] = pick
        }
        self.picks = selected
        self.selectable = selectable
        self.combinable = combinable
        self.edit = result
        destinationFolder = result.folderId == nil ? nil : folder
    }

    func verifies(_ current: VaultItem) -> Bool {
        ready && DuplicateMerge.matches(saved, current, applying: edit)
    }

    /// The result is derived from the same patch that delivery verifies. The
    /// middle cell stays blank for conflicts until an explicit side is chosen.
    func result(for field: Field, revealing: Field?) -> String? {
        guard let pick = picks[field] else { return nil }
        switch field {
        case .notes: return Self.secret(edit.notes ?? saved.notes, revealed: revealing == field)
        case .websites:
            let item = DuplicateReview.resultSites(keeper: saved, edit: edit)
            return Self.websites(item, revealed: revealing == field)
        case .history where replacesPassword: return String(min(5, saved.passwordHistory.count + 1))
        default: return source(pick, for: field, revealing: revealing)
        }
    }

    func source(_ side: Pick, for field: Field, revealing: Field?) -> String? {
        guard side != .both, fields.contains(field) else { return nil }
        let item = side == .left ? saved : file
        let revealed = revealing == field
        switch field {
        case .name: return item.name
        case .username: return item.username ?? ""
        case .password: return Self.secret(item.password, revealed: revealed)
        case .notes: return Self.secret(item.notes, revealed: revealed)
        case .apiKey: return Self.secret(item.apiKeyField?.value, revealed: revealed)
        case .property(let name): return Self.secret(item.properties[name], revealed: revealed)
        case .websites: return Self.websites(item, revealed: revealed)
        case .totp: return item.hasTOTP ? String(localized: "Saved") : String(localized: "Not set")
        case .favorite: return item.favorite ? String(localized: "Yes") : String(localized: "No")
        case .reprompt: return item.reprompt ? String(localized: "On") : String(localized: "Off")
        case .folder: return side == .right ? fileFolderLabel : item.folderName ?? DuplicateReview.folderLabel(item)
        case .history: return String(side == .right ? fileHistoryCount : item.passwordHistory.count)
        case .customFields: return String(item.customFields.count)
        case .details, .passkey: return nil
        }
    }

    private static func secret(_ value: String?, revealed: Bool) -> String? {
        guard let value, !value.isEmpty else { return "" }
        return revealed ? value : nil
    }

    private static func websites(_ item: VaultItem, revealed: Bool) -> String {
        if !revealed { return DuplicateReview.sitePreview(item) }
        return ImportComparison.Site.saved(item).map(\.description).joined(separator: "\n")
    }
}

private extension VaultItem {
    var apiKeyField: CustomField? {
        isAPIKey ? customFields.first(where: { $0.name == APIKeyTemplate.keyField }) : nil
    }
}

private extension ImportMerge {
    /// Never take a folder ID from the file, move into another account or
    /// change collection membership. A name must identify one writable folder.
    static func matchFolder(_ file: VaultItem, saved: VaultItem, in folders: [Grouping]) -> Grouping? {
        guard saved.organizationId == nil, saved.collectionIds.isEmpty,
              saved.folderId == nil || saved.folderName?.isEmpty == false,
              let name = file.folderName, !name.isEmpty else { return nil }
        let matches = folders.filter { $0.accountId == saved.accountId && $0.name == name }
        guard matches.count == 1, let match = matches.first, match.canWrite, !match.id.isEmpty,
              match.id != saved.folderId else { return nil }
        return match
    }

    static func supports(_ key: String, on item: VaultItem) -> Bool {
        switch item.kind {
        case .card:
            return ["cardholderName", "brand", "number", "expMonth", "expYear", "code"].contains(key)
        case .identity:
            return ["title", "firstName", "middleName", "lastName", "company", "email", "phone", "username",
                    "address1", "address2", "city", "state", "postalCode", "country", "ssn",
                    "passportNumber", "licenseNumber"].contains(key)
        default:
            guard let kind = item.kind.documentKind else { return false }
            return item.properties[key] != nil || DocumentField.fields(for: kind).contains { $0.key == key }
        }
    }

    /// ImportComparison is deliberately tolerant. Before offering to update
    /// anything, ensure the file's login can be represented without coercion.
    static func project(_ incoming: ImportedItem, folders: [String], kind: VaultItem.Kind) -> VaultItem? {
        typealias Object = [String: Any]
        let json = incoming.json
        let login = json["login"] as? Object ?? [:]
        func present(_ value: Any?) -> Bool { value != nil && !(value is NSNull) }
        func emptyList(_ value: Any?) -> Bool { !present(value) || (value as? [Any])?.isEmpty == true }
        let reprompt = json["reprompt"] as? Int ?? 0
        guard !incoming.name.isEmpty, emptyList(json["attachments"]), emptyList(login["fido2Credentials"]),
              !present(json["login"]) || (kind == .login && json["login"] is Object),
              [0, 1].contains(reprompt), !present(json["reprompt"]) || json["reprompt"] is Int,
              [json["notes"], login["username"], login["password"], login["totp"]].allSatisfy({ !present($0) || $0 is String }),
              !Contents(incoming, folders: folders, compareFolder: false).unverifiedDetails else { return nil }

        var sites: [String] = []
        var rules: [String: URIMatch] = [:]
        if present(login["uris"]) {
            guard let entries = login["uris"] as? [Object] else { return nil }
            var seen = [String: URIMatch]()
            for entry in entries {
                guard let site = entry["uri"] as? String, !site.isEmpty,
                      site == site.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
                let rule: URIMatch
                if present(entry["match"]) {
                    guard let raw = entry["match"] as? Int, let parsed = URIMatch(rawValue: raw) else { return nil }
                    rule = parsed
                    rules[site] = rule
                } else { rule = .domain }
                if let known = seen.updateValue(rule, forKey: site), known != rule { return nil }
                sites.append(site)
            }
        }

        let rawCode = login["totp"] as? String
        var item = VaultItem(id: "", kind: kind, name: incoming.name,
                             username: incoming.username, host: incoming.host, password: login["password"] as? String,
                             totp: rawCode.flatMap(TOTP.init), notes: json["notes"] as? String, totpSecret: rawCode,
                             uri: sites.first, uris: sites, uriMatches: rules, favorite: json["favorite"] as? Bool ?? false,
                             reprompt: reprompt == 1)
        guard DuplicateMerge.readableCode(item) else { return nil }
        if !incoming.missingFolders, incoming.additionalFolders.isEmpty,
           let index = incoming.folder, folders.indices.contains(index) { item.folderName = folders[index] }
        if let key = CipherEditor.Kind(rawValue: incoming.type)?.propertyObject {
            item.properties = (json[key] as? Object ?? [:]).compactMapValues { $0 as? String }
        }
        if present(json["fields"]) {
            guard let custom = json["fields"] as? [Object] else { return nil }
            for field in custom {
                guard let type = CustomField.Kind(rawValue: field["type"] as? Int ?? 0),
                      !present(field["value"]) || field["value"] is String else { return nil }
                item.customFields.append(.init(name: field["name"] as? String ?? "",
                                               value: field["value"] as? String ?? "", kind: type))
            }
        }
        return item
    }
}
