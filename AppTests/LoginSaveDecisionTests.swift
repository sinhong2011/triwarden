import XCTest

final class LoginSaveDecisionTests: XCTestCase {
    func testPendingLabelsDisambiguateOnlyRepeatedEmails() {
        let labels = PendingLoginSave.labels(for: [
            ("work", "alex@example.org", "bitwarden.com"),
            ("home", "Alex@example.org", "vault.example.org"),
            ("other", "sam@example.org", "bitwarden.com")
        ])
        XCTAssertEqual(labels["work"], "alex@example.org · bitwarden.com")
        XCTAssertEqual(labels["home"], "Alex@example.org · vault.example.org")
        XCTAssertEqual(labels["other"], "sam@example.org")
    }

    func testPendingSaveKeepsTheAttemptedDestinationForRetries() {
        var pending = PendingLoginSave(host: "app.example.org", scheme: "https", username: "user", password: "sample",
                                       accountID: "home")
        pending.choose(account: "work", folder: "servers")
        pending.choose(account: nil, folder: nil) // Retry from the bell or menu bar.
        XCTAssertEqual(pending.accountID, "work")
        XCTAssertEqual(pending.folderID, "servers")
        pending.choose(account: "work", folder: nil) // Reloaded card, same account.
        XCTAssertEqual(pending.folderID, "servers")
        pending.choose(account: "work", folder: "")
        XCTAssertNil(pending.folderID)
        pending.choose(account: nil, folder: "projects")
        pending.choose(account: "home", folder: nil)
        XCTAssertEqual(pending.accountID, "home")
        XCTAssertNil(pending.folderID)
    }

    func testDestinationEditorRequiresExplicitRecoveryAndResetsOnAccountChange() {
        let work = [Grouping(id: "team", name: "Team")]
        var draft = PendingLoginSave.Destination(accountID: "a", folderID: "gone")
        XCTAssertFalse(draft.isAvailable(in: nil))
        XCTAssertFalse(draft.isAvailable(in: work))
        draft.choose(account: nil, folder: "")
        XCTAssertTrue(draft.isAvailable(in: []))
        XCTAssertFalse(draft.isAvailable(in: nil))
        draft.choose(account: "a", folder: "team")
        XCTAssertTrue(draft.isAvailable(in: work))
        draft.choose(account: "b", folder: nil)
        XCTAssertNil(draft.folderID)
        XCTAssertTrue(draft.isAvailable(in: []))
    }

    func testUpdatesStayInTheirExistingAccount() {
        var pending = PendingLoginSave(host: "app.example.org", scheme: "https", username: "user", password: "sample",
                                       targets: [LoginUpdateTarget(login("id", user: "user", password: "old"))], accountID: "work")
        pending.choose(account: "home", folder: "personal")
        XCTAssertEqual(pending.accountID, "work")
        XCTAssertNil(pending.folderID)
    }

    private func login(_ id: String, user: String?, password: String, site: String = "https://www.amazon.com") -> VaultItem {
        VaultItem(id: id, name: "Amazon \(id)", username: user, host: nil, password: password, totp: nil, notes: nil,
                  uris: [site], favorite: false)
    }

    private func decide(user username: String = "", _ password: String, current: String? = nil,
                        in items: [VaultItem]) -> LoginSaveDecision {
        LoginSaveRules.decide(host: "www.amazon.com", username: username, password: password, currentPassword: current,
                              items: items)
    }

    // Issue #294: Amazon's change-password form shows no username, so the update was dropped without a word.
    func testChangeFormWithoutUsernameUpdatesTheLoginWithTheOldPassword() {
        let items = [login("a", user: "me@example.com", password: "old"), login("b", user: "kid@example.com", password: "other")]
        XCTAssertEqual(decide("new", current: "old", in: items), .update([LoginUpdateTarget(items[0])]))
    }

    func testChangeFormUpdatesTheOnlyLoginEvenWhenItsSavedPasswordWasStale() {
        let items = [login("a", user: "me@example.com", password: "older")]
        XCTAssertEqual(decide("new", current: "old", in: items), .update([LoginUpdateTarget(items[0])]))
    }

    func testChangeFormWithSeveralLoginsAndNoMatchStaysQuiet() {
        let items = [login("a", user: "me@example.com", password: "x"), login("b", user: "kid@example.com", password: "y")]
        XCTAssertEqual(decide("new", current: "old", in: items), .ignore)
    }

