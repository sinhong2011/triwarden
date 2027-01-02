import VaultwardenAPI

/// Adding a code is deliberately narrower than editing a login. The user chose
/// an empty slot. Check it again online and change only that field.
@MainActor
enum CodeSave {
    enum Result: Equatable {
        case copied, changed, refreshFailed, failed, unconfirmed, pendingSync, savedWithoutCopy
    }

    static func add(_ input: CodeSetupInput, to login: CodeLogin, in session: any ItemSaveSession,
                    currentItems: () -> [VaultItem], refresh: () async throws -> Void,
                    write: (CipherEdit) async -> ItemSaveOutcome, copy: (VaultItem, String) -> Void) async -> Result {
        guard session.id == login.id.accountID, login.target(in: currentItems()) != nil else { return .changed }
        do { try await refresh() } catch { return .refreshFailed }
        guard !Task.isCancelled, login.target(in: currentItems()) != nil else { return .changed }

        switch await write(CipherEdit(totp: input.secret)) {
        case .failed: return .failed
        case .unconfirmed: return .unconfirmed
        case .saved(let receipt):
            guard receipt.belongs(to: session), receipt.accountID == login.id.accountID,
                  receipt.itemID == login.id.itemID else { return .savedWithoutCopy }
            guard receipt.isSynced else { return .pendingSync }
            // Use the saved login, never the draft or a code computed before the round trip.
            guard !Task.isCancelled, let item = login.savedItem(in: currentItems(), matching: input.totp),
                  let code = item.totp?.code() else { return .savedWithoutCopy }
            copy(item, code)
            return .copied
        }
    }
}
