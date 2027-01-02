import Foundation

/// What a login submitted in the browser means for the vault.
enum LoginSaveDecision: Equatable {
    /// Already in the vault as typed.
    case unchanged
    /// Not worth asking: no username on a site that already has logins, so it is most likely a "confirm your
    /// password" step (GitHub's sudo mode and the like), and there is no telling which login it belongs to.
    case ignore
    case add
    /// A single match can be confirmed directly. Multiple matches always require an explicit choice.
    case update([LoginUpdateTarget])

    static func matching(_ items: [VaultItem]) -> Self {
        items.isEmpty ? .add : .update(items.map(LoginUpdateTarget.init))
    }
}

/// Cipher IDs alone are not unique across servers or shared organizations.
/// Keep no passwords from the candidate logins and reject changes since the offer.
struct LoginUpdateTarget: Equatable, Sendable {
    let accountID: String
    let itemID: String
    let name: String
    let revision: Date?
    let username: String?

    init(_ item: VaultItem) {
        accountID = item.accountId
        itemID = item.id
        name = item.name
        revision = item.revised
        username = item.username
    }

    func matches(_ item: VaultItem) -> Bool {
        item.id == itemID && item.accountId == accountID && item.kind == .login &&
            !item.isDeleted && !item.isArchived && item.revised == revision &&
            item.name == name && item.username == username
    }
}

/// The rules behind the browser's Save / Update offers, apart from the bridge so they can be tested on their own.
enum LoginSaveRules {
    /// A code field needs a usable code, regardless of how the person signs in.
    /// The right-click menu offers both login actions and one-time code copying.
    enum Purpose { case signIn, code, contextMenu }

    /// Logins for `host`: by each website's match detection (see `EquivalentDomains.matcher`).
    /// `equivalents`: sites that share sign-ins (the account's groups in Settings), so a google.com login also
    /// belongs on youtube.com.
    static func logins(for host: String, page: URL? = nil, in items: [VaultItem], equivalents: EquivalentDomains = .none,
                       includePasskeys: Bool = false, purpose: Purpose = .signIn) -> [VaultItem] {
        guard !host.isEmpty else { return [] }
        let matches = equivalents.matcher(for: host, page: page)
        return items.filter { item in
            guard !item.isDeleted, !item.isArchived, item.kind == .login else { return false }
            if purpose == .code { return item.totp != nil && matches(item) }
            guard item.hasBrowserPassword || (includePasskeys && item.hasPasskey) || item.signInProvider != nil ||
                  (purpose == .contextMenu && item.totp != nil) else { return false }
            return matches(item)
        }
    }

    /// What the browser's search finds: every login by name, username or website, whatever site it is for. Names that
    /// start with the text come first.
    static func search(_ text: String, withCode: Bool = false, in items: [VaultItem], limit: Int = 20) -> [VaultItem] {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return [] }
        let found = items.filter { item in
            guard !item.isDeleted, !item.isArchived, item.kind == .login,
                  withCode ? item.totp != nil : item.hasBrowserPassword else { return false }
            let texts = [item.name, item.username ?? ""] + item.websites
            return words.allSatisfy { word in texts.contains { $0.localizedStandardContains(word) } }
        }
        func leads(_ item: VaultItem) -> Bool {
            item.name.range(of: words[0], options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
        }
        return Array(found.sorted { a, b in
            leads(a) != leads(b) ? leads(a) : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }.prefix(limit))
    }

    /// Suggestions may include a sibling domain. Only this site's logins
    /// can be updated here, or identify a retry that omits the username.
    fileprivate static func updateCandidates(for host: String, among suggestions: [VaultItem]) -> [VaultItem] {
        suggestions.filter { item in
            item.hasBrowserPassword && item.hosts.contains { EquivalentDomains.none.matches(itemHost: $0, site: host) }
        }
    }

    /// What a submitted login means for the vault. `currentPassword` is the old password on a change-password form
    /// (current, new, confirm). Those forms rarely show a username, so the old password is what names the login.
    static func decide(host: String, username: String, password: String, currentPassword: String? = nil,
                       items: [VaultItem]) -> LoginSaveDecision {
        // A "Sign in with" login has no password to compare or replace: a typed password is a separate login.
        let baseLogins = logins(for: host, in: items).filter(\.hasBrowserPassword)
        // Another subdomain's login was offered here too, so submitting it as saved is nothing new. It is never the one
        // to update: two subdomains can have separate accounts under one username.
        if !username.isEmpty, baseLogins.contains(where: {
            $0.password == password && ($0.username ?? "").caseInsensitiveCompare(username) == .orderedSame
        }) { return .unchanged }
        let siteLogins = updateCandidates(for: host, among: baseLogins)
        func sameUser(_ item: VaultItem) -> Bool {
            username.isEmpty || (item.username ?? "").caseInsensitiveCompare(username) == .orderedSame
        }
        let changing = currentPassword.map { !$0.isEmpty && $0 != password } ?? false
        if changing {
            let owners = siteLogins.filter { $0.password == currentPassword && sameUser($0) }
            if !owners.isEmpty { return .matching(owners) }
        }
        guard !username.isEmpty else {
            if siteLogins.contains(where: { $0.password == password }) { return .unchanged }
            // A password change on a site with one login is that login's, even when the old password saved here
            // was already out of date.
            if changing, siteLogins.count == 1 { return .matching(siteLogins) }
            return siteLogins.isEmpty ? .add : .ignore
        }
        return .matching(siteLogins.filter(sameUser))
    }

