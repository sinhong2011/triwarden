import Foundation
import SSHAgent

/// Row IDs round-trip unchanged through old and new extensions. Keep their
/// account and item mapping in the app for this unlock, never a credential.
struct BrowserLogins {
    struct ID: Hashable {
        let account: String
        let item: String
    }

    private var tokens: [ID: String] = [:]
    private var targets: [String: ID] = [:]
    private static let prefix = "login-"

    mutating func token(for item: VaultItem) -> String {
        let id = item.browserID
        if let token = tokens[id] { return token }
        let token = Self.prefix + UUID().uuidString
        tokens[id] = token
        targets[token] = id
        return token
    }

    func resolve(_ query: String?, in items: [VaultItem], allowLegacy: Bool = true) -> VaultItem? {
        guard let query, !query.isEmpty else { return nil }
        let matches: [VaultItem]
        if let target = targets[query] {
            matches = items.filter { $0.browserID == target }
        } else {
            // A cached legacy row has a bare cipher ID. Never reinterpret an
            // expired token or retarget an ambiguous row when one vault locks.
            guard allowLegacy, !query.hasPrefix(Self.prefix) else { return nil }
            matches = items.filter { $0.id == query }
            guard let only = matches.first,
                  !tokens.keys.contains(where: { $0.item == query && $0.account != only.accountId }) else { return nil }
        }
        guard matches.count == 1, let item = matches.first, item.kind == .login,
              !item.isArchived, !item.isDeleted else { return nil }
        return item
    }
}

extension VaultItem {
    var browserID: BrowserLogins.ID { .init(account: accountId, item: id) }

    // An empty password slot is common on passkey-only logins. Spaces can be a real password.
    var hasBrowserPassword: Bool { password?.isEmpty == false }

    /// Match and search disclose capabilities, never the password or passkey itself.
    func browserLoginRow(token: String, icon: String?, exact: Bool? = nil, includeCode: Bool = false) -> CLIResponse.Row {
        CLIResponse.Row(id: token, name: name, detail: username ?? "", totpPeriod: totp?.period, icon: icon,
                        code: includeCode && !reprompt ? totp?.code() : nil, exact: exact,
                        passkey: hasPasskey, hasPassword: hasBrowserPassword,
                        provider: exact == nil ? nil : signInProvider?.rawValue)
    }

    /// Recheck the live entry before asking for approval. A shortcut or an older extension can
    /// request a password after it was removed, even if today's suggestion list wouldn't offer it.
    func browserFillFailure(codeOnly: Bool) -> CLIResponse? {
        guard kind == .login, !isDeleted, !isArchived else { return .failure("That login is no longer in your vault.") }
        if codeOnly {
            return totp == nil ? .failure("“\(name)” has no one-time code.") : nil
        }
        guard !hasBrowserPassword else { return nil }
        if let provider = signInProvider {
            return .failure("“\(name)” signs in with \(provider.displayName): use that button on the page.")
        }
        if hasPasskey {
            return .failure(String(localized: "Choose your passkey in macOS AutoFill."), code: "passkey_autofill")
        }
        return .failure("“\(name)” has no password.")
    }
}
