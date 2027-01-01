import AppKit
import LocalAuthentication
import SwiftUI
import TriCrypto

/// Only device authentication performed for this particular request can stand in for a fresh macOS check.
enum AccessUnlockResult: Equatable { case cancelled, unlocked, authenticated }

extension AppModel {
    func requestAccessUnlock(id: UUID, accountID: String, title: String, subtitle: String,
                             deadline: ContinuousClock.Instant, allowNotch: Bool,
                             isCurrent: @escaping @MainActor () -> Bool) async -> AccessUnlockResult {
        guard let account = accounts.first(where: { $0.id == accountID }),
              accessUnlock.pendingID == nil else { return .cancelled }
        let prompt = AccessUnlockPrompt(model: self, id: id, account: account, title: title,
                                        subtitle: subtitle, deadline: deadline, isCurrent: isCurrent)
        return await accessUnlock.wait(for: prompt, allowNotch: allowNotch)
    }

    func cancelAccessUnlock(id: UUID) {
        if accessUnlock.pendingID == id { accessUnlock.cancel() }
    }

    func revealAccessUnlock(id: UUID) { accessUnlock.reveal(id: id) }
}

/// Never keep credentials in the notch status, the request queue or the approval card.
/// A separate object for each account also isolates late callbacks when a tool needs several accounts.
@MainActor
final class AccessUnlockPrompt {
    let model: AppModel
    let id: UUID
    let accountID: String
    let accountLabel: String
    let title: String
    let subtitle: String
    let deadline: ContinuousClock.Instant
    let quickUnlock: AccountStore.QuickUnlockMethod?
    private let isCurrent: @MainActor () -> Bool
    fileprivate var answer: CheckedContinuation<AccessUnlockResult, Never>?
    fileprivate var context: LAContext?

    init(model: AppModel, id: UUID, account: SavedAccount, title: String, subtitle: String,
         deadline: ContinuousClock.Instant, isCurrent: @escaping @MainActor () -> Bool) {
        self.model = model
        self.id = id
        accountID = account.id
        accountLabel = account.email + " · " + account.serverSummary
        self.title = title
        self.subtitle = subtitle
        self.deadline = deadline
        self.isCurrent = isCurrent
        quickUnlock = AccountStore.quickUnlockMethod(account.id)
    }

    fileprivate var valid: Bool {
        guard ContinuousClock.now < deadline, !Task.isCancelled,
              model.accounts.contains(where: { $0.id == accountID }) else { return false }
        switch model.phase {
        case .locked, .vault: return isCurrent()
        default: return false
        }
    }

    private var canUnlock: Bool {
        model.accessUnlock.pending === self && !model.isUnlocked(accountID) && valid
    }

    /// A successful attempt elsewhere, including the full vault, can continue to review but never
    /// supplies this prompt's device-authentication proof.
    fileprivate var unlocked: Bool {
        model.isUnlocked && (model.isUnlocked(accountID) || model.previewUnlocked)
    }

    func authenticate(_ context: LAContext) async -> AppModel.TouchIDUnlockResult {
        guard canUnlock, !model.isBusy else { return .stopped }
        self.context?.invalidate()
        self.context = context
        let attempt = await AccountStore.attemptUnlockAllWithTouchID([accountID],
            reason: String(localized: "Unlock to review a request from \(title)"), context: context)
        guard self.context === context, canUnlock else { return .stopped }
        self.context = nil
        guard let key = attempt.keys[accountID] else {
            return attempt.shouldRetryWhenInteractive ? .retryWhenInteractive : .stopped
        }
        model.finishAccessUnlock(key, accountID: accountID)
        model.accessUnlock.finish(self, result: .authenticated)
        return .unlocked
    }

