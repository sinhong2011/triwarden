import SecretsAgent
import XCTest

final class ToolKeyChoiceTests: XCTestCase {
    private let accounts = ["demo": "alex@example.com · vault.work", "other": "alex@example.com · vault.home"]

    private func guideTool(_ id: String, key: VaultItem) -> SecretsProfile {
        .init(name: id, accountID: key.accountId, itemID: key.id, field: .hidden(APIKeyTemplate.keyField),
              variable: "API_KEY", executable: "/usr/bin/true", arguments: [], directory: "/tmp", displayName: "Assistant")
    }

    func testGuideChoosingAnotherVaultKeyDropsOldCommandAndConfirmation() {
        let oldKey = APIKeyTemplate.fixture
        var newKey = oldKey
        newKey.accountId = "other" // Same cipher ID, name and email on another server.
        let oldTool = guideTool("original", key: oldKey)
        let index = ToolBrowserIndex(profiles: [oldTool], items: [oldKey, newKey], unlocked: ["demo", "other"])
        var selection = ToolGuideSelection(profiles: [oldTool])
        XCTAssertEqual(selection.target(in: index)?.launchCommand(helper: .installed), "tw run --profile original")
        selection.launchConfirmed = true
        let reference = ToolLaunchReference(accountID: newKey.accountId, itemID: newKey.id)
        selection = ToolGuideSelection(reference: reference, profiles: [oldTool])
        XCTAssertNil(selection.toolID)
        XCTAssertFalse(selection.launchConfirmed)
        XCTAssertNil(selection.target(in: index))
        selection.toolID = oldTool.name // A stale menu action cannot resurrect the old tool.
        XCTAssertNil(selection.target(in: index)?.launchCommand(helper: .installed))
        XCTAssertFalse(ToolGuide.Step.tool.canContinue(keyReady: true,
            toolReady: selection.target(in: index)?.availability == .ready, helperReady: true))
    }

