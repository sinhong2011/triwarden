import Foundation

/// Formats reference metadata only. This type never resolves a vault value or grants access.
public enum SavedToolCommands {
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    public static func launch(_ profile: SecretsProfile) throws -> String {
        try profile.validate()
        return "tw run --profile " + profile.name
    }

    public static func alias(_ profile: SecretsProfile) throws -> String {
        try alias(profile, in: [])
    }

    public static func alias(_ profile: SecretsProfile, in profiles: [SecretsProfile]) throws -> String {
        let command = try launch(profile)
        return "alias " + aliasName(profile, in: profiles) + "=" + shellQuote(command)
    }

    private static func slug(_ value: String, limit: Int) -> String {
        let words = value.lowercased().components(separatedBy: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789").inverted)
            .filter { !$0.isEmpty }
        return String(words.joined(separator: "-").prefix(limit)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// The default shortcut for a single tool.
    public static func aliasName(_ profile: SecretsProfile) -> String {
        let title = slug(profile.title, limit: 48)
        return "tw-" + (title.isEmpty ? profile.name : title)
    }

    /// Resolve against the entire catalog, including paused tools. Search and sort must never change a shortcut.
    public static func aliasName(_ profile: SecretsProfile, in profiles: [SecretsProfile]) -> String {
        func project(_ tool: SecretsProfile) -> String {
            let folder = slug((tool.directory as NSString).lastPathComponent, limit: 24)
            return folder.isEmpty ? aliasName(tool) : aliasName(tool) + "-" + folder
        }

        let tools = profiles.filter { $0.name != profile.name } + [profile]
        let byTitle = Dictionary(grouping: tools, by: aliasName)
        let short = aliasName(profile)
        guard (byTitle[short]?.count ?? 0) > 1 else { return short }

        // Reserve ordinary shortcuts first, then unambiguous project names. A tool named
        // "Codex Store" already owns tw-codex-store even if "Codex" has a project named store.
        let duplicates = byTitle.values.filter { $0.count > 1 }.flatMap { $0 }
        let byProject = Dictionary(grouping: duplicates, by: project)
        let candidate = project(profile)
        if byTitle[candidate] == nil, byProject[candidate]?.count == 1 { return candidate }

        // Identical folders and names which normalize to the same text need the stable tool ID.
        // Reserve in ID order so even a manually named tool cannot shadow another suggestion.
        var used = Set(byTitle.keys).union(byProject.keys)
        func reserve(_ stem: String) -> String {
            var unique = stem, number = 2
            while !used.insert(unique).inserted {
                unique = stem + "-" + String(number)
                number += 1
            }
            return unique
        }
        for tool in duplicates.sorted(by: { $0.name < $1.name }) where tool.name < profile.name {
            let name = project(tool)
            if byTitle[name] != nil || (byProject[name]?.count ?? 0) > 1 {
                _ = reserve(name + "-" + tool.name)
            }
        }
        return reserve(candidate + "-" + profile.name)
    }

    public static func validateListArguments(_ arguments: [String]) throws {
        guard arguments.isEmpty || arguments == ["list"] else {
            throw SecretsFailure("usage: tw tools list\nOpen Tools in Triwarden to save or edit a tool.")
        }
    }

    public static func list(_ profiles: [SecretsProfile]) throws -> String {
        guard !profiles.isEmpty else { return "No saved tools. Open Tools in Triwarden to add a tool." }
        // Stable ordering and IDs disambiguate tools that have the same display name.
        return try profiles.sorted { $0.name < $1.name }.map { profile in
            let command = try launch(profile)
            return profile.title + (profile.enabled ? "" : " (paused)") + "\n  " + command
        }.joined(separator: "\n\n")
    }
}
