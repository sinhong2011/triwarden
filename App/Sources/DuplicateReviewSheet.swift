import SwiftUI

/// Keep the proposal and authorization scoped to this sheet and this unlock.
struct DuplicateReviewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let review: DuplicateReview
    @State private var draft: DuplicateReview.Draft
    @State private var authenticated = false
    @State private var checkedGeneration: Int?
    @State private var canWrite = false
    @State private var confirmation: DuplicateSave.Confirmation?
    @State private var error: String?
    @State private var work: Task<Void, Never>?

    init(review: DuplicateReview) {
        self.review = review
        _draft = State(initialValue: review.initial)
    }

    private var session: AccountSession? {
        guard model.isUnlocked, model.vaultGeneration == review.generation,
              let current = model.session(for: review.left.accountId),
              ObjectIdentifier(current) == review.sessionID else { return nil }
        return current
    }

    var body: some View {
        VStack(spacing: 0) {
            if let session, let proposal = review.proposal(draft) {
                let plan = proposal.plan
                if let error {
                    problem(error)
                } else if checkedGeneration == nil {
                    ProgressView().frame(width: 420, height: 140)
                } else if !authenticated, let protected = [review.left, review.right].first(where: { !model.isRepromptPassed($0) }) {
                    // One master password for this pair in this account only.
                    RepromptSheet(item: protected) {
                        guard self.session === session else { return }
                        authenticated = true
                    }
                } else if let confirmation {
                    DuplicateCleanup(plan: plan, savedRevision: confirmation.revision, busy: work != nil, cancel: { dismiss() }) {
                        remove(plan, after: confirmation, in: session)
                    }
                } else if work != nil || review.current(in: model.vaultItems) {
                    let checking = checkedGeneration != session.comparisonGeneration && work == nil
                    let account = session.account
                    let vault = plan.keeper.organizationId.map { id in
                        session.organizations.first { $0.id == id }?.name ?? id
                    } ?? String(localized: "Personal")
                    DuplicateComparison(review: review, proposal: proposal, draft: $draft,
                                        scope: [account.email, account.serverSummary, vault].joined(separator: " · "),
                                        busy: work != nil || checking, canWrite: canWrite && proposal.knownFolders,
                                        cancel: { dismiss() }) { save(in: session) }
                        .opacity(checking ? 0 : 1)
                        .accessibilityHidden(checking)
                } else {
                    problem(String(localized: "A login changed. Compare again before merging."))
                }
            }
        }
        .interactiveDismissDisabled(work != nil)
        .onChange(of: session?.comparisonGeneration, initial: true) { _, generation in
            guard let generation, let session, work == nil, confirmation == nil else { return }
            guard review.current(in: model.vaultItems) else {
                error = String(localized: "A login changed. Compare again before merging.")
                return
            }
            let pair = [review.left, review.right]
            guard pair.allSatisfy({ session.canCompareLogin($0) }) else {
                error = String(localized: "Can’t verify both logins or their edit permissions.")
                return
            }
            canWrite = pair.allSatisfy { session.canMergeLogin($0) }
            checkedGeneration = generation
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { authenticated = false }
        }
        .onChange(of: session == nil, initial: true) { _, gone in if gone { dismiss() } }
        .onDisappear { work?.cancel(); authenticated = false }
    }

    private func problem(_ message: String) -> some View {
        VStack(alignment: .trailing, spacing: 20) {
            Text(verbatim: message).frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button("Done") { dismiss() }.buttonStyle(.appPrimary).keyboardShortcut(.cancelAction)
        }
        .padding(24).frame(width: 420)
    }

    private func save(in current: AccountSession) {
        guard work == nil, confirmation == nil, session === current, canWrite,
              checkedGeneration == current.comparisonGeneration,
              let plan = review.proposal(draft)?.ready else { return }
        work = Task { @MainActor in
            defer { work = nil }
            let result = await DuplicateSave.save(plan, in: current) { session === current }
            guard !Task.isCancelled, session === current else { return }
            switch result {
            case .changed: error = String(localized: "A login changed. Compare again before merging.")
            case .unavailable: error = current.lastSyncError ?? String(localized: "Can’t verify both logins or their edit permissions.")
            case .failed: error = String(localized: "Couldn’t merge. Both logins are still in your vault.")
            case .unconfirmed: error = ItemSaveOutcome.unconfirmedMessage
            case .unverified: error = String(localized: "Couldn’t verify the saved login. Both logins are still in your vault.")
            case .verified(let proof): confirmation = proof
            }
        }
    }

    private func remove(_ plan: DuplicateMerge, after proof: DuplicateSave.Confirmation, in current: AccountSession) {
        guard work == nil, session === current else { return }
        work = Task { @MainActor in
            defer { work = nil }
            let result = await proof.moveToTrash(plan, in: current, isCurrent: { session === current }) { source in
                await model.trash(source)
            }
            guard !Task.isCancelled, session === current else { return }
            switch result {
            case .changed: error = String(localized: "The logins changed. Nothing was moved to Trash.")
            case .unavailable: error = String(localized: "Couldn’t check both logins. Nothing was moved to Trash.")
            case .submitted: dismiss()
            }
        }
    }
}

