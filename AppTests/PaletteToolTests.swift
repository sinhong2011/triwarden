import SecretsAgent
import VaultwardenAPI
import XCTest

final class PaletteToolTests: XCTestCase {
    private func key(_ name: String = "OpenAI work", account: String = "work") -> VaultItem {
        // Two servers can assign the same cipher ID.
        var item = VaultItem(id: "key", accountId: account, kind: .note, name: name, username: nil,
                             host: nil, password: nil, totp: nil, notes: "private-notes", favorite: false)
        item.customFields = [CustomField(name: APIKeyTemplate.keyField, value: "secret-canary", kind: .hidden)]
        return item
    }

    private func tool(_ id: String, _ project: String, account: String = "work") -> SecretsProfile {
        SecretsProfile(name: id, accountID: account, itemID: "key", field: .hidden(APIKeyTemplate.keyField),
                       variable: "OPENAI_API_KEY", executable: "/usr/bin/true", arguments: ["private-argument"],
                       directory: "/Users/private-parent/\(project)", displayName: "Codex CLI")
    }

    private func search(_ text: String, in index: ToolBrowserIndex, helper: TerminalHelperInstallation.State? = .installed,
                        unlocked: Bool = true, shown: Bool = true) -> [PaletteTool] {
        let query = PaletteQuery(text, folders: ["Finance"],
                                 accounts: [("work", "work@example.org"), ("home", "home@example.org")])
        return PaletteTool.results(for: query, in: index, helper: helper, isUnlocked: unlocked, showsTools: shown)
    }

    func testRanksProjectMatchesAndCopiesOnlyTheSelectedToolsReference() {
        let tools = [tool("first", "bookstore"), tool("second", "storefront"), tool("third", "Store")]
        let index = ToolBrowserIndex(profiles: tools, items: [key()], unlocked: ["work"])
        let matches = search("STORE", in: index)
        XCTAssertEqual(matches.map(\.id), ["third", "second", "first"])
        XCTAssertEqual(matches.map(\.isDirectMatch), [true, true, false])
        XCTAssertEqual(matches.map(\.project), ["Store", "storefront", "bookstore"])
        for match in matches {
            XCTAssertEqual(match.action, .copy)
            XCTAssertEqual(match.confirmedCommand(in: index, helper: .installed), "tw run --profile \(match.id)")
        }
    }

    func testSameToolAndProjectNamesAreDistinctAndStableAcrossReordering() {
        let tools = [tool("a", "work/store"), tool("b", "home/store"), tool("c", "home/store")]
        func rows(_ profiles: [SecretsProfile]) -> [PaletteTool] {
            search("Codex", in: .init(profiles: profiles, items: [key()], unlocked: ["work"]))
        }
        let original = rows(tools)
        let reordered = rows(tools.reversed())
        XCTAssertEqual(Set(original.map(\.id)), ["a", "b", "c"])
        XCTAssertEqual(Set(original.map(\.project)).count, 3)
        XCTAssertEqual(original.map(\.id), reordered.map(\.id))
        XCTAssertEqual(original.map(\.project), reordered.map(\.project))
    }

    func testCombinesProjectToolAndKeyWordsWithoutSearchingPrivateFields() {
        let index = ToolBrowserIndex(profiles: [tool("a", "商店"), tool("b", "docs")], items: [key()], unlocked: ["work"])
        for query in ["商店", "商店 CoDeX openai", "> OpenAI 商店 CLI"] {
            XCTAssertEqual(search(query, in: index).map(\.id), ["a"], query)
        }
        for query in ["private-parent", "private-argument", "private-notes", "secret-canary", "商店 nonexistent"] {
            XCTAssertTrue(search(query, in: index).isEmpty, query)
        }
    }

    func testCanNarrowDuplicateProjectNamesWithTheirDisplayedPathOnly() {
        let tools = [tool("office", "work/Café"), tool("personal", "home/Cafe")]
        let index = ToolBrowserIndex(profiles: tools, items: [key()], unlocked: ["work"])
        XCTAssertEqual(search("CAFE", in: index).count, 2)
        XCTAssertEqual(search("WORK/CAFE", in: index).map(\.id), ["office"])
        XCTAssertEqual(search("codex home café", in: index).map(\.id), ["personal"])
        XCTAssertTrue(search("private-parent", in: index).isEmpty)
    }

