import Foundation
import VaultwardenAPI

/// What the sidebar has selected: a built-in category, a folder, an organization or a collection.
enum SidebarSelection: Hashable {
    case section(VaultSection)
    case folder(String)
    case folders
    /// Your own items (not in any shared vault).
    case myVault
    case organization(String)
    case collection(String)
    case account(String)
    case watchtower
    case sends
    case generator
    case codes
    case toolLaunches
    case access

    /// The vault a row stands for ("personal" or an organization id), for the vault filter.
    var vaultKey: String? {
        switch self {
        case .myVault: VaultSelection.personalKey
        case .organization(let id): id
        default: nil
        }
    }

    func includes(_ item: VaultItem) -> Bool {
        switch self {
        case .folders: !item.isDeleted && !item.isArchived && item.folderName != nil
        case .codes: !item.isDeleted && !item.isArchived && item.hasTOTP
        case .watchtower, .sends, .generator, .toolLaunches, .access: false
        case .account(let id): !item.isDeleted && !item.isArchived && item.accountId == id
        case .section(let s): s.includes(item)
        case .folder(let path): !item.isDeleted && !item.isArchived && (item.folderName == path || item.folderName?.hasPrefix(path + "/") == true)
        case .myVault: !item.isDeleted && !item.isArchived && item.organizationId == nil
        case .organization(let id): !item.isDeleted && !item.isArchived && item.organizationId == id
        case .collection(let id): !item.isDeleted && !item.isArchived && item.collectionIds.contains(id)
        }
    }
}

enum VaultSection: Hashable, CaseIterable {
    case all, favorites, logins, passkeys, cards, identities, documents, notes, apiKeys, sshKeys
    case archive, trash

    func includes(_ item: VaultItem) -> Bool {
        if self == .trash { return item.isDeleted }
        if item.isDeleted { return false }
        // Archived items live only in Archive (as in Bitwarden): out of every other list.
        if self == .archive { return item.isArchived }
        if item.isArchived { return false }
        switch self {
        case .trash, .archive: return true
        case .all: return true
        case .favorites: return item.favorite
        case .logins: return item.kind == .login
        case .passkeys: return item.hasPasskey
        case .sshKeys: return item.kind == .sshKey
        case .cards: return item.kind == .card
        case .identities: return item.kind == .identity
        case .documents: return item.kind.isDocument
        case .notes: return item.kind == .note
        case .apiKeys: return item.isAPIKey
        }
    }
}

extension VaultItem.Kind {
    init(_ type: SearchFilters.ItemType) {
        switch type {
        case .login: self = .login
        case .card: self = .card
        case .identity: self = .identity
        case .note: self = .note
        case .sshKey: self = .sshKey
        case .bankAccount: self = .bankAccount
        case .driversLicense: self = .driversLicense
        case .passport: self = .passport
        }
    }
}

/// Search within the current sidebar and vault scope. Clearing a search must never widen that scope.
struct VaultListSearch: Equatable {
    var filters = SearchFilters()
    var query = ""

    enum APIKeyEmptyState: Equatable {
        case noKeys
        case noResults(retry: VaultListSearch)
    }

    struct Results {
        var items: [VaultItem]
        var apiKeyEmptyState: APIKeyEmptyState?
    }

    /// The caller has already restricted the source to the chosen account and vault.
    func results(in scope: [VaultItem], section: SidebarSelection, breachCounts: [String: Int]? = nil) -> Results {
        let items = scope.filter { section.includes($0) && matches($0, breachCounts: breachCounts) }
        guard section == .section(.apiKeys), items.isEmpty else { return Results(items: items) }
        let candidates = scope.filter(section.includes)
        let empty: APIKeyEmptyState = candidates.isEmpty ? .noKeys : .noResults(retry: retry(in: candidates))
        return Results(items: [], apiKeyEmptyState: empty)
    }

    /// Keep the typed name if possible, then the compatible chips in their visible order.
    /// Each retained constraint leaves at least one key, even when several chips conflict.
    private func retry(in keys: [VaultItem]) -> Self {
        var retry = Self()
        var remaining = keys
        if !query.isEmpty {
            let named = keys.filter { Self.matchesText($0, query) }
            if !named.isEmpty { remaining = named; retry.query = query }
        }
        for token in filters.tokens {
            var criterion = Self()
            criterion.filters.apply(token)
            let matches = remaining.filter { criterion.matches($0, breachCounts: nil) }
            if !matches.isEmpty { remaining = matches; retry.filters.apply(token) }
        }
        return retry
    }

    private func matches(_ item: VaultItem, breachCounts: [String: Int]?) -> Bool {
        if let type = filters.type, item.kind != VaultItem.Kind(type) { return false }
        if let folder = filters.folder, !(item.folderName == folder || item.folderName?.hasPrefix(folder + "/") == true) { return false }
        if filters.favorites, !item.favorite { return false }
        if filters.hasCode, !item.hasTOTP { return false }
        if filters.hasPasskey, !item.hasPasskey { return false }
        if filters.hasIssue, item.passwordIssue(breaches: breachCounts) == nil { return false }
        return Self.matchesText(item, query)
    }

    /// Whether an item matches the typed text: every word in its name, username, or website.
    static func matchesText(_ item: VaultItem, _ query: String) -> Bool {
        let words = query.split(separator: " ")
        guard !words.isEmpty else { return true }
        return words.allSatisfy { word in
            item.name.localizedStandardContains(word)
                || (item.username?.localizedStandardContains(word) ?? false)
                || (item.host?.localizedStandardContains(word) ?? false)
                || item.websites.contains { $0.localizedStandardContains(word) }
        }
    }
}
