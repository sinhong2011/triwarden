import Foundation
import Testing
@testable import SecretsAgent

struct SavedToolCommandsTests {
    private func tool(_ id: String = "tool-123", title: String = "My Assistant") -> SecretsProfile {
        .init(name: id, accountID: "private-account", itemID: "private-item", field: .hidden("private-field"),
              variable: "PRIVATE_API_KEY", executable: "/usr/bin/true", arguments: ["private-argument"],
              directory: "/tmp", displayName: title)
    }

    @Test func copyAndAliasUseStableIDsRatherThanDisplayNames() throws {
        let p = tool(title: "My 'Assistant' $(touch /tmp/not-executed)")
        #expect(try SavedToolCommands.launch(p) == "tw run --profile tool-123")
        let alias = try SavedToolCommands.alias(p)
        #expect(alias.hasPrefix("alias tw-my-assistant-touch-tmp-not-executed="))
        #expect(alias.hasSuffix("='tw run --profile tool-123'"))
        #expect(!alias.contains("$("))
        #expect(try SavedToolCommands.alias(tool(title: "文件助理")).hasPrefix("alias tw-tool-123="))
        #expect(SavedToolCommands.aliasName(p) == "tw-my-assistant-touch-tmp-not-executed")
        #expect(SavedToolCommands.aliasName(tool(title: "文件助理")) == "tw-tool-123")
    }

    @Test func sameNameProjectsGetDistinctAliasesAndKeepTheirExactLaunches() throws {
        var store = tool("tool-store", title: "Codex CLI")
        store.directory = "/work/store"
        var docs = tool("tool-docs", title: "Codex CLI")
        docs.directory = "/home/docs"
        docs.enabled = false
        let catalog = [store, docs]
        #expect(SavedToolCommands.aliasName(store, in: catalog) == "tw-codex-cli-store")
        #expect(SavedToolCommands.aliasName(docs, in: catalog) == "tw-codex-cli-docs")
        #expect(try SavedToolCommands.alias(store, in: catalog) == "alias tw-codex-cli-store='tw run --profile tool-store'")
        #expect(try SavedToolCommands.alias(docs, in: catalog) == "alias tw-codex-cli-docs='tw run --profile tool-docs'")
        docs.enabled = true
        #expect(SavedToolCommands.aliasName(store, in: [docs, store]) == "tw-codex-cli-store")
        #expect(SavedToolCommands.aliasName(store, in: [store]) == "tw-codex-cli")
    }

    @Test func aliasesResolveNormalizedProjectAndIdentifierCollisionsIndependentlyOfOrder() throws {
        var a = tool("a", title: "Shared assistant")
        a.directory = "/private/work/Store"
        var b = tool("b", title: "SHARED-ASSISTANT")
        b.directory = "/private/personal/store"
        let c = tool("c", title: "Shared assistant store")
        let d = tool("d", title: "Shared assistant store a")
        let catalog = [b, a, d, c]
        let names = catalog.map { SavedToolCommands.aliasName($0, in: catalog) }
        #expect(Set(names).count == catalog.count)
        #expect(names == ["tw-shared-assistant-store-b", "tw-shared-assistant-store-a-2",
                          "tw-shared-assistant-store-a", "tw-shared-assistant-store"])
        for (profile, name) in zip(catalog, names) {
            #expect(try SavedToolCommands.alias(profile, in: catalog.reversed()) == "alias " + name + "='tw run --profile " + profile.name + "'")
        }
    }

    @Test func aliasesNormalizeLongNamesAndDoNotCopyShellSyntaxOrPrivatePaths() throws {
        let title = String(repeating: "a", count: 48)
        var a = tool("a", title: title + " work")
        a.directory = "/private/account/$(echo 'Store'); &"
        var b = tool("b", title: title + " home")
        b.directory = "/private/account/文件"
        let catalog = [a, b]
        #expect(try SavedToolCommands.alias(a, in: catalog) == "alias tw-" + title + "-echo-store='tw run --profile a'")
        #expect(try SavedToolCommands.alias(b, in: catalog) == "alias tw-" + title + "-b='tw run --profile b'")
        #expect(throws: (any Error).self) { try SavedToolCommands.alias(tool("bad; id"), in: catalog) }
    }

    @Test func shellQuoteRoundTripsWithoutEvaluation() throws {
        let value = "space ' apostrophe $HOME `id` $(id)\nnext line"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf '%s' " + SavedToolCommands.shellQuote(value)]
        let output = Pipe(); process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(String(decoding: data, as: UTF8.self) == value)
    }

    @Test func listingShowsTitlesAndExactCommandsOnly() throws {
        let a = tool("tool-a", title: "Shared assistant")
        var b = tool("tool-b", title: "Shared assistant"); b.enabled = false
        let listing = try SavedToolCommands.list([b, a])
        #expect(listing.contains("Shared assistant\n  tw run --profile tool-a"))
        #expect(listing.contains("Shared assistant (paused)\n  tw run --profile tool-b"))
        for forbidden in ["private-account", "private-item", "private-field", "PRIVATE_API_KEY", "private-argument", "/usr/bin/true"] {
            #expect(!listing.contains(forbidden))
        }
        #expect(try SavedToolCommands.list([a, b]) == listing)
        #expect(try SavedToolCommands.list([]).contains("Open Tools"))
    }

    @Test func invalidMetadataAndUnexpectedArgumentsFail() throws {
        #expect(throws: (any Error).self) { try SavedToolCommands.list([tool(title: "hidden\ncommand")]) }
        #expect(throws: (any Error).self) { try SavedToolCommands.launch(tool("bad; id")) }
        try SavedToolCommands.validateListArguments([])
        try SavedToolCommands.validateListArguments(["list"])
        for args in [["list", "extra"], ["get"], ["--profile", "tool-a"]] {
            #expect(throws: (any Error).self) { try SavedToolCommands.validateListArguments(args) }
        }
    }
}
