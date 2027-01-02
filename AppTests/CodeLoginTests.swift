import TriCrypto
import XCTest

final class CodeLoginTests: XCTestCase {
    private let key = "JBSWY3DPEHPK3PXP"

    private func login(_ id: String, account: String = "work", name: String = "GitHub", user: String = "me@example.org",
                       hosts: [String] = ["github.com"], secret: String? = nil) -> VaultItem {
        VaultItem(id: id, accountId: account, name: name, username: user, host: hosts.first,
                  password: "password-canary", totp: secret.flatMap(TOTP.init), notes: "notes-canary",
                  totpSecret: secret, uris: hosts.map { "https://\($0)/path-canary" }, favorite: false)
    }

    private func rows(_ items: [VaultItem], issuer: String? = nil, account: String? = nil,
                      query: String = "") -> [CodeLogin] {
        CodeLogin.results(in: items, issuer: issuer, account: account, query: query)
    }

    func testCodePageScopeIncludesLoginsWithoutCodesButNeverWidensAccountOrVault() {
        var team = login("team")
        team.organizationId = "org"
        let items = [team, login("private"), login("private", account: "home")]
        let personal = VaultSelection.personalKey
        func ids(_ keys: Set<String>?, _ tag: String?) -> [String] {
            let scope = CodeSetupScope(accountIDs: ["work"], vaultKeys: keys, tag: tag)
            return scope.items(in: items).map(\.id)
        }
        XCTAssertEqual(ids(nil, nil), ["team", "private"])
        XCTAssertEqual(ids(nil, personal), ["private"])
        XCTAssertEqual(ids([personal, "org"], "org"), ["team"])
        XCTAssertTrue(ids([personal], "org").isEmpty)
        XCTAssertTrue(CodeSetupScope(accountIDs: [], vaultKeys: nil, tag: nil).items(in: items).isEmpty)
    }

    func testSameSiteAccountsStayDistinctAndOnlyMatchingUserIsRecommended() {
        let items = [
            login("unrelated", hosts: ["github.com.other.org"]),
            login("other", user: "alex@example.org"),
            login("mine", name: "Source control", hosts: ["other.org", "login.github.com"])
        ]
        let matches = rows(items, issuer: " GitHub ", account: "ME@EXAMPLE.ORG")
        XCTAssertEqual(matches.map(\.id.itemID), ["mine", "other", "unrelated"])
        XCTAssertEqual(matches.map(\.recommended), [true, false, false])
        XCTAssertEqual(matches.first?.host, "login.github.com")
        XCTAssertEqual(matches.map(\.username), ["me@example.org", "alex@example.org", "me@example.org"])
    }

    func testPickerShowsSharedLocationOnceButKeepsDifferencesOnEachLogin() {
        var original = login("one")
        original.folderId = "work"
        original.folderName = "Work"
        var other = login("two", user: "kai@example.org")
        other.folderId = "work"
        other.folderName = "Work"
        XCTAssertTrue(CodeLogin.Locations(rows([original, other])).shared)

        other.folderId = "different"
        let folders = CodeLogin.Locations(rows([original, other]))
        XCTAssertTrue(folders.foldersDiffer)
        XCTAssertFalse(folders.vaultsDiffer)
        XCTAssertFalse(folders.accountsDiffer)
        XCTAssertFalse(folders.shared)

        other.organizationId = "team"
        let sharedVault = CodeLogin.Locations(rows([original, other]))
        XCTAssertTrue(sharedVault.vaultsDiffer)
        XCTAssertFalse(sharedVault.shared)
        let accounts = CodeLogin.Locations(rows([login("one"), login("one", account: "home")]))
        XCTAssertTrue(accounts.accountsDiffer)
        XCTAssertFalse(accounts.shared)
    }

