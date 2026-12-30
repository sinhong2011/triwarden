import SecretsAgent
import XCTest

final class ToolKeyChoiceTests: XCTestCase {
    private let accounts = ["demo": "alex@example.com · vault.work", "other": "alex@example.com · vault.home"]

    func testBatchStartsEachToolWithOnlyTheChosenKeyAndTracksTheLastSave() throws {
        let key = ToolBrowserIndex.Reference(account: "work", item: "shared")
        var batch = try XCTUnwrap(ToolSetupBatch(key: key, selection: [.opencode, .aider, .claudeCode], capacity: 3))
        XCTAssertEqual(batch.current, .claudeCode)
        XCTAssertTrue(batch.advance(saved: "first"))
        XCTAssertEqual(batch.current, .aider)
        XCTAssertTrue(batch.advance(saved: nil))
        XCTAssertEqual(batch.lastSaved, "first")
        XCTAssertEqual(batch.current, .opencode)
        XCTAssertEqual(batch.reference.accountID, key.account)
        XCTAssertEqual(batch.reference.itemID, key.item)
        XCTAssertNil(batch.reference.toolName)
        XCTAssertTrue(batch.reference.initialBindings.isEmpty)
        XCTAssertFalse(batch.hasNext)
        XCTAssertFalse(batch.advance(saved: "third"))
        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(batch.savedIDs, ["first", "third"])
        XCTAssertEqual(batch.skipped, [.aider])
        XCTAssertEqual(batch.lastSaved, "third")
        batch.lastCopied = "first"
        XCTAssertTrue(batch.retry(.aider))
        XCTAssertFalse(batch.advance(saved: nil))
        XCTAssertEqual(batch.lastCopied, "first")
        XCTAssertNil(ToolSetupBatch(key: key, selection: [.codex, .aider], capacity: 1))
        XCTAssertNil(ToolSetupBatch(key: key, selection: [], capacity: 64))
    }

    func testSkippingTheLastToolKeepsEarlierSavesAndOnlySkippedToolsCanBeRetried() throws {
        let key = ToolBrowserIndex.Reference(account: "work", item: "shared")
        var batch = try XCTUnwrap(ToolSetupBatch(key: key, selection: [.claudeCode, .aider, .opencode], capacity: 3))
        XCTAssertTrue(batch.advance(saved: nil))
        XCTAssertFalse(batch.retry(.claudeCode))
        XCTAssertTrue(batch.advance(saved: "aider-project"))
        XCTAssertFalse(batch.isComplete)
        XCTAssertEqual(batch.current, .opencode)
        XCTAssertFalse(batch.advance(saved: nil))
        XCTAssertTrue(batch.isComplete)
        XCTAssertFalse(batch.advance(saved: "late"))
        XCTAssertEqual(batch.savedIDs, ["aider-project"])
        XCTAssertEqual(batch.skipped, [.claudeCode, .opencode])
        XCTAssertEqual(batch.lastSaved, "aider-project")
        XCTAssertFalse(batch.retry(.aider))
        XCTAssertFalse(batch.retry(.node))

        XCTAssertTrue(batch.retry(.claudeCode))
        XCTAssertTrue(batch.isRetry)
        XCTAssertFalse(batch.isComplete)
        XCTAssertEqual(batch.current, .claudeCode)
        XCTAssertFalse(batch.hasNext)
        XCTAssertFalse(batch.retry(.opencode))
        XCTAssertFalse(batch.advance(saved: "claude-project"))
        XCTAssertTrue(batch.isComplete)
        XCTAssertFalse(batch.isRetry)
        XCTAssertEqual(batch.savedIDs, ["aider-project", "claude-project"])
        XCTAssertEqual(batch.lastSaved, "claude-project")
        XCTAssertEqual(batch.skipped, [.opencode])
        XCTAssertFalse(batch.retry(.claudeCode))
    }