    func testParentProjectRemainsSearchableBeforeDuringAndAfterNamingCollision() {
        let saved = tool("store", "Storefront/api")
        let other = tool("notes", "notes/api")
        for profiles in [[saved], [other, saved], [saved, other], [saved]] {
            let index = ToolBrowserIndex(profiles: profiles, items: [key()], unlocked: ["work"])
            XCTAssertEqual(index.results(query: "storefront", filter: .all, order: .ascending).map(\.id), ["store"])
            for query in ["storefront", "STOREfront/API", "> storefront codex OpenAI"] {
                let results = search(query, in: index)
                XCTAssertEqual(results.map(\.id), ["store"], query)
                XCTAssertEqual(results.first?.project, "Storefront/api")
            }
            XCTAssertTrue(search("storefront", in: index).first?.isDirectMatch == true)
            XCTAssertTrue(search("private-parent", in: index).isEmpty)
        }
    }

    func testProjectFoldersNamedUsersOrHomeAreNotSystemHomeDirectories() {
        for parent in ["users", "home"] {
            let profile = tool("a", "Projects/\(parent)/Storefront/api")
            let index = ToolBrowserIndex(profiles: [profile], items: [key()], unlocked: ["work"])
            XCTAssertEqual(search("storefront", in: index).first?.project, "Storefront/api")
        }
    }

    func testProjectSearchExcludesPrivateAncestorsEvenWhenNamesCollide() {
        let tools = [tool("a", "api"), tool("b", "api"), tool("c", "private-ancestor/Café/api")]
        let index = ToolBrowserIndex(profiles: tools, items: [key()], unlocked: ["work"])
        XCTAssertEqual(search("cafe", in: index).map(\.id), ["c"])
        for query in ["private-parent", "private-ancestor", "/Users/"] {
            XCTAssertTrue(search(query, in: index).isEmpty)
            XCTAssertFalse(search("api", in: index).contains { $0.project.contains(query) })
        }
    }

    func testDuplicateIDsAndConfigurationErrorsCannotProduceCommands() throws {
        let saved = tool("same", "store")
        let snapshot = ToolBrowserIndex(profiles: [saved], items: [key()], unlocked: ["work"])
        let row = try XCTUnwrap(search("store", in: snapshot).first)
        let duplicate = ToolBrowserIndex(profiles: [saved, tool("same", "blog")], items: [key()], unlocked: ["work"])
        XCTAssertTrue(search("store", in: duplicate).isEmpty)
        XCTAssertNil(row.confirmedCommand(in: duplicate, helper: .installed))
        let broken = ToolBrowserIndex(profiles: [saved], items: [key()], unlocked: ["work"], configurationError: true)
        XCTAssertEqual(search("store", in: broken).first?.action, .review)
        XCTAssertNil(row.confirmedCommand(in: broken, helper: .installed))
    }

    func testRejectsEmptyQueriesHiddenToolsLockedPaletteAndItemScopes() {
        let index = ToolBrowserIndex(profiles: [tool("a", "store")], items: [key()], unlocked: ["work"])
        for query in ["", "   ", ">", "login: store", "note: store", "#Finance store"] {
            XCTAssertTrue(search(query, in: index).isEmpty, query)
        }
        XCTAssertTrue(search("store", in: index, shown: false).isEmpty)
        XCTAssertTrue(search("> store", in: index, unlocked: false).isEmpty)
    }

