import VaultwardenAPI
import XCTest

@MainActor
final class DuplicateSaveTests: XCTestCase {
    private enum Failure: Error { case offline, notVerified }

    /// Exercise ItemSave.commit and its weak session binding. Only the server
    /// operations are stubbed. Each read can deliver concurrent edits or lock.
    private final class Session: DuplicateSession {
        let plan: DuplicateMerge
        let id: String
        var items: [VaultItem]
        var saved: VaultItem
        var current = true
        var denied: String?
        var writeFailure: APIError?
        var onRefresh: (Session) throws -> Void = { _ in }
        var onRead: (Session) throws -> Void = { _ in }
        var steps: [String] = []

        init(_ plan: DuplicateMerge, saved: VaultItem, id: String = "work") {
            self.plan = plan
            self.id = id
            self.saved = saved
            items = [plan.other, plan.keeper]
        }

        func refreshLogins(_ ids: Set<String>) async throws {
            steps.append("refresh")
            XCTAssertEqual(ids, [plan.keeper.id, plan.other.id])
            try onRefresh(self)
        }

        func canMergeLogin(_ item: VaultItem) -> Bool { denied != item.id }

        func update(_ id: String, edit: CipherEdit) async throws {
            steps.append("write")
            XCTAssertEqual(id, plan.keeper.id)
            XCTAssertEqual(edit, plan.edit)
            if let writeFailure { throw writeFailure }
        }

        func reloadSavedItem(_ itemID: String) async throws {
            steps.append("read")
            XCTAssertEqual(itemID, plan.keeper.id)
            items = [plan.other, saved]
            try onRead(self)
        }

        func save() async -> DuplicateSave.Result {
            await DuplicateSave.save(plan, in: self, isCurrent: { current })
        }

        func verified() async throws -> DuplicateSave.Confirmation {
            guard case .verified(let confirmation) = await save() else { throw Failure.notVerified }
            return confirmation
        }

        func confirm(_ confirmation: DuplicateSave.Confirmation) async -> DuplicateSave.Confirmation.Outcome {
            await confirmation.moveToTrash(plan, in: self, isCurrent: { current }) { item in
                steps.append("trash")
                XCTAssertEqual(item.reference, plan.other.reference)
                XCTAssertTrue(DuplicateMerge.unchanged(plan.other, item))
            }
        }
    }

    private func session(identical: Bool = false) throws -> Session {
        func login(_ id: String, notes: String? = nil, revision: TimeInterval = 1) -> VaultItem {
            VaultItem(id: id, accountId: "work", name: "Example", username: "alex", host: "example.org",
                      password: "test", totp: nil, notes: notes, uri: "https://example.org",
                      favorite: false, revised: Date(timeIntervalSince1970: revision))
        }
        let notes = identical ? nil : "Only in the other login"
        let plan = try XCTUnwrap(DuplicateMerge(keeper: login("keeper"), other: login("other", notes: notes)))
        return Session(plan, saved: login("keeper", notes: notes, revision: 2))
    }

    func testSavingOnlyUpdatesAndReadsKeeperThenUserCanStop() async throws {
        let s = try session()
        XCTAssertEqual(s.plan.edit, CipherEdit(notes: s.plan.other.notes))
        _ = try await s.verified() // dismiss without confirming
        XCTAssertEqual(s.steps, ["refresh", "write", "read"])
        XCTAssertTrue(DuplicateMerge.unchanged(s.plan.other, s.items[0]))
    }

    func testIdenticalLoginsStillRequireAcceptedWriteReadbackAndSeparateConfirmation() async throws {
        let s = try session(identical: true)
        XCTAssertEqual(s.plan.edit, CipherEdit())
        let confirmation = try await s.verified()
        XCTAssertEqual(s.steps, ["refresh", "write", "read"])
        let outcome = await s.confirm(confirmation)
        XCTAssertEqual(outcome, .submitted)
        XCTAssertEqual(s.steps, ["refresh", "write", "read", "refresh", "trash"])
    }

    func testEveryFieldChoiceMustSurviveReadbackBeforeOfferingTrash() async throws {
        let keeper = try session().plan.keeper
        let site = "https://example.org/work"
        let changed = Date(timeIntervalSince1970: 2)
        let other = VaultItem(id: "other", accountId: "work", name: "Work", username: "Alex", host: "example.org",
                              password: "new", totp: nil, notes: "work notes", uri: site, uriMatches: [site: .exact],
                              favorite: true, folderId: "work")
        let plan = try XCTUnwrap(DuplicateMerge(keeper: keeper, other: other, choices: [
            .name: .other, .username: .other, .password: .other, .favorite: .keeper,
            .folder: .other, .notes: .other, .websites: .both
        ]))
        func readback(password: String = "new", notes: String? = "work notes") -> VaultItem {
            VaultItem(id: keeper.id, accountId: "work", name: "Work", username: "Alex", host: "example.org",
                      password: password, totp: nil, notes: notes, uri: keeper.uri, uris: keeper.websites + [site],
                      uriMatches: [site: .exact], favorite: false, folderId: "work", revised: changed,
                      passwordRevised: changed, passwordHistory: [.init(password: "test", date: changed)])
        }
        _ = try await Session(plan, saved: readback()).verified()
        let partial: [(inout VaultItem) -> Void] = [
            { $0.name = keeper.name }, { $0.username = keeper.username }, { $0.folderId = nil },
            { $0.favorite = true }, { $0.uris = keeper.websites }, { $0.uriMatches = [:] },
            { $0 = readback(password: "test") }, { $0 = readback(notes: nil) },
            { $0.passwordHistory = [] }, { $0.passwordRevised = nil }
        ]
        for (index, omit) in partial.enumerated() {
            var saved = readback()
            omit(&saved)
            let s = Session(plan, saved: saved)
            guard case .unverified = await s.save() else { return XCTFail("Accepted partial readback \(index)") }
            XCTAssertEqual(s.steps, ["refresh", "write", "read"])
        }
    }

