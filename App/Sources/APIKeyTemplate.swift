import Foundation
import SecretsAgent
import VaultwardenAPI

/// A vault preset, not a new server cipher type. Other Bitwarden clients see a normal Secure Note.
enum APIKeyTemplate {
    static let keyField = "api-key"
    static let serviceField = "service"
    static let environmentField = "environment-variable"
    static var fields: [CustomField] {
        [CustomField(name: keyField, value: "", kind: .hidden),
         CustomField(name: serviceField, value: "", kind: .text),
         CustomField(name: environmentField, value: "API_KEY", kind: .text)]
    }

    /// Identify preset rows when the editor loads; names typed into extra rows never hide those rows.
    static func primaryFieldIDs(in fields: [CustomField]) -> Set<UUID> {
        Set([fields.first { $0.name == keyField && $0.kind == .hidden }?.id,
             fields.first { $0.name == serviceField && $0.kind == .text }?.id,
             fields.first { $0.name == environmentField && $0.kind == .text }?.id].compactMap { $0 })
    }

    static func suggestedVariable(service: String) -> String {
        switch service.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "anthropic": "ANTHROPIC_API_KEY"
        case "openai": "OPENAI_API_KEY"
        default: "API_KEY"
        }
    }

    static func variableProblem(_ name: String) -> String? {
        guard !name.isEmpty else { return String(localized: "Enter the variable name your tool expects, for example OPENAI_API_KEY.") }
        guard name.range(of: "^[A-Za-z_][A-Za-z0-9_]{0,127}$", options: .regularExpression) != nil else {
            return String(localized: "Use up to 128 letters, numbers or underscores. Start with a letter or underscore, for example OPENAI_API_KEY.")
        }
        do { try LaunchPolicy.validateVariable(name); return nil }
        catch { return String(localized: "Use a key variable such as API_KEY. Program-control variables such as PATH and NODE_OPTIONS aren't allowed.") }
    }

    #if DEBUG
    static var fixture: VaultItem {
        var item = VaultItem(id: "api-key-demo", accountId: "demo", kind: .note, name: "Anthropic development",
            username: nil, host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        item.customFields = [CustomField(name: keyField, value: "triwarden-test-only", kind: .hidden),
                             CustomField(name: serviceField, value: "Anthropic", kind: .text),
                             CustomField(name: environmentField, value: "ANTHROPIC_API_KEY", kind: .text)]
        item.fields = [ItemField(label: keyField, value: "triwarden-test-only", secret: true),
                       ItemField(label: serviceField, value: "Anthropic"),
                       ItemField(label: environmentField, value: "ANTHROPIC_API_KEY", monospaced: true)]
        return item
    }
    #endif
}

extension VaultItem {
    var isAPIKey: Bool {
        kind == .note && customFields.filter { $0.name == APIKeyTemplate.keyField }.count == 1 &&
            customFields.contains { $0.name == APIKeyTemplate.keyField && $0.kind == .hidden }
    }
    var apiKeyService: String { customFields.first { $0.name == APIKeyTemplate.serviceField && $0.kind == .text }?.value ?? "" }
    var apiKeyVariable: String {
        let saved = customFields.filter { $0.name == APIKeyTemplate.environmentField && $0.kind == .text }
        return saved.count == 1 && !saved[0].value.isEmpty ? saved[0].value : APIKeyTemplate.suggestedVariable(service: apiKeyService)
    }
}

extension SecretsProfile {
    /// Environment variables through which this exact API-key field is provided by the saved tool.
    func variables(using item: VaultItem) -> [String] {
        bindings.compactMap { binding in
            binding.accountID == item.accountId && binding.itemID == item.id &&
                binding.field == .hidden(APIKeyTemplate.keyField) ? binding.variable : nil
        }
    }
}