    /// What a "Sign in with" on the site means for the vault: already remembered (same provider, and the same account
    /// when the page showed one), or new. The only change to an existing login: an email for one saved without it
    /// (the provider skipped its chooser that time), so the same account is not saved twice.
    static func decide(host: String, username: String, provider: SignInProvider, items: [VaultItem]) -> LoginSaveDecision {
        let known = logins(for: host, in: items).filter { $0.signInProvider == provider }
        if known.contains(where: { username.isEmpty || ($0.username ?? "").caseInsensitiveCompare(username) == .orderedSame }) {
            return .unchanged
        }
        return .matching(known.filter { ($0.username ?? "").isEmpty })
    }
}

extension VaultItem {
    /// The provider this login signs in with, from its "Sign in with" text field.
    var signInProvider: SignInProvider? {
        customFields.lazy
            .filter { $0.kind == .text && $0.name.caseInsensitiveCompare(SignInProvider.fieldName) == .orderedSame }
            .compactMap { SignInProvider(fieldValue: $0.value) }.first
    }
}

/// A login the browser extension saw you submit, waiting for Save or Discard.
struct PendingLoginSave: Identifiable, Equatable, Sendable {
    let id = UUID().uuidString
    let host: String
    let scheme: String
    let username: String
    let password: String
    /// Assigned by the extension background. Older clients have no tab identity.
    var saveScope: UUID?
    var targets: [LoginUpdateTarget] = []
    /// An opaque choice from this offer. Empty means explicitly save as a new login.
    var loginChoice: String?
    struct Choice: Equatable, Identifiable, Sendable {
        let id: String
        let name: String
        let detail: String
    }
    /// Nil is a direct save/update. An empty list still requires an explicit Save as New.
    /// Resolve this afresh on display and before writing, never cache it in the queue.
    var choices: [Choice]?
    /// Keep the actual destination in the queue through browser reloads and native retries.
    var accountID: String
    var folderID: String?
    var isSaving = false
    /// Only set on copies for display, from currently unlocked accounts.
    var accountLabel: String?
    var folderName: String?
    /// Remembers a "Sign in with" instead of a password (`password` is then empty).
    var provider: SignInProvider? = nil
    let date = Date.now

    var key: String { Self.key(host: host, username: username, provider: provider) }
    static func key(host: String, username: String, provider: SignInProvider? = nil) -> String {
        host + "\u{0}" + username.lowercased() + (provider.map { "\u{0}" + $0.rawValue } ?? "")
    }

    var isUpdate: Bool { targets.count == 1 && !requiresChoice }
    var requiresChoice: Bool { choices != nil || targets.count > 1 || (!targets.isEmpty && loginChoice != nil) }
    var existingName: String? { isUpdate ? targets[0].name : nil }

    enum Action: Equatable {
        case add
        case update(LoginUpdateTarget)
    }

    func choiceID(_ index: Int) -> String { id + "-" + String(index) }

    /// Skip unavailable targets without renumbering any of the remaining choices. If a
    /// previously unique match disappears, a stale Update must never become an implicit Add.
    mutating func resolveChoices(accountFor: (LoginUpdateTarget) -> String?) {
        choices = nil
        guard !targets.isEmpty else { return }
        var visible: [(index: Int, detail: String)] = []
        for (index, target) in targets.enumerated() {
            guard let account = accountFor(target) else { continue }
            let detail = [target.username, account].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            visible.append((index, detail))
        }
        guard requiresChoice || visible.isEmpty else { return }
        let groups = Dictionary(grouping: visible) { [targets[$0.index].name, $0.detail] }
        choices = visible.map { row in
            let target = targets[row.index]
            var detail = row.detail
            // Place the distinguishing text first so narrow menus don't truncate it.
            // No folder name, password or full cipher ID is included in the label.
            if let group = groups[[target.name, detail]], group.count > 1 {
                let suffix = String(target.itemID.suffix(6))
                let collision = group.contains { $0.index != row.index && targets[$0.index].itemID.hasSuffix(suffix) }
                let tag = collision || target.itemID.count <= 6 ? "#\(row.index + 1)" : "#\(suffix)"
                let edited = target.revision.map { String(localized: "Last edited \($0.formatted(date: .abbreviated, time: .shortened))") }
                detail = [tag, edited, detail].compactMap { $0 }.joined(separator: " · ")
            }
            return Choice(id: choiceID(row.index), name: target.name, detail: detail)
        }
    }

