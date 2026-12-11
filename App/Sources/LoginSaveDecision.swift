import Foundation

/// What a login submitted in the browser means for the vault.
enum LoginSaveDecision: Equatable {
    /// Already in the vault as typed.
    case unchanged
    /// Not worth asking: no username on a site that already has logins, so it is most likely a "confirm your
    /// password" step (GitHub's sudo mode and the like), and there is no telling which login it belongs to.
    case ignore
    case add
    case update(existingID: String, name: String)
}

/// The rules behind the browser's Save / Update offers, apart from the bridge so they can be tested on their own.
enum LoginSaveRules {
    /// Logins for `host`: same host or a subdomain/parent of it.
    /// `equivalents`: sites that share sign-ins (the account's groups in Settings), so a google.com login also
    /// belongs on youtube.com. Saving a new login looks at the exact site only.
    static func logins(for host: String, in items: [VaultItem], equivalents: EquivalentDomains = .none) -> [VaultItem] {
        guard !host.isEmpty else { return [] }
        return items.filter { item in
            guard !item.isDeleted, !item.isArchived, item.kind == .login,
                  item.password != nil || item.signInProvider != nil else { return false }
            return item.hosts.contains { h in equivalents.matches(itemHost: h, site: host) }
        }
    }

    /// What a submitted login means for the vault. `currentPassword` is the old password on a change-password form
    /// (current, new, confirm). Those forms rarely show a username, so the old password is what names the login.
    static func decide(host: String, username: String, password: String, currentPassword: String? = nil,
                       items: [VaultItem]) -> LoginSaveDecision {
        // A "Sign in with" login has no password to compare or replace: a typed password is a separate login.
        let siteLogins = logins(for: host, in: items).filter { $0.password != nil }
        func sameUser(_ item: VaultItem) -> Bool {
            username.isEmpty || (item.username ?? "").caseInsensitiveCompare(username) == .orderedSame
        }
        let changing = currentPassword.map { !$0.isEmpty && $0 != password } ?? false
        if changing {
            let owners = siteLogins.filter { $0.password == currentPassword && sameUser($0) }
            if owners.count == 1, let owner = owners.first { return .update(existingID: owner.id, name: owner.name) }
        }
        guard !username.isEmpty else {
            if siteLogins.contains(where: { $0.password == password }) { return .unchanged }
            // A password change on a site with one login is that login's, even when the old password saved here
            // was already out of date.
            if changing, siteLogins.count == 1, let only = siteLogins.first { return .update(existingID: only.id, name: only.name) }
            return siteLogins.isEmpty ? .add : .ignore
        }
        guard let existing = siteLogins.first(where: sameUser) else { return .add }
        return existing.password == password ? .unchanged : .update(existingID: existing.id, name: existing.name)
    }

    /// What a "Sign in with" on the site means for the vault: already remembered (same provider, and the same account
    /// when the page showed one), or new. The only change to an existing login: an email for one saved without it
    /// (the provider skipped its chooser that time), so the same account is not saved twice.
    static func decide(host: String, username: String, provider: SignInProvider, items: [VaultItem]) -> LoginSaveDecision {
        let known = logins(for: host, in: items).filter { $0.signInProvider == provider }
        if known.contains(where: { username.isEmpty || ($0.username ?? "").caseInsensitiveCompare(username) == .orderedSame }) {
            return .unchanged
        }
        if let bare = known.first(where: { ($0.username ?? "").isEmpty }) { return .update(existingID: bare.id, name: bare.name) }
        return .add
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