private struct DuplicateComparison: View {
    typealias Field = ImportComparison.Field
    typealias Pick = DuplicateReview.Pick
    @Environment(\.scenePhase) private var scenePhase
    let review: DuplicateReview
    let proposal: DuplicateReview.Proposal
    @Binding var draft: DuplicateReview.Draft
    let scope: String
    let busy: Bool
    let canWrite: Bool
    let cancel: () -> Void
    let merge: () -> Void
    @State var reveal: Field?

    private var plan: DuplicateMerge { proposal.plan }
    private var editable: Bool { canWrite && plan.blockers.isEmpty }
    private var canSwitch: Bool { canWrite && plan.blockers.allSatisfy { $0 == .customFields } }
    private var width: CGFloat { min(800, (NSScreen.main?.visibleFrame.width ?? 900) - 40) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(editable ? "Merge Logins" : "Compare Logins")
                        .font(.system(size: 18, weight: .bold))
                    Text(verbatim: scope).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if editable && draft != review.initial {
                    Button("Reset Changes") {
                        reveal = nil
                        draft = review.initial
                    }
                    .buttonStyle(.borderless).font(.callout)
                }
            }
            .padding(.bottom, 14)
            comparison
            if let blocker = plan.blockers.first {
                Text(blocker.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 12)
            } else if !canWrite {
                Text("Can’t verify both logins or their edit permissions.").font(.callout).padding(.top, 12)
            }
            HStack(spacing: 10) {
                if canSwitch { destination }
                Spacer(minLength: 4)
                if busy { ProgressView().controlSize(.small) }
                if editable {
                    Button("Cancel", action: cancel).buttonStyle(.appSecondary).keyboardShortcut(.cancelAction)
                    Button("Merge", action: merge).buttonStyle(.appPrimary)
                        .disabled(proposal.ready == nil).accessibilityIdentifier("mergeResolvedLogins")
                } else {
                    Button("Keep Both", action: cancel).buttonStyle(.appSecondary).keyboardShortcut(.cancelAction)
                }
            }
            .padding(.top, 16)
        }
        .padding(20)
        .disabled(busy)
        .frame(width: editable ? width : min(width, 660))
        .onChange(of: draft.updateRight) { reveal = nil }
        .onChange(of: busy) { reveal = nil }
        .onChange(of: scenePhase) { _, phase in if phase != .active { reveal = nil } }
        .onDisappear { reveal = nil }
        .task(id: reveal) {
            guard let shown = reveal else { return }
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled, reveal == shown { reveal = nil }
        }
    }

    /// Changing the item ID to update does not choose its version of every field.
    private var destination: some View {
        HStack(spacing: 5) {
            Text("Update login").font(.callout).foregroundStyle(.secondary).fixedSize()
            Menu {
                Picker("Update login", selection: $draft.updateRight) {
                    Text(verbatim: destinationName(false)).tag(false)
                    Text(verbatim: destinationName(true)).tag(true)
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 6) {
                    Text(verbatim: destinationName(draft.updateRight)).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .font(.system(size: 12, weight: .medium))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .frame(maxWidth: 220, alignment: .leading)
            .accessibilityLabel("Update login").accessibilityValue(destinationName(draft.updateRight))
        }
    }

    private func destinationName(_ right: Bool) -> String {
        let item = right ? review.right : review.left
        let side = right ? String(localized: "Right login") : String(localized: "Left login")
        return item.name + " · " + side
    }

    private var comparison: some View {
        MergeTable(left: identity(review.left), middle: editable ? "Merge Result" : nil,
                   right: identity(review.right), rows: proposal.fields.map(row), revealed: reveal,
                   reveal: { reveal = $0 }) { field, pick in
            let initial = review.proposal(review.initial)?.picks[field]
            draft.choices[field] = initial == pick ? nil : pick
        }
        .frame(maxHeight: min(486, max(220, (NSScreen.main?.visibleFrame.height ?? 800) - 260)))
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.panelStrong)
        .clipShape(.rect(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.panelEdge))
    }

    private func identity(_ item: VaultItem) -> MergeTable.Column {
        .init(title: item.name, detail: [item.username, item.host].compactMap { $0 }.joined(separator: " · "),
              date: item.revised)
    }

    private func row(_ field: Field) -> MergeTable.Row {
        let visible = review.values(for: field, revealing: reveal)
        let canPick = editable && proposal.canChoose(field)
        return .init(field: field, left: source(review.left, field, visible?.0),
                     result: editable ? proposal.result(for: field, revealing: reveal) : nil,
                     right: source(review.right, field, visible?.1), pick: editable ? proposal.picks[field] : nil,
                     editable: canPick, combine: canPick && proposal.canCombine(field),
                     pending: editable && proposal.unresolved.contains(field),
                     resettable: canPick && draft.choices[field] != nil,
                     revealable: [.password, .notes, .websites].contains(field),
                     note: editable ? note(field) : nil)
    }

    private func note(_ field: Field) -> LocalizedStringKey? {
        switch field {
        case .websites where proposal.unresolved.contains(field): return "Choose one set of website rules."
        case .websites where DuplicateReview.expandsAutoFill(plan): return "AutoFill may suggest this login on additional websites."
        case .password where proposal.replacesPassword:
            return plan.keeper.passwordHistory.count >= 5 ? "Password history keeps the last five passwords."
                : "The previous password will be saved in password history."
        default: return nil
        }
    }

    private func source(_ item: VaultItem, _ field: Field, _ revealed: String?) -> String? {
        switch field {
        case .name: item.name
        case .username: item.username ?? ""
        case .password: item.password?.isEmpty == false ? revealed : ""
        case .notes: item.notes?.isEmpty == false ? revealed : ""
        case .websites: revealed ?? DuplicateReview.sitePreview(item)
        case .folder: DuplicateReview.folderLabel(item)
        case .favorite: item.favorite ? String(localized: "Yes") : String(localized: "No")
        case .reprompt: item.reprompt ? String(localized: "On") : String(localized: "Off")
        case .totp: item.hasTOTP || item.hasUnreadableTOTP || item.totpSecret?.isEmpty == false
            ? String(localized: "Saved") : String(localized: "Not set")
        case .history: String(item.passwordHistory.count)
        case .customFields: String(item.customFields.count)
        case .passkey: item.hasPasskey || !item.passkeys.isEmpty ? String(localized: "Yes") : String(localized: "No")
        default: nil
        }
    }
}