    func testGuideMatchesAdditionalAPIKeyAndRechecksLiveCatalog() {
        let key = APIKeyTemplate.fixture
        var second = VaultItem(id: "second", accountId: key.accountId, kind: .note, name: "Other",
                               username: nil, host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        second.customFields = key.customFields
        var primary = guideTool("primary", key: key)
        var multi = guideTool("multi", key: second)
        multi.additionalBindings = [.init(accountID: key.accountId, itemID: key.id, field: .hidden(APIKeyTemplate.keyField), variable: "EXTRA_KEY")]
        let reference = ToolLaunchReference(accountID: key.accountId, itemID: key.id)
        var selection = ToolGuideSelection(reference: reference, profiles: [primary, multi])
        XCTAssertNil(selection.toolID, "Two compatible projects need an explicit choice")
        primary.field = .hidden("different")
        selection = ToolGuideSelection(reference: reference, profiles: [primary, multi])
        XCTAssertEqual(selection.toolID, multi.name)
        let items = [key, second]
        XCTAssertEqual(selection.target(in: .init(profiles: [multi], items: items, unlocked: ["demo"]))?.availability, .ready)
        var converted = key
        converted.kind = .login
        XCTAssertNil(selection.target(in: .init(profiles: [multi], items: [converted, second], unlocked: ["demo"])))
        multi.additionalBindings = nil
        XCTAssertNil(selection.target(in: .init(profiles: [multi], items: items, unlocked: ["demo"])))
        selection.saved(multi) // The user changed the primary key in the setup form and reviewed it.
        XCTAssertEqual(selection.reference?.itemID, second.id)
        XCTAssertEqual(selection.target(in: .init(profiles: [multi], items: items, unlocked: ["demo"]))?.id, multi.name)
    }

    func testGuideImportRequiresEverySelectedKeyAndVariable() {
        let key = APIKeyTemplate.fixture
        let partial = guideTool("partial", key: key)
        var complete = partial
        complete.name = "complete"
        complete.additionalBindings = [.init(accountID: key.accountId, itemID: "second", field: .hidden(APIKeyTemplate.keyField), variable: "SECOND_KEY")]
        let reference = ToolLaunchReference(accountID: key.accountId, itemID: key.id, initialBindings: complete.bindings)
        var renamed = complete
        renamed.name = "renamed"
        renamed.variable = "ANOTHER_NAME"
        var selection = ToolGuideSelection(reference: reference, profiles: [partial, renamed, complete])
        XCTAssertEqual(selection.toolID, complete.name)
        XCTAssertFalse(selection.accepts(partial))
        XCTAssertFalse(selection.accepts(renamed))
        selection.saved(renamed)
        XCTAssertEqual(selection.toolID, renamed.name)
        XCTAssertTrue(selection.accepts(renamed))
        XCTAssertFalse(selection.accepts(partial))
    }

    func testApprovalIdentifiesActualSourceAndRestrictsCompactPrompts() {
        let api = ToolCredentialSource(field: .hidden(APIKeyTemplate.keyField), isAPIKey: true)
        let password = ToolCredentialSource(field: .password, isAPIKey: false)
        let custom = ToolCredentialSource(field: .hidden("Password"), isAPIKey: false)
        let extra = ToolCredentialSource(field: .hidden("deploy"), isAPIKey: true)
        let loginField = ToolCredentialSource(field: .hidden(APIKeyTemplate.keyField), isAPIKey: false)
        XCTAssertEqual(api, .apiKey)
        XCTAssertEqual(password, .loginPassword)
        XCTAssertEqual(custom, .hidden("Password"))
        XCTAssertEqual(extra, .hidden("deploy"))
        XCTAssertEqual(loginField, .hidden(APIKeyTemplate.keyField))
        XCTAssertNotEqual(password.label, custom.label)
        XCTAssertTrue(extra.label.contains("deploy"))
        XCTAssertTrue(ToolCredentialSource.allowsCompactApproval([api], verifiedLauncher: true))
        XCTAssertFalse(ToolCredentialSource.allowsCompactApproval([api], verifiedLauncher: false))
        for sources in [[], [password], [custom], [extra], [loginField], [api, api], [api, password]] {
            XCTAssertFalse(ToolCredentialSource.allowsCompactApproval(sources, verifiedLauncher: true))
        }
    }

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

    func testSameNameGrantsIdentifyProjectAndRevokeOnlyTheChosenOne() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = try ["store", "docs"].map { project in
            let folder = root.appendingPathComponent(project)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return SecretsProfile(name: "tool-" + project, accountID: "work", itemID: "key",
                                  field: .hidden("api-key"), variable: "OPENAI_API_KEY", executable: "/usr/bin/true",
                                  arguments: [], directory: folder.path, displayName: "Codex CLI")
        }
        let sameShell = SecretsCallerIdentity(pid: 42, uid: 501, startedSeconds: 1, startedMicros: 0,
                                              codeHash: Data([1]), path: "/bin/zsh")
        var grants = SecretsGrantStore()
        for profile in profiles {
            let scope = SecretsGrantBinding(caller: sameShell, helper: "/App/tw", revision: "fixture",
                                            credentialFingerprint: "fixture", launch: try .capture(profile), tool: profile.name)
            grants.grant(.untilLock, for: scope)
        }
        let titles = ToolBrowserIndex.accessTitles(profiles)
        XCTAssertEqual(titles, ["tool-store": "Codex CLI · store", "tool-docs": "Codex CLI · docs"])
        let selected = try XCTUnwrap(grants.activeGrants().first { titles[$0.tool] == "Codex CLI · store" })
        grants.revoke(selected.id)
        XCTAssertEqual(grants.activeGrants().map(\.tool), ["tool-docs"])

        var other = profiles[0]
        other.name = "tool-other"
        let shared = ToolBrowserIndex.accessTitles([other] + profiles)
        XCTAssertEqual(shared[other.name], "Codex CLI · store · tool-other")
        XCTAssertEqual(shared[profiles[0].name], "Codex CLI · store · tool-store")
        XCTAssertEqual(ToolBrowserIndex.accessTitles([other])[other.name], "Codex CLI")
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