    func testAllSkippedToolsCanBeSkippedAgainWithoutDuplicatingOrReorderingRows() throws {
        let key = ToolBrowserIndex.Reference(account: "work", item: "shared")
        var batch = try XCTUnwrap(ToolSetupBatch(key: key, selection: [.opencode, .aider], capacity: 2))
        XCTAssertTrue(batch.advance(saved: nil))
        XCTAssertFalse(batch.advance(saved: nil))
        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(batch.skipped, [.aider, .opencode])
        XCTAssertTrue(batch.retry(.aider))
        XCTAssertFalse(batch.advance(saved: nil))
        XCTAssertTrue(batch.isComplete)
        XCTAssertFalse(batch.isRetry)
        XCTAssertTrue(batch.savedIDs.isEmpty)
        XCTAssertNil(batch.lastSaved)
        XCTAssertEqual(batch.skipped, [.aider, .opencode])
        XCTAssertTrue(batch.retry(.aider))
    }

    func testPickerGroupsByAccountAndPreservesKeyOrderAfterFiltering() {
        var work = APIKeyTemplate.fixture
        work.name = "Zulu"
        var home = work
        home.accountId = "other"
        var first = VaultItem(id: "another", accountId: work.accountId, kind: .note, name: "Alpha",
                              username: nil, host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        first.customFields = work.customFields
        let keys = ToolKeyChoice.options(items: [work, home, first], accounts: accounts)
        let groups = ToolKeyChoice.groupedByAccount(keys)
        XCTAssertEqual(groups.map(\.id), ["other", "demo"])
        XCTAssertEqual(groups.map(\.keys.count), [1, 2])
        XCTAssertEqual(groups.last?.keys.map(\.id.item), [first.id, work.id])
        XCTAssertEqual(ToolKeyChoice.groupedByAccount(keys.filter { $0.matches("vault.work Alpha") }).first?.keys.map(\.id), [keys[0].id])
        XCTAssertTrue(ToolKeyChoice.groupedByAccount([]).isEmpty)
    }

    func testTwoProgramsKeepSeparateLaunchesForTheSameKey() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SecretsProfileStore(directory: folder)
        let item = APIKeyTemplate.fixture
        let key = ToolBrowserIndex.Reference(account: item.accountId, item: item.id)
        var batch = try XCTUnwrap(ToolSetupBatch(key: key, selection: [.claudeCode, .aider], capacity: 2))
        repeat {
            let recipe = batch.current
            let profile = SecretsProfile(name: recipe.rawValue, accountID: batch.reference.accountID,
                itemID: batch.reference.itemID, field: .hidden(APIKeyTemplate.keyField),
                variable: recipe.variable ?? item.apiKeyVariable, executable: "/usr/local/bin/" + (try XCTUnwrap(recipe.binary)),
                arguments: [], directory: "/Projects/" + recipe.rawValue, displayName: recipe.title)
            try store.save(profile)
        } while batch.advance(saved: batch.current.rawValue)
        let saved = try store.loadAll()
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(Set(saved.map(\.executable)), ["/usr/local/bin/claude", "/usr/local/bin/aider"])
        XCTAssertEqual(Set(saved.map(\.directory)), ["/Projects/claudeCode", "/Projects/aider"])
        XCTAssertTrue(saved.allSatisfy { $0.variables(using: item) == ["ANTHROPIC_API_KEY"] })
        XCTAssertFalse(try String(contentsOf: store.fileURL, encoding: .utf8).contains("triwarden-test-only"))
    }

    func testSummaryResolvesDuplicateNamesByShortcutAndOffersOnlyReadyCommands() throws {
        let item = APIKeyTemplate.fixture
        let key = ToolBrowserIndex.Reference(account: item.accountId, item: item.id)
        var batch = try XCTUnwrap(ToolSetupBatch(key: key, selection: [.aider, .opencode], capacity: 2))
        batch.advance(saved: "z")
        batch.advance(saved: "a")
        let profiles = ["a", "unrelated", "z"].map { id in
            SecretsProfile(name: id, accountID: item.accountId, itemID: item.id, field: .hidden(APIKeyTemplate.keyField),
                           variable: item.apiKeyVariable, executable: "/usr/bin/true", arguments: [],
                           directory: "/tmp/" + id, displayName: "Assistant")
        }
        func entries(_ tools: [SecretsProfile], unlocked: Bool = true, error: Bool = false) -> [ToolBrowserIndex.Entry] {
            batch.entries(in: ToolBrowserIndex(profiles: tools, items: [item],
                                              unlocked: unlocked ? [item.accountId] : [], configurationError: error))
        }
        let results = entries(profiles)
        XCTAssertEqual(results.map(\.id), ["z", "a"])
        XCTAssertEqual(results.compactMap { $0.launchCommand(helper: .installed) },
                       ["tw run --profile z", "tw run --profile a"])
        XCTAssertNil(results.first?.launchCommand(helper: nil))
        XCTAssertNil(results.first?.launchCommand(helper: .wrongLink))
        XCTAssertNil(entries(profiles, unlocked: false).first?.launchCommand(helper: .installed))
        XCTAssertNil(entries(profiles, error: true).first?.launchCommand(helper: .installed))
        var paused = profiles[0]
        paused.enabled = false
        XCTAssertEqual(entries([paused]).map(\.id), ["a"])
        XCTAssertNil(entries([paused]).first?.launchCommand(helper: .installed))
    }

