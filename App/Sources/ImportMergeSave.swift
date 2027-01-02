import Foundation
import VaultwardenAPI

@MainActor
protocol ImportMergeSession: ItemSaveSession {
    var items: [VaultItem] { get }
    var folders: [Grouping] { get }
    func refreshImportTargets(_ ids: Set<String>, includingScope: Bool) async throws
    func canMergeImport(_ item: VaultItem) -> Bool
    func update(_ id: String, edit: CipherEdit) async throws
}

/// Import merges patch existing ciphers individually. A file can also include
/// new items, which the caller submits only after all patches are verified.
@MainActor
enum ImportMergeSave {
    enum Result: Equatable {
        case completed, changed, unavailable
        /// Stop on the first uncertain response. The caller must not retry the
        /// file automatically, even if just one request might have succeeded.
        case interrupted(confirmed: Int, uncertain: Int)
    }

    static func run(_ plans: [ImportMerge], in session: any ImportMergeSession,
                    organizationID: String?, isCurrent: () -> Bool) async -> Result {
        func current() -> Bool { !Task.isCancelled && isCurrent() }
        guard current(), plans.allSatisfy({ plan in
            plan.ready && plan.saved.accountId == session.id && plan.saved.organizationId == organizationID
                && !plan.saved.id.isEmpty && !plan.saved.isArchived && !plan.saved.isDeleted
        }) else { return .changed }
        let updates = plans.filter(\.hasChanges)
        guard !updates.isEmpty else { return .completed }
        let targets = VaultTargets(updates.map { $0.saved.reference })
        guard targets.references.count == updates.count else { return .changed }

        func folderIsCurrent(_ plan: ImportMerge) -> Bool {
            guard let folder = plan.destinationFolder else { return true }
            let matches = session.folders.filter { $0.id == folder.id }
            return matches.count == 1 && matches.first == folder && folder.accountId == session.id && folder.canWrite
        }

        // Validate the whole batch before the first PUT, including changes to a
        // later target that didn't advance its server revision.
        func unchanged() -> Bool {
            guard current(), let items = targets.resolve(in: session.items, inTrash: false) else { return false }
            return zip(updates, items).allSatisfy { plan, item in
                DuplicateMerge.unchanged(plan.saved, item) && folderIsCurrent(plan)
            }
        }
        guard unchanged() else { return .changed }
        do {
            let scope = organizationID != nil || updates.contains { $0.edit.folderId != nil || $0.saved.folderId != nil }
            try await session.refreshImportTargets(Set(updates.map { $0.saved.id }), includingScope: scope)
        } catch { return .unavailable }
        guard unchanged() else { return .changed }
        guard updates.allSatisfy({ session.canMergeImport($0.saved) }) else { return .unavailable }

        for (confirmed, plan) in updates.enumerated() {
            let target = VaultTargets([plan.saved.reference])
            // Each write and read suspends. A sync, lock or permission change
            // while processing one item must stop a subsequent stale write.
            if confirmed > 0 {
                guard current(), let item = target.resolve(in: session.items, inTrash: false)?.first,
                      DuplicateMerge.unchanged(plan.saved, item), folderIsCurrent(plan), session.canMergeImport(item)
                else { return .interrupted(confirmed: confirmed, uncertain: 0) }
            }
            let receipt: ItemSave
            do {
                receipt = try await ItemSave.commit(in: session) {
                    try await session.update(plan.saved.id, edit: plan.edit)
                    return plan.saved.id
                }
            } catch {
                let ambiguous = ItemSaveOutcome.isUnconfirmed(error) || error is CancellationError
                if !ambiguous && confirmed == 0 {
                    if case .http(let status, _)? = error as? APIError, status == 409 || status == 412 { return .changed }
                    return .unavailable
                }
                return .interrupted(confirmed: confirmed, uncertain: ambiguous ? 1 : 0)
            }
            guard current(), receipt.isSynced, let saved = target.resolve(in: session.items, inTrash: false)?.first,
                  saved.revised != nil, plan.verifies(saved), folderIsCurrent(plan), session.canMergeImport(saved)
            else { return .interrupted(confirmed: confirmed, uncertain: 1) }
        }
        return .completed
    }
}
