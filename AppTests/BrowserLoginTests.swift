import TriCrypto
import VaultwardenAPI
import XCTest

final class BrowserLoginTests: XCTestCase {
    private let site = "https://account.example.org"

    private func login(_ id: String, password: String? = nil, passkey: Bool = true, code: Bool = false) -> VaultItem {
        VaultItem(id: id, name: "Example \(id)", username: "alex", host: "account.example.org",
                  password: password, totp: code ? TOTP("JBSWY3DPEHPK3PXP") : nil, notes: nil,
                  uris: [site], favorite: false, hasPasskey: passkey)
    }

    func testPasskeyOnlySuggestionsRequireSupportAndRespectTheSiteAndVaultState() {
        var archived = login("archive")
        archived.archived = .now
        var deleted = login("trash")
        deleted.isDeleted = true
        var disabled = login("disabled")
        disabled.uriMatches = [site: .never]
        var nonLogin = login("note")
        nonLogin.kind = .note
        let items = [login("password", password: "normal", passkey: false), login("both", password: "other"),
                     login("only"), login("blank", password: ""), login("empty", passkey: false),
                     archived, deleted, disabled, nonLogin]
        let matches = LoginSaveRules.logins(for: "account.example.org", in: items, includePasskeys: true)
        XCTAssertEqual(matches.map(\.id), ["password", "both", "only", "blank"])
        XCTAssertEqual(matches.map(\.hasBrowserPassword), [true, true, false, false])
        XCTAssertTrue(LoginSaveRules.logins(for: "other.example.net", in: items, includePasskeys: true).isEmpty)
        XCTAssertEqual(LoginSaveRules.logins(for: "account.example.org", in: items).map(\.id), ["password", "both"])
    }

