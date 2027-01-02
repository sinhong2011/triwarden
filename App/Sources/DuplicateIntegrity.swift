import Foundation
import TriCrypto
import VaultwardenAPI

/// Display decoding tolerates individual unreadable fields. Before merging,
/// check the reviewed values against the raw cipher and its permissions.
enum DuplicateIntegrity {
    private typealias Exact = ImportComparison.Exact

    /// A read-only login can still be compared. The caller handles any
    /// master-password prompt and provides the owning account's current cipher.
    static func allowsViewing(_ item: VaultItem, raw: Data, forImport: Bool = false) -> Bool {
        viewable(item, raw: raw, forImport: forImport) != nil
    }

    private static func viewable(_ item: VaultItem, raw: Data, forImport: Bool) -> (SyncResponse.Cipher, Access)? {
        let decoder = JSONDecoder()
        guard (forImport ? item.isSupported : item.kind == .login),
              !item.accountId.isEmpty, !item.id.isEmpty, !item.isDeleted, !item.isArchived,
              let cipher = try? decoder.decode(SyncResponse.Cipher.self, from: raw),
              cipher.id == item.id, cipher.type == item.kind.rawValue, cipher.hasFieldData,
              cipher.deletedDate == nil, cipher.archivedDate == nil, cipher.organizationId == item.organizationId,
              Set(cipher.collectionIds ?? []) == Set(item.collectionIds),
              (cipher.reprompt ?? 0) == (item.reprompt ? 1 : 0),
              let access = try? decoder.decode(Access.self, from: raw), access.canView(item) else { return nil }
        return (cipher, access)
    }

    static func allows(_ item: VaultItem, raw: Data, key: SymmetricKeyPair, organizations: [Grouping],
                       forImport: Bool = false) -> Bool {
        guard let (cipher, access) = viewable(item, raw: raw, forImport: forImport),
              access.canWrite(item, organizations, needsDelete: !forImport),
              item.kind != .sshKey,
              !item.hasPasskey, item.passkeys.isEmpty, item.attachments.isEmpty, !item.hasUnreadableTOTP,
              cipher.attachments?.isEmpty != false,
              let revision = VaultDecoder.date(cipher.revisionDate), revision == item.revised,
              cipher.folderId == item.folderId, (cipher.favorite ?? false) == item.favorite,
              item.websites.allSatisfy({ $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        else { return false }

        if cipher.isSealedBlob {
            guard let data = cipher.data, let blob = try? CipherBlob.unseal(data, key: key) else { return false }
            return matches(item, blob)
        }
        // Bitwarden may mirror V1 fields in a JSON string. CipherEditor drops
        // that copy on PUT. Never treat an unknown sealed format as that mirror.
        if let data = cipher.data, !data.isEmpty {
            guard let mirror = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any],
                  mirror["format_version"] == nil, mirror["envelope"] == nil, mirror["wrapped_cek"] == nil
            else { return false }
        }
        return (try? matches(item, cipher, key, raw: raw)) == true
    }

    /// Servers may provide per-cipher permissions in addition to collection access.
    private struct Access: Decodable {
        struct Permissions: Decodable { let edit, delete, viewPassword, hidePasswords: Bool? }
        let edit, readOnly, viewPassword, hidePasswords: Bool?
        let permissions: Permissions?

        func canView(_ item: VaultItem) -> Bool {
            guard viewPassword != false, hidePasswords != true,
                  permissions?.viewPassword != false, permissions?.hidePasswords != true else { return false }
            if item.organizationId == nil { return item.collectionIds.isEmpty }
            return viewPassword == true || permissions?.viewPassword == true
        }

        func canWrite(_ item: VaultItem, _ organizations: [Grouping], needsDelete: Bool) -> Bool {
            guard edit != false, readOnly != true,
                  permissions?.edit != false, !needsDelete || permissions?.delete != false else { return false }
            guard let org = item.organizationId else { return true }
            guard edit == true || permissions?.edit == true,
                  let vault = organizations.first(where: { $0.id == org && $0.accountId == item.accountId })
            else { return false }
            if item.collectionIds.isEmpty { return vault.canManage }
            return item.collectionIds.allSatisfy { id in
                vault.children.contains { $0.id == id && $0.accountId == item.accountId && $0.canWrite }
            }
        }
    }

    private static func matches(_ item: VaultItem, _ cipher: SyncResponse.Cipher, _ key: SymmetricKeyPair, raw: Data) throws -> Bool {
        func plain(_ input: String?) throws -> Exact {
            Exact(try input.map { try EncString($0).decryptString(with: key) })
        }
        guard try plain(cipher.name) == Exact(item.name), try plain(cipher.notes) == Exact(item.notes) else { return false }
        if item.kind == .login {
            guard let login = cipher.login, login.fido2Credentials?.isEmpty != false,
                  try plain(login.username) == Exact(item.username), try plain(login.password) == Exact(item.password),
                  try plain(login.totp) == Exact(item.totpSecret),
                  VaultDecoder.date(login.passwordRevisionDate) == item.passwordRevised else { return false }
        } else {
            // Read the raw property map so a future field or a broken encrypted
            // value omitted by the display decoder cannot masquerade as empty.
            guard cipher.login == nil, let root = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return false }
            if item.kind == .note {
                guard let note = root["secureNote"] as? [String: Any], note["type"] as? Int == 0 else { return false }
            } else {
                guard let object = CipherEditor.Kind(rawValue: cipher.type)?.propertyObject,
                      let properties = root[object] as? [String: Any] else { return false }
                var decoded: [String: Exact] = [:]
                for (name, value) in properties where !(value is NSNull) {
                    guard let text = value as? String else { return false }
                    let property = try plain(text)
                    if !property.text.isEmpty { decoded[name] = property }
                }
                guard decoded == item.properties.mapValues({ Exact($0) }) else { return false }
            }
        }

        let websites = item.websites, uris = cipher.login?.uris ?? [], fields = cipher.fields ?? [], history = cipher.passwordHistory ?? []
        guard uris.count == websites.count, fields.count == item.customFields.count,
              history.count == item.passwordHistory.count else { return false }
        for (row, site) in zip(uris, websites) {
            guard try plain(row.uri) == Exact(site), row.match == item.uriMatches[site]?.rawValue else { return false }
        }
        for (row, field) in zip(fields, item.customFields) {
            guard row.type == field.kind.rawValue, try plain(row.name) == Exact(field.name),
                  try plain(row.value) == Exact(field.value) else { return false }
        }
        for (row, entry) in zip(history, item.passwordHistory) {
            guard try plain(row.password) == Exact(entry.password),
                  VaultDecoder.date(row.lastUsedDate) == entry.date else { return false }
        }
        return true
    }

