import Foundation
import VaultwardenAPI

/// The server can accept a write even if the reply never arrives or doesn't contain a usable ID.
enum ItemSaveOutcome {
    case saved(ItemSave)
    case unconfirmed(accountID: String)
    case failed

    var receipt: ItemSave? {
        guard case .saved(let item) = self else { return nil }
        return item
    }

    static var unconfirmedMessage: String {
        String(localized: "Save not confirmed. Sync and check your vault before trying again.")
    }

    static func isUnconfirmed(_ error: Error) -> Bool {
        guard case .http(let status, _)? = error as? APIError else { return false }
        // VaultClient uses -1 for transport failures and the original 2xx status for decoding failures.
        return status == -1 || (200..<300).contains(status) || status == 408 || (500..<600).contains(status)
    }
}

/// A retry can read only from the session that accepted the write.
@MainActor
protocol ItemSaveSession: AnyObject {
    var id: String { get }
    func reloadSavedItem(_ itemID: String) async throws
}

/// Proof of an accepted write, even if the subsequent read failed. Do not retain
/// the edited values, a write closure, or a session's unlocked vault across retries.
@MainActor
struct ItemSave {
    let accountID: String
    let itemID: String
    private weak var session: (any ItemSaveSession)?
    private(set) var isSynced = false

    static func commit(in session: any ItemSaveSession, write: () async throws -> String) async rethrows -> Self {
        let id = try await write()
        let receipt = Self(accountID: session.id, itemID: id, session: session)
        return await receipt.retrySync(in: session)
    }

    func belongs(to current: (any ItemSaveSession)?) -> Bool {
        guard let session else { return false }
        return session === current
    }

    func retrySync(in current: (any ItemSaveSession)?) async -> Self {
        guard !isSynced, let current, belongs(to: current) else { return self }
        do {
            try await current.reloadSavedItem(itemID)
            var synced = self
            synced.isSynced = true
            return synced
        } catch {
            // The session reports its sync error. Never turn an accepted write into a failed save.
            return self
        }
    }
}
