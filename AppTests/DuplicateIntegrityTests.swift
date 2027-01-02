import TriCrypto
import VaultwardenAPI
import XCTest

final class DuplicateIntegrityTests: XCTestCase {
    private typealias Object = [String: Any]
    private var key: SymmetricKeyPair {
        get throws { try SymmetricKeyPair(combined: Data(repeating: 7, count: 64)) }
    }

    private func cipher(sealed: Bool = false, password: String = "test-password") throws -> Object {
        let site = "https://example.org"
        var edit = CipherEdit(name: "Example", notes: "sample", username: "alex",
                              password: password, totp: "JBSWY3DPEHPK3PXP")
        edit.uris = [site]
        edit.uriMatches = [site: .exact]
        edit.customFields = [.init(name: "Code", value: "test", kind: .hidden)]
        var raw: Object = ["id": "login", "type": 1, "revisionDate": "2026-01-01T12:00:00Z"]
        if sealed {
            raw["data"] = try CipherBlob(kind: .login, edit: edit).seal(key: key)
        } else {
            let body = try CipherEditor.newCipher(kind: .login, edit: edit, key: key)
            raw.merge(try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? Object)) { first, _ in first }
        }
        return raw
    }

    private func decoded(_ raw: Object) throws -> VaultItem {
        let sync: Object = ["profile": ["id": "a", "email": "alex@example.org", "key": ""], "ciphers": [raw]]
        let data = try JSONSerialization.data(withJSONObject: sync)
        return try XCTUnwrap(VaultDecoder.decode(data, userKey: key, accountId: "a").items.first)
    }

    private func allows(_ raw: Object, as item: VaultItem? = nil, organizations: [Grouping] = []) throws -> Bool {
        let data = try JSONSerialization.data(withJSONObject: raw)
        return try DuplicateIntegrity.allows(item ?? decoded(raw), raw: data, key: key, organizations: organizations)
    }

    func testLegacyAndSealedLoginsMustMatchTheReviewedBytesAndRevision() throws {
        for sealed in [false, true] {
            var raw = try cipher(sealed: sealed, password: "caf\u{e9}")
            let item = try decoded(raw)
            XCTAssertTrue(try allows(raw, as: item))
            XCTAssertFalse(try allows(cipher(sealed: sealed, password: "cafe\u{301}"), as: item))
            raw["revisionDate"] = "2026-01-01T12:00:01Z"
            XCTAssertFalse(try allows(raw, as: item))
            raw["revisionDate"] = nil
            XCTAssertFalse(try allows(raw))
        }
    }

    func testLegacyDataMirrorsAreAllowedButUnknownEnvelopesAreNot() throws {
        var raw = try cipher()
        let login = try XCTUnwrap(raw["login"] as? Object)
        raw["data"] = login
        XCTAssertTrue(try allows(raw))
        raw["data"] = String(decoding: try JSONSerialization.data(withJSONObject: login), as: UTF8.self)
        XCTAssertTrue(try allows(raw))
        raw["data"] = #"{"format_version":2,"envelope":"future","wrapped_cek":"unknown"}"#
        XCTAssertFalse(try allows(raw))
    }

    func testUnreadableFieldsAreNotEmptySlots() throws {
        let original = try cipher()
        var raw = original
        raw["notes"] = "broken"
        XCTAssertNil(try decoded(raw).notes)
        XCTAssertFalse(try allows(raw))
        for key in ["totp", "password", "username"] {
            raw = original
            var login = try XCTUnwrap(raw["login"] as? Object)
            login[key] = "broken"
            raw["login"] = login
            XCTAssertFalse(try allows(raw))
        }
        raw = original
        raw["fields"] = [["type": 1, "value": "broken"] as Object]
        XCTAssertFalse(try allows(raw))
        raw["fields"] = [["type": 99]]
        XCTAssertFalse(try allows(raw))
        raw = original
        raw["passwordHistory"] = [["password": "broken"]]
        XCTAssertFalse(try allows(raw))
    }

    func testDroppedOrAmbiguousWebsiteRulesBlockMerge() throws {
        var raw = try cipher()
        var login = try XCTUnwrap(raw["login"] as? Object)
        let site = try XCTUnwrap((login["uris"] as? [Object])?.first)
        let uri = try XCTUnwrap(site["uri"] as? String)
        let invalid: [[Object]] = [
            [site, ["uri": "broken"]],
            [["uri": uri, "match": 99]],
            [site, ["uri": uri, "match": URIMatch.never.rawValue]]
        ]
        for sites in invalid {
            login["uris"] = sites
            raw["login"] = login
            XCTAssertFalse(try allows(raw))
        }
    }

    func testAttachmentAndPasskeyMetadataBlockEvenWithoutUsableCredentials() throws {
        for sealed in [false, true] {
            var raw = try cipher(sealed: sealed)
            raw["attachments"] = [["id": "attachment", "key": "broken"]]
            XCTAssertTrue(try decoded(raw).attachments.isEmpty)
            XCTAssertFalse(try allows(raw))
        }
        var raw = try cipher()
        let reviewed = try decoded(raw)
        var login = try XCTUnwrap(raw["login"] as? Object)
        login["fido2Credentials"] = [["credentialId": "broken"]]
        raw["login"] = login
        XCTAssertFalse(try allows(raw, as: reviewed))
    }

    func testMalformedSealedFieldsAreNotDroppedDuringComparison() throws {
        var raw = try cipher(sealed: true)
        let sealed = try XCTUnwrap(raw["data"] as? String)
        let blob = try CipherBlob.unseal(sealed, key: key)
        let content = blob.content + [(.text("passwordHistory"), CBORValue.array([.null]))]
        let malformed = try CipherBlob(cbor: .map([(.text("version"), .text("1")), (.text("content"), .map(content))]))
        raw["data"] = try malformed.seal(key: key)
        XCTAssertTrue(try decoded(raw).passwordHistory.isEmpty)
        XCTAssertFalse(try allows(raw))
    }

    func testReadOnlyIsDistinctFromHiddenAndSharedLoginsNeedExplicitReadAccess() throws {
        var raw = try cipher()
        var item = try decoded(raw)
        func canView() throws -> Bool {
            DuplicateIntegrity.allowsViewing(item, raw: try JSONSerialization.data(withJSONObject: raw))
        }
        raw["readOnly"] = true
        XCTAssertTrue(try canView())
        XCTAssertFalse(try allows(raw))
        raw["viewPassword"] = false
        XCTAssertFalse(try canView())
        raw["viewPassword"] = nil
        item.organizationId = "org"
        raw["organizationId"] = "org"
        XCTAssertFalse(try canView())
        raw["viewPassword"] = true
        XCTAssertTrue(try canView())
        raw["permissions"] = ["viewPassword": false]
        XCTAssertFalse(try canView())
        raw["permissions"] = nil
        raw["hidePasswords"] = true
        XCTAssertFalse(try canView())
    }

    func testViewingRequiresTheRightLoginAndCurrentProtection() throws {
        let raw = try cipher(sealed: true)
        let item = try decoded(raw)
        let changes: [Object] = [
            ["reprompt": 1], ["id": "another"], ["organizationId": "org"],
            ["collectionIds": ["different"]], ["deletedDate": "2026-02-01T12:00:00Z"]
        ]
        for change in changes {
            let altered = raw.merging(change) { _, value in value }
            let data = try JSONSerialization.data(withJSONObject: altered)
            XCTAssertFalse(DuplicateIntegrity.allowsViewing(item, raw: data))
        }
    }

    func testSharedVaultRequiresEveryCollectionAndCurrentCipherAccess() throws {
        var raw = try cipher()
        var item = try decoded(raw)
        item.organizationId = "org"
        item.collectionIds = ["one", "two"]
        raw["organizationId"] = "org"
        raw["collectionIds"] = item.collectionIds
        raw["viewPassword"] = true
        raw["edit"] = true
        let children = item.collectionIds.map { Grouping(id: $0, name: $0, accountId: "a", canWrite: true) }
        var vault = Grouping(id: "org", name: "Work", children: children, accountId: "a")
        XCTAssertTrue(try allows(raw, as: item, organizations: [vault]))
        let restrictions: [Object] = [
            ["viewPassword": false], ["hidePasswords": true], ["readOnly": true], ["edit": false],
            ["permissions": ["edit": false]], ["permissions": ["delete": false]]
        ]
        for restriction in restrictions {
            let restricted = raw.merging(restriction) { _, value in value }
            XCTAssertFalse(try allows(restricted, as: item, organizations: [vault]))
        }
        vault.children[1].canWrite = false
        XCTAssertFalse(try allows(raw, as: item, organizations: [vault]))
        vault.children = children
        vault.accountId = "another-account"
        XCTAssertFalse(try allows(raw, as: item, organizations: [vault]))
    }
}

