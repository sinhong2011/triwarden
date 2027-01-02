import Foundation
import SecretsAgent

/// Until the user chooses a row, the first result follows the current query. After
/// that, a refresh can move the row but must never substitute a different setup.
enum PaletteSelection: Equatable {
    case first
    case result(String)
    case tool(SecretsProfile)

    func index(in rows: [Self]) -> Int? {
        self == .first ? rows.indices.first : rows.firstIndex(of: self)
    }
}

/// A search result contains display metadata and a reference to the saved setup. It never
/// holds a VaultItem or resolves the credentials the tool will request when it starts.
struct PaletteTool: Identifiable, Equatable {
    enum Action: Equatable {
        case copy, checkHelper, setupHelper, unlock(String), review, paused

        var title: String {
            switch self {
            case .copy: String(localized: "Copy Launch Command")
            case .checkHelper: String(localized: "Checking…")
            case .setupHelper: String(localized: "Terminal Helper Setup…")
            case .unlock: String(localized: "Unlock Vault")
            case .review: String(localized: "Needs attention")
            case .paused: String(localized: "Paused")
            }
        }
    }

    let profile: SecretsProfile
    let project: String
    let keyNames: [String]
    let action: Action
    private let rank: Int
    var id: String { profile.name }
    var isDirectMatch: Bool { rank >= 3 }

    var keySummary: String {
        var names = keyNames
        if names.count < profile.bindings.count { names.append(String(localized: "Unavailable key")) }
        return names.joined(separator: " · ")
    }

    static func results(for query: PaletteQuery, in index: @autoclosure () -> ToolBrowserIndex,
                        helper: TerminalHelperInstallation.State?, isUnlocked: Bool, showsTools: Bool) -> [Self] {
        // An item type or folder chip is about the vault, never a project on disk.
        guard isUnlocked, showsTools, query.canShowResults, query.kind == nil, query.folder == nil else { return [] }
        let text = PaletteQuery.fold(query.text).trimmingCharacters(in: .whitespacesAndNewlines)
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return [] }
        let entries = index().entries
        let byID = Dictionary(grouping: entries, by: \.id)
        let byProject = Dictionary(grouping: entries) { [PaletteQuery.fold($0.profile.title), PaletteQuery.fold($0.folder)] }
        return entries.compactMap { entry -> Self? in
            guard byID[entry.id]?.count == 1 else { return nil }
            if let account = query.account, !entry.keys.allSatisfy({ $0.binding.accountID == account }) { return nil }
            let folder = PaletteQuery.fold(entry.folder)
            let title = PaletteQuery.fold(entry.profile.title)
            // Search a stable folder suffix even when no other setup needs disambiguation.
            let path = projectPath(entry)
            let label = PaletteQuery.fold(path)
            let names = entry.keys.filter(\.canView).map(\.name)
            let executable = (entry.profile.executable as NSString).lastPathComponent
            let fields = [label, title, PaletteQuery.fold(executable)] + names.map(PaletteQuery.fold)
            guard words.allSatisfy({ word in fields.contains { $0.contains(word) } }) else { return nil }
            let needsParent = words.contains { label.contains($0) && !folder.contains($0) }
            let project = projectLabel(entry, path: path, showParent: needsParent, peers: byProject[[title, folder]] ?? [])
            let score: Int
            if folder == text || label == text { score = 5 }
            else if title == text { score = 4 }
            else if folder.hasPrefix(text) || label.hasPrefix(text) || title.hasPrefix(text) { score = 3 }
            else if label.contains(text) || title.contains(text) { score = 2 }
            else { score = 1 }
            return Self(profile: entry.profile, project: project, keyNames: names,
                        action: nextAction(entry, helper: helper), rank: score)
        }.sorted {
            if $0.rank != $1.rank { return $0.rank > $1.rank }
            let order = $0.project.localizedStandardCompare($1.project)
            if order != .orderedSame { return order == .orderedAscending }
            let title = $0.profile.title.localizedStandardCompare($1.profile.title)
            return title == .orderedSame ? $0.id < $1.id : title == .orderedAscending
        }
    }

    /// Include one project parent, never the owner of a home directory or a full absolute path.
    private static func projectPath(_ entry: ToolBrowserIndex.Entry) -> String {
        let parts = entry.profile.directory.split(separator: "/")
        guard parts.count >= 2 else { return entry.folder }
        if parts.first == "~" && parts.count == 2 { return entry.folder }
        if parts.count == 3, ["users", "home"].contains(parts[0].lowercased()) { return entry.folder }
        return parts.suffix(2).joined(separator: "/")
    }

    /// Reveal the parent for a matching query or to distinguish lookalike tools.
    private static func projectLabel(_ entry: ToolBrowserIndex.Entry, path label: String, showParent: Bool,
                                     peers: [ToolBrowserIndex.Entry]) -> String {
        guard peers.count > 1 else { return showParent ? label : entry.folder }
        let folded = PaletteQuery.fold(label)
        let repeats = peers.contains { $0.id != entry.id && PaletteQuery.fold(projectPath($0)) == folded }
        return repeats ? label + " · " + entry.id : label
    }

    private static func nextAction(_ entry: ToolBrowserIndex.Entry, helper: TerminalHelperInstallation.State?) -> Action {
        switch entry.availability {
        case .paused: return .paused
        case .locked:
            guard let key = entry.keys.first(where: { $0.repair == .unlockVault }) else { return .review }
            return .unlock(key.binding.accountID)
        case .needsRepair: return .review
        case .ready:
            guard let helper else { return .checkHelper }
            return helper == .installed ? .copy : .setupHelper
        }
    }

    /// A row can outlive an edit, a lock or a helper check. Always use the current, unique
    /// setup and its readiness checks. This only formats the reference passed to tw.
    func confirmedCommand(in index: ToolBrowserIndex, helper: TerminalHelperInstallation.State?) -> String? {
        guard action == .copy || action == .checkHelper else { return nil }
        let current = index.entries.filter { $0.id == id }
        guard current.count == 1, let entry = current.first, entry.profile == profile else { return nil }
        return entry.launchCommand(helper: helper)
    }
}