    /// A missing, stale or unrelated choice is never permission to write.
    func action(for choice: String?) -> Action? {
        if requiresChoice {
            guard let choice else { return nil }
            if choice.isEmpty { return .add }
            if let choices, !choices.contains(where: { $0.id == choice }) { return nil }
            guard let index = targets.indices.first(where: { choiceID($0) == choice }) else { return nil }
            return .update(targets[index])
        }
        guard choice == nil else { return nil }
        return targets.first.map(Action.update) ?? .add
    }

    /// A UI draft holds only identifiers. Clearing a folder is different from omitting it on a retry.
    struct Destination: Equatable {
        var accountID: String
        var folderID: String?

        mutating func choose(account: String?, folder: String?) {
            if let account, account != accountID {
                accountID = account
                folderID = nil
            }
            if let folder { folderID = folder.isEmpty ? nil : folder }
        }

        func isAvailable(in folders: [Grouping]?) -> Bool {
            guard let folders else { return false }
            guard let folderID else { return true }
            return folders.contains { $0.id == folderID }
        }
    }
    var location: Destination { .init(accountID: accountID, folderID: folderID) }

    mutating func choose(account: String?, folder: String?) {
        guard !isUpdate else { return }
        var next = location
        next.choose(account: account, folder: folder)
        accountID = next.accountID
        folderID = next.folderID
    }

    /// The same email can belong to independent vaults on different servers.
    static func labels(for accounts: [(id: String, email: String, server: String)]) -> [String: String] {
        let byEmail = Dictionary(grouping: accounts) { $0.email.lowercased() }
        return Dictionary(uniqueKeysWithValues: accounts.map { account in
            let matches = byEmail[account.email.lowercased()] ?? []
            let label = matches.count > 1 ? account.email + " · " + account.server : account.email
            return (account.id, label)
        })
    }

    var title: String {
        if requiresChoice && choices?.isEmpty != true { return String(localized: "Choose a login to update") }
        if let provider {
            let site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            return String(localized: "Remember that you sign in to \(site) with \(provider.displayName)?")
        }
        if let existingName { return String(localized: "Update the password for “\(existingName)”?") }
        let site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return String(localized: "Save the login for \(site)?")
    }
    var login: String { [username.isEmpty ? nil : username, host].compactMap(\.self).joined(separator: " · ") }
    var destination: String? {
        guard let accountLabel else { return folderName }
        return folderName.map { accountLabel + " › " + $0 } ?? accountLabel
    }
    var detail: String { [login, destination].compactMap(\.self).joined(separator: " · ") }
}

extension Array where Element == PendingLoginSave {
    /// A corrected retry supersedes a typo, but not a different tab or an
    /// independent update to the same username in another vault.
    mutating func retireCorrectedLogin(host: String, username: String, password: String, scope: UUID?,
                                       items: [VaultItem]) -> [String] {
        guard !isEmpty else { return [] }
        let candidates: [VaultItem]
        let user: String
        if username.isEmpty {
            // A retry page may show only a password field. Never infer the
            // original user when two logins on this site share the password.
            let suggestions = LoginSaveRules.logins(for: host, in: items)
            candidates = LoginSaveRules.updateCandidates(for: host, among: suggestions).filter { $0.password == password }
            guard candidates.count == 1, let only = candidates.first else { return [] }
            user = only.username ?? ""
        } else {
            candidates = items
            user = username
        }
        let key = PendingLoginSave.key(host: host, username: user)
        var retired: [String] = []
        removeAll { offer in
            guard !offer.isSaving, offer.saveScope == scope, offer.host == host, offer.provider == nil,
                  offer.key == key || (username.isEmpty && offer.username.isEmpty),
                  offer.password != password else { return false }
            let matches = offer.targets.enumerated().contains { index, target in
                if let choice = offer.loginChoice, offer.choiceID(index) != choice { return false }
                return candidates.contains { target.matches($0) && $0.password == password }
            }
            if matches { retired.append(offer.id) }
            return matches
        }
        return retired
    }

    /// A confirmed write consumes its offer even if syncing failed. Never
    /// recreate an offer removed during the write by a lock or a newer login.
    @MainActor
    mutating func finishSave(_ id: String, result: ItemSave?) -> String? {
        if let result {
            removeAll { $0.id == id }
            return result.isSynced ? "done" : "saved_pending_sync"
        }
        if let index = firstIndex(where: { $0.id == id }) { self[index].isSaving = false }
        return nil
    }
}