    func testMatchingNamesAndCipherIDsAreScopedByAccountAndSearchUsesOnlyMetadata() {
        var work = APIKeyTemplate.fixture
        work.name = "Development"
        var home = work
        home.accountId = "other"
        let choices = ToolKeyChoice.options(items: [work, home], accounts: accounts)
        XCTAssertEqual(Set(choices.map(\.id)).count, 2)
        XCTAssertEqual(choices.filter { $0.matches("vault.work Anthropic") }.first?.id.account, "demo")
        XCTAssertEqual(choices.filter { $0.matches("ANTHROPIC_API_KEY vault.home") }.count, 1)
        XCTAssertFalse(choices.contains { $0.matches("triwarden-test-only") })
        let saved = ToolBrowserIndex.Reference(account: "other", item: home.id)
        XCTAssertEqual(saved.savedKey(in: [work, home])?.accountId, "other")
        XCTAssertNil(saved.savedKey(in: [work]))
        home.isDeleted = true
        XCTAssertNil(saved.savedKey(in: [work, home]))
    }

    func testPickerExcludesLockedArchivedAndProtectedItems() {
        var item = APIKeyTemplate.fixture
        XCTAssertTrue(ToolKeyChoice.options(items: [item], accounts: [:]).isEmpty)
        item.reprompt = true
        XCTAssertTrue(ToolKeyChoice.options(items: [item], accounts: accounts).isEmpty)
        item.reprompt = false
        item.archived = .now
        XCTAssertTrue(ToolKeyChoice.options(items: [item], accounts: accounts).isEmpty)
    }

    func testRemovalImpactMatchesPrimaryAndAdditionalKeysAndKeepsTheOriginalWarning() {
        let key = APIKeyTemplate.fixture
        let first = SecretsProfile(name: "a", accountID: key.accountId, itemID: key.id, field: .hidden("api-key"),
                                   variable: "KEY", executable: "/usr/bin/env", arguments: [], directory: "/tmp",
                                   displayName: "Code assistant")
        var other = first
        other.name = "b"
        other.displayName = "Different vault"
        other.accountID = "other"
        var paused = other
        paused.name = "c"
        paused.enabled = false
        paused.displayName = "Project server"
        paused.additionalBindings = first.bindings
        var unrelated = first
        unrelated.name = "d"
        unrelated.displayName = "Different field"
        unrelated.field = .hidden("another-field")
        let base = "Can be restored"
        let message = ToolRemovalImpact.message(base, removing: [key, key], profiles: [first, other, paused, unrelated], permanent: false)
        XCTAssertTrue(message.hasPrefix(base))
        XCTAssertEqual(message.components(separatedBy: first.title).count, 2)
        XCTAssertTrue(message.contains(paused.title))
        XCTAssertFalse(message.contains(other.title))
        XCTAssertFalse(message.contains(unrelated.title))
        XCTAssertFalse(message.contains("triwarden-test-only"))
        XCTAssertEqual(ToolRemovalImpact.message(base, removing: [key], profiles: [other, unrelated], permanent: true), base)
        XCTAssertNotEqual(ToolRemovalImpact.message(base, removing: [key], profiles: [first, paused], permanent: true), message)
    }
}