    func testAccountScopeChecksAllKeysAndOnlyRevealsUnlockedNames() throws {
        var combined = tool("joint", "store")
        combined.additionalBindings = [.init(accountID: "home", itemID: "key", field: .hidden(APIKeyTemplate.keyField),
                                             variable: "SECOND_KEY")]
        let tools = [tool("office", "work"), tool("personal", "home", account: "home"), combined]
        let items = [key(), key("Personal billing", account: "home")]
        let index = ToolBrowserIndex(profiles: tools, items: items, unlocked: ["work", "home"])
        XCTAssertEqual(search("@work codex", in: index).map(\.id), ["office"])
        XCTAssertEqual(search("> @home codex", in: index).map(\.id), ["personal"])
        let joint = try XCTUnwrap(search("store billing", in: index).first)
        XCTAssertEqual(joint.keyNames, ["OpenAI work", "Personal billing"])
        XCTAssertEqual(joint.action, .copy)

        // A stale item can survive briefly while the set of unlocked accounts changes.
        let locked = ToolBrowserIndex(profiles: tools, items: items, unlocked: ["work"])
        XCTAssertTrue(search("billing", in: locked).isEmpty)
        let result = try XCTUnwrap(search("store", in: locked).first)
        XCTAssertEqual(result.keyNames, ["OpenAI work"])
        XCTAssertFalse(result.keySummary.contains("Personal billing"))
        XCTAssertEqual(result.action, .unlock("home"))
        XCTAssertNil(joint.confirmedCommand(in: locked, helper: .installed))
    }

    func testOnlyInstalledHelperAllowsCopy() throws {
        let index = ToolBrowserIndex(profiles: [tool("a", "store")], items: [key()], unlocked: ["work"])
        let ready = try XCTUnwrap(search("store", in: index).first)
        let checking = try XCTUnwrap(search("store", in: index, helper: nil).first)
        XCTAssertEqual(checking.action, .checkHelper)
        XCTAssertEqual(checking.confirmedCommand(in: index, helper: .installed), "tw run --profile a")
        XCTAssertNil(ready.confirmedCommand(in: index, helper: nil))
        for state: TerminalHelperInstallation.State in [.missingLink, .wrongLink, .occupied, .missingSource, .invalidSignature] {
            XCTAssertEqual(search("store", in: index, helper: state).first?.action, .setupHelper)
            XCTAssertNil(ready.confirmedCommand(in: index, helper: state))
        }
    }

    func testChangingDeletingOrPausingTheHighlightedToolCannotCopyItsOldCommand() throws {
        let saved = tool("a", "store")
        let index = ToolBrowserIndex(profiles: [saved], items: [key()], unlocked: ["work"])
        let row = try XCTUnwrap(search("store", in: index).first)
        var paused = saved
        paused.enabled = false
        let pausedIndex = ToolBrowserIndex(profiles: [paused], items: [key()], unlocked: ["work"])
        XCTAssertEqual(search("store", in: pausedIndex).first?.action, .paused)
        XCTAssertNil(row.confirmedCommand(in: pausedIndex, helper: .installed))
        for tools in [[], [tool("a", "docs")], [tool("replacement", "store")]] {
            let changed = ToolBrowserIndex(profiles: tools, items: [key()], unlocked: ["work"])
            XCTAssertNil(row.confirmedCommand(in: changed, helper: .installed))
        }
    }

    func testChosenToolFollowsReorderedRowsAndNeverFallsThroughToAnotherAction() {
        let store = tool("saved", "store")
        let choice = PaletteSelection.tool(store)
        let other = PaletteSelection.tool(tool("other", "blog"))
        XCTAssertEqual(PaletteSelection.first.index(in: [choice, other]), 0)
        XCTAssertEqual(choice.index(in: [.result("ssh-request"), other, .tool(store)]), 2)
        XCTAssertNil(choice.index(in: [other, .result("login")]))
        XCTAssertNil(choice.index(in: [.tool(tool("saved", "blog"))]))
        XCTAssertNil(PaletteSelection.first.index(in: []))
    }

    func testMissingKeyOrAccountRequiresReviewAndNeverCopies() throws {
        let tools = [tool("a", "store")]
        let ready = ToolBrowserIndex(profiles: tools, items: [key()], unlocked: ["work"])
        let row = try XCTUnwrap(search("store", in: ready).first)
        let missingKey = ToolBrowserIndex(profiles: tools, items: [], unlocked: ["work"])
        let missingAccount = ToolBrowserIndex(profiles: tools, items: [key("Unavailable canary")], unlocked: [],
                                              configuredAccounts: ["home"])
        for index in [missingKey, missingAccount] {
            let result = try XCTUnwrap(search("store", in: index).first)
            XCTAssertEqual(result.action, .review)
            XCTAssertTrue(result.keyNames.isEmpty)
            XCTAssertTrue(search("canary", in: index).isEmpty)
            XCTAssertNil(row.confirmedCommand(in: index, helper: .installed))
        }
    }
}