struct ToolLaunchReference: Identifiable {
    let accountID: String
    let itemID: String
    var toolName: String? = nil
    var initialBindings: [SecretsBinding] = []
    var suggestedName: String? = nil
    var suggestedDirectory: String? = nil
    var id: String { accountID + "|" + itemID + "|" + (toolName ?? "new") }
}

/// The only shared credential information is the chosen key's identity. Each tool starts
/// with a fresh shortcut, command, folder and set of additional bindings.
struct ToolSetupBatch {
    let reference: ToolLaunchReference
    let recipes: [ToolLaunchRecipe]
    private(set) var index = 0
    // The in-memory summary keeps only shortcuts. Resolve titles and commands against the live catalog.
    private(set) var savedIDs: [String] = []
    var lastCopied: String?
    private var skippedRecipes: Set<ToolLaunchRecipe> = []
    private(set) var isRetry = false
    var skipped: [ToolLaunchRecipe] { recipes.filter(skippedRecipes.contains) }
    var lastSaved: String? { savedIDs.last }
    var current: ToolLaunchRecipe { recipes[index] }
    var isComplete: Bool { savedIDs.count + skippedRecipes.count == recipes.count }
    var hasNext: Bool { !isComplete && !isRetry && index + 1 < recipes.count }

    init?(key: ToolBrowserIndex.Reference, selection: Set<ToolLaunchRecipe>, capacity: Int) {
        guard selection.count >= 2, selection.count <= capacity else { return nil }
        reference = ToolLaunchReference(accountID: key.account, itemID: key.item)
        recipes = ToolLaunchRecipe.allCases.filter(selection.contains)
    }

    /// A skipped tool never becomes the next launch target.
    @discardableResult
    mutating func advance(saved shortcut: String?) -> Bool {
        guard !isComplete else { return false }
        if let shortcut { savedIDs.append(shortcut) } else { skippedRecipes.insert(current) }
        isRetry = false
        guard !isComplete else { return false }
        index += 1
        return true
    }

    /// Reopen just this step. Saving or skipping it returns to the same summary.
    @discardableResult
    mutating func retry(_ recipe: ToolLaunchRecipe) -> Bool {
        guard isComplete, let position = recipes.firstIndex(of: recipe),
              skippedRecipes.remove(recipe) != nil else { return false }
        index = position
        isRetry = true
        return true
    }

    func entries(in catalog: ToolBrowserIndex) -> [ToolBrowserIndex.Entry] {
        savedIDs.compactMap { id in catalog.entries.first { $0.id == id } }
    }
}

/// Names only. Match the exact vault, item and hidden field, including additional keys and paused tools.
enum ToolRemovalImpact {
    static func message(_ original: String, removing items: [VaultItem], profiles: [SecretsProfile], permanent: Bool) -> String {
        guard !profiles.isEmpty else { return original }
        let keys = Set(items.filter(\.isAPIKey).map { ToolBrowserIndex.Reference(account: $0.accountId, item: $0.id) })
        guard !keys.isEmpty else { return original }
        let affected = profiles.filter { profile in
            profile.bindings.contains {
                $0.field == .hidden(APIKeyTemplate.keyField) && keys.contains(.init(account: $0.accountID, item: $0.itemID))
            }
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        guard !affected.isEmpty else { return original }
        let titles = Dictionary(grouping: affected, by: \.title)
        var lines = affected.prefix(4).map { tool in
            let name = (titles[tool.title]?.count ?? 0) > 1 ? tool.title + " · " + tool.name : tool.title
            return "• " + name
        }
        if affected.count > lines.count {
            let remaining = affected.count - lines.count
            lines.append(String(localized: "and \(remaining) more"))
        }
        let explanation = permanent
            ? String(localized: "Replace missing keys before launching these tools again. Running tools may still have the keys.")
            : String(localized: "Restore or replace missing keys before launching these tools again. Running tools may still have the keys.")
        return original + "\n\n" + String(localized: "Affected tools") + "\n" + lines.joined(separator: "\n") + "\n\n" + explanation
    }
}