    func testChangeFormAlreadySavedIsUnchanged() {
        let items = [login("a", user: "me@example.com", password: "new")]
        XCTAssertEqual(decide("new", current: "old", in: items), .unchanged)
    }

    func testChangeFormWithUsernameUsesThatLogin() {
        let items = [login("a", user: "me@example.com", password: "old"), login("b", user: "kid@example.com", password: "old")]
        XCTAssertEqual(decide(user: "kid@example.com", "new", current: "old", in: items), .update([LoginUpdateTarget(items[1])]))
    }

    // Unchanged behaviour without an old password.
    func testPasswordOnlyStepOnAKnownSiteIsIgnored() {
        XCTAssertEqual(decide("typed", in: [login("a", user: "me@example.com", password: "saved")]), .ignore)
    }

    func testUsernameAndNewPasswordUpdates() {
        let items = [login("a", user: "me@example.com", password: "old")]
        XCTAssertEqual(decide(user: "me@example.com", "new", in: items),
                       .update([LoginUpdateTarget(items[0])]))
    }

    func testUnknownUsernameAdds() {
        XCTAssertEqual(decide(user: "new@example.com", "pw", in: [login("a", user: "me@example.com", password: "old")]), .add)
    }

    func testOtherSitesDoNotCount() {
        XCTAssertEqual(decide("new", current: "old", in: [login("a", user: "me", password: "old", site: "https://ebay.com")]), .add)
    }

    // A login offered by base domain (#346): submitting it on another subdomain is nothing new, but it is never the
    // one to overwrite.
    func testLoginOfAnotherSubdomainIsKnownButNotUpdated() {
        let items = [login("a", user: "me@example.com", password: "x", site: "https://login.amazon.com")]
        XCTAssertEqual(decide(user: "me@example.com", "x", in: items), .unchanged)
        XCTAssertEqual(decide(user: "me@example.com", "y", in: items), .add)
    }

    func testMatchingUsernamesNeedAnExplicitChoiceScopedToTheOfferAndAccount() {
        var a = login("shared", user: "me", password: "old")
        var b = login("shared", user: "ME", password: "other")
        a.accountId = "work"
        b.accountId = "home"
        let targets = [LoginUpdateTarget(a), LoginUpdateTarget(b)]
        XCTAssertEqual(decide(user: "me", "new", in: [a, b]), .update(targets))
        XCTAssertEqual(decide(user: "me", "new", current: "other", in: [a, b]), .update([targets[1]]))
        XCTAssertEqual(decide(user: "me", "old", in: [a, b]), .unchanged)
        let pending = PendingLoginSave(host: "www.amazon.com", scheme: "https", username: "me",
                                       password: "new", targets: targets, accountID: "work")
        XCTAssertNil(pending.action(for: nil))
        XCTAssertNil(pending.action(for: "foreign-1"))
        XCTAssertNil(pending.action(for: pending.choiceID(2)))
        XCTAssertEqual(pending.action(for: pending.choiceID(1)), .update(targets[1]))
        XCTAssertEqual(pending.action(for: ""), .add)
        XCTAssertFalse(targets[1].matches(a))
        XCTAssertTrue(targets[1].matches(b))
        b.isDeleted = true
        XCTAssertFalse(targets[1].matches(b))
        b.isDeleted = false
        b.revised = .now
        XCTAssertFalse(targets[1].matches(b))
    }

    func testOldPasswordSharedByTwoOwnersDoesNotPickTheFirst() {
        let owners = [login("a", user: "alice", password: "old"), login("b", user: "bob", password: "old")]
        XCTAssertEqual(decide("new", current: "old", in: owners), .update(owners.map(LoginUpdateTarget.init)))
    }

