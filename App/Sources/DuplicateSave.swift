import Foundation
import VaultwardenAPI

@MainActor
protocol DuplicateSession: ItemSaveSession {
    var items: [VaultItem] { get }
    func refreshLogins(_ ids: Set<String>) async throws
    func canMergeLogin(_ item: VaultItem) -> Bool
    func update(_ id: String, edit: CipherEdit) async throws
}

/// A comparison is valid for just the two logins the user saw. A sync can
/// replace their contents even when a server's revision date hasn't advanced.
@MainActor
enum DuplicateSave {
    enum Result {
        case changed, unavailable, failed, unconfirmed, unverified
        case verified(Confirmation)
    }

    private static func resolve(_ plan: DuplicateMerge, in session: any DuplicateSession) -> (VaultItem, VaultItem)? {
        guard !Task.isCancelled, plan.keeper.accountId == session.id, plan.blockers.isEmpty,
              let current = VaultTargets([plan.keeper.reference, plan.other.reference])
                .resolve(in: session.items, inTrash: false), current.count == 2,
              DuplicateMerge.unchanged(plan.other, current[1]) else { return nil }
        return (current[0], current[1])
    }

    static func save(_ plan: DuplicateMerge, in session: any DuplicateSession,
                     isCurrent: () -> Bool) async -> Result {
        func ready() -> Bool {
            guard isCurrent(), let (keeper, _) = resolve(plan, in: session) else { return false }
            return DuplicateMerge.unchanged(plan.keeper, keeper)
        }
        guard ready() else { return .changed }
        do { try await session.refreshLogins([plan.keeper.id, plan.other.id]) }
        catch { return .unavailable }
        guard ready() else { return .changed }
        guard session.canMergeLogin(plan.keeper), session.canMergeLogin(plan.other) else { return .unavailable }

        let receipt: ItemSave
        do {
            // Even an identical pair requires an accepted write and a fresh
            // read of the chosen login before offering to remove the other.
            receipt = try await ItemSave.commit(in: session) {
                try await session.update(plan.keeper.id, edit: plan.edit)
                return plan.keeper.id
            }
        } catch {
            return ItemSaveOutcome.isUnconfirmed(error) ? .unconfirmed : .failed
        }
        guard isCurrent(), receipt.isSynced, let (saved, other) = resolve(plan, in: session),
              let revision = saved.revised, plan.verifies(saved),
              session.canMergeLogin(saved), session.canMergeLogin(other) else { return .unverified }
        return .verified(Confirmation(receipt: receipt, revision: revision, other: other.reference))
    }

    /// A receipt is not permission to trash. Only the explicit, second action
    /// enters this path. Bind it to the same session, source and saved revision.
    @MainActor
    struct Confirmation {
        fileprivate let receipt: ItemSave
        let revision: Date
        fileprivate let other: VaultItem.Reference

        enum Outcome { case changed, unavailable, submitted }

        func moveToTrash(_ plan: DuplicateMerge, in session: any DuplicateSession, isCurrent: () -> Bool,
                         trash: (VaultItem) async -> Void) async -> Outcome {
            func target() -> VaultItem? {
                guard isCurrent(), receipt.belongs(to: session), receipt.accountID == plan.keeper.accountId,
                      receipt.itemID == plan.keeper.id, other == plan.other.reference,
                      let (saved, source) = DuplicateSave.resolve(plan, in: session),
                      saved.revised == revision, plan.verifies(saved),
                      session.canMergeLogin(saved), session.canMergeLogin(source) else { return nil }
                return source
            }
            guard target() != nil else { return .changed }
            do { try await session.refreshLogins([receipt.itemID, other.itemID]) }
            catch { return .unavailable }
            guard let source = target() else { return .changed }
            await trash(source)
            return .submitted
        }
    }
}