    func testKeyboardNavigationSkipsConfiguredLoginsAndStopsAtTheEnds() throws {
        let choices = rows([login("alex"), login("bea", secret: key), login("cai")])
        let alex = try XCTUnwrap(choices.first { $0.id.itemID == "alex" })
        let bea = try XCTUnwrap(choices.first { $0.id.itemID == "bea" })
        let cai = try XCTUnwrap(choices.first { $0.id.itemID == "cai" })
        let displayed = [alex, bea, cai]
        XCTAssertEqual(CodeLogin.next(in: displayed, after: nil, forward: true), alex)
        XCTAssertEqual(CodeLogin.next(in: displayed, after: alex, forward: true), cai)
        XCTAssertEqual(CodeLogin.next(in: displayed, after: cai, forward: false), alex)
        XCTAssertNil(CodeLogin.next(in: displayed, after: cai, forward: true))
        XCTAssertNil(CodeLogin.next(in: displayed, after: alex, forward: false))
        XCTAssertNil(CodeLogin.next(in: [bea], after: nil, forward: true))
        XCTAssertNil(CodeLogin.next(in: [], after: nil, forward: false))
    }

    func testExplicitIssuerDoesNotCrossHostingTenantsOrMatchDomainFragments() {
        let items = [
            login("mine", hosts: ["login.shop.github.io"]),
            login("neighbor", hosts: ["another.github.io"]),
            login("prefix", hosts: ["shop.github.io.example.org"]),
            login("suffix", hosts: ["notshop.github.io"])
        ]
        let matches = rows(items, issuer: "https://Shop.github.io/sign-in", account: "me@example.org")
        XCTAssertEqual(matches.filter(\.recommended).map(\.id.itemID), ["mine"])
    }

    func testMissingHintsUseOnlyKnownFieldsAndManualKeysHaveNoRecommendations() {
        let items = [login("no-website", name: "商店", hosts: []), login("other", user: "alex@example.org")]
        XCTAssertEqual(rows(items, issuer: "商店").filter(\.recommended).map(\.id.itemID), ["no-website"])
        XCTAssertEqual(rows(items, account: "alex@example.org").filter(\.recommended).map(\.id.itemID), ["other"])
        XCTAssertTrue(rows(items, issuer: " ", account: nil).allSatisfy { !$0.recommended })
        XCTAssertTrue(rows(items, issuer: "GitHub", account: "alex").allSatisfy { !$0.recommended })
    }

    func testSearchOnlyUsesActiveLoginNamesUsernamesAndWebsiteHosts() {
        var deleted = login("trash")
        deleted.isDeleted = true
        var archived = login("archive")
        archived.archived = .now
        var note = login("note")
        note.kind = .note
        let active = login("active", name: "Café", hosts: ["github.com", "billing.example.org"], secret: key)
        let items = [active, archived, deleted, note]
        XCTAssertEqual(rows(items).map(\.id.itemID), ["active"])
        XCTAssertEqual(rows(items, query: "CAFE me@ billing").map(\.id.itemID), ["active"])
        for text in ["path-canary", "password-canary", "notes-canary", key] {
            XCTAssertTrue(rows(items, query: text).isEmpty)
        }
    }

    func testSameItemIDAcrossServersUsesExactAccountAndRejectsAmbiguousCopies() throws {
        let home = login("same", account: "home")
        let work = login("same")
        let choices = rows([work, home], issuer: "github.com", account: work.username)
        XCTAssertEqual(choices.map(\.id.accountID), ["home", "work"])
        XCTAssertEqual(choices, rows([home, work], issuer: "github.com", account: work.username))
        let selected = try XCTUnwrap(choices.last)
        XCTAssertEqual(selected.target(in: [home, work])?.accountId, "work")
        XCTAssertNil(selected.target(in: [home]))
        XCTAssertNil(selected.target(in: [work, work]))
        XCTAssertTrue(rows([work, work]).isEmpty)
    }

    func testExistingAndUnreadableCodesRemainVisibleButNeverWritable() throws {
        let original = login("same")
        let selected = try XCTUnwrap(rows([original]).first)
        var unreadable = original
        unreadable.hasUnreadableTOTP = true
        var parsedOnly = login("same", secret: key)
        parsedOnly.totpSecret = nil
        for protected in [login("same", secret: key), login("same", secret: "not a valid secret!"), unreadable, parsedOnly] {
            let row = try XCTUnwrap(rows([protected], issuer: "GitHub", account: protected.username).first)
            XCTAssertTrue(row.hasCode)
            XCTAssertFalse(row.recommended)
            XCTAssertNil(row.target(in: [original]))
            XCTAssertNil(selected.target(in: [protected]))
        }
    }