    func testUnavailableSingleUpdateAllowsOnlyExplicitSaveAsNew() {
        var existing = login("original", user: "me", password: "old")
        existing.accountId = "work"
        let target = LoginUpdateTarget(existing)
        var offer = PendingLoginSave(host: "www.amazon.com", scheme: "https", username: "me", password: "new",
                                     targets: [target], accountID: "work")
        offer.resolveChoices { $0.matches(existing) ? "Work" : nil }
        XCTAssertNil(offer.choices)
        XCTAssertEqual(offer.action(for: nil), .update(target))
        XCTAssertNil(offer.action(for: ""))

        var deleted = existing, archived = existing, changed = existing
        deleted.isDeleted = true
        archived.archived = .now
        changed.revised = .now
        let snapshots: [[VaultItem]] = [[], [deleted], [archived], [changed]]
        for available in snapshots {
            offer.resolveChoices { available.contains(where: $0.matches) ? "Work" : nil }
            XCTAssertTrue(offer.requiresChoice)
            XCTAssertFalse(offer.isUpdate)
            XCTAssertNil(offer.existingName)
            XCTAssertEqual(offer.choices, [])
            XCTAssertNil(offer.action(for: nil))
            XCTAssertNil(offer.action(for: offer.choiceID(0)))
            XCTAssertEqual(offer.action(for: ""), .add)
        }
    }

    func testExplicitNewRetryKeepsDestinationEvenIfOriginalLoginReturns() {
        var existing = login("original", user: "me", password: "old")
        existing.accountId = "work"
        let target = LoginUpdateTarget(existing)
        var queued = PendingLoginSave(host: "www.amazon.com", scheme: "https", username: "me", password: "new",
                                      targets: [target], accountID: "work")
        var request = queued
        request.resolveChoices { _ in nil }
        XCTAssertFalse(request.location.isAvailable(in: nil))
        XCTAssertEqual(request.action(for: ""), .add)
        queued.loginChoice = ""
        queued.choose(account: "home", folder: "family")
        queued.resolveChoices { _ in "Work" }
        XCTAssertEqual(queued.accountID, "home")
        XCTAssertEqual(queued.folderID, "family")
        XCTAssertFalse(queued.location.isAvailable(in: []))
        XCTAssertTrue(queued.location.isAvailable(in: [Grouping(id: "family", name: "Family")]))
        XCTAssertEqual(queued.action(for: queued.loginChoice), .add)
        XCTAssertNil(queued.action(for: nil))
        XCTAssertEqual(queued.action(for: queued.choiceID(0)), .update(target))
    }

    func testIdenticalLoginLabelsHaveDistinctNonSecretDetailsAndStableTokens() throws {
        let targets = ["first-abcdef", "second-123456", "third-123456"].map { id in
            var item = login(id, user: "alex", password: "sensitive-password")
            item.accountId = "work"
            item.name = "Store"
            item.folderName = "sensitive-folder"
            item.revised = Date(timeIntervalSince1970: 1_700_000_000)
            return LoginUpdateTarget(item)
        }
        var offer = PendingLoginSave(host: "www.amazon.com", scheme: "https", username: "alex", password: "new",
                                     targets: targets, accountID: "work")
        offer.resolveChoices { _ in "alex@example.org · vault.example.org" }
        let choices = try XCTUnwrap(offer.choices)
        XCTAssertEqual(Set(choices.map(\.detail)).count, 3)
        XCTAssertTrue(choices.first?.detail.contains("#abcdef") == true)
        XCTAssertFalse(choices.contains { $0.detail.contains("sensitive") || $0.detail.contains("first-abcdef") })
        offer.resolveChoices { $0 == targets[2] ? "Work" : nil }
        XCTAssertEqual(offer.choices?.map(\.id), [offer.choiceID(2)])
        XCTAssertNil(offer.action(for: offer.choiceID(0)))
        XCTAssertNil(offer.action(for: nil))
        XCTAssertEqual(offer.action(for: offer.choiceID(2)), .update(targets[2]))
    }

    func testBrowserSearch() {
        var trashed = login("c", user: "x", password: "x"); trashed.isDeleted = true
        let items = [login("a", user: "me@example.com", password: "x", site: "https://shop.example"),
                     login("b", user: "kid@other.test", password: "x"), trashed]
        func found(_ text: String, code: Bool = false) -> [String] { LoginSaveRules.search(text, withCode: code, in: items).map(\.id) }
        XCTAssertEqual(found("amazon"), ["a", "b"])
        XCTAssertEqual(found("AMAZON kid"), ["b"], "Every word, in any field")
        XCTAssertEqual(found("shop.example"), ["a"])
        XCTAssertEqual(found("  "), [])
        XCTAssertEqual(found("amazon", code: true), [], "A code field wants logins with a code")
    }
}