    func testStaleSelectionWrongAccountAndLockedSessionStopBeforeNetwork() async throws {
        let s = try session()
        let other = Session(s.plan, saved: s.saved, id: "personal")
        guard case .changed = await other.save() else { return XCTFail("Accepted wrong account") }
        XCTAssertTrue(other.steps.isEmpty)
        s.current = false
        guard case .changed = await s.save() else { return XCTFail("Accepted closed session") }
        s.current = true
        s.items[0].favorite.toggle()
        guard case .changed = await s.save() else { return XCTFail("Accepted stale comparison") }
        XCTAssertTrue(s.steps.isEmpty)
    }

    func testRefreshFailureOrRevokedAccessPreventsTheWrite() async throws {
        for id in [nil, "keeper", "other"] {
            let s = try session()
            s.onRefresh = { session in
                guard let id else { throw Failure.offline }
                session.denied = id
            }
            guard case .unavailable = await s.save() else { return XCTFail("Used stale access") }
            XCTAssertEqual(s.steps, ["refresh"])
        }
    }

    func testSameRevisionEditsOfEitherLoginAndLockDuringRefreshPreventTheWrite() async throws {
        let changes: [(Session) -> Void] = [
            { $0.items[0].name = "Changed" }, { $0.items[1].reprompt = true }, { $0.current = false }
        ]
        for change in changes {
            let s = try session()
            s.onRefresh = change
            guard case .changed = await s.save() else { return XCTFail("Saved an outdated comparison") }
            XCTAssertEqual(s.steps, ["refresh"])
        }
    }

    func testCancellationDuringEitherRefreshStopsTheNextMutation() async throws {
        let first = try session()
        first.onRefresh = { _ in withUnsafeCurrentTask { $0?.cancel() } }
        await Task { @MainActor in
            guard case .changed = await first.save() else { return XCTFail("Cancelled save continued") }
        }.value
        XCTAssertEqual(first.steps, ["refresh"])

        let second = try session()
        let confirmation = try await second.verified()
        second.onRefresh = first.onRefresh
        await Task { @MainActor in
            let result = await second.confirm(confirmation)
            XCTAssertEqual(result, .changed)
        }.value
        XCTAssertEqual(second.steps, ["refresh", "write", "read", "refresh"])
    }

    func testRejectedAndAmbiguousWritesNeverRetryOrOfferCleanup() async throws {
        for status in [403, 409, -1, 200, 408, 503] {
            let s = try session()
            s.writeFailure = .http(status: status, message: nil)
            switch await s.save() {
            case .failed where status == 403 || status == 409: break
            case .unconfirmed where status != 403 && status != 409: break
            default: XCTFail("Unexpected save outcome for \(status)")
            }
            XCTAssertEqual(s.steps, ["refresh", "write"])
        }
    }

    func testReadFailurePartialResultConcurrentEditOrLockCannotProduceAConfirmation() async throws {
        let changes: [(Session) throws -> Void] = [
            { _ in throw Failure.offline }, { $0.current = false }, { $0.items.removeFirst() },
            { $0.items[1].revised = nil }, { $0.items[0].favorite.toggle() },
            { $0.items[1] = $0.plan.keeper }, { $0.denied = "keeper" }, { $0.denied = "other" }
        ]
        for change in changes {
            let s = try session()
            s.onRead = change
            guard case .unverified = await s.save() else { return XCTFail("Accepted incomplete readback") }
            XCTAssertEqual(s.steps, ["refresh", "write", "read"])
        }
    }

    func testReceiptCannotBeUsedAfterReopeningTheSameAccount() async throws {
        let original = try session()
        let confirmation = try await original.verified()
        let replacement = Session(original.plan, saved: original.saved)
        replacement.items = original.items
        let result = await replacement.confirm(confirmation)
        XCTAssertEqual(result, .changed)
        XCTAssertTrue(replacement.steps.isEmpty)
    }

    func testConfirmationNeedsAnotherOnlineReadAndNeverResendsTheWrite() async throws {
        let s = try session()
        let confirmation = try await s.verified()
        s.onRefresh = { _ in throw Failure.offline }
        let offline = await s.confirm(confirmation)
        XCTAssertEqual(offline, .unavailable)
        XCTAssertEqual(s.steps, ["refresh", "write", "read", "refresh"])
        s.onRefresh = { _ in }
        let retried = await s.confirm(confirmation)
        XCTAssertEqual(retried, .submitted)
        XCTAssertEqual(s.steps, ["refresh", "write", "read", "refresh", "refresh", "trash"])
    }

    func testFinalReadRechecksBothLoginsRevisionPermissionsAndLock() async throws {
        let changes: [(Session) -> Void] = [
            { $0.items[0].name = "Changed" }, { $0.items[1].favorite.toggle() },
            { $0.items[1].revised = Date(timeIntervalSince1970: 3) }, { $0.items[0].isDeleted = true },
            { $0.denied = "keeper" }, { $0.denied = "other" }, { $0.current = false }
        ]
        for change in changes {
            let s = try session()
            let confirmation = try await s.verified()
            s.onRefresh = change
            let result = await s.confirm(confirmation)
            XCTAssertEqual(result, .changed)
            XCTAssertEqual(s.steps, ["refresh", "write", "read", "refresh"])
        }
    }
}