    /// Recheck after the KDF. A cancellation, lock, disconnected helper or timeout must beat a late success.
    func submit(_ text: String, pin: Bool) async -> String? {
        guard !text.isEmpty, canUnlock, !model.isBusy else { return nil }
        context?.invalidate()
        context = nil
        model.isBusy = true
        defer { model.isBusy = false }
        let key: SymmetricKeyPair?
        let error: String?
        if pin {
            (key, error) = await model.checkPIN(text, accountID: accountID)
        } else {
            let id = accountID
            key = await Task.detached(priority: .userInitiated) { AccountStore.unlock(id, password: text) }.value
            error = String(localized: "Wrong master password.")
        }
        guard canUnlock else { return nil }
        guard let key else { return error }
        model.finishAccessUnlock(key, accountID: accountID)
        model.accessUnlock.finish(self, result: .unlocked)
        return nil
    }
}

@MainActor
final class AccessUnlockController: NSObject, NSWindowDelegate {
    private(set) var panel: NSPanel?
    private(set) var pending: AccessUnlockPrompt?
    var pendingID: UUID? { pending?.id }

    fileprivate func wait(for prompt: AccessUnlockPrompt, allowNotch: Bool) async -> AccessUnlockResult {
        guard pending == nil, prompt.valid else { return .cancelled }
        if prompt.unlocked { return .unlocked }
        pending = prompt
        // The main vault, menu bar and command palette can also unlock this account. Complete immediately
        // for our own buttons, and observe those other paths and disconnected helpers while waiting.
        let observer = Task {
            while pending === prompt {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard prompt.valid else { finish(prompt, result: .cancelled); return }
                if prompt.unlocked { finish(prompt, result: .unlocked); return }
            }
        }
        defer { observer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                prompt.answer = answer
                present(prompt, allowNotch: allowNotch)
            }
        } onCancel: {
            Task { @MainActor in self.finish(prompt, result: .cancelled) }
        }
    }

    private func present(_ prompt: AccessUnlockPrompt, allowNotch: Bool) {
        if allowNotch, let notch = prompt.model.notchForApprovals {
            notch.present(NotchRequest(id: prompt.id, kind: .unlock, symbol: "lock.fill", title: prompt.title,
                subtitle: prompt.subtitle, detail: prompt.accountLabel,
                deadline: Date.now.addingTimeInterval(NotchStatusController.seconds(ContinuousClock.now.duration(to: prompt.deadline))),
                unlock: prompt) { [weak self, weak prompt] choice in
                    guard let self, let prompt, pending === prompt else { return }
                    if choice == .review { showPanel(prompt) }
                    else { finish(prompt, result: .cancelled) }
                })
        } else { showPanel(prompt) }
    }

    func cancel(accountID: String? = nil) {
        guard let pending, accountID == nil || pending.accountID == accountID else { return }
        finish(pending, result: .cancelled)
    }

    fileprivate func finish(_ prompt: AccessUnlockPrompt, result: AccessUnlockResult) {
        guard pending === prompt else { return }
        pending = nil
        dismiss(prompt)
        prompt.answer?.resume(returning: result)
        prompt.answer = nil
    }

    private func dismiss(_ prompt: AccessUnlockPrompt) {
        prompt.context?.invalidate()
        prompt.context = nil
        prompt.model.notch?.clearRequest(.unlock)
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }

    func reveal(id: UUID) {
        guard let pending, pending.id == id, pending.valid else { return }
        if let panel { panel.makeKeyAndOrderFront(nil) }
        else if pending.model.notch?.revealUnlock(id: id) != true { showPanel(pending) }
    }

    fileprivate func openVault(_ prompt: AccessUnlockPrompt) {
        guard pending === prompt, prompt.valid else { return }
        dismiss(prompt)
        prompt.model.openVaultForAccess(accountID: prompt.accountID)
    }

    private func showPanel(_ prompt: AccessUnlockPrompt) {
        let window = AccessUnlockPanel(contentRect: NSRect(x: 0, y: 0, width: 428, height: 212),
                                       styleMask: [.titled, .closable, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
        window.title = String(localized: "Unlock to review")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isFloatingPanel = true
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self
        window.contentView = NSHostingView(rootView: AccessUnlockCard(prompt: prompt)
            .modifier(LiveAppearance()).modifier(ReducedMotionPolicy()))
        panel = window
        CaptureShield.apply(window)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        cancel()
    }
}

private final class AccessUnlockPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct AccessUnlockCard: View {
    let prompt: AccessUnlockPrompt
    @State private var text = ""
    @State private var usePassword = false
    @State private var focused = false
    @State private var interactive = false
    @State private var touchIDTrigger = 0
    @State private var activationPulse = 0
    @State private var error: String?
    private var model: AppModel { prompt.model }
    private var hasPIN: Bool { model.isPINEnabled(prompt.accountID) }
    private var pin: Bool { hasPIN && !usePassword }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "lock.fill").font(.system(size: 17)).foregroundStyle(.secondary)
                    .frame(width: 32, height: 32).background(.primary.opacity(0.08), in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Unlock to review").font(.system(size: 15, weight: .semibold))
                    Text(verbatim: prompt.accountLabel).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(prompt.accountLabel)
                }
                Spacer(minLength: 4)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let left = max(0, ContinuousClock.now.duration(to: prompt.deadline) / .seconds(1))
                    CountdownRing(fraction: min(1, left / 60), seconds: Int(left.rounded(.up)), size: 30, digits: 0.4, lively: false)
                        .accessibilityLabel(Text("\(Int(left.rounded(.up))) seconds remaining"))
                }
            }
            HStack(spacing: 6) {
                Text(verbatim: prompt.title).fontWeight(.semibold).truncationMode(.middle)
                Text(verbatim: prompt.subtitle).foregroundStyle(.secondary).truncationMode(.middle)
            }
            .font(.system(size: 12)).lineLimit(1).help(prompt.title + " " + prompt.subtitle)
            UnlockCapsuleField(pinMode: pin, password: $text, focused: $focused, submit: submit)
                .clipShape(.capsule)
                .disabled(model.isBusy)
            HStack(spacing: 8) {
                if prompt.quickUnlock != nil {
                    InlineTouchID(ready: interactive && !model.isBusy, access: prompt, compact: error != nil,
                                  trigger: touchIDTrigger, activationPulse: activationPulse)
                }
                if let error {
                    Text(verbatim: error).foregroundStyle(.orange).lineLimit(2).minimumScaleFactor(0.9)
                } else if prompt.quickUnlock == nil {
                    UnlockReturnHint(hasInput: true)
                }
                Spacer(minLength: 0)
                if hasPIN {
                    Button(pin ? "Use master password" : "Use PIN") {
                        text = ""; error = nil; usePassword.toggle(); focused = true
                    }.buttonStyle(.link).disabled(model.isBusy)
                }
            }.font(.system(size: 11)).frame(height: prompt.quickUnlock == nil ? 24 : 34)
            HStack {
                Button("Open Triwarden") { model.accessUnlock.openVault(prompt) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { model.accessUnlock.finish(prompt, result: .cancelled) }
                    .buttonStyle(.appSecondary).keyboardShortcut(.cancelAction)
            }.font(.system(size: 12))
        }
        .padding(.horizontal, 22)
        .environment(model)
        .background {
            UnlockWindowReadinessProbe(needsActiveApp: false, changed: { interactive = $0 },
                                       appActivated: { activationPulse += 1 })
        }
        .onAppear { focused = true }
        .onChange(of: text) { _, value in if !value.isEmpty { error = nil } }
    }

    private func submit() {
        switch AccessUnlockSubmitAction.resolve(text: text, hasQuickUnlock: prompt.quickUnlock != nil, isBusy: model.isBusy) {
        case .ignore: return
        case .quickUnlock:
            touchIDTrigger += 1
            return
        case .submitCredentials:
            let typed = text, wasPIN = pin
            text = ""
            Task {
                error = await prompt.submit(typed, pin: wasPIN)
                if error != nil { focused = true }
            }
        }
    }
}