    func testLegacyLoginDecoderDistinguishesAnUnreadableCodeFromAnEmptyField() throws {
        let userKey = try SymmetricKeyPair(combined: Data((0..<64).map(UInt8.init)))
        let otherKey = try SymmetricKeyPair(combined: Data((64..<128).map(UInt8.init)))
        let name = try EncString.encrypt(Data("GitHub".utf8), with: userKey).description
        func decoded(_ field: String?) throws -> VaultItem {
            var login = [String: String]()
            login["totp"] = field
            let cipher: [String: Any] = ["id": "mine", "type": 1, "name": name, "login": login]
            let data = try JSONSerialization.data(withJSONObject: [
                "profile": ["id": "owner", "email": "owner@example.org", "key": ""], "ciphers": [cipher]
            ] as [String: Any])
            return try XCTUnwrap(VaultDecoder.emergencyItems(data, userKey: userKey).first)
        }

        let absent = try decoded(nil)
        let empty = try decoded(EncString.encrypt(Data(), with: userKey).description)
        let selected = try XCTUnwrap(rows([absent]).first)
        for item in [absent, empty] {
            XCTAssertFalse(item.hasUnreadableTOTP)
            XCTAssertNil(item.totpSecret)
            XCTAssertNotNil(selected.target(in: [item]))
        }

        let unreadable = try decoded(EncString.encrypt(Data(key.utf8), with: otherKey).description)
        XCTAssertTrue(unreadable.hasUnreadableTOTP)
        XCTAssertNil(unreadable.totpSecret)
        XCTAssertNil(unreadable.totp)
        XCTAssertNotEqual(absent, unreadable)

        let saved = try decoded(EncString.encrypt(Data(key.utf8), with: userKey).description)
        XCTAssertFalse(saved.hasUnreadableTOTP)
        XCTAssertEqual(saved.totpSecret, key)
        let expected = try XCTUnwrap(TOTP(key))
        for item in [unreadable, saved] {
            XCTAssertEqual(rows([item]).first?.hasCode, true)
            XCTAssertNil(selected.target(in: [item]))
        }
        XCTAssertNil(selected.savedItem(in: [unreadable], matching: expected))
        XCTAssertNotNil(selected.savedItem(in: [saved], matching: expected))
    }

    func testConfirmationRefusesChangedLoginOrVaultScope() throws {
        let original = login("mine")
        let selected = try XCTUnwrap(rows([original]).first)
        let changes: [(inout VaultItem) -> Void] = [
            { $0.name = "New" }, { $0.username = "another" }, { $0.uris = ["https://example.org"] },
            { $0.organizationId = "team" }, { $0.collectionIds = ["team"] }, { $0.folderId = "new" },
            { $0.revised = .now }, { $0.reprompt = true }, { $0.kind = .card },
            { $0.archived = .now }, { $0.isDeleted = true }
        ]
        for change in changes {
            var current = original
            change(&current)
            XCTAssertNil(selected.target(in: [current]))
        }
    }

    func testCopyAfterSyncRequiresSameLoginAndMatchingCodeSettings() throws {
        let selected = try XCTUnwrap(rows([login("mine")]).first)
        let expected = try XCTUnwrap(TOTP(key))
        var saved = login("mine", secret: key)
        saved.revised = .now
        XCTAssertEqual(selected.savedItem(in: [saved], matching: expected)?.id, "mine")
        let changed = login("mine", secret: "otpauth://totp/GitHub?secret=\(key)&period=60")
        for wrong in [login("mine"), login("mine", account: "home", secret: key), login("other", secret: key),
                      login("mine", user: "another", secret: key), login("mine", secret: "MZXW6YTBOI"), changed] {
            XCTAssertNil(selected.savedItem(in: [wrong], matching: expected))
        }
        XCTAssertNil(selected.savedItem(in: [saved, saved], matching: expected))
    }
}
