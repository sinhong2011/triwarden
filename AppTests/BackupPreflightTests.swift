import TriCrypto
import VaultwardenAPI
import XCTest

final class BackupPreflightTests: XCTestCase {
    private func item(_ id: String, _ kind: VaultItem.Kind = .login, account: String = "a", org: String? = nil) -> VaultItem {
        VaultItem(id: id, accountId: account, kind: kind, name: "private-title", username: "private-username",
                  host: nil, password: kind == .login ? "private-password" : nil, totp: nil, notes: "private-note",
                  favorite: false, organizationId: org)
    }

    private func passkey(_ id: String) -> PasskeyCredential {
        PasskeyCredential(credentialId: id, keyValue: "private-passkey", rpId: "private-site")
    }

    func testScopeKeepsOnlyTheSelectedAccountVaultAndItsGroupsEvenWithRepeatedIDs() {
        let items = [item("id", account: "b", org: "org"), item("id"), item("id", org: "org"), item("id", org: "other")]
        let local = Grouping(id: "same", name: "Personal", accountId: "a")
        let other = Grouping(id: "same", name: "Other", accountId: "b")
        let collection = Grouping(id: "same", name: "Shared", accountId: "a")
        let orgs = [Grouping(id: "org", name: "Work", children: [other], accountId: "b"),
                    Grouping(id: "org", name: "Work", children: [collection, other], accountId: "a")]
        let shared = BackupCheck.Source(items: items, accountID: "a", organizationID: "org",
                                        folders: [other, local], organizations: orgs)
        XCTAssertTrue(shared.organization)
        XCTAssertEqual(shared.items, [items[2]])
        XCTAssertEqual(shared.groups, [collection])
        let personal = BackupCheck.Source(items: items, accountID: "a", organizationID: nil, folders: [other, local], organizations: orgs)
        XCTAssertFalse(personal.organization)
        XCTAssertEqual(personal.items, [items[1]])
        XCTAssertEqual(personal.groups, [local])
    }

    func testUndecodableAttachmentsAreStillMissingFromAnOtherwiseMatchingBackup() throws {
        let notes = [item("plain", .note), item("has-file", .note)]
        let rows: [[String: Any]] = notes.map { ["type": 2, "name": $0.name, "notes": $0.notes ?? ""] }
        let preview = try VaultImport.preview(VaultExport.json(folders: [], items: rows))
        var source = BackupCheck.Source(items: notes, accountID: "a", organizationID: nil)
        XCTAssertTrue(source.items.allSatisfy { $0.attachments.isEmpty })
        XCTAssertTrue(BackupCheck.forecast(source, format: .json).matches)
        XCTAssertTrue(BackupCheck.compare(preview, to: source).matches)

        source.unavailableAttachments = ["has-file"]
        for report in [BackupCheck.forecast(source, format: .json), BackupCheck.compare(preview, to: source)] {
            XCTAssertFalse(report.matches)
            XCTAssertEqual(report.fileCount, report.itemCount)
            XCTAssertEqual(report.rows, [.init(id: 1, issues: [.attachments])])
        }
    }

    func testOnlyProtectedLiveItemsInTheSelectedVaultRequireAPrompt() {
        var other = item("same", account: "b")
        var shared = item("shared", org: "team")
        var trash = item("trashed")
        other.reprompt = true
        shared.reprompt = true
        trash.reprompt = true
        trash.isDeleted = true
        let items = [other, shared, trash, item("same")]
        XCTAssertFalse(BackupCheck.Source(items: items, accountID: "a", organizationID: nil).hasProtectedItems)
        XCTAssertTrue(BackupCheck.Source(items: items, accountID: "a", organizationID: "team").hasProtectedItems)
        XCTAssertTrue(BackupCheck.Source(items: items, accountID: "b", organizationID: nil).hasProtectedItems)
    }

    func testTrashDoesNotBlockExportAndArchivedAttachmentsAreReportedForEveryFormat() throws {
        var discarded = item("private-id", .unsupported)
        discarded.isDeleted = true
        var active = item("private-active")
        active.archived = .now
        active.attachments = [.init(id: "file", fileName: "private-file", size: 1, sizeName: "1 B",
                                    fileKey: try SymmetricKeyPair(combined: Data(repeating: 3, count: 64)))]
        let source = BackupCheck.Source(items: [discarded, active], accountID: "a", organizationID: nil, incomplete: true)
        for format in VaultExport.Format.allCases {
            let report = BackupCheck.forecast(source, format: format)
            XCTAssertEqual(report.itemCount, 1)
            XCTAssertEqual(report.fileCount, 1)
            XCTAssertTrue(report.incomplete)
            XCTAssertEqual(report.rows, [.init(id: 0, issues: [.trash]), .init(id: 1, issues: [.attachments, .archived])])
            XCTAssertFalse(String(reflecting: report).contains("private-"))
        }
    }

    func testUnsupportedLiveTypeBlocksExportInsteadOfOfferingAnotherIncompatibleFormat() {
        let source = BackupCheck.Source(items: [item("good"), item("future", .unsupported)], accountID: "a", organizationID: nil)
        for format in VaultExport.Format.allCases {
            let report = BackupCheck.forecast(source, format: format)
            XCTAssertEqual(report.itemCount, 2)
            XCTAssertEqual(report.fileCount, 0)
            XCTAssertEqual(report.rows, [.init(id: 1, issues: [.unsupported])])
            XCTAssertFalse(BackupCheck.recommendsJSON(report, format: format))
        }
        let empty = BackupCheck.Source(items: [], accountID: "a", organizationID: nil)
        XCTAssertFalse(BackupCheck.recommendsJSON(BackupCheck.forecast(empty, format: .csv), format: .csv))
    }

