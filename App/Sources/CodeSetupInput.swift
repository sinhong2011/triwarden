import Foundation
import TriCrypto

/// An explicit addition should fail visibly when a link asks for a code we can't
/// generate. Keep the original link so every client retains the site's settings.
struct CodeSetupInput: Equatable {
    let secret: String
    let totp: TOTP
    private(set) var issuer: String?
    private(set) var account: String?

    /// A field left untouched on an existing login may use a legacy format.
    /// Explicit additions and replacements follow exactly the Codes page rules.
    static func editorValue(_ raw: String, original: String?) -> String? {
        if raw.isEmpty || original?.utf8.elementsEqual(raw.utf8) == true { return raw }
        return Self(raw)?.secret
    }

    static func problem(for raw: String) -> String {
        if raw.lowercased().contains("://") {
            return String(localized: "That doesn't look like a valid one-time code secret.")
        }
        return String(localized: "Paste the setup key, not a short verification code.")
    }

    init?(_ raw: String) {
        let secret = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if secret.lowercased().hasPrefix("otpauth:") {
            guard let link = URLComponents(string: secret), link.host?.lowercased() == "totp",
                  link.user == nil, link.password == nil, link.port == nil, link.fragment == nil else { return nil }
            var parameters = [String: String]()
            for item in link.queryItems ?? [] {
                let key = item.name.lowercased()
                guard parameters[key] == nil else { return nil }
                parameters[key] = item.value ?? ""
            }
            // The vault reader tolerates old data and falls back to defaults. At
            // setup time a silently different code would leave the user stuck.
            guard let key = parameters["secret"], Self.isSetupKey(key),
                  parameters["counter"] == nil, parameters["encoder"] == nil,
                  TOTP.Algorithm(rawValue: (parameters["algorithm"] ?? "SHA1").uppercased()) != nil,
                  Int(parameters["digits"] ?? "6") != nil, Int(parameters["period"] ?? "30") != nil else { return nil }
            (issuer, account) = Self.details(in: link)
        } else {
            guard Self.isSetupKey(secret) else { return nil }
            issuer = nil
            account = nil
        }
        guard let totp = TOTP(secret) else { return nil }
        self.secret = secret
        self.totp = totp
    }

    private static func isSetupKey(_ key: String) -> Bool {
        // Spaces and hyphens are common in a site's manual entry instructions.
        // A short verification code can contain only valid Base32 digits (2–7).
        let compact = key.filter { $0 != " " && $0 != "-" }
        let body = compact.prefix { $0 != "=" }
        let length = body.count
        guard length >= 8, length > 10 || !body.allSatisfy(\.isNumber),
              body.allSatisfy(\.isASCII) else { return false }
        // TOTP checks the Base32 alphabet but deliberately tolerates stray "="
        // in old vault data. Require complete groups and trailing padding here.
        let padding = compact.dropFirst(length)
        return [0, 2, 4, 5, 7].contains(length % 8)
            && (padding.isEmpty || (padding.count < 8 && compact.count.isMultiple(of: 8) && padding.allSatisfy { $0 == "=" }))
    }

    /// A QR label is untrusted. Never turn a URL, query string, formatting control,
    /// or a copy of the setup key into a visible title or a login suggestion.
    private static func fingerprint(_ value: String) -> String {
        value.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    static func setupKeys(in link: URLComponents) -> [String] {
        (link.queryItems ?? []).compactMap { item in
            guard item.name.lowercased() == "secret", let value = item.value else { return nil }
            let key = fingerprint(value)
            return key.count >= 8 ? key : nil
        }
    }

    /// A label could also repeat another code's key, including across its issuer/account separator.
    mutating func hideKeys(_ keys: Set<String>) {
        let text = Self.fingerprint((issuer ?? "") + (account ?? ""))
        if keys.contains(where: { text.contains($0) }) { issuer = nil; account = nil }
    }

    static func details(in link: URLComponents) -> (issuer: String?, account: String?) {
        func label(_ text: String?) -> String? {
            guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty, value.count <= 254,
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  value.rangeOfCharacter(from: CharacterSet(charactersIn: "/?#%&=:")) == nil else { return nil }
            return value
        }
        let path = link.path.hasPrefix("/") ? link.path.dropFirst() : link.path[...]
        let parts = path.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let issuer = link.queryItems?.first { $0.name.lowercased() == "issuer" }?.value
        let service = label(issuer) ?? (parts.count == 2 ? label(parts[0]) : nil)
        let account = label(parts.last)
        let text = fingerprint((service ?? "") + (account ?? ""))
        guard !setupKeys(in: link).contains(where: { text.contains($0) }) else { return (nil, nil) }
        return (service, account)
    }
}
