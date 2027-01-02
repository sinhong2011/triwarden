import Foundation
import TriCrypto

/// Local to one unlocked account. The encrypted file contains only an account ID, exact merchant origins,
/// item IDs, revisions and times. It never contains a card number, code or payment-frame address.
@MainActor
final class BrowserCardPreferences {
    static let limit = 64

    private struct Entry: Codable {
        let id: String
        let revision: Date?
        let used: Date
    }

    private struct Archive: Codable {
        let account: String
        let entries: [String: Entry]
    }

    private let account: String
    private let key: SymmetricKeyPair
    private let file: URL
    private var entries: [String: Entry] = [:]

    init(account: String, key: SymmetricKeyPair, file: URL) {
        self.account = account
        self.key = key
        self.file = file
        guard let sealed = try? String(contentsOf: file, encoding: .utf8),
              let data = try? EncString(sealed).decrypt(with: key),
              let saved = try? JSONDecoder().decode(Archive.self, from: data),
              saved.account == account, saved.entries.count <= Self.limit else { return }
        entries = saved.entries
    }

    func lastUse(of item: VaultItem, at origin: String) -> Date? {
        guard item.accountId == account, let saved = entries[origin],
              saved.id == item.id, saved.revision == item.revised else { return nil }
        return saved.used
    }

    func remember(_ item: VaultItem, at origin: String, now: Date = .now) {
        guard item.accountId == account else { return }
        entries[origin] = Entry(id: item.id, revision: item.revised, used: now)
        if entries.count > Self.limit, let oldest = entries.min(by: { $0.value.used < $1.value.used }) {
            entries.removeValue(forKey: oldest.key)
        }
        // A storage failure must not disrupt checkout or cause a plaintext fallback.
        guard let data = try? JSONEncoder().encode(Archive(account: account, entries: entries)),
              let sealed = try? EncString.encrypt(data, with: key) else { return }
        try? Data(sealed.description.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
