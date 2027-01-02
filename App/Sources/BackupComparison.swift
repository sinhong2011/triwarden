import Foundation
import TriCrypto
import VaultwardenAPI

extension BackupCheck {
    /// A trial read has no write path. All values and comparison indexes stay
    /// local to this call. The report retains only offsets, counts and field kinds.
    static func compare(_ preview: ImportPreview, to source: Source) -> Report {
        let groups = Dictionary(source.groups.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let file = preview.items.map { Record($0, preview: preview, organization: source.organization) }
        var current = [Int: Record]()
        var issues = [Int: Set<Issue>]()
        var used = Set<String>()
        var itemCount = 0
        for (i, item) in source.items.enumerated() {
            if item.isDeleted {
                issues[i] = [.trash]
                continue
            }
            itemCount += 1
            if !item.attachments.isEmpty || source.unavailableAttachments.contains(item.id) { issues[i, default: []].insert(.attachments) }
            if item.isArchived { issues[i, default: []].insert(.archived) }
            let memberships = source.organization ? item.collectionIds : [item.folderId].compactMap { $0 }
            guard item.isSupported else {
                issues[i, default: []].insert(.unsupported)
                continue
            }
            if preview.format == .bitwardenCSV && item.kind != .login && item.kind != .note {
                issues[i, default: []].insert(.skipped)
                continue
            }
            used.formUnion(memberships)
            let saved = Record(item, memberships: memberships, groups: groups, organization: source.organization)
            issues[i, default: []].formUnion(saved.warnings)
            current[i] = saved
        }

        // Reserve all exact matches first. A changed row at the start of a
        // backup must not consume an identical copy needed by a later row.
        // Each pass is indexed and each file offset can be used only once.
        var remaining = Set(file.indices)
        var pairs = [Int: Int]()
        func pair<Key: Hashable>(by key: (Record) -> Key?) {
            var candidates = [Key: [Int]]()
            for j in file.indices.reversed() where remaining.contains(j) {
                if let group = key(file[j]) { candidates[group, default: []].append(j) }
            }
            for i in source.items.indices where pairs[i] == nil {
                guard let item = current[i], let group = key(item),
                      let j = candidates[group]?.popLast() else { continue }
                pairs[i] = j
                remaining.remove(j)
            }
        }
        pair { $0.signature }
        if !remaining.isEmpty {
            // Weaker identities only explain differences. They cannot certify
            // a match. The reader drops server IDs when preparing a new item.
            pair { $0.identity }
            pair { $0.title }
            pair { $0.login }
        }

        // CSV folds separate same-named collections into one. Looking only
        // at individual rows would miss this even if all assignments collapsed.
        let fileIDs = Set(preview.items.flatMap(\.folderIndices))
        let fileGroups = fileIDs.compactMap { preview.folders.indices.contains($0) ? preview.folders[$0] : nil }
        let fileGroupCounts = Dictionary(grouping: fileGroups, by: { $0 }).mapValues(\.count)
        let currentGroupCounts = Dictionary(grouping: used.compactMap { groups[$0] }, by: { $0 }).mapValues(\.count)
        let ambiguous = Set(currentGroupCounts.compactMap { name, count in
            (count > 1 || (fileGroupCounts[name] ?? 0) > 1) && fileGroupCounts[name] != count ? Data(name.utf8) : nil
        })
        for (i, item) in current {
            guard let j = pairs[i] else {
                issues[i, default: []].insert(.missing)
                continue
            }
            if !ambiguous.isDisjoint(with: item.signature.memberships) {
                issues[i, default: []].insert(source.organization ? .collections : .folder)
            }
            issues[i, default: []].formUnion(file[j].differences(from: item, organization: source.organization))
        }
        let rows = source.items.indices.compactMap { i -> Row? in
            guard let fields = issues[i], !fields.isEmpty else { return nil }
            return Row(id: i, issues: fields)
        }
        return Report(itemCount: itemCount, fileCount: file.count, extraCount: remaining.count,
                      problemCount: preview.problems.count, incomplete: source.incomplete, rows: rows,
                      unusedGroupCount: source.groups.filter { !used.contains($0.id) }.count,
                      extraIndices: remaining.sorted())
    }

    private struct Record {
        typealias Exact = ImportComparison.Exact
        struct Signature: Hashable {
            let kind: Int
            let contents: ImportComparison.Contents
            let memberships: [Data]
            let passkeys: [Credential]
        }

        struct Title: Hashable {
            let kind: Int
            let name: Exact
        }

        struct Identity: Hashable {
            let title: Title
            let user: Exact
        }

        struct Login: Hashable {
            let username: Exact
            let site: ImportComparison.Site
        }

        let signature: Signature
        var warnings: Set<Issue> = []
        var title: Title { Title(kind: signature.kind, name: signature.contents.title) }
        var identity: Identity { Identity(title: title, user: signature.contents.username) }
        var login: Login? {
            let contents = signature.contents
            guard signature.kind == VaultItem.Kind.login.rawValue, !contents.username.text.isEmpty,
                  let site = contents.sites.first else { return nil }
            return Login(username: contents.username, site: site)
        }

        init(_ item: VaultItem, memberships: [String], groups: [String: String], organization: Bool) {
            let names = memberships.compactMap { groups[$0] }
            var resolved = names
            if !organization && memberships.isEmpty, let name = item.folderName { resolved = [name] }
            if names.count != memberships.count { warnings.formUnion([organization ? .collections : .folder, .unverified]) }
            if organization && (item.folderId != nil || item.folderName != nil) { warnings.insert(.folder) }
            if !organization && !item.collectionIds.isEmpty { warnings.insert(.collections) }
            if item.hasPasskey && item.passkeys.isEmpty { warnings.formUnion([.passkey, .unverified]) }
            if item.hasUnreadableTOTP || (item.totp != nil && item.totpSecret == nil) { warnings.formUnion([.totp, .unverified]) }
            let contents = ImportComparison.Contents(item, compareFolder: false)
            if contents.hostOnly { warnings.formUnion([.websites, .unverified]) }
            signature = Signature(kind: item.kind.rawValue, contents: contents,
                                  memberships: Self.sortedNames(resolved), passkeys: item.passkeys.map(Credential.init))
        }

        init(_ item: ImportedItem, preview: ImportPreview, organization: Bool) {
            let names = item.folderIndices.compactMap { preview.folders.indices.contains($0) ? preview.folders[$0] : nil }
            if item.missingFolders || item.folderIndices.count != names.count || (!organization && names.count > 1) {
                warnings.formUnion([organization ? .collections : .folder, .unverified])
            }
            let login = item.json["login"] as? [String: Any]
            let credentials = login?["fido2Credentials"]
            let raw = credentials as? [[String: Any]]
            let passkeys = (raw ?? []).compactMap(Credential.init)
            if let credentials, !(credentials is NSNull), raw?.count != passkeys.count {
                warnings.formUnion([.passkey, .unverified])
            }
            let contents = ImportComparison.Contents(item, folders: preview.folders, compareFolder: false)
            signature = Signature(kind: item.type, contents: contents,
                                  memberships: Self.sortedNames(names), passkeys: passkeys)
        }

        /// Folder IDs are local to each vault. Compare the entire set of
        /// destination names including multiplicity, independent of file order.
        private static func sortedNames(_ names: [String]) -> [Data] {
            names.map { Data($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) }
        }

        func differences(from saved: Record, organization: Bool) -> Set<Issue> {
            var result = warnings
            if signature.memberships != saved.signature.memberships { result.insert(organization ? .collections : .folder) }
            if signature.passkeys != saved.signature.passkeys { result.insert(.passkey) }
            for field in signature.contents.differences(from: saved.signature.contents) {
                // Never return arbitrary strings (including property names) from a file.
                let issue: Issue = switch field {
                case .apiKey: .apiKey
                case .property: .details
                case .details: .unverified
                case .password: .password
                case .notes: .notes
                case .totp: .totp
                case .websites: .websites
                case .customFields: .customFields
                case .name: .name
                case .username: .username
                case .passkey: .passkey
                case .favorite: .favorite
                case .reprompt: .reprompt
                case .history: .history
                case .folder: .folder
                }
                result.insert(issue)
            }
            if result.isEmpty && signature != saved.signature { result.insert(.unverified) }
            return result
        }
    }

    /// Import duplicate detection uses credential IDs. A backup with the right
    /// IDs but different private keys or relying-party data is still incomplete.
    private struct Credential: Hashable {
        let id: Data
        let fields: [ImportComparison.Exact]
        let counter: Int
        let discoverable: Bool

        init(_ credential: PasskeyCredential) {
            id = credential.rawId ?? Data(credential.credentialId.utf8)
            fields = [credential.keyValue, credential.rpId, credential.rpName, credential.userHandle,
                      credential.userName, credential.userDisplayName].map(ImportComparison.Exact.init)
            counter = credential.counter
            discoverable = credential.discoverable
        }

        init?(_ raw: [String: Any]) {
            guard let id = raw["credentialId"] as? String, !id.isEmpty,
                  let value = raw["keyValue"] as? String, !value.isEmpty,
                  let site = raw["rpId"] as? String, !site.isEmpty,
                  (raw["keyType"] as? String ?? "public-key") == "public-key",
                  (raw["keyAlgorithm"] as? String ?? "ECDSA") == "ECDSA",
                  (raw["keyCurve"] as? String ?? "P-256") == "P-256" else { return nil }
            let counter = raw["counter"] as? String ?? (raw["counter"] as? Int).map(String.init) ?? "0"
            let discoverable = raw["discoverable"] as? String ?? (raw["discoverable"] as? Bool).map(String.init) ?? "true"
            guard let count = Int(counter), let discover = Bool(discoverable) else { return nil }
            self.init(PasskeyCredential(credentialId: id, keyValue: value, rpId: site, rpName: raw["rpName"] as? String,
                                        userHandle: raw["userHandle"] as? String, userName: raw["userName"] as? String,
                                        userDisplayName: raw["userDisplayName"] as? String, counter: count, discoverable: discover))
        }
    }
}
