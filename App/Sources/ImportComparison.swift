import Foundation
import TriCrypto
import VaultwardenAPI

/// Compare against the destination only. Keep each source offset (even for
/// identical rows in the file), but never retain credentials in the result.
struct ImportComparison: Equatable {
    enum Field: Hashable {
        case apiKey, property(String), details, password, notes, totp, websites, customFields, name, username, passkey, favorite, reprompt, history, folder
    }

    enum Match: Equatable {
        case new, identical, changed([Field]), likelyDuplicate
    }

    struct Row: Identifiable, Equatable {
        let id: Int
        let existingID: String?
        let revision: Date?
        let match: Match

        init(id: Int, existing: VaultItem?, match: Match) {
            self.id = id
            existingID = existing?.id
            revision = existing?.revised
            self.match = match
        }
    }

    let rows: [Row]
    /// A stable sort is useful for comparison, but cannot authorize choosing
    /// which of two active, equally good matches should be overwritten.
    let ambiguous: Set<Int>

    init(preview: ImportPreview, existing: [VaultItem], accountID: String, organizationID: String?) {
        // A stable order gives the same comparison after a sort or sync. Prefer
        // an exact match over any other item with the same name and account.
        let target = existing.filter {
            $0.accountId == accountID && $0.organizationId == organizationID && !$0.isDeleted
        }.sorted {
            if $0.isArchived != $1.isArchived { return !$0.isArchived }
            return $0.id < $1.id
        }
        var first = [Identity: Int]()
        var multiple = Set<Identity>()
        var variants = [Identity: [Contents: Int]]()
        var passkeys = [Data: Set<Int>]()
        for (i, item) in target.enumerated() {
            let key = Identity(type: item.kind.rawValue, name: item.name, username: item.username,
                               host: item.host ?? item.hosts.first)
            if let prior = first[key] {
                if !item.isArchived { multiple.insert(key) }
                // Index the contents only for colliding identities. Comparing a
                // large file full of matching names must not scan the vault per row.
                if variants[key] == nil { variants[key] = [Contents(target[prior]): prior] }
                let value = Contents(item)
                if variants[key]?[value] == nil { variants[key]?[value] = i }
            } else {
                first[key] = i
            }
            if let site = key.withoutTitle {
                if first[site] == nil { first[site] = i }
                else if !item.isArchived { multiple.insert(site) }
            }
            for passkey in item.passkeys {
                passkeys[passkey.rawId ?? Data(passkey.credentialId.utf8), default: []].insert(i)
            }
        }

        var ambiguousRows = Set<Int>()
        rows = preview.items.enumerated().map { offset, item in
            let fresh = Row(id: offset, existing: nil, match: .new)
            let credentials = item.passkeyCredentialIDs
            if !credentials.isEmpty {
                // All passkeys must already exist together on ONE item. GUID and
                // b64. encodings of the same credential resolve to identical bytes.
                let sets = credentials.map { passkeys[Passkey.rawCredentialID($0) ?? Data($0.utf8)] ?? [] }
                guard let smallest = sets.min(by: { $0.count < $1.count }),
                      let i = smallest.filter({ i in sets.allSatisfy { $0.contains(i) } }).min() else { return fresh }
                // Credential Exchange can bundle other credentials on this login.
                let imported = Contents(item, folders: preview.folders)
                let changes = imported.differences(from: Contents(target[i])).filter { imported.supplies($0) }
                return Row(id: offset, existing: target[i],
                           match: changes.isEmpty ? .likelyDuplicate : .changed(changes))
            }

            let key = Identity(type: item.type, name: item.name, username: item.username, host: item.host)
            let sameTitle = first[key]
            guard let candidate = sameTitle ?? key.withoutTitle.flatMap({ first[$0] }) else { return fresh }
            let imported = Contents(item, folders: preview.folders)
            let i = variants[key]?[imported] ?? candidate
            let changes = imported.differences(from: Contents(target[i]))
            if !changes.isEmpty, multiple.contains(sameTitle == nil ? key.withoutTitle ?? key : key) {
                ambiguousRows.insert(offset)
            }
            return Row(id: offset, existing: target[i], match: changes.isEmpty ? .identical : .changed(changes))
        }
        ambiguous = ambiguousRows
    }

