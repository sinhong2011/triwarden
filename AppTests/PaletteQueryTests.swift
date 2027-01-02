import SecretsAgent
import XCTest

final class PaletteQueryTests: XCTestCase {
    let work = PaletteQuery.Account(id: "work", email: "alex@example.org", server: "work.example.org")
    let home = PaletteQuery.Account(id: "home", email: "alex@example.org", server: "home.example.org")
    let other = PaletteQuery.Account(id: "other", email: "alexander@example.org", server: "home.example.org")

    private func item(_ account: String) -> VaultItem {
        VaultItem(id: "same", accountId: account, kind: .login, name: "GitHub", username: nil, host: nil,
                  password: nil, totp: nil, notes: nil, favorite: false)
    }

    func testSameEmailOffersServersInStableOrderAndBlocksItemsAndToolsUntilChosen() {
        for accounts in [[work, home], [home, work]] {
            let pq = PaletteQuery("@ALEX@example.org github", candidates: accounts)
            XCTAssertNil(pq.account)
            XCTAssertEqual(pq.accountChoices, [home, work])
            XCTAssertFalse(pq.admits(item(work.id)))
            XCTAssertFalse(pq.admits(item(home.id)))
            func unexpectedIndex() -> ToolBrowserIndex {
                XCTFail("Unresolved scope must not evaluate any tool results")
                return .init(profiles: [], items: [], unlocked: [])
            }
            XCTAssertTrue(PaletteTool.results(for: pq, in: unexpectedIndex(), helper: .installed,
                                              isUnlocked: true, showsTools: true).isEmpty)
        }
    }

    func testChoicePinsIDAndPreservesTypedWordsAndOtherScopes() {
        var input = PaletteQuery.Input(text: "login: git @alex #Work hub")
        input.promote(folders: ["Work"], candidates: [work, home, other])
        let pending = PaletteQuery(input.text, candidates: [work, home, other], chips: input.chips)
        XCTAssertEqual(pending.accountChoices, [home, work, other])
        XCTAssertNil(pending.account)
        input.choose(work, candidates: [other, home, work])
        XCTAssertEqual(input.text, "git hub")
        XCTAssertEqual(input.chips.last?.label, "alex@example.org · work.example.org")
        for order in [[home, work], [work, home, other], [work]] {
            let scoped = PaletteQuery(input.text, candidates: order, chips: input.chips)
            XCTAssertEqual(scoped.folder, "Work")
            XCTAssertEqual(scoped.kind, .login)
            XCTAssertEqual(scoped.account, work.id)
            XCTAssertTrue(scoped.accountChoices.isEmpty)
            var match = item(work.id)
            match.folderName = "Work"
            XCTAssertTrue(scoped.admits(match))
            match.accountId = home.id
            XCTAssertFalse(scoped.admits(match))
        }
        input.chips.removeLast()
        XCTAssertNil(PaletteQuery(input.text, candidates: [work, home], chips: input.chips).account)
    }

    func testRemovedChoiceDoesNotFallBackToSameEmailOrAllAccounts() {
        var input = PaletteQuery.Input(text: "> @alex github")
        input.promote(folders: [], candidates: [home, work])
        input.choose(work, candidates: [home, work])
        let missing = PaletteQuery(input.text, candidates: [home], chips: input.chips)
        XCTAssertTrue(missing.commandsOnly)
        XCTAssertTrue(missing.accountUnavailable)
        XCTAssertFalse(missing.canShowResults)
        XCTAssertFalse(missing.admits(item(home.id)))
        XCTAssertFalse(missing.admits(item(work.id)))
        XCTAssertEqual(missing.account, work.id)
        XCTAssertEqual(missing.text, "github")
    }

    func testUniqueCompletedPrefixStaysPinnedWhenAnotherAccountIsAdded() {
        var input = PaletteQuery.Input(text: "@alex ")
        input.promote(folders: [], candidates: [work])
        XCTAssertTrue(input.text.isEmpty)
        let pq = PaletteQuery("search", candidates: [home, work], chips: input.chips)
        XCTAssertEqual(pq.account, work.id)
        XCTAssertTrue(pq.admits(item(work.id)))
        XCTAssertFalse(pq.admits(item(home.id)))
    }

    func testStaleChoiceIsIgnoredAndUnmatchedEmailIsPlainText() {
        var input = PaletteQuery.Input(text: "@alex")
        input.choose(home, candidates: [work, other])
        XCTAssertTrue(input.chips.isEmpty)
        XCTAssertEqual(input.text, "@alex")
        input.text = "@gmail password"
        input.promote(folders: [], candidates: [home, work])
        input.choose(work, candidates: [home, work])
        XCTAssertTrue(input.chips.isEmpty)
        XCTAssertEqual(PaletteQuery(input.text, candidates: [home, work]).text, "@gmail password")
    }

    func testServerLabelDistinguishesSelfHostedPortsAndPathsWithoutURLSecrets() {
        let url = URL(string: "https://user:private@vault.example.org:8443/work/?secret=private#fragment")
        XCTAssertEqual(PaletteQuery.Account.serverLabel(url, fallback: "vault.example.org"), "vault.example.org:8443/work")
    }
}
