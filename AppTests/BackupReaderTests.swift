import TriCrypto
import VaultwardenAPI
import XCTest

/// Exercise the actual local file reader, including the separate outcomes for
/// opening a backup and recovering all the original important fields.
@MainActor
final class BackupReaderTests: XCTestCase {
    private var source: BackupCheck.Source {
        let entry = VaultItem(id: "private-id", accountId: "a", kind: .note, name: "private-name", username: nil,
                              host: nil, password: nil, totp: nil, notes: "private-notes", favorite: false)
        return .init(items: [entry], accountID: "a", organizationID: nil)
    }

    private func backup(notes: String = "private-notes") throws -> Data {
        try VaultExport.json(folders: [], items: [["name": "private-name", "type": 2, "notes": notes]])
    }

    private func file(_ name: String = "private-file.json") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent(name)
    }

    private func check(_ url: URL, password: String? = nil, key: SymmetricKeyPair? = nil) async throws -> BackupCheck.Result {
        let outcome = try await BackupCheck.read(url, password: password, accountKey: key, source: source)
        XCTAssertFalse(String(reflecting: outcome).contains("private-"), "Reports must not retain names or field values")
        return outcome
    }

    func testSavedFileIsReopenedAndNeverChangedByAnEncryptedBackupCheck() async throws {
        let url = try file()
        let password = "private-password"
        let encrypted = try VaultExport.passwordProtected(backup(), password: password, kdf: .pbkdf2(iterations: 10_000))
        try VaultExport.save(encrypted, to: url)
        let required = try await check(url)
        XCTAssertEqual(required, .filePassword(wrong: false))
        let wrong = try await check(url, password: "private-wrong")
        XCTAssertEqual(wrong, .filePassword(wrong: true))
        let retried = try await check(url, password: password)
        guard case .readable(let report) = retried else { return XCTFail("Could not open the saved encrypted file") }
        XCTAssertTrue(report.matches)
        XCTAssertEqual(report.fileCount, 1)
        XCTAssertEqual(try Data(contentsOf: url), encrypted)

        // An older backup at exactly the same path and with the same number
        // of entries is readable, but its notes no longer match.
        let changed = try backup(notes: "private-earlier")
        try VaultExport.save(changed, to: url)
        let reread = try await check(url)
        guard case .readable(let mismatch) = reread else { return XCTFail("Could not open the replaced file") }
        XCTAssertFalse(mismatch.matches)
        XCTAssertEqual(mismatch.fileCount, report.fileCount)
        XCTAssertEqual(mismatch.rows, [.init(id: 0, issues: [.notes])])
        XCTAssertEqual(try Data(contentsOf: url), changed)
    }

    func testAccountProtectedBackupNeedsItsOwnKeyAndCannotUseTheFilePassword() async throws {
        let key = try SymmetricKeyPair(combined: Data(repeating: 1, count: 64))
        let other = try SymmetricKeyPair(combined: Data(repeating: 2, count: 64))
        func seal(_ text: String) throws -> String { try EncString.encrypt(Data(text.utf8), with: key).description }
        let doc: [String: Any] = [
            "encrypted": true, "encKeyValidation_DO_NOT_EDIT": try seal("private-check"),
            "items": [["name": try seal("private-name"), "type": 2, "notes": try seal("private-notes")]]
        ]
        let url = try file()
        try VaultExport.save(JSONSerialization.data(withJSONObject: doc), to: url)
        let wrong = try await check(url, password: "private-password", key: other)
        XCTAssertEqual(wrong, .otherAccount)
        let correct = try await check(url, key: key)
        guard case .readable(let report) = correct else { return XCTFail("Expected the original account to read its file") }
        XCTAssertTrue(report.matches)
    }

    func testUnsupportedRowsKeepOnlySourcePositionsEvenWhenNoneCanBeRestored() async throws {
        let url = try file("private-data.csv")
        let rows = (1...8).map { "private-name-\($0),private-type-\($0)," }
        let csv = Data((["name,type,login_uri", ""] + rows).joined(separator: "\n").utf8)
        try VaultExport.save(csv, to: url)
        let outcome = try await check(url)
        guard case .readable(let report) = outcome else { return XCTFail("Recognized file with unsupported rows") }
        XCTAssertFalse(report.matches)
        XCTAssertEqual(report.problemCount, 8)
        XCTAssertEqual(report.problemPositions, Array(3...10))
        XCTAssertEqual(report.fileCount, 0)
        XCTAssertEqual(try Data(contentsOf: url), csv)

        let json = try VaultExport.json(folders: [], items: [["type": 2, "name": "private-name", "notes": "private-notes"],
                                                             ["type": 99, "name": "private-unknown"]])
        try VaultExport.save(json, to: url)
        let mixed = try await check(url)
        guard case .readable(let partial) = mixed else { return XCTFail("Expected content detection despite file extension") }
        XCTAssertEqual(partial.problemPositions, [2])
        XCTAssertEqual(partial.fileCount, 1)
        XCTAssertFalse(partial.matches)
    }

    func testUnreadableEmptyInvalidAndKeePassFilesNeverReportCompletion() async throws {
        let url = try file()
        let missing = try await check(url)
        XCTAssertEqual(missing, .inaccessible)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try VaultExport.save(Data(), to: url)
        let empty = try await check(url)
        XCTAssertEqual(empty, .empty)
        try VaultExport.save(Data("private-invalid,data\none,two".utf8), to: url)
        let invalid = try await check(url)
        XCTAssertEqual(invalid, .unsupported)
        let kdbx = try KeePassExport.kdbx(folders: [], items: [["type": 2, "name": "private-name"]],
                                          databaseName: "private-database", password: "private-password",
                                          kdf: .init(iterations: 1, memoryMiB: 8, parallelism: 1))
        try VaultExport.save(kdbx, to: url)
        let notChecked = try await check(url, password: "private-password")
        XCTAssertEqual(notChecked, .keepass)
        XCTAssertEqual(try Data(contentsOf: url), kdbx)
    }

    func testCancelledTrialReadCannotPublishAResult() async throws {
        let url = try file()
        let saved = try backup()
        try VaultExport.save(saved, to: url)
        let reference = source
        let read = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BackupCheck.read(url, password: nil, accountKey: nil, source: reference)
        }
        do {
            _ = try await read.value
            XCTFail("A cancelled check must not publish even an otherwise successful report")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: url), saved)
    }
}