    /// A merge must concern the same pair the comparison could have matched.
    /// Passkeys have their own comparison path and are never merged.
    static func isMatch(_ saved: VaultItem, _ incoming: ImportedItem) -> Bool {
        let left = Identity(type: saved.kind.rawValue, name: saved.name, username: saved.username,
                            host: saved.host ?? saved.hosts.first)
        let right = Identity(type: incoming.type, name: incoming.name, username: incoming.username, host: incoming.host)
        return left == right || (left.withoutTitle != nil && left.withoutTitle == right.withoutTitle)
    }

    private struct Identity: Hashable {
        let type: Int
        var name: String?
        let username: String
        let host: String?

        init(type: Int, name: String, username: String?, host: String?) {
            self.type = type
            self.name = name.lowercased()
            // A card number suffix or the first line of a note is a display
            // subtitle in the vault. It never identifies an exported login.
            let login = type == VaultItem.Kind.login.rawValue
            self.username = login ? username ?? "" : ""
            let site = login ? host?.lowercased() : nil
            self.host = site?.hasPrefix("www.") == true ? site.map { String($0.dropFirst(4)) } : site
        }

        /// Other exporters may title the same login differently. Never infer
        /// this relationship from an empty username or a missing site.
        var withoutTitle: Self? {
            guard type == VaultItem.Kind.login.rawValue, !username.isEmpty, host?.isEmpty == false else { return nil }
            var key = self
            key.name = nil
            return key
        }
    }

