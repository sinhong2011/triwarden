import Foundation

/// A folder in the sidebar tree. "Work/Servers" nests under "Work"; parents without a real folder are virtual.
struct FolderNode: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let name: String
    var folders: [Grouping] = []
    var folderIds: [String] { folders.map(\.id) }
    var children: [FolderNode] = []

    static func tree(_ folders: [Grouping]) -> [FolderNode] {
        var roots: [FolderNode] = []
        for folder in folders {
            let parts = folder.name.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !parts.isEmpty else { continue }
            insert(parts[...], prefix: "", folder: folder, into: &roots)
        }
        return sorted(roots)
    }

    private static func insert(_ parts: ArraySlice<String>, prefix: String, folder: Grouping, into nodes: inout [FolderNode]) {
        guard let head = parts.first else { return }
        let path = prefix.isEmpty ? head : prefix + "/" + head
        var index = nodes.firstIndex { $0.path == path }
        if index == nil { nodes.append(FolderNode(path: path, name: head)); index = nodes.count - 1 }
        if parts.count == 1 { nodes[index!].folders.append(folder) } else {
            insert(parts.dropFirst(), prefix: path, folder: folder, into: &nodes[index!].children)
        }
    }

    private static func sorted(_ nodes: [FolderNode]) -> [FolderNode] {
        nodes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { var n = $0; n.children = sorted(n.children); return n }
    }
}

/// The account and vault selection shared by the item list, Watchtower and its breach check.
/// Search text and item-type filters narrow the list only.
struct VaultSelection {
    static let personalKey = "personal"
    let accountID: String?
    let vaultKeys: Set<String>?

    func contains(_ item: VaultItem) -> Bool {
        if let accountID, item.accountId != accountID { return false }
        return vaultKeys?.contains(item.organizationId ?? Self.personalKey) ?? true
    }

    func items(in all: [VaultItem]) -> [VaultItem] {
        accountID == nil && vaultKeys == nil ? all : all.filter(contains)
    }
}

/// Pure helpers for scoping folders to the focused account, deduplicating names, and checking open paths.
enum FolderScope {
    /// Every selected account must have one unambiguous destination. Never reuse
    /// a folder ID from one account as a lookup key in another.
    static func commonDestinations(in folders: [Grouping], for accounts: Set<String>) -> [String: [Grouping]] {
        let scoped = folders.filter { $0.accountId.map(accounts.contains) == true }
        return Dictionary(grouping: scoped, by: \.name).filter { _, matches in
            matches.count == accounts.count && Set(matches.compactMap(\.accountId)) == accounts
        }
    }

    static func visible(in allFolders: [Grouping], focusedAccountID: String?) -> [Grouping] {
        guard let id = focusedAccountID else { return allFolders }
        return allFolders.filter { $0.accountId == id }
    }

    static func uniqueSortedNames(_ folders: [Grouping]) -> [String] {
        Array(Set(folders.map(\.name))).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func containsPath(_ path: String, in folders: [Grouping]) -> Bool {
        folders.contains { $0.name == path || $0.name.hasPrefix(path + "/") }
    }
}
