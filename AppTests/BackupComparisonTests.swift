import TriCrypto
import VaultwardenAPI
import XCTest

final class BackupComparisonTests: XCTestCase {
    private func login(_ id: String = "saved", password: String = "saved-secret") -> VaultItem {
        VaultItem(id: id, accountId: "work", name: "Private title", username: "alex@example.org", host: "example.org",
                  password: password, totp: nil, notes: "private-notes", uris: ["https://example.org"], favorite: false)
    }

    private func fileLogin(password: String = "saved-secret", name: String = "Private title",
                           details: [String: Any] = [:]) -> [String: Any] {
        var login: [String: Any] = ["username": "alex@example.org", "password": password, "uris": [["uri": "https://example.org"]]]
        login.merge(details) { _, value in value }
        return ["type": 1, "name": name, "login": login, "notes": "private-notes"]
    }

    private func check(_ rows: [[String: Any]], against saved: [VaultItem], groups: [Grouping] = [],
                       organization: Bool = false, incomplete: Bool = false) throws -> BackupCheck.Report {
        let folders = groups.map { ["id": $0.id, "name": $0.name] }
        let data = try organization ? VaultExport.json(collections: folders, items: rows)
                                    : VaultExport.json(folders: folders, items: rows)
        let file = try VaultImport.preview(data, includeProblemOnlyFiles: true)
        return BackupCheck.compare(file, to: .init(items: saved, groups: groups, organization: organization, incomplete: incomplete))
    }

    func testExactRowsAreConsumedOnceEvenWhenNamesAndCountsMatch() throws {
        let saved = [login("a"), login("b", password: "different")]
        for rows in [[fileLogin(password: "changed"), fileLogin()], [fileLogin(), fileLogin(password: "changed")], [fileLogin(), fileLogin()]] {
            let report = try check(rows, against: saved)
            XCTAssertEqual(report.fileCount, report.itemCount)
            XCTAssertEqual(report.rows, [.init(id: 1, issues: [.password])])
        }
        let identical = try check([fileLogin()], against: [login("a"), login("b")])
        XCTAssertEqual(identical.rows, [.init(id: 1, issues: [.missing])])
        let reordered = try check([fileLogin(password: "different"), fileLogin()], against: saved)
        XCTAssertTrue(reordered.rows.isEmpty)
        XCTAssertEqual(reordered.extraCount, 0)
        XCTAssertTrue(reordered.matches)
    }

    func testExtraAndUnsupportedFileRowsNeverCancelOutMissingVaultEntries() throws {
        let unknown: [String: Any] = ["name": "unknown-item", "type": 999]
        let report = try check([fileLogin(), unknown, ["name": "private-extra", "type": 2]], against: [login(), login("b")])
        XCTAssertEqual(report.fileCount, 2)
        XCTAssertEqual(report.itemCount, 2)
        XCTAssertEqual(report.extraCount, 1)
        XCTAssertEqual(report.extraIndices, [1])
        XCTAssertEqual(report.problemCount, 1)
        XCTAssertEqual(report.rows, [.init(id: 1, issues: [.missing])])
        XCTAssertFalse(String(reflecting: report).contains("private-extra"))
        let unsupported = try check([unknown], against: [login()])
        XCTAssertEqual(unsupported.fileCount, 0)
        XCTAssertEqual(unsupported.problemCount, 1)
        XCTAssertEqual(unsupported.rows.first?.issues, [.missing])
    }

    func testChangedLoginFieldsUseExactBytesAndReportNeverContainsSecrets() throws {
        var saved = login(password: "caf\u{e9}")
        saved.totpSecret = "private-code"
        saved.uriMatches = ["https://example.org": .exact]
        saved.reprompt = true
        saved.favorite = true
        saved.passwordHistory = [.init(password: "private-history")]
        saved.customFields = [.init(name: "private-field", value: "private-value", kind: .hidden)]
        var row = fileLogin(password: "cafe\u{301}", details: ["totp": "other-code"])
        row["notes"] = "other-notes"
        let report = try check([row], against: [saved])
        XCTAssertEqual(report.rows.first?.issues, [.password, .notes, .websites, .totp, .favorite, .reprompt, .history, .customFields])
        for secret in ["Private title", "alex@", "example.org", "caf", "private-", "other-"] {
            XCTAssertFalse(String(reflecting: report).contains(secret))
        }
    }

    func testSamePasskeyIDAloneCannotVerifyItsKeySiteOrCounter() throws {
        let id = "b64.AAECAwQFBgcICQoLDA0ODw"
        var saved = login()
        saved.passkeys = [PasskeyCredential(credentialId: id, keyValue: "private-key", rpId: "example.org", counter: 8)]
        let raw = ["credentialId": id, "keyValue": "private-key", "rpId": "example.org", "counter": "8"]
        func compare(_ credentials: [[String: String]]) throws -> BackupCheck.Report {
            try check([fileLogin(details: ["fido2Credentials": credentials])], against: [saved])
        }
        XCTAssertTrue(try compare([raw]).rows.isEmpty)
        for change in [["keyValue": "other-key"], ["rpId": "elsewhere.example"], ["counter": "9"], ["keyCurve": "unknown"]] {
            let report = try compare([raw.merging(change) { _, new in new }])
            XCTAssertTrue(report.rows.first?.issues.contains(.passkey) == true)
            XCTAssertFalse(String(reflecting: report).contains("-key"))
        }
        XCTAssertEqual(try compare([raw, raw]).rows.first?.issues, [.passkey])
        XCTAssertEqual(try compare([["credentialId": id]]).rows.first?.issues, [.passkey, .unverified])
    }

