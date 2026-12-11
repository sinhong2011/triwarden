import XCTest

final class LoginSaveDecisionTests: XCTestCase {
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
        XCTAssertEqual(decide("new", current: "old", in: items), .update(existingID: "a", name: "Amazon a"))
    }

    func testChangeFormUpdatesTheOnlyLoginEvenWhenItsSavedPasswordWasStale() {
        let items = [login("a", user: "me@example.com", password: "older")]
        XCTAssertEqual(decide("new", current: "old", in: items), .update(existingID: "a", name: "Amazon a"))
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
        XCTAssertEqual(decide(user: "kid@example.com", "new", current: "old", in: items), .update(existingID: "b", name: "Amazon b"))
    }

    // Unchanged behaviour without an old password.
    func testPasswordOnlyStepOnAKnownSiteIsIgnored() {
        XCTAssertEqual(decide("typed", in: [login("a", user: "me@example.com", password: "saved")]), .ignore)
    }

    func testUsernameAndNewPasswordUpdates() {
        XCTAssertEqual(decide(user: "me@example.com", "new", in: [login("a", user: "me@example.com", password: "old")]),
                       .update(existingID: "a", name: "Amazon a"))
    }

    func testUnknownUsernameAdds() {
        XCTAssertEqual(decide(user: "new@example.com", "pw", in: [login("a", user: "me@example.com", password: "old")]), .add)
    }

    func testOtherSitesDoNotCount() {
        XCTAssertEqual(decide("new", current: "old", in: [login("a", user: "me", password: "old", site: "https://ebay.com")]), .add)
    }
}
