import Foundation
import VaultwardenAPI

/// The edit form's original item stays the baseline. Compare the fields it
/// changed with the same account's current values, including for servers with
/// missing or coarse revision dates. The server still checks the latest revision.
enum ItemEditMerge {
    enum Choice { case mine, synced }

    struct Conflict {
        fileprivate let current: VaultItem
        let labels: [String]
    }

    enum Result {
        case ready(CipherEdit)
        case conflict(Conflict)
        case unavailable
    }

    static func resolve(_ draft: CipherEdit, from original: VaultItem, in items: [VaultItem],
                        decision: (Conflict, Choice)? = nil, editingAttachments: Bool = false,
                        changingAccess: Bool = false) -> Result {
        let matches = items.filter { $0.accountId == original.accountId && $0.id == original.id }
        guard matches.count == 1, let latest = matches.first, latest.isSupported, latest.kind == original.kind,
              !latest.isDeleted, latest.archived == original.archived, latest.organizationId == original.organizationId,
              !latest.reprompt || original.reprompt,
              !editingAttachments || latest.attachments == original.attachments,
              !changingAccess || (latest.revised == original.revised && latest == original) else { return .unavailable }

        // Choosing a version authorizes only what was reviewed. Recompute the
        // proposal if another sync landed while the choice was on screen.
        let choice = decision.flatMap { conflict, selection in
            conflict.current.revised == latest.revised && conflict.current == latest
                && sameSecrets(conflict.current, latest) ? selection : nil
        }
        var conflicts: [String] = []
        func keepMine(_ label: String) -> Bool {
            if !conflicts.contains(label) { conflicts.append(label) }
            return choice == .mine
        }
        func merge(_ mine: String?, _ before: String?, _ now: String?, _ label: @autoclosure () -> String) -> String? {
            guard let mine, !same(mine, before), !same(mine, now) else { return nil }
            return same(now, before) || keepMine(label()) ? mine : nil
        }

        var edit = draft
        edit.name = merge(draft.name, original.name, latest.name, String(localized: "Name"))
        edit.notes = merge(draft.notes, original.notes, latest.notes, String(localized: "Notes"))
        edit.username = merge(draft.username, original.username, latest.username, String(localized: "Username"))
        edit.password = merge(draft.password, original.password, latest.password, String(localized: "Password"))
        if draft.totp != nil && latest.hasUnreadableTOTP { return .unavailable }
        edit.totp = merge(draft.totp, original.totpSecret, latest.totpSecret, String(localized: "One-time code"))
        if let folder = draft.folderId, folder == latest.folderId ||
            (latest.folderId != original.folderId && !keepMine(String(localized: "Folder"))) {
            edit.folderId = nil
        }
        if draft.reprompt == latest.reprompt { edit.reprompt = nil }
        if let uris = draft.uris {
            let sameAsRemote = uris == latest.websites && (draft.uriMatches ?? [:]) == latest.uriMatches
            let remoteChanged = original.websites != latest.websites || original.uriMatches != latest.uriMatches
            if sameAsRemote || (remoteChanged && !keepMine(String(localized: "Websites"))) {
                edit.uris = nil
                edit.uriMatches = nil
            }
        }
        for (key, value) in draft.properties {
            edit.properties[key] = merge(value, original.properties[key], latest.properties[key], String(localized: "Details"))
        }
        if let local = draft.customFields {
            let base = original.customFields.filter { $0.kind != .linked }
            let remote = latest.customFields.filter { $0.kind != .linked }
            if equal(local, remote) || equal(local, base) {
                edit.customFields = nil
            } else if !equal(base, remote) {
                // Field UUIDs are regenerated on decode. Only unique names
                // identify a field reliably across devices.
                guard [base, local, remote].allSatisfy({ Set($0.map(\.name)).count == $0.count }) else {
                    return .unavailable
                }
                let before = Dictionary(uniqueKeysWithValues: base.map { ($0.name, $0) })
                let mine = Dictionary(uniqueKeysWithValues: local.map { ($0.name, $0) })
                let now = Dictionary(uniqueKeysWithValues: remote.map { ($0.name, $0) })
                let names = remote.map(\.name) + local.map(\.name).filter { now[$0] == nil }
                let combined = names.compactMap { name -> CustomField? in
                    if equal(mine[name], before[name]) || equal(mine[name], now[name]) { return now[name] }
                    if equal(now[name], before[name]) { return mine[name] }
                    let label: String = switch name {
                    case APIKeyTemplate.keyField: String(localized: "API key")
                    case APIKeyTemplate.serviceField: String(localized: "Service")
                    case APIKeyTemplate.environmentField: String(localized: "Default environment variable")
                    default: String(localized: "Additional fields")
                    }
                    return keepMine(label) ? mine[name] : now[name]
                }
                edit.customFields = equal(combined, remote) ? nil : combined
            }
        }

        if !conflicts.isEmpty && choice == nil { return .conflict(Conflict(current: latest, labels: conflicts)) }
        return .ready(edit)
    }

    private static func same(_ a: String?, _ b: String?) -> Bool {
        (a ?? "").utf8.elementsEqual((b ?? "").utf8)
    }

    private static func equal(_ a: CustomField?, _ b: CustomField?) -> Bool {
        a == b && same(a?.value, b?.value)
    }

    private static func equal(_ a: [CustomField], _ b: [CustomField]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { equal($0, $1) }
    }

    private static func sameSecrets(_ a: VaultItem, _ b: VaultItem) -> Bool {
        same(a.password, b.password) && same(a.totpSecret, b.totpSecret) && equal(a.customFields, b.customFields)
            && a.properties.allSatisfy { same($0.value, b.properties[$0.key]) }
    }
}