    func testCSVForecastMatchesActualCountAndFlagsLossesWithoutRecordingValues() throws {
        var login = item("private-id")
        login.uris = ["https://private-site/"]
        login.uriMatches = [login.uris[0]: .exact]
        login.passwordHistory = [.init(password: "private-previous")]
        login.passkeys = [passkey("private-key-id")]
        login.reprompt = true
        login.favorite = true
        var note = item("key", .note)
        note.customFields = [.init(name: APIKeyTemplate.keyField, value: "private-key", kind: .hidden),
                             .init(name: APIKeyTemplate.serviceField, value: "private-service", kind: .text)]
        let items = [login, note, item("credit", .card), item("ssh", .sshKey), item("id", .identity),
                     item("doc", .passport), item("bank", .bankAccount), item("licence", .driversLicense)]
        let source = BackupCheck.Source(items: items, accountID: "a", organizationID: nil)
        let report = BackupCheck.forecast(source, format: .csv)
        let actual = VaultExport.csv(folders: [], items: items.map { ["type": $0.kind.rawValue, "name": $0.name] })
        XCTAssertEqual(report.fileCount, try VaultImport.preview(actual.data).items.count)
        XCTAssertEqual(report.itemCount - report.fileCount, actual.skipped)
        XCTAssertEqual(report.rows[0].issues, [.websites, .history, .passkey])
        XCTAssertEqual(report.rows[1].issues, [.customFields, .apiKey])
        XCTAssertEqual(report.rows.filter { $0.issues == [.skipped] }.count, 6)
        XCTAssertFalse(String(reflecting: report).contains("private-"))
        XCTAssertTrue(BackupCheck.recommendsJSON(report, format: .csv))
        for format in [VaultExport.Format.encryptedJSON, .json] {
            let json = BackupCheck.forecast(source, format: format)
            XCTAssertEqual(json.fileCount, items.count)
            XCTAssertTrue(json.rows.isEmpty)
            XCTAssertEqual(BackupCheck.recommendsJSON(json, format: format), format == .json)
        }
    }

    func testSharedMembershipCanRoundTripInJSONAndCSVButKeePassPicksOneGroup() {
        let org = Grouping(id: "org", name: "Work", children: [.init(id: "1", name: "Ops"), .init(id: "2", name: "Sales")])
        var shared = item("shared", org: org.id)
        shared.collectionIds = ["2", "1"]
        shared.favorite = true
        shared.passkeys = [passkey("one"), passkey("two")]
        shared.reprompt = true
        shared.passwordHistory = [.init(password: "private-old")]
        let source = BackupCheck.Source(items: [shared], accountID: "a", organizationID: org.id, organizations: [org])
        XCTAssertTrue(BackupCheck.forecast(source, format: .encryptedJSON).rows.isEmpty)
        XCTAssertEqual(BackupCheck.forecast(source, format: .csv).rows.first?.issues, [.favorite, .passkey, .history])
        let kdbx = BackupCheck.forecast(source, format: .kdbx)
        XCTAssertEqual(kdbx.rows.first?.issues, [.collections, .passkey, .reprompt])
        XCTAssertTrue(BackupCheck.recommendsJSON(kdbx, format: .kdbx))
    }

    func testCSVDelimitersAndMissingReferencesAreDistinguishedFromValidSharedAssignments() {
        let org = Grouping(id: "org", name: "Work", children: [.init(id: "1", name: "Marketing, Sales")])
        var shared = item("shared", org: org.id)
        shared.collectionIds = ["1"]
        shared.uris = ["https://example.org/a,b"]
        var missing = item("missing", org: org.id)
        missing.collectionIds = ["deleted"]
        missing.folderId = "personal"
        let source = BackupCheck.Source(items: [shared, missing], accountID: "a", organizationID: org.id, organizations: [org])
        XCTAssertEqual(BackupCheck.forecast(source, format: .csv).rows.first?.issues, [.collections, .websites])
        XCTAssertEqual(BackupCheck.forecast(source, format: .json).rows, [.init(id: 1, issues: [.collections, .folder])])
    }

    func testEmptyFoldersAndFoldersUsedOnlyBySkippedItemsAreCountedOnRestore() {
        let folders: [Grouping] = [.init(id: "1", name: "Duplicate"), .init(id: "2", name: "Duplicate"),
                                   .init(id: "3", name: "Cards"), .init(id: "4", name: "Empty")]
        let items = (1...3).map { index in
            var login = item(String(index), index == 3 ? .card : .login)
            login.folderId = String(index)
            return login
        }
        let source = BackupCheck.Source(items: items, accountID: "a", organizationID: nil, folders: folders)
        let csv = BackupCheck.forecast(source, format: .csv)
        XCTAssertEqual(csv.unusedGroupCount, 2)
        XCTAssertEqual(csv.rows.map(\.issues), [[.folder], [.folder], [.skipped]])
        let json = BackupCheck.forecast(source, format: .encryptedJSON)
        XCTAssertEqual(json.unusedGroupCount, 1)
        XCTAssertTrue(json.rows.isEmpty)
        XCTAssertEqual(BackupCheck.forecast(source, format: .kdbx).unusedGroupCount, 0)
    }
}
