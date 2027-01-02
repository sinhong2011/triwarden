import VaultwardenAPI
import XCTest

@MainActor
final class ImportMergeSaveTests: XCTestCase {
    private enum Failure: Error { case offline }

    /// Exercise the production preflight, edit, receipt and readback code with
    /// mutations inserted at the points where the actual server can suspend.
    private final class Session: ImportMergeSession {
        let plans: [ImportMerge]
        var items: [VaultItem]
        var saved: [VaultItem]
        var folders: [Grouping] = []
        var id = "work"
        var current = true
        var denied: String?
        var steps: [String] = []
        var onRefresh: (Session) throws -> Void = { _ in }
        var onWrite: (Session, String) throws -> Void = { _, _ in }
        var onRead: (Session) throws -> Void = { _ in }

        init(_ plans: [ImportMerge], saved: [VaultItem]) {
            self.plans = plans
            items = plans.map(\.saved)
            self.saved = saved
        }

        func refreshImportTargets(_ ids: Set<String>, includingScope: Bool) async throws {
            steps.append("refresh")
            XCTAssertEqual(ids, Set(plans.map { $0.saved.id }))
            XCTAssertEqual(includingScope, plans.contains { $0.destinationFolder != nil || $0.saved.organizationId != nil })
            try onRefresh(self)
        }

        func canMergeImport(_ item: VaultItem) -> Bool { denied != item.id }

        func update(_ id: String, edit: CipherEdit) async throws {
            steps.append("write-" + id)
            XCTAssertEqual(edit, plans.first { $0.saved.id == id }?.edit)
            try onWrite(self, id)
        }

        func reloadSavedItem(_ itemID: String) async throws {
            steps.append("read-" + itemID)
            let index = try XCTUnwrap(items.firstIndex { $0.id == itemID })
            items[index] = try XCTUnwrap(saved.first { $0.id == itemID })
            try onRead(self)
        }

        func run(_ overrides: [ImportMerge]? = nil, vault: String? = nil) async -> ImportMergeSave.Result {
            await ImportMergeSave.run(overrides ?? plans, in: self, organizationID: vault, isCurrent: { current })
        }
    }

    private func session(choices: [ImportComparison.Field: DuplicateReview.Pick] = [.notes: .right],
                         folder: Grouping? = nil) throws -> Session {
        let ids = ["a", "b"]
        func login(_ id: String, updated: Bool) -> VaultItem {
            VaultItem(id: id, accountId: "work", name: id, username: "alex", host: "example.org",
                      password: "fixture", totp: nil, notes: updated ? "incoming" : "saved",
                      uri: "https://example.org", favorite: false, folderId: updated ? folder?.id : nil,
                      folderName: updated ? folder?.name : nil, revised: Date(timeIntervalSince1970: updated ? 10 : 1))
        }
        let csv = CSV.write([
            ["folder", "favorite", "type", "name", "notes", "fields", "login_uri", "login_username", "login_password", "login_totp"]
        ] + ids.map { [folder?.name ?? "", "", "login", $0, "incoming", "", "https://example.org", "alex", "fixture", ""] })
        let file = try VaultImport.preview(Data(csv.utf8))
        let original = ids.map { login($0, updated: false) }
        let folders = folder.map { [$0] } ?? []
        let review = ImportReview(preview: file, existing: original, accountID: "work", organizationID: nil)
        let plans = try review.comparison.rows.map { row in
            try XCTUnwrap(review.proposal(for: row, in: file, saved: original[row.id], folders: folders, picks: choices))
        }
        let session = Session(plans, saved: ids.map { login($0, updated: true) })
        session.folders = folders
        return session
    }

    func testChecksEntireSelectionThenVerifiesEachTargetOnceInFileOrder() async throws {
        let s = try session()
        s.items.reverse()
        let result = await s.run()
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(s.steps, ["refresh", "write-a", "read-a", "write-b", "read-b"])
        XCTAssertTrue(s.items.allSatisfy { $0.notes == "incoming" })
    }

    func testKeepingOnlySavedFieldsDoesNotRewriteTheCipher() async throws {
        let s = try session(choices: [.notes: .left])
        let result = await s.run()
        XCTAssertEqual(result, .completed)
        XCTAssertTrue(s.steps.isEmpty)
    }