private extension DuplicateMerge.Blocker {
    var message: LocalizedStringKey {
        switch self {
        case .passkey: "Keep both. Passkeys can’t be moved between logins."
        case .attachment: "Keep both. Attachments can’t be merged."
        case .code: "Keep both. The one-time codes differ or can’t be read."
        case .collections: "Keep both. These logins are shared with different collections."
        case .customFields: "The other login has custom fields that can’t be merged."
        case .websiteRules: "Keep both. The same website has different matching rules."
        case .missingPassword: "Select the login with a password."
        }
    }
}

/// The write is complete. Keep Both closes without touching the second item.
/// No default Return action on the destructive button.
private struct DuplicateCleanup: View {
    @Environment(AppModel.self) private var model
    let plan: DuplicateMerge
    let savedRevision: Date
    let busy: Bool
    let cancel: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                FormHeader(symbol: "checkmark", title: "Login saved and verified")
                FormCard {
                    identity(plan.keeper, title: "Saved", saved: true)
                    Divider()
                    identity(plan.other, title: "Move “\(plan.other.name)” to Trash?")
                    if plan.differences.contains(.password), plan.edit.password == nil, plan.other.password?.isEmpty == false {
                        Text("The other login has a different password.").font(.callout)
                    }
                    Text(verbatim: removal).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
            Divider().opacity(0.5)
            HStack(spacing: 10) {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Keep Both", action: cancel).buttonStyle(.appSecondary).keyboardShortcut(.cancelAction)
                Button("Move to Trash", role: .destructive, action: remove)
                    .buttonStyle(.appDestructive).accessibilityIdentifier("trashVerifiedDuplicate")
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .disabled(busy)
        .frame(width: 500)
    }

    private func identity(_ item: VaultItem, title: LocalizedStringKey, saved: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(2).truncationMode(.middle)
            let date = (saved ? savedRevision : item.revised)?.formatted(date: .abbreviated, time: .shortened)
            let name = saved ? plan.edit.name ?? item.name : item.name
            let user = saved ? plan.edit.username ?? item.username : item.username
            Text(verbatim: [name, user, date].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
        }
    }

    private var removal: String {
        let message = model.isCloud(plan.other.accountId)
            ? String(localized: "You can restore it from Trash for \(AppModel.cloudTrashDays) days.")
            : String(localized: "You can restore it from Trash later.")
        return model.removalMessage(message, items: [plan.other])
    }
}

#if DEBUG
import TriCrypto

extension Snapshot {
    static func duplicateViews(model: AppModel) -> [(String, AnyView, CGSize)] {
        let first = "https://example.org", second = "https://accounts.example.org"
        let secret = "JBSWY3DPEHPK3PXP"
        var left = VaultItem(id: "recent", accountId: "demo", name: "Example", username: "alex@example.org",
                             host: "example.org", password: "sample-a", totp: nil, notes: "Personal account",
                             uri: first, uris: [first], favorite: false, revised: Date(timeIntervalSince1970: 1798848000))
        let right = VaultItem(id: "other", accountId: "demo", name: "Example · Work", username: "alex@example.org",
                              host: "example.org", password: "sample-b", totp: TOTP(secret), notes: "Use the team workspace",
                              totpSecret: secret, uri: first, uris: [first, second], uriMatches: [second: .host],
                              favorite: false, revised: Date(timeIntervalSince1970: 1767225600))
        func comparison(_ pair: DuplicateReview, _ draft: DuplicateReview.Draft, reveal: ImportComparison.Field? = nil) -> AnyView {
            AnyView(DuplicateComparison(review: pair, proposal: pair.proposal(draft)!, draft: .constant(draft),
                                        scope: "alex@example.org · vault.example.org", busy: false, canWrite: true,
                                        cancel: {}, merge: {}, reveal: reveal))
        }
        guard let review = DuplicateReview(left, right, generation: 0, session: model) else { return [] }
        var draft = review.initial
        draft.choices = [.password: .right]
        guard let plan = review.proposal(draft)?.ready else { return [] }
        left.hasPasskey = true
        guard let blocked = DuplicateReview(left, right, generation: 0, session: model) else { return [] }
        let size = CGSize(width: 800, height: 560)
        return [("merge-logins", comparison(review, review.initial), size),
                ("merge-result", comparison(review, draft, reveal: .notes), size),
                ("merge-blocked", comparison(blocked, blocked.initial), CGSize(width: 660, height: 580)),
                ("merge-trash", AnyView(DuplicateCleanup(plan: plan, savedRevision: Date(timeIntervalSince1970: 1798848600),
                                                         busy: false, cancel: {}, remove: {})),
                 CGSize(width: 500, height: 380))]
    }
}
#endif