    /// Swift strings equate canonically equivalent Unicode. Passwords can
    /// differ by their exact UTF-8 bytes even when they look the same.
    struct Exact: Hashable {
        let text: String
        init(_ text: String?) { self.text = text ?? "" }
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.text.utf8.elementsEqual(rhs.text.utf8) }
    }

    /// Use the same address and effective match rule for comparison and display.
    /// Only the reveal path formats these values for the UI.
    struct Site: Hashable {
        private let address: Exact
        private let match: Int

        private init(_ address: String, match: Int?) {
            self.address = Exact(address)
            self.match = match ?? URIMatch.domain.rawValue
        }

        static func saved(_ item: VaultItem) -> [Self] {
            item.websites.map { Self($0, match: item.uriMatches[$0]?.rawValue) }
        }

        static func incoming(_ item: ImportedItem) -> [Self] {
            let login = item.json["login"] as? [String: Any]
            return (login?["uris"] as? [[String: Any]] ?? []).compactMap { site in
                guard let address = site["uri"] as? String, !address.isEmpty else { return nil }
                return Self(address, match: site["match"] as? Int)
            }
        }

        var usesDefaultRule: Bool { match == URIMatch.domain.rawValue }

        var description: String {
            let rule = URIMatch(rawValue: match).map { URIMatch.title($0) } ?? "#\(match)"
            return rule + " · " + address.text
        }
    }

    /// Short-lived only. A backup check can compare all folder and collection
    /// memberships separately, where an ordinary import has just the destination.
    struct Contents: Hashable {
        struct Custom: Hashable {
            let name: Exact
            let value: Exact
            let type: Int
        }
        struct Previous: Hashable {
            let password: Exact
            let date: Date?
        }

        let properties: [String: Exact]
        let unverifiedDetails: Bool
        let key: [Custom]
        let title: Exact
        let username: Exact
        let hasPasskey: Bool
        let password: Exact
        let notes: Exact
        let totp: Exact
        let unreadableCode: Bool
        let sites: [Site]
        let hostOnly: Bool
        let custom: [Custom]
        let favorite: Bool
        let reprompt: Bool
        let history: [Previous]
        let folder: String?

        init(_ item: VaultItem, compareFolder: Bool = true) {
            title = Exact(item.name)
            username = Exact(item.kind == .login ? item.username : nil)
            properties = item.properties.mapValues { Exact($0) }
            unverifiedDetails = (compareFolder && !item.collectionIds.isEmpty) || item.customFields.contains { $0.kind == .linked }
            hasPasskey = item.hasPasskey || !item.passkeys.isEmpty
            password = Exact(item.password)
            notes = Exact(item.notes)
            totp = Exact(item.totpSecret)
            unreadableCode = item.hasUnreadableTOTP || (item.totp != nil && item.totpSecret == nil)
            sites = Site.saved(item)
            hostOnly = sites.isEmpty && item.host?.isEmpty == false
            let fields = item.customFields.map { Custom(name: Exact($0.name), value: Exact($0.value), type: $0.kind.rawValue) }
            key = fields.filter { item.kind == .note && $0.name.text == APIKeyTemplate.keyField }
            custom = fields.filter { item.kind != .note || $0.name.text != APIKeyTemplate.keyField }
            favorite = item.favorite
            reprompt = item.reprompt
            history = item.passwordHistory.map { Previous(password: Exact($0.password), date: $0.date) }
            folder = compareFolder ? item.folderName : nil
        }

        init(_ item: ImportedItem, folders: [String], compareFolder: Bool = true) {
            let login = item.json["login"] as? [String: Any] ?? [:]
            title = Exact(item.name)
            username = Exact(item.type == VaultItem.Kind.login.rawValue ? item.username : nil)
            let object = CipherEditor.Kind(rawValue: item.type)?.propertyObject
            let values = object.flatMap { item.json[$0] as? [String: Any] } ?? [:]
            properties = values.compactMapValues { ($0 as? String).map { Exact($0) } }
            unverifiedDetails = (compareFolder && (item.missingFolders || !item.additionalFolders.isEmpty))
                || values.values.contains { !($0 is String || $0 is NSNull) }
                || ((item.json["secureNote"] as? [String: Any])?["type"] as? Int ?? 0) != 0
            hasPasskey = (login["fido2Credentials"] as? [Any])?.isEmpty == false
            password = Exact(login["password"] as? String)
            notes = Exact(item.json["notes"] as? String)
            totp = Exact(login["totp"] as? String)
            unreadableCode = false
            sites = Site.incoming(item)
            hostOnly = false
            let fields = (item.json["fields"] as? [[String: Any]] ?? []).map {
                Custom(name: Exact($0["name"] as? String), value: Exact($0["value"] as? String), type: $0["type"] as? Int ?? 0)
            }
            key = fields.filter { item.type == VaultItem.Kind.note.rawValue && $0.name.text == APIKeyTemplate.keyField }
            custom = fields.filter { item.type != VaultItem.Kind.note.rawValue || $0.name.text != APIKeyTemplate.keyField }
            favorite = item.json["favorite"] as? Bool ?? false
            reprompt = item.json["reprompt"] as? Int == 1
            history = (item.json["passwordHistory"] as? [[String: Any]] ?? []).map {
                Previous(password: Exact($0["password"] as? String), date: ($0["lastUsedDate"] as? String).flatMap(ServerDate.parse))
            }
            folder = compareFolder ? item.folder.flatMap { folders.indices.contains($0) ? folders[$0] : nil } : nil
        }

        func differences(from saved: Self) -> [Field] {
            var fields: [Field] = []
            if key != saved.key { fields.append(.apiKey) }
            for name in Set(properties.keys).union(saved.properties.keys).sorted() where properties[name] != saved.properties[name] {
                fields.append(.property(name))
            }
            if unverifiedDetails || saved.unverifiedDetails { fields.append(.details) }
            if password != saved.password { fields.append(.password) }
            if notes != saved.notes { fields.append(.notes) }
            if totp != saved.totp || saved.unreadableCode { fields.append(.totp) }
            // Some historical items have only the host used by the identity lookup.
            let sameHostOnly = saved.hostOnly && sites.count == 1 && sites.first?.usesDefaultRule == true
            if !sameHostOnly && sites != saved.sites { fields.append(.websites) }
            if custom != saved.custom { fields.append(.customFields) }
            if title != saved.title { fields.append(.name) }
            if username != saved.username { fields.append(.username) }
            if hasPasskey != saved.hasPasskey { fields.append(.passkey) }
            if favorite != saved.favorite { fields.append(.favorite) }
            if reprompt != saved.reprompt { fields.append(.reprompt) }
            if history != saved.history { fields.append(.history) }
            if folder != saved.folder { fields.append(.folder) }
            return fields
        }

        func supplies(_ field: Field) -> Bool {
            switch field {
            case .apiKey, .property, .details: true
            case .password: !password.text.isEmpty
            case .notes: !notes.text.isEmpty
            case .totp: !totp.text.isEmpty
            case .customFields: !custom.isEmpty
            case .websites, .name, .username, .passkey, .favorite, .reprompt, .history, .folder: false
            }
        }
    }
}
