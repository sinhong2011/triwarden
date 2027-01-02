import Foundation

extension VaultItem {
    /// Server IDs are unique only inside one account. Keep the two parts separate
    /// until the request reaches that account's session.
    struct Reference: Hashable, Codable, Sendable {
        let accountID: String
        let itemID: String

        static func unique(_ id: String, in items: [VaultItem]) -> Self? {
            var found: Self?
            for item in items where item.id == id {
                guard found == nil else { return nil }
                found = item.reference
            }
            return found
        }
    }

    var reference: Reference { Reference(accountID: accountId, itemID: id) }
}

/// The confirmation retains only the exact references and the original order, never credentials.
struct VaultTargets {
    let references: [VaultItem.Reference]
    let accounts: [String: [String]]

    init(_ selection: [VaultItem.Reference]) {
        var seen = Set<VaultItem.Reference>()
        references = selection.filter { seen.insert($0).inserted }
        accounts = Dictionary(grouping: references, by: \.accountID).mapValues { $0.map(\.itemID) }
    }

    /// All or nothing. A missing, restored or ambiguous item invalidates the confirmation.
    func resolve(in items: [VaultItem], inTrash: Bool? = nil) -> [VaultItem]? {
        guard !references.isEmpty else { return nil }
        let wanted = Set(references)
        var matches = [VaultItem.Reference: VaultItem]()
        for item in items where wanted.contains(item.reference) {
            guard inTrash == nil || item.isDeleted == inTrash,
                  matches.updateValue(item, forKey: item.reference) == nil else { return nil }
        }
        guard matches.count == wanted.count else { return nil }
        return references.compactMap { matches[$0] }
    }

    static func dragging(_ item: VaultItem.Reference, selection: Set<VaultItem.Reference>,
                         ordered: [VaultItem.Reference]) -> [VaultItem.Reference] {
        guard selection.count > 1, selection.contains(item) else { return [item] }
        return ordered.isEmpty ? Array(selection) : ordered.filter(selection.contains)
    }
}

/// A clone can contain the source's secrets even after a different destination is picked.
struct VaultEditorState<Request> {
    private(set) var request: Request?
    private(set) var source: String?
    var destination: String?
    var previous: VaultItem.Reference?
    var dirty = false
    var pendingLeave: (() -> Void)?

    mutating func open(_ request: Request, source: String?, destination: String?, previous: VaultItem.Reference?) {
        self = Self()
        self.request = request
        self.source = source
        self.destination = destination
        self.previous = previous
    }

    mutating func invalidate(accountID: String?) {
        // Pending navigation may itself capture a credential from the account being closed.
        pendingLeave = nil
        if accountID == nil || source == accountID || destination == accountID || (source == nil && destination == nil) {
            self = Self()
        } else if previous?.accountID == accountID {
            previous = nil
        }
    }
}