    func testComparesAPIKeyAndTypedDetailsWithoutRetainingFileControlledPropertyNames() throws {
        var key = VaultItem(id: "key", accountId: "work", kind: .note, name: "Dev", username: nil, host: nil,
                            password: nil, totp: nil, notes: nil, favorite: false)
        key.customFields = [.init(name: "api-key", value: "secret", kind: .hidden)]
        var card = key
        card.kind = .card
        card.properties = ["number": "1234"]
        card.customFields = []
        let field: [String: Any] = ["name": "api-key", "value": "other-secret", "type": 1]
        let file: [[String: Any]] = [["type": 2, "name": "Dev", "fields": [field]],
                                     ["type": 3, "name": "Dev", "card": ["file-controlled": "5678"]]]
        let report = try check(file, against: [key, card])
        XCTAssertEqual(report.rows, [.init(id: 0, issues: [.apiKey]), .init(id: 1, issues: [.details])])
        for secret in ["file-controlled", "5678", "secret"] { XCTAssertFalse(String(reflecting: report).contains(secret)) }
    }

    func testComparesAllOrganizationMembershipsByNameAndCountsEmptyCollections() throws {
        var saved = login()
        saved.organizationId = "org"
        saved.collectionIds = ["a", "b"]
        let groups = [Grouping(id: "a", name: "Team"), Grouping(id: "b", name: "Dev"), Grouping(id: "c", name: "Empty")]
        var row = fileLogin()
        row["collectionIds"] = ["b", "a"]
        let report = try check([row], against: [saved], groups: groups, organization: true)
        XCTAssertTrue(report.rows.isEmpty)
        XCTAssertEqual(report.unusedGroupCount, 1)
        row["collectionIds"] = ["a"]
        XCTAssertEqual(try check([row], against: [saved], groups: groups, organization: true).rows.first?.issues, [.collections])
        row["collectionIds"] = ["a", "b", "missing"]
        XCTAssertEqual(try check([row], against: [saved], groups: groups, organization: true).rows.first?.issues,
                       [.collections, .unverified])
    }

    func testSameNamedFoldersCollapsedByCSVAreNotReportedAsFullyRestored() throws {
        let groups = [Grouping(id: "a", name: "Shared"), Grouping(id: "b", name: "Shared")]
        let items: [VaultItem] = groups.map { group in
            var item = login(group.id)
            item.folderId = group.id
            return item
        }
        let rows: [[String: Any]] = groups.map { group in
            var row = fileLogin()
            row["folderId"] = group.id
            return row
        }
        let data = VaultExport.csv(folders: groups.map { ["id": $0.id, "name": $0.name] }, items: rows).data
        let preview = try VaultImport.preview(data)
        let report = BackupCheck.compare(preview, to: .init(items: items, groups: groups, organization: false, incomplete: false))
        XCTAssertEqual(report.rows.map(\.issues), [[.folder], [.folder]])
        XCTAssertTrue(try check(rows, against: items, groups: groups).matches)
    }

    func testEncryptedBackupIsReadableWithAttachmentsArchiveAndTrashStillExcluded() throws {
        var saved = login()
        saved.attachments = [.init(id: "attachment", fileName: "private-name", size: 9, sizeName: "9 B",
                                  fileKey: try SymmetricKeyPair(combined: Data(repeating: 1, count: 64)))]
        saved.archived = .now
        var trash = login("trash")
        trash.isDeleted = true
        let json = try VaultExport.json(folders: [], items: [fileLogin()])
        let encrypted = try VaultExport.passwordProtected(json, password: "fixture-only", kdf: .pbkdf2(iterations: 10_000))
        let preview = try VaultImport.preview(encrypted, password: "fixture-only")
        let report = BackupCheck.compare(preview, to: .init(items: [saved, trash], groups: [], organization: false, incomplete: false))
        XCTAssertEqual(report.itemCount, 1)
        XCTAssertEqual(report.fileCount, 1)
        XCTAssertEqual(report.rows, [.init(id: 0, issues: [.attachments, .archived]), .init(id: 1, issues: [.trash])])
        XCTAssertFalse(String(reflecting: report).contains("private-name"))
    }

    func testCSVSkipsCardsAndUnknownSourceTypesRemainUnverified() throws {
        var card = login("card")
        card.kind = .card
        var unknown = login("unknown")
        unknown.kind = .unsupported
        let data = VaultExport.csv(folders: [], items: [fileLogin(), ["type": 3, "name": "Private title"]]).data
        let file = try VaultImport.preview(data)
        let report = BackupCheck.compare(file, to: .init(items: [login(), card, unknown], groups: [], organization: false, incomplete: true))
        XCTAssertEqual(report.rows, [.init(id: 1, issues: [.skipped]), .init(id: 2, issues: [.unsupported])])
        XCTAssertEqual(report.itemCount, 3)
        XCTAssertEqual(report.fileCount, 1)
        XCTAssertTrue(report.incomplete)
    }
}