    /// Check the original arrays too. The convenience accessors omit malformed
    /// records, and a missing value must not make a partial projection look complete.
    private static func matches(_ item: VaultItem, _ blob: CipherBlob) -> Bool {
        func list(_ value: CBORValue?) -> [CBORValue]? {
            guard let value, !value.isNull else { return [] }
            return value.arrayValue
        }
        func same(_ value: CBORValue?, _ expected: String?) -> Bool {
            guard let value, !value.isNull else { return expected?.isEmpty != false }
            guard let text = value.stringValue else { return false }
            return Exact(text) == Exact(expected)
        }
        let content = CBORValue.map(blob.content), data = CBORValue.map(blob.typeDataMap)
        let websites = item.websites
        guard blob.kind?.rawValue == item.kind.rawValue, list(data["fido2Credentials"])?.isEmpty == true,
              same(content["name"], item.name), same(content["notes"], item.notes),
              let uris = list(data["uris"]), uris.count == websites.count,
              let fields = list(content["fields"]), fields.count == item.customFields.count,
              let history = list(content["passwordHistory"]), history.count == item.passwordHistory.count
        else { return false }
        switch item.kind {
        case .login:
            guard same(data["username"], item.username), same(data["password"], item.password),
                  same(data["totp"], item.totpSecret),
                  VaultDecoder.date(data["passwordRevisionDate"]?.stringValue) == item.passwordRevised else { return false }
        case .note:
            guard data["secureNoteType"]?.intValue == 0 else { return false }
        default:
            guard blob.typeDataMap.allSatisfy({ $0.0.stringValue != nil && ($0.1.isNull || $0.1.stringValue != nil) }),
                  blob.stringProperties.mapValues({ Exact($0) }) == item.properties.mapValues({ Exact($0) }) else { return false }
        }
        for (row, site) in zip(uris, websites) {
            let rule = item.uriMatches[site].map { CBORValue.int(Int64($0.rawValue)) } ?? .null
            guard same(row["uri"], site), (row["match"] ?? .null) == rule else { return false }
        }
        for (row, field) in zip(fields, item.customFields) {
            guard row["type"]?.intValue == Int64(field.kind.rawValue),
                  same(row["name"], field.name), same(row["value"], field.value) else { return false }
        }
        for (row, entry) in zip(history, item.passwordHistory) {
            guard same(row["password"], entry.password),
                  VaultDecoder.date(row["lastUsedDate"]?.stringValue) == entry.date else { return false }
        }
        return true
    }
}
