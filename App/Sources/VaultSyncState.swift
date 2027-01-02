import Foundation

/// A notification or write receipt identifies specific items. Neither can prove
/// that the rest of the vault matches the server, even at the same revision.
struct VaultSyncState {
    private(set) var lastSynced: Date?
    private(set) var lastItemUpdate: Date?
    private(set) var revision: String?
    /// A complete read may also have no server revision. Only an item-only
    /// update makes the displayed state partial.
    private(set) var hasPartialSync = false
    private(set) var generation = 0

    mutating func fullRead(revision: String?, at date: Date = .now) {
        self.revision = revision
        hasPartialSync = false
        lastSynced = date
        lastItemUpdate = date
        generation += 1
    }

    mutating func partialRead(at date: Date = .now) {
        revision = nil
        hasPartialSync = true
        lastItemUpdate = date
        generation += 1
    }

    /// A response that was in flight during a payload replacement is stale.
    mutating func confirm(_ serverRevision: String, since expected: Int, at date: Date = .now) -> Bool {
        guard generation == expected, revision == serverRevision else { return false }
        lastSynced = date
        return true
    }
}
