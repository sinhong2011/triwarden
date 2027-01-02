import XCTest

final class BackupReviewTests: XCTestCase {
    private let session = NSObject()
    private let other = NSObject()
    private let file = URL(fileURLWithPath: "/sample/backup.json")

    private func scope(_ subject: NSObject, account: String = "personal", organization: String? = nil,
                       generation: Int = 1) -> BackupCheck.Scope {
        .init(session: ObjectIdentifier(subject), account: account, organization: organization, generation: generation, incomplete: false)
    }

    func testAnOldFileMustPassTheProtectedItemPromptBeforeAnyComparison() {
        let current = scope(session)
        var check = BackupCheck.Review(scope: current, file: file, saved: false, protected: true)
        XCTAssertEqual(check.stage, .protectedItems(wrong: false))
        check.retry()
        XCTAssertEqual(check.stage, .protectedItems(wrong: true))
        check.finish(.unsupported, request: check.request, current: current)
        XCTAssertEqual(check.stage, .protectedItems(wrong: true))
        check.retry(verified: true)
        XCTAssertEqual(check.stage, .reading)
        XCTAssertEqual(BackupCheck.Review(scope: current, file: file, saved: true, protected: true).stage, .reading)
        XCTAssertEqual(BackupCheck.Review(scope: current, file: file, saved: false, protected: false).stage, .reading)
    }

    func testNoAnswerCanFollowALockReplacementSyncOrVaultChange() {
        let current = scope(session)
        var check = BackupCheck.Review(scope: current, file: file, saved: true, protected: false)
        for changed in [nil, scope(other), scope(session, account: "other"), scope(session, organization: "org"),
                        scope(session, generation: 2)] {
            check.finish(.empty, request: check.request, current: changed)
            XCTAssertEqual(check.stage, .reading)
        }
        check.finish(.filePassword(wrong: false), request: check.request, current: current)
        let stale = check.request
        check.retry()
        check.finish(.unsupported, request: stale, current: current)
        XCTAssertEqual(check.stage, .reading)
        check.finish(.filePassword(wrong: true), request: check.request, current: current)
        XCTAssertEqual(check.stage, .finished(.filePassword(wrong: true)))
        var next = BackupCheck.Review(scope: current, file: file, saved: false, protected: false)
        next.finish(.empty, request: check.request, current: current)
        XCTAssertEqual(next.stage, .reading)
    }

    func testRepeatedIssuesAreGroupedOnceInVaultOrderAndTrashDoesNotReduceMatchCount() {
        let report = BackupCheck.Report(itemCount: 4, fileCount: 3, extraCount: 1, problemCount: 1, incomplete: false, rows: [
            .init(id: 0, issues: [.missing]), .init(id: 1, issues: [.trash]),
            .init(id: 2, issues: [.missing, .attachments]), .init(id: 4, issues: [.missing])
        ])
        XCTAssertEqual(report.groups.map(\.indices), [[0, 4], [1], [2]])
        XCTAssertEqual(report.groups.map(\.issues), [[.missing], [.trash], [.attachments, .missing]])
        XCTAssertEqual(report.matchedCount, 1)
        XCTAssertFalse(report.matches)
    }

    func testHeaderOnlyCSVDoesNotReplaceAUsableBackup() {
        let report = BackupCheck.Report(itemCount: 1, fileCount: 0, extraCount: 0, problemCount: 0, incomplete: false,
                                        rows: [.init(id: 0, issues: [.skipped])])
        XCTAssertFalse(report.allowsExport(.csv))
        XCTAssertTrue(BackupCheck.recommendsJSON(report, format: .csv))
    }

    func testReadableFileWithMatchingCountAloneCannotBeCertified() {
        let clean = BackupCheck.Report(itemCount: 1, fileCount: 1, extraCount: 0, problemCount: 0, incomplete: false, rows: [])
        XCTAssertTrue(clean.matches)
        var unused = clean
        unused.unusedGroupCount = 1
        XCTAssertFalse(unused.matches)
        for bad in [BackupCheck.Report(itemCount: 1, fileCount: 1, extraCount: 0, problemCount: 0, incomplete: true, rows: []),
                    .init(itemCount: 0, fileCount: 0, extraCount: 0, problemCount: 0, incomplete: false, rows: []),
                    .init(itemCount: 1, fileCount: 1, extraCount: 0, problemCount: 1, incomplete: false, rows: []),
                    .init(itemCount: 1, fileCount: 1, extraCount: 0, problemCount: 0, incomplete: false,
                          rows: [.init(id: 0, issues: [.password])])] {
            XCTAssertFalse(bad.matches)
        }
    }
}