    func testDuplicateTargetsAmbiguousMatchesAndWrongScopeCannotReachNetwork() async throws {
        let s = try session()
        let duplicate = await s.run([s.plans[0], s.plans[0]])
        XCTAssertEqual(duplicate, .changed)
        let shared = await s.run(vault: "team")
        XCTAssertEqual(shared, .changed)
        s.id = "another"
        let other = await s.run()
        XCTAssertEqual(other, .changed)
        s.id = "work"
        s.items.append(s.items[0])
        let ambiguous = await s.run()
        XCTAssertEqual(ambiguous, .changed)
        XCTAssertTrue(s.steps.isEmpty)
    }

    func testChangesToLaterTargetStopEvenTheFirstUpdate() async throws {
        for mutation in [
            { (s: Session) in s.items[1].reprompt = true },
            { (s: Session) in s.items[1].favorite.toggle() },
            { (s: Session) in s.items[1].isDeleted = true },
            { (s: Session) in s.items[1].organizationId = "other" },
            { (s: Session) in s.current = false }
        ] {
            let s = try session()
            s.onRefresh = mutation
            let result = await s.run()
            XCTAssertEqual(result, .changed)
            XCTAssertEqual(s.steps, ["refresh"])
        }
    }

    func testDeniedLaterItemAndFailedPreflightDoNotTriggerAnyWrite() async throws {
        for denied in [false, true] {
            let s = try session()
            s.onRefresh = { session in
                guard denied else { throw Failure.offline }
                session.denied = "b"
            }
            let result = await s.run()
            XCTAssertEqual(result, .unavailable)
            XCTAssertEqual(s.steps, ["refresh"])
        }
    }

    func testCancellationDuringRefreshAndServerRevisionConflictRequireAnotherReview() async throws {
        let cancelled = try session()
        cancelled.onRefresh = { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let stopped = await Task { @MainActor in await cancelled.run() }.value
        XCTAssertEqual(stopped, .changed)
        XCTAssertEqual(cancelled.steps, ["refresh"])
        let conflict = try session()
        conflict.onWrite = { _, _ in throw APIError.http(status: 409, message: nil) }
        let result = await conflict.run()
        XCTAssertEqual(result, .changed)
        XCTAssertEqual(conflict.steps, ["refresh", "write-a"])
    }

    func testRenamedDestinationFolderRequiresNewReviewBeforeAnyMove() async throws {
        let folder = Grouping(id: "folder", name: "Team", accountId: "work", canWrite: true)
        let s = try session(choices: [.notes: .right, .folder: .right], folder: folder)
        XCTAssertEqual(s.plans.first?.destinationFolder, folder)
        s.onRefresh = { $0.folders = [Grouping(id: "folder", name: "Renamed", accountId: "work", canWrite: true)] }
        let result = await s.run()
        XCTAssertEqual(result, .changed)
        XCTAssertEqual(s.steps, ["refresh"])
    }

    func testUnconfirmedWriteFailedReadAndLostEditStopWithoutResending() async throws {
        for failure in 0..<4 {
            let s = try session()
            switch failure {
            case 0: s.onWrite = { _, _ in throw APIError.http(status: -1, message: nil) }
            case 1: s.onRead = { _ in throw Failure.offline }
            case 2: s.saved[0] = s.items[0]
            default: s.onRead = { $0.current = false }
            }
            let result = await s.run()
            XCTAssertEqual(result, .interrupted(confirmed: 0, uncertain: 1))
            XCTAssertEqual(s.steps, failure == 0 ? ["refresh", "write-a"] : ["refresh", "write-a", "read-a"])
        }
    }

    func testChangedOrNewlyReadOnlySecondTargetCannotBePatchedAfterFirstWrite() async throws {
        for revoked in [false, true] {
            let s = try session()
            s.onRead = { session in
                if revoked { session.denied = "b" } else { session.items[1].name = "changed" }
            }
            let result = await s.run()
            XCTAssertEqual(result, .interrupted(confirmed: 1, uncertain: 0))
            XCTAssertEqual(s.steps, ["refresh", "write-a", "read-a"])
        }
    }

    func testRejectedAndAmbiguousSecondWritesCountOnlyVerifiedPredecessors() async throws {
        for status in [403, 409, 500, -1] {
            let s = try session()
            s.onWrite = { _, id in
                if id == "b" { throw APIError.http(status: status, message: nil) }
            }
            let result = await s.run()
            XCTAssertEqual(result, .interrupted(confirmed: 1, uncertain: status == 403 || status == 409 ? 0 : 1))
            XCTAssertEqual(s.steps, ["refresh", "write-a", "read-a", "write-b"])
        }
    }
}
