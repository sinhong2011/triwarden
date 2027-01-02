import Foundation

/// What the palette's query asks for: plain words, plus scopes —
/// `>` (commands only), `#folder`, `@account` and `type:` (`login:`, `card:`, `note:`, `identity:`, `ssh:`).
/// A `#…` or `@…` that names no folder or account stays part of the text, so searching for "@gmail" still works.
struct PaletteQuery: Equatable {
    var text = ""
    var commandsOnly = false
    /// A folder path (as the sidebar shows it).
    var folder: String?
    /// An account id.
    var account: String?
    var kind: VaultItem.Kind?

    struct Account: Equatable, Identifiable {
        let id: String
        let email: String
        let server: String

        var label: String { server.isEmpty ? email : email + " · " + server }

        /// Keep distinct self-hosted ports and paths visible. Never display URL credentials or query parameters.
        static func serverLabel(_ url: URL?, fallback: String) -> String {
            guard let url, let host = url.host() else { return fallback }
            let port = url.port.map { ":\($0)" } ?? ""
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return (url.scheme == "http" ? "http://" : "") + host + port + (path.isEmpty ? "" : "/" + path)
        }

        func chip(_ token: String) -> Scope {
            Scope(label: label, symbol: "person.crop.circle", token: token, account: self)
        }
    }

    private(set) var accountChoices: [Account] = []
    private var accountToken: String?
    private(set) var accountUnavailable = false
    var canShowResults: Bool { accountChoices.isEmpty && !accountUnavailable }

    /// One scope, as a chip; `token` is the text it was typed as.
    struct Scope: Identifiable, Equatable {
        var id: String { token }
        let label: String
        let symbol: String
        let token: String
        var account: Account?
    }
    private(set) var scopes: [Scope] = []

    /// Keep completed chips separate from editable words. Re-parsing an email after a
    /// refresh could redirect the same filter to another server.
    struct Input: Equatable {
        var text = ""
        var chips: [Scope] = []

        mutating func promote(folders: [String], candidates: [Account]) {
            if text.hasPrefix(">"), !chips.contains(where: { $0.token == ">" }) {
                chips.insert(Scope(label: String(localized: "Commands"), symbol: "command", token: ">"), at: 0)
                text.removeFirst()
            }
            guard let end = text.lastIndex(of: " ") else { return }
            let prefix = PaletteQuery(String(text[..<end]), folders: folders, candidates: candidates, chips: chips)
            guard prefix.scopes != chips else { return }
            chips = prefix.scopes
            text = (prefix.text.isEmpty ? "" : prefix.text + " ") + text[text.index(after: end)...]
        }

        mutating func choose(_ choice: Account, candidates: [Account]) {
            let current = PaletteQuery(text, candidates: candidates, chips: chips)
            guard current.accountChoices.contains(choice), let token = current.accountToken else { return }
            var words = text.split(separator: " ")
            guard let i = words.firstIndex(where: { $0 == token }) else { return }
            chips.append(choice.chip(token))
            words.remove(at: i)
            text = words.joined(separator: " ")
        }
    }

    static let kinds: [String: VaultItem.Kind] = [
        "login": .login, "logins": .login, "card": .card, "cards": .card, "note": .note, "notes": .note,
        "identity": .identity, "identities": .identity, "ssh": .sshKey, "key": .sshKey, "keys": .sshKey,
    ]

    init(_ raw: String, folders: [String] = [], accounts: [(id: String, email: String)] = []) {
        self.init(raw, folders: folders, candidates: accounts.map { Account(id: $0.id, email: $0.email, server: "") })
    }

    init(_ raw: String, folders: [String] = [], candidates: [Account], chips: [Scope] = []) {
        scopes = chips
        for chip in chips {
            if let pinned = chip.account {
                account = pinned.id
                accountUnavailable = !candidates.contains { $0.id == pinned.id }
            } else if chip.token == ">" { commandsOnly = true }
            else if chip.token.hasPrefix("#") { folder = chip.label }
            else { kind = Self.kinds[chip.token.dropLast().lowercased()] }
        }
        var s = raw.trimmingCharacters(in: .whitespaces)
        if !commandsOnly, s.hasPrefix(">") {
            commandsOnly = true
            s.removeFirst()
            scopes.append(Scope(label: String(localized: "Commands"), symbol: "command", token: ">"))
        }
        var words: [String] = []
        for token in s.split(separator: " ").map(String.init) {
            let body = String(token.dropFirst())
            if token.count > 1, token.hasPrefix("#"), folder == nil,
               let path = folders.first(where: { Self.fold($0).hasPrefix(Self.fold(body)) })
                ?? folders.first(where: { Self.fold($0).contains(Self.fold(body)) }) {
                folder = path
                scopes.append(Scope(label: path, symbol: "folder", token: token))
            } else if token.count > 1, token.hasPrefix("@"), account == nil, accountChoices.isEmpty {
                let needle = Self.fold(body)
                let matches = candidates.filter { Self.fold($0.email).contains(needle) }
                if matches.count == 1, let match = matches.first {
                    account = match.id
                    scopes.append(match.chip(token))
                } else {
                    // Leave the token editable until the person chooses a server or types more.
                    words.append(token)
                    if !matches.isEmpty {
                        accountToken = token
                        accountChoices = matches.sorted {
                            let lhs = Self.fold($0.email), rhs = Self.fold($1.email)
                            if lhs.hasPrefix(needle) != rhs.hasPrefix(needle) { return lhs.hasPrefix(needle) }
                            if lhs != rhs { return lhs < rhs }
                            if $0.server != $1.server { return $0.server < $1.server }
                            return $0.id < $1.id
                        }
                    }
                }
            } else if token.count > 1, token.hasSuffix(":"), kind == nil, let k = Self.kinds[token.dropLast().lowercased()] {
                kind = k
                scopes.append(Scope(label: k.paletteLabel, symbol: k.paletteSymbol, token: token))
            } else {
                words.append(token)
            }
        }
        text = words.joined(separator: " ")
    }

    /// Whether an item is inside the scopes (the text is ranked separately).
    func admits(_ item: VaultItem) -> Bool {
        guard canShowResults else { return false }
        if let kind, item.kind != kind { return false }
        if let account, item.accountId != account { return false }
        if let folder, !(item.folderName == folder || item.folderName?.hasPrefix(folder + "/") == true) { return false }
        return true
    }

    /// Case and accent blind, for matching.
    static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
}

extension VaultItem.Kind {
    var paletteLabel: String {
        switch self {
        case .unsupported: String(localized: "Unsupported item")
        case .login: String(localized: "Logins")
        case .note: String(localized: "Secure Notes")
        case .card: String(localized: "Cards")
        case .identity: String(localized: "Identities")
        case .sshKey: String(localized: "SSH Keys")
        case .bankAccount: String(localized: "Bank Accounts")
        case .driversLicense: String(localized: "Driver's Licences")
        case .passport: String(localized: "Passports")
        }
    }

    var paletteSymbol: String {
        switch self {
        case .unsupported: "questionmark.square"
        case .login: "key"
        case .note: "note.text"
        case .card: "creditcard"
        case .identity: "person.crop.rectangle"
        case .sshKey: "terminal"
        case .bankAccount: "building.columns"
        case .driversLicense: "car"
        case .passport: "globe.americas"
        }
    }
}