    func testMatchAndSearchExposeCapabilitiesWithoutSendingCredentials() throws {
        let dual = login("both", password: "secret-for-test", code: true)
        for row in [dual.browserLoginRow(token: "row", icon: nil, exact: false), dual.browserLoginRow(token: "row", icon: nil)] {
            XCTAssertEqual(row.passkey, true)
            XCTAssertEqual(row.hasPassword, true)
            XCTAssertNil(row.code)
            XCTAssertEqual(row.totpPeriod, 30)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("secret-for-test"))
        }
        let key = login("only").browserLoginRow(token: "row", icon: nil, exact: true)
        XCTAssertEqual(key.hasPassword, false)
        XCTAssertEqual(key.passkey, true)
        XCTAssertTrue(login("spaces", password: " ").hasBrowserPassword)
    }

    func testStalePasswordActionIsRejectedButExplicitCodeAccessStillWorks() {
        for password: String? in [nil, ""] {
            var item = login("key", password: password, code: true)
            XCTAssertEqual(item.browserFillFailure(codeOnly: false)?.code, "passkey_autofill")
            XCTAssertNil(item.browserFillFailure(codeOnly: true))
            XCTAssertNotNil(item.browserLoginRow(token: "row", icon: nil, exact: true, includeCode: true).code)
            item.reprompt = true
            XCTAssertNil(item.browserLoginRow(token: "row", icon: nil, exact: true, includeCode: true).code)
        }
        XCTAssertNotNil(login("only").browserFillFailure(codeOnly: true))
        XCTAssertNil(login("both", password: "password").browserFillFailure(codeOnly: false))
    }

    func testPasswordSearchAndUpdateNeverTargetAPasskeyOnlyEntry() {
        let items = [login("only"), login("blank", password: "", code: true)]
        XCTAssertTrue(LoginSaveRules.search("Example", in: items).isEmpty)
        XCTAssertEqual(LoginSaveRules.search("Example", withCode: true, in: items).map(\.id), ["blank"])
        XCTAssertEqual(LoginSaveRules.decide(host: "account.example.org", username: "alex", password: "new", items: items), .add)
        let both = login("both", password: "previous")
        XCTAssertEqual(LoginSaveRules.search("Example", in: items + [both]).map(\.id), ["both"])
        XCTAssertEqual(LoginSaveRules.decide(host: "account.example.org", username: "alex", password: "new",
                                             items: items + [both]), .update([LoginUpdateTarget(both)]))
    }

    func testCodeFieldsMatchCodeOnlyLoginsButDoNotChangePasswordOrSaveRules() throws {
        let host = "account.example.org"
        let only = login("only", passkey: false, code: true)
        let blank = login("blank", password: "", passkey: false, code: true)
        let passkey = login("passkey", code: true)
        let both = login("both", password: "sample", passkey: false, code: true)
        let items = [only, blank, passkey, both, login("password", password: "other", passkey: false), login("noCode")]
        let codes = LoginSaveRules.logins(for: host, in: items, purpose: .code)
        XCTAssertEqual(codes.map(\.id), ["only", "blank", "passkey", "both"])
        XCTAssertEqual(LoginSaveRules.logins(for: host, in: items, includePasskeys: true, purpose: .code), codes)
        XCTAssertEqual(LoginSaveRules.logins(for: host, in: items).map(\.id), ["both", "password"])
        XCTAssertEqual(LoginSaveRules.logins(for: host, in: items, includePasskeys: true).map(\.id),
                       ["passkey", "both", "password", "noCode"])
        XCTAssertEqual(LoginSaveRules.logins(for: host, in: items, includePasskeys: true, purpose: .contextMenu), items)
        XCTAssertEqual(LoginSaveRules.search("Example", withCode: true, in: items).count, codes.count)
        XCTAssertEqual(LoginSaveRules.decide(host: host, username: "alex", password: "new", items: [only, blank]), .add)
        XCTAssertNil(only.browserFillFailure(codeOnly: true))
        XCTAssertNotNil(only.browserFillFailure(codeOnly: false))
        let row = only.browserLoginRow(token: "opaque", icon: nil, exact: true)
        XCTAssertEqual(row.hasPassword, false)
        XCTAssertEqual(row.totpPeriod, 30)
        XCTAssertNil(row.code)
        XCTAssertNotNil(only.browserLoginRow(token: "opaque", icon: nil, includeCode: true).code)
        var protected = only
        protected.reprompt = true
        XCTAssertNil(protected.browserLoginRow(token: "opaque", icon: nil, includeCode: true).code)
    }

    func testCodeSuggestionsRespectSiteRulesAndRequireUsableCodesFromLiveLogins() {
        let only = login("only", passkey: false, code: true)
        var blocked = only, deleted = only, archived = only, note = only, exact = only
        blocked.uriMatches = [site: .never]
        deleted.isDeleted = true
        archived.archived = .now
        note.kind = .note
        exact.uriMatches = [site: .exact]
        var invalid = login("invalid", password: "password", passkey: false)
        invalid.totpSecret = "invalid"
        let items = [blocked, deleted, archived, note, invalid, exact]
        XCTAssertEqual(LoginSaveRules.logins(for: "account.example.org", page: URL(string: site), in: items, purpose: .code), [exact])
        XCTAssertTrue(LoginSaveRules.logins(for: "account.example.org", page: URL(string: site + "/other"),
                                           in: items, purpose: .code).isEmpty)
        XCTAssertTrue(LoginSaveRules.logins(for: "elsewhere.example.net", in: [only], purpose: .code).isEmpty)
        let sites = EquivalentDomains(groups: [["account.example.org", "elsewhere.example.net"]])
        XCTAssertEqual(LoginSaveRules.logins(for: "elsewhere.example.net", in: [blocked, only],
                                            equivalents: sites, purpose: .code), [only])
    }

    func testProviderStaysAvailableWhenThereIsNoPassword() {
        var item = login("provider", passkey: false)
        item.customFields = [CustomField(name: SignInProvider.fieldName, value: "Google", kind: .text)]
        XCTAssertEqual(LoginSaveRules.logins(for: "account.example.org", in: [item]).map(\.id), ["provider"])
        XCTAssertEqual(item.browserLoginRow(token: "row", icon: nil, exact: true).provider, "google")
        XCTAssertEqual(item.browserFillFailure(codeOnly: false)?.ok, false)
    }

    func testBrowserReferencesSurviveReorderAndNeverSwitchVault() throws {
        var a = login("shared", password: "a-test")
        var b = login("shared", password: "b-test")
        a.accountId = "first"
        b.accountId = "second"
        var index = BrowserLogins()
        let aID = index.token(for: a)
        let bID = index.token(for: b)
        XCTAssertNotEqual(aID, bID)
        XCTAssertEqual(index.token(for: b), bID)
        XCTAssertNil(index.resolve("shared", in: [a, b]))
        XCTAssertNil(index.resolve("shared", in: [a]))
        XCTAssertNil(index.resolve(bID, in: [a]))
        XCTAssertNil(index.resolve(bID, in: [b, b]))
        XCTAssertEqual(index.resolve(bID, in: [a, b]), b)
        XCTAssertEqual(index.resolve(bID, in: [b, a]), b)
        XCTAssertEqual(index.resolve(bID, in: [b], allowLegacy: false), b)
        let approved = LoginUpdateTarget(b)
        XCTAssertFalse(approved.matches(try XCTUnwrap(index.resolve(aID, in: [b, a]))))
        XCTAssertTrue(approved.matches(try XCTUnwrap(index.resolve(bID, in: [a, b]))))
        XCTAssertNil(BrowserLogins().resolve(bID, in: [a, b]))
        XCTAssertEqual(BrowserLogins().resolve("shared", in: [b]), b)
        XCTAssertNil(BrowserLogins().resolve("shared", in: [b], allowLegacy: false))
    }

    func testBrowserReferenceCannotResolveRemovedOrReclassifiedLogins() {
        var item = login("original", password: "sample")
        var index = BrowserLogins()
        let token = index.token(for: item)
        XCTAssertEqual(item.browserLoginRow(token: token, icon: nil).id, token)
        XCTAssertNil(index.resolve(token, in: []))
        item.archived = .now
        XCTAssertNil(index.resolve(token, in: [item]))
        item.archived = nil
        item.isDeleted = true
        XCTAssertNil(index.resolve(token, in: [item]))
        item.isDeleted = false
        item.kind = .note
        XCTAssertNil(index.resolve(token, in: [item]))
    }
}
