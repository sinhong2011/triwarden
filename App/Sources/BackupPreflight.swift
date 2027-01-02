import Foundation
import VaultwardenAPI

extension BackupCheck.Source {
    /// Grouping IDs and item IDs are only meaningful within one account. Keep
    /// Trash in scope for the warning, but never include it in the export total.
    init(items: [VaultItem], accountID: String, organizationID: String?, folders: [Grouping] = [],
         organizations: [Grouping] = [], incomplete: Bool = false) {
        func belongs(_ group: Grouping) -> Bool { group.accountId == nil || group.accountId == accountID }
        let groups: [Grouping]
        if let organizationID {
            let org = organizations.first { belongs($0) && $0.id == organizationID }
            groups = org?.children.filter(belongs) ?? []
        } else {
            groups = folders.filter(belongs)
        }
        self.init(items: items.filter { $0.accountId == accountID && $0.organizationId == organizationID },
                  groups: groups, organization: organizationID != nil, incomplete: incomplete)
    }
}

extension BackupCheck {
    /// Predict the same file that VaultExport will write, without serializing
    /// credentials or asking for a password as the person switches formats.
    static func forecast(_ source: Source, format: VaultExport.Format) -> Report {
        let risks = GroupRisks(source, format: format)
        var used = Set<String>()
        var rows = [Row]()
        var count = 0, skipped = 0
        var blocked = false
        for (index, item) in source.items.enumerated() {
            if item.isDeleted {
                rows.append(Row(id: index, issues: [.trash]))
                continue
            }
            count += 1
            var issues = Set<Issue>()
            if !item.attachments.isEmpty || source.unavailableAttachments.contains(item.id) { issues.insert(.attachments) }
            if !item.isSupported {
                // requireSupportedType aborts the entire export, even to CSV.
                blocked = true
                issues.insert(.unsupported)
            } else if format == .csv && item.kind != .login && item.kind != .note {
                skipped += 1
                issues.insert(.skipped)
            } else {
                let memberships = source.organization ? item.collectionIds : [item.folderId].compactMap { $0 }
                used.formUnion(memberships)
                if memberships.contains(where: { !risks.safe.contains($0) }) {
                    issues.insert(source.organization ? .collections : .folder)
                }
                if source.organization {
                    // The personal folder a shared item was filed under is not an org collection.
                    if item.folderId != nil || item.folderName != nil { issues.insert(.folder) }
                    if format == .kdbx && Set(memberships).count > 1 { issues.insert(.collections) }
                    if format == .csv && item.favorite { issues.insert(.favorite) }
                }
                fieldIssues(item, format: format, into: &issues)
            }
            if !issues.isEmpty { rows.append(Row(id: index, issues: issues)) }
        }
        // The importer recreates only referenced folders and collections. KDBX
        // carries empty groups directly and has no in-app restore reader.
        let unused = format == .kdbx ? 0 : source.groups.filter { !used.contains($0.id) }.count
        return Report(itemCount: count, fileCount: blocked ? 0 : count - skipped, extraCount: 0,
                      problemCount: 0, incomplete: source.incomplete, rows: rows, unusedGroupCount: unused)
    }

    /// Encrypted JSON is both protected and readable here. This recommendation
    /// never implies it includes attachments or can bypass an unsupported item.
    static func recommendsJSON(_ report: Report, format: VaultExport.Format) -> Bool {
        format != .encryptedJSON && report.itemCount > 0 && !report.rows.contains { $0.issues.contains(.unsupported) }
    }

    private static func fieldIssues(_ item: VaultItem, format: VaultExport.Format, into issues: inout Set<Issue>) {
        if item.isArchived { issues.insert(.archived) }
        if item.hasUnreadableTOTP { issues.insert(.totp) }
        if item.hasPasskey && item.passkeys.isEmpty && format != .csv { issues.insert(.unverified) }
        guard format == .csv || format == .kdbx else { return }

        if item.uriMatches.values.contains(where: { $0 != .domain }) { issues.insert(.websites) }
        if format == .csv {
            if !item.passwordHistory.isEmpty { issues.insert(.history) }
            if item.hasPasskey || !item.passkeys.isEmpty { issues.insert(.passkey) }
            // The CSV reader splits the URL column on commas, even for a
            // single URL, and rebuilds every custom field as hidden text.
            if item.websites.contains(where: { $0.contains(",") || $0 != $0.trimmingCharacters(in: .whitespaces) }) {
                issues.insert(.websites)
            }
            if !item.customFields.isEmpty { issues.insert(.customFields) }
            if item.isAPIKey { issues.insert(.apiKey) }
        } else {
            // KeePassExport keeps one passkey, maps typed documents into named
            // fields, and represents linked fields with KeePass placeholders.
            if item.passkeys.count > 1 { issues.insert(.passkey) }
            if item.reprompt { issues.insert(.reprompt) }
            if item.kind != .login && item.kind != .note { issues.insert(.details) }
            if item.customFields.contains(where: { $0.kind == .linked || $0.kind == .boolean }) {
                issues.insert(.customFields)
            }
        }
    }

    /// Bitwarden JSON refers to groups by ID. CSV matches by a trimmed name,
    /// and KeePass merges groups under the same slash-separated path.
    private struct GroupRisks {
        let safe: Set<String>

        init(_ source: Source, format: VaultExport.Format) {
            var ids = Set<String>()
            var names = [String: String]()
            for group in source.groups where !group.id.isEmpty && !group.name.isEmpty {
                let name: String
                switch format {
                case .json, .encryptedJSON:
                    ids.insert(group.id)
                    continue
                case .csv:
                    name = group.name.trimmingCharacters(in: .whitespaces)
                    if source.organization && name.contains(",") { continue }
                case .kdbx:
                    name = group.name.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }.joined(separator: "/")
                }
                if let previous = names[name] {
                    ids.remove(previous)
                } else {
                    names[name] = group.id
                    if name == group.name { ids.insert(group.id) }
                }
            }
            safe = ids
        }
    }
}
