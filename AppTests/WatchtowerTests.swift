import XCTest

@MainActor
final class WatchtowerTests: XCTestCase {
    private func login(_ account: String, _ id: String, password: String?, organization: String? = nil) -> VaultItem {
        var item = VaultItem(id: id, accountId: account, name: "Example", username: "alex", host: "example.org",
                             password: password, totp: nil, notes: nil, favorite: false)
        item.organizationId = organization
        return item
    }

    func testReportBadgeAndLookupCoverTheSameSelectedLogins() async {
        let work = login("work", "same-id", password: "sample-work-login", organization: "org")
        let home = login("home", "same-id", password: "sample-home-login")
        let second = login("work", "other", password: "another-sample-login", organization: "org")
        var trash = login("work", "trash", password: "deleted", organization: "org")
        trash.isDeleted = true
        var note = login("work", "note", password: "not-a-login", organization: "org")
        note.kind = .note
        let empty = login("work", "passkey", password: nil, organization: "org")
        let all = [home, work, second, trash, note, empty, login("work", "blank", password: "", organization: "org"),
                   login("work", "personal", password: "personal")]
        let selected = VaultSelection(accountID: "work", vaultKeys: ["org"]).items(in: all)
        let check = WatchtowerBreachCheck()
        await check.start(in: selected) { values in
            XCTAssertEqual(values, ["sample-work-login", "another-sample-login"])
            return ["sample-work-login": 8]
        } onFailure: { XCTFail("unexpected lookup failure") }?.value
        let report = WatchtowerReport(items: selected, breaches: check.counts)
        XCTAssertEqual(report.logins, [work, second])
        XCTAssertEqual(report.issues[.breached], [work])
        XCTAssertEqual(report.problemCount, 1)
        XCTAssertEqual(WatchtowerReport.countProblems(in: selected, breaches: check.counts), report.problemCount)
        XCTAssertEqual(check.counts?[work.watchtowerID], 8)
        XCTAssertNil(check.counts?[home.watchtowerID])
        XCTAssertNil(home.passwordIssue(breaches: check.counts))
        XCTAssertEqual(WatchtowerReport.countProblems(in: [home], breaches: check.counts), 0)
        XCTAssertNotNil(check.checkedAt)
    }

    func testCombinedVaultSelectionAndIdenticalIDsAcrossServers() async {
        let a = login("first", "shared-id", password: "bad")
        let b = login("second", "shared-id", password: "very-different-sample", organization: "team")
        let c = login("second", "other", password: "outside", organization: "other")
        let all = [a, b, c]
        let combined = VaultSelection(accountID: nil, vaultKeys: [VaultSelection.personalKey, "team"]).items(in: all)
        XCTAssertEqual(combined, [a, b])
        XCTAssertEqual(VaultSelection(accountID: nil, vaultKeys: nil).items(in: all), all)
        XCTAssertEqual(VaultSelection(accountID: "first", vaultKeys: nil).items(in: all), [a])
        let check = WatchtowerBreachCheck()
        await check.start(in: combined) { passwords in
            XCTAssertEqual(passwords, ["bad", "very-different-sample"])
            return ["very-different-sample": 17]
        } onFailure: { XCTFail() }?.value
        let report = WatchtowerReport(items: combined, breaches: check.counts)
        XCTAssertEqual(report.issues[.breached], [b])
        XCTAssertEqual(report.problemCount, 2)
        XCTAssertEqual(WatchtowerReport.countProblems(in: combined, breaches: check.counts), 2)
        XCTAssertEqual(check.counts?[a.watchtowerID], 0)
        XCTAssertEqual(check.counts?[b.watchtowerID], 17)
    }

    func testSwitchOrLockDiscardsAnInFlightReplyWithoutReplacingTheNextCheck() async {
        let home = login("home", "same", password: "original")
        let work = login("work", "same", password: "different")
        let check = WatchtowerBreachCheck()
        let (started, signal) = AsyncStream<CheckedContinuation<[String: Int], Never>>.makeStream()
        let request = check.start(in: [home]) { _ in
            await withCheckedContinuation { signal.yield($0); signal.finish() }
        } onFailure: { XCTFail("A cancelled lookup shouldn't show an error") }
        var iterator = started.makeAsyncIterator()
        guard let reply = await iterator.next() else { XCTFail("Lookup didn't start"); return }
        XCTAssertTrue(check.isChecking)
        XCTAssertNil(check.start(in: [home], lookup: { _ in XCTFail(); return [:] }, onFailure: { XCTFail() }))
        check.reset()
        XCTAssertFalse(check.isChecking)
        await check.start(in: [work], lookup: { _ in ["different": 2] }, onFailure: { XCTFail() })?.value
        reply.resume(returning: ["original": 5])
        await request?.value
        XCTAssertEqual(check.counts, [work.watchtowerID: 2])
        check.reset()
        XCTAssertNil(check.counts)
        XCTAssertNil(check.checkedAt)
    }

    func testFailedLookupCanBeRetriedAndSharedPasswordsAreCheckedOnlyOnce() async {
        let items = [login("home", "one", password: "shared-example"),
                     login("work", "two", password: "shared-example")]
        let check = WatchtowerBreachCheck()
        var failures = 0
        await check.start(in: items, lookup: { _ in throw URLError(.timedOut) }, onFailure: { failures += 1 })?.value
        XCTAssertEqual(failures, 1)
        XCTAssertFalse(check.isChecking)
        XCTAssertNil(check.counts)
        XCTAssertNil(check.checkedAt)
        await check.start(in: items) { passwords in
            XCTAssertEqual(passwords, ["shared-example"])
            return ["shared-example": 9]
        } onFailure: { XCTFail() }?.value
        XCTAssertEqual(check.counts, [items[0].watchtowerID: 9, items[1].watchtowerID: 9])
    }

    func testPasswordChangesInvalidateResultsButUnrelatedSyncDoesNot() async {
        let item = login("work", "id", password: "original")
        var other = item
        other.favorite.toggle()
        let check = WatchtowerBreachCheck()
        XCTAssertNil(check.start(in: [], lookup: { _ in XCTFail(); return [:] }, onFailure: { XCTFail() }))
        await check.start(in: [item], lookup: { _ in [:] }, onFailure: { XCTFail() })?.value
        check.itemsChanged(from: [item], to: [other])
        XCTAssertNotNil(check.checkedAt)
        check.itemsChanged(from: [other], to: [login("work", "id", password: "updated")])
        XCTAssertNil(check.counts)
        XCTAssertNil(check.checkedAt)
    }
}
