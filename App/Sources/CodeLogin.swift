import Foundation
import TriCrypto
import VaultwardenAPI

extension VaultItem {
    var codeLoginID: CodeLogin.ID { .init(accountID: accountId, itemID: id) }
}

/// The vault the user opened the sheet from. An empty intersection is never "all".
struct CodeSetupScope: Identifiable {
    let id = UUID()
    let accountIDs: [String]
    let vaultKeys: Set<String>?

    init(accountIDs: [String], vaultKeys: Set<String>?, tag: String?) {
        self.accountIDs = accountIDs
        if let tag {
            self.vaultKeys = vaultKeys?.intersection([tag]) ?? [tag]
        } else {
            self.vaultKeys = vaultKeys
        }
    }

    func items(in items: [VaultItem]) -> [VaultItem] {
        let vault = VaultSelection(accountID: nil, vaultKeys: vaultKeys)
        return items.filter { accountIDs.contains($0.accountId) && vault.contains($0) }
    }
}

/// A choice on the One-Time Codes page. Keep the identity the user saw, never the
/// login's password, setup key or full website URLs.
struct CodeLogin: Identifiable, Equatable {
    struct ID: Hashable {
        let accountID: String
        let itemID: String
    }

    let id: ID
    let name: String
    let username: String?
    let host: String?
    let organizationID: String?
    let folderName: String?
    let reprompt: Bool
    let hasCode: Bool
    private let revision: Date?
    private let hosts: [String]
    private let collectionIDs: Set<String>
    private let folderID: String?

    /// Show a shared destination once. If any part differs, show that part
    /// beside each candidate so even identical logins can be told apart.
    struct Locations {
        let accountsDiffer: Bool
        let vaultsDiffer: Bool
        let foldersDiffer: Bool

        init(_ rows: [CodeLogin]) {
            let first = rows.first
            accountsDiffer = rows.contains { $0.id.accountID != first?.id.accountID }
            vaultsDiffer = rows.contains { $0.organizationID != first?.organizationID }
            foldersDiffer = rows.contains { $0.folderID != first?.folderID || $0.folderName != first?.folderName }
        }

        var shared: Bool { !accountsDiffer && !vaultsDiffer && !foldersDiffer }
    }

    private enum Match: Int { case allHints, siteOnly, other }
    private let match: Match
    var recommended: Bool { match == .allHints && !hasCode }

    /// Arrow keys in the picker never select an existing code. Keep the
    /// selection at the boundary so a repeated key can't wrap to another login.
    static func next(in rows: [CodeLogin], after current: CodeLogin?, forward: Bool) -> CodeLogin? {
        guard let current, let index = rows.firstIndex(of: current) else {
            return forward ? rows.first { !$0.hasCode } : rows.last { !$0.hasCode }
        }
        return forward ? rows.dropFirst(index + 1).first { !$0.hasCode } : rows.prefix(index).last { !$0.hasCode }
    }

    /// A stored secret Triwarden can't parse still belongs to the user.
    private static func configured(_ item: VaultItem) -> Bool {
        item.hasUnreadableTOTP || item.totp != nil || item.totpSecret?.isEmpty == false
    }

    /// Resolve again after confirmation or a master-password prompt. An account
    /// lock, sync, move or new code must never redirect a pending edit.
    func target(in items: [VaultItem]) -> VaultItem? {
        guard let item = resolve(in: items), item.revised == revision, !Self.configured(item) else { return nil }
        return item
    }

    /// A save changes the revision. Copy only from that same login when sync
    /// returned the exact key and code settings the user confirmed.
    func savedItem(in items: [VaultItem], matching totp: TOTP) -> VaultItem? {
        guard let item = resolve(in: items), !item.hasUnreadableTOTP, item.totp == totp else { return nil }
        return item
    }

    private func resolve(in items: [VaultItem]) -> VaultItem? {
        guard !hasCode else { return nil }
        let candidates = items.filter { $0.accountId == id.accountID && $0.id == id.itemID }
        guard candidates.count == 1, let item = candidates.first, item.kind == .login,
              !item.isDeleted, !item.isArchived, item.name == name, item.username == username,
              item.hosts == hosts, item.organizationId == organizationID,
              Set(item.collectionIds) == collectionIDs, item.folderId == folderID,
              item.reprompt == reprompt else { return nil }
        return item
    }

    static func results(in items: [VaultItem], issuer: String?, account: String?, query: String) -> [CodeLogin] {
        func normalized(_ value: String?) -> String? {
            value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty
        }
        let site = normalized(issuer)
        let domain = site.flatMap { VaultItem.websiteURL($0)?.host()?.lowercased() }
        let user = normalized(account)
        let words = query.split(whereSeparator: \.isWhitespace)
        let counts = Dictionary(items.lazy.map { (ID(accountID: $0.accountId, itemID: $0.id), 1) }, uniquingKeysWith: +)
        return items.compactMap { item -> CodeLogin? in
            let id = ID(accountID: item.accountId, itemID: item.id)
            guard counts[id] == 1, item.kind == .login, !item.isDeleted, !item.isArchived else { return nil }
            let hosts = item.hosts
            let fields = [item.name, item.username ?? ""] + hosts
            guard words.allSatisfy({ word in fields.contains { $0.localizedStandardContains(word) } }) else { return nil }

            let siteHost = hosts.first { host in
                guard let site else { return false }
                if host == domain { return true }
                // GitHub matches login.github.com, but not github.com.example.org
                // or a different tenant on a shared hosting domain.
                guard let base = PublicSuffix.baseDomain(of: host) else { return false }
                return base == domain || base.prefix(while: { $0 != "." }) == site
            }
            let sameSite = siteHost != nil || (site != nil && item.websites.isEmpty && hosts.isEmpty && normalized(item.name) == site)
            let sameUser = user != nil && normalized(item.username) == user
            let match: Match
            if sameSite { match = user == nil || sameUser ? .allHints : .siteOnly }
            else { match = site == nil && sameUser ? .allHints : .other }
            return CodeLogin(id: id, name: item.name, username: item.username, host: siteHost ?? hosts.first,
                             organizationID: item.organizationId, folderName: item.folderName,
                             reprompt: item.reprompt, hasCode: configured(item), revision: item.revised, hosts: hosts,
                             collectionIDs: Set(item.collectionIds), folderID: item.folderId, match: match)
        }.sorted { a, b in
            if a.match != b.match { return a.match.rawValue < b.match.rawValue }
            if a.hasCode != b.hasCode { return !a.hasCode }
            let title = a.name.localizedStandardCompare(b.name)
            if title != .orderedSame { return title == .orderedAscending }
            let user = (a.username ?? "").localizedStandardCompare(b.username ?? "")
            if user != .orderedSame { return user == .orderedAscending }
            return (a.id.accountID, a.id.itemID) < (b.id.accountID, b.id.itemID)
        }
    }
}
