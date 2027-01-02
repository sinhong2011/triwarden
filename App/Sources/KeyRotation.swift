import Foundation
import SecretsAgent

/// A review contains only references and local launch settings, never vault values.
struct KeyRotation: Identifiable {
    typealias Reference = ToolBrowserIndex.Reference
    let id = UUID()
    let source: Reference
    let tools: [SecretsProfile]

    init(source: Reference, profiles: [SecretsProfile]) {
        self.source = source
        tools = ToolRemovalImpact.affected(by: [source], in: profiles)
            .sorted { ($0.title, $0.directory, $0.name) < ($1.title, $1.directory, $1.name) }
    }

    static var changed: SecretsFailure {
        SecretsFailure(String(localized: "The key or tool settings changed. Close this window and review them again."))
    }

    static func validate(source: VaultItem, replacement: VaultItem) throws {
        func key(_ item: VaultItem) throws -> String {
            guard item.isSupported, item.isAPIKey, !item.isDeleted, !item.isArchived, !item.reprompt,
                  let field = item.customFields.first(where: { $0.name == APIKeyTemplate.keyField }),
                  !field.value.isEmpty, !field.value.utf8.contains(0), field.value.utf8.count <= 32_768 else {
                throw SecretsFailure(String(localized: "This API key is empty or invalid. Update it in your vault before configuring a tool."))
            }
            return field.value
        }
        guard source.accountId != replacement.accountId || source.id != replacement.id,
              try !key(source).utf8.elementsEqual(key(replacement).utf8) else {
            throw SecretsFailure(String(localized: "These keys have the same value. Choose a different API key."))
        }
    }

    /// Include paused tools and repeated uses. Never substitute the new key's default
    /// variable, change a launch command or touch a different field of the same item.
    func replacing(with replacement: Reference, in profiles: [SecretsProfile]) throws -> [SecretsProfile] {
        guard replacement != source, !tools.isEmpty,
              KeyRotation(source: source, profiles: profiles).tools == tools else { throw Self.changed }
        return tools.map { tool in
            var updated = tool
            if source.matchesAPIKey(tool.bindings[0]) {
                updated.accountID = replacement.account
                updated.itemID = replacement.item
            }
            updated.additionalBindings = tool.additionalBindings?.map { binding in
                guard source.matchesAPIKey(binding) else { return binding }
                var next = binding
                next.accountID = replacement.account
                next.itemID = replacement.item
                return next
            }
            return updated
        }
    }

    /// Only kept for the current unlock. A successful reply to tw is evidence of
    /// delivery, not evidence that the provider accepted the key.
    struct Progress {
        enum Status { case updated, delivered, confirmed }
        enum Launch: Equatable {
            case command, needsExport, file(URL)
            var usesFile: Bool { self != .command }
        }

        let id = UUID()
        let source: Reference
        let replacement: Reference
        private(set) var tools: [SecretsProfile]
        private var launches: [String: Launch] = [:]
        private var delivered: Set<String> = []
        private var confirmed: Set<String> = []

        init(source: Reference, replacement: Reference, tools: [SecretsProfile]) {
            self.source = source
            self.replacement = replacement
            self.tools = tools
        }

        func isCurrent(in profiles: [SecretsProfile]) -> Bool {
            !tools.isEmpty && !profiles.contains { $0.bindings.contains(where: source.matchesAPIKey) }
                && tools.allSatisfy { profiles.contains($0) && $0.bindings.contains(where: replacement.matchesAPIKey) }
        }

        mutating func resume(_ id: String) throws -> SecretsProfile {
            guard let index = tools.firstIndex(where: { $0.name == id && !$0.enabled }) else {
                throw KeyRotation.changed
            }
            tools[index].enabled = true
            return tools[index]
        }

        func launch(for tool: SecretsProfile) -> Launch { launches[tool.name] ?? .command }

        func testCommand(for tool: SecretsProfile) throws -> String? {
            guard tool.enabled, tools.contains(tool) else { throw KeyRotation.changed }
            switch launch(for: tool) {
            case .command: return try SavedToolCommands.launch(tool)
            case .needsExport: return nil
            case .file(let url): return try EnvReferenceFile.launchCommand(for: url)
            }
        }

        /// Choosing a different way to start a tool requires a fresh check.
        /// No project files are read or written when the checkbox changes.
        mutating func useReferenceFile(_ value: Bool, for tool: SecretsProfile) throws {
            guard tool.enabled, tools.contains(tool) else { throw KeyRotation.changed }
            guard launch(for: tool).usesFile != value else { return }
            resetTest(for: tool, launch: value ? .needsExport : .command)
        }

        /// The destination comes from a confirmed save panel. A failed export
        /// leaves the previous command and any other tool's checks intact.
        mutating func exportReferences(for tool: SecretsProfile, to url: URL, write: (Data) throws -> Void) throws {
            guard tool.enabled, tools.contains(tool), launch(for: tool).usesFile else { throw KeyRotation.changed }
            _ = try EnvReferenceFile.launchCommand(for: url)
            try write(Data(EnvReferenceFile(profile: tool).text.utf8))
            resetTest(for: tool, launch: .file(url))
        }

        private mutating func resetTest(for tool: SecretsProfile, launch: Launch) {
            launches[tool.name] = launch
            delivered.remove(tool.name)
            confirmed.remove(tool.name)
        }

        mutating func recordDelivery(of profile: SecretsProfile, revision: String) {
            guard profile.enabled, tools.contains(profile), launch(for: profile) != .needsExport,
                  (try? profile.revision()) == revision else { return }
            delivered.insert(profile.name)
        }

        mutating func setConfirmed(_ value: Bool, for id: String) {
            guard delivered.contains(id) else { return }
            if value { confirmed.insert(id) } else { confirmed.remove(id) }
        }

        func status(for id: String) -> Status {
            if confirmed.contains(id) { return .confirmed }
            return delivered.contains(id) ? .delivered : .updated
        }

        var allConfirmed: Bool { !tools.isEmpty && tools.allSatisfy { confirmed.contains($0.name) } }
    }
}

extension ToolBrowserIndex.Reference {
    func matchesAPIKey(_ binding: SecretsBinding) -> Bool {
        binding.accountID == account && binding.itemID == item && binding.field == .hidden(APIKeyTemplate.keyField)
    }
}