extension DuplicateIntegrityTests {
    private func importCipher(_ kind: CipherEditor.Kind, sealed: Bool) throws -> Object {
        var edit = CipherEdit(name: "Example", notes: "Reviewed")
        if kind == .secureNote {
            edit.customFields = [.init(name: "Hidden", value: "example", kind: .hidden)]
        } else {
            let property: String = switch kind {
            case .card: "code"
            case .identity: "firstName"
            case .bankAccount: "accountNumber"
            case .passport, .driversLicense: "firstName"
            default: "privateKey"
            }
            edit.properties[property] = "caf\u{e9}"
        }
        var raw: Object = ["id": "saved", "type": kind.rawValue, "revisionDate": "2026-01-01T12:00:00Z"]
        if sealed {
            raw["data"] = try CipherBlob(kind: kind, edit: edit).seal(key: key)
        } else {
            let body = try CipherEditor.newCipher(kind: kind, edit: edit, key: key)
            raw.merge(try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? Object)) { first, _ in first }
        }
        return raw
    }

    private func allowsImport(_ raw: Object, as item: VaultItem? = nil) throws -> Bool {
        let data = try JSONSerialization.data(withJSONObject: raw)
        return try DuplicateIntegrity.allows(item ?? decoded(raw), raw: data, key: key, organizations: [], forImport: true)
    }

    func testImportValidatesLegacyAndSealedDocumentsAgainstRawFields() throws {
        for sealed in [false, true] {
            for kind in [CipherEditor.Kind.card, .identity, .bankAccount, .driversLicense, .passport] {
                var raw = try importCipher(kind, sealed: sealed)
                var item = try decoded(raw)
                XCTAssertTrue(try allowsImport(raw, as: item), "\(kind) \(sealed)")
                XCTAssertFalse(try allows(raw, as: item)) // Watchtower still only handles logins.
                let property = try XCTUnwrap(item.properties.keys.first)
                item.properties[property] = "cafe\u{301}"
                XCTAssertFalse(try allowsImport(raw, as: item))
                if !sealed {
                    raw[try XCTUnwrap(kind.propertyObject)] = [property: "malformed"]
                    let unreadable = try decoded(raw)
                    XCTAssertTrue(unreadable.properties.isEmpty)
                    XCTAssertFalse(try allowsImport(raw, as: unreadable))
                }
            }
        }
    }

    func testImportChecksSecureNoteFieldsAndDoesNotNeedPermissionToTrash() throws {
        for sealed in [false, true] {
            var raw = try importCipher(.secureNote, sealed: sealed)
            raw["permissions"] = ["delete": false, "edit": true]
            var item = try decoded(raw)
            XCTAssertTrue(try allowsImport(raw, as: item))
            item.customFields.removeAll()
            XCTAssertFalse(try allowsImport(raw, as: item))
            raw["readOnly"] = true
            XCTAssertFalse(try allowsImport(raw))
            let readable = try decoded(raw)
            XCTAssertTrue(DuplicateIntegrity.allowsViewing(readable, raw: try JSONSerialization.data(withJSONObject: raw),
                                                         forImport: true))
            raw["hidePasswords"] = true
            XCTAssertFalse(DuplicateIntegrity.allowsViewing(readable, raw: try JSONSerialization.data(withJSONObject: raw),
                                                          forImport: true))
        }
        var raw = try importCipher(.secureNote, sealed: false)
        raw["secureNote"] = ["type": 99]
        XCTAssertFalse(try allowsImport(raw))
    }
}
