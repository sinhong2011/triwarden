import AppKit
import CryptoKit
import Foundation
import LocalAuthentication
import Observation
import SecretsAgent
import SwiftUI

/// Owns approval. Only the authenticated bundled CLI receives vault values.
/// The guide's local exercise runs that helper with a fixed sample and no vault lookup.
@MainActor @Observable
final class SecretsController: NSObject, NSWindowDelegate {
    static let approvalTimeout: Duration = .seconds(60)

    struct Prompt {
        struct Credential: Identifiable {
            let name: String
            let account: String
            let source: ToolCredentialSource
            let variable: String
            var id: String { variable }
        }
        let request: SecretsRunRequest
        let credential: String
        let account: String
        let helper: String
        let deadline: ContinuousClock.Instant
        var caller: SecretsCallerIdentity? = nil
        var credentials: [Credential] = []
        // Set only by the guide, never inferred from an incoming command or profile.
        var isPractice = false
        // Only the device-owner check performed for this request can satisfy a one-time approval.
        var authenticatedOnUnlock = false

        func confirmedByUnlock(_ duration: SecretsGrantDuration) -> Bool {
            authenticatedOnUnlock && duration == .once && !isPractice && caller != nil && request.profile.bindings.count == 1
        }
    }
    private(set) var profiles: [SecretsProfile] = []
    private(set) var lastError: String?
    private(set) var rotation: KeyRotation.Progress?
    @ObservationIgnored private var rotationKeys: [RotationKey] = []
    private(set) var pending: Prompt?
    private(set) var authenticating = false
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let store: SecretsProfileStore
    @ObservationIgnored private let configurationAllowed: Bool
    @ObservationIgnored private let confirmation: SecretsProfileConfirmation
    @ObservationIgnored private var server: SecretsServer?
    @ObservationIgnored private var gate = RunGate()
    @ObservationIgnored private(set) var unlockingID: UUID?
    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var panelIsPractice = false
    @ObservationIgnored private var answer: CheckedContinuation<SecretsGrantDuration?, Never>?
    @ObservationIgnored private var authentication: LAContext?
    @ObservationIgnored private var refreshWork: Task<Void, any Error>?
    private var grants = SecretsGrantStore()
    @ObservationIgnored private let fingerprintKey = SymmetricKey(size: .bits256)
    var activeGrantCount: Int { grants.activeCount() }
    var activeGrants: [SecretsActiveGrant] { grants.activeGrants() }

    func revokeGrant(_ id: UUID) {
        // Cached requests recheck this store immediately before delivery, including after refresh.
        grants.revoke(id)
    }
    #if DEBUG
    private(set) var lastDeliveryDuration: SecretsGrantDuration?
    // UI fixture configuration only; this never grants access or bypasses authentication.
    var selfTestInitialDuration: SecretsGrantDuration = .once
    #endif

    init(model: AppModel, start: Bool = true, store: SecretsProfileStore = .shared,
         confirmation: SecretsProfileConfirmation = SecretsProfileConfirmation()) {
        self.model = model
        configurationAllowed = start
        self.store = store
        self.confirmation = confirmation
        super.init()
        if start { reload() }
    }

    func save(_ profile: SecretsProfile) throws {
        guard configurationAllowed else { throw SecretsFailure("Saving a Secrets profile is disabled in demo and snapshot mode.") }
        let existing = try store.loadAll()
        // Never bless unreviewed changes to other tools when saving this tool.
        if !existing.isEmpty && !(existing.count == 1 && existing[0].name == profile.name) {
            try store.requireApprovedRevision(confirmation.read(), profiles: existing)
        }
        reset()
        defer { reload() }
        try store.save(profile, basedOn: existing) { [confirmation] in try confirmation.write($0) }
    }

    func remove(_ name: String) throws {
        guard configurationAllowed else { throw SecretsFailure("Removing saved tools is disabled in preview mode.") }
        let existing = try store.loadAll()
        try store.requireApprovedRevision(confirmation.read(), profiles: existing)
        reset()
        defer { reload() }
        try store.remove(named: name, basedOn: existing) { [confirmation] in try confirmation.write($0) }
    }

    func clearSetups() throws {
        guard configurationAllowed else { throw SecretsFailure("Resetting tool settings is disabled in preview mode.") }
        reset()
        defer { reload() }
        try store.clear { [confirmation] in try confirmation.write($0) }
    }

    func retryLoadingTools() {
        guard configurationAllowed else { return }
        reset()
        reload()
    }

    private func reload() {
        defer { checkRotation() }
        do {
            let approved = confirmation.read()
            try store.recoverConfirmedChange(approved: approved)
            profiles = try store.loadAll()
            lastError = nil
            guard !profiles.isEmpty else { stopServer(); return }
            try store.requireApprovedRevision(approved, profiles: profiles)
            guard profiles.contains(where: \.enabled) else { stopServer(); return }
            guard server == nil else { return }
            let socket = try store.bindSocketURL()
            let server = SecretsServer(socketURL: socket,
                                       expectedCLI: Bundle.main.bundleURL.appending(path: "Contents/MacOS/tw")) { [weak self] request, peer in
                guard let self else { return }
                await self.handle(request, peer: peer)
            }
            try server.start()
            self.server = server
            try store.publishSocket(socket.path)
        } catch {
            // Missing settings are normal on first run; other failures appear in Secrets.
            lastError = error.localizedDescription
            stopServer()
        }
    }

    private func stopServer() {
        server?.stop()
        server = nil
        store.unpublishSocket()
    }

    func reset() {
        gate.cancel()
        if let unlockingID { model?.cancelAccessUnlock(id: unlockingID) }
        grants.reset()
        refreshWork?.cancel()
        complete(nil)
    }

    func vaultWillLock() {
        reset()
        model?.keyRotation = nil
        endRotation()
    }

    private func currentSetup(_ request: SecretsRunRequest, peer: SecretsPeer) -> Bool {
        guard gate.allows(request.nonce), peer.isConnected,
              let catalog = try? store.loadAll(),
              let saved = catalog.first(where: { $0.name == request.profile.name }), saved.enabled, saved == request.profile,
              (try? saved.revision()) == request.revision else { return false }
        return (try? store.requireApprovedRevision(confirmation.read(), profiles: catalog)) != nil
    }

    private func current(_ request: SecretsRunRequest, peer: SecretsPeer) -> Bool {
        currentSetup(request, peer: peer) && request.profile.bindings.allSatisfy { model?.session(for: $0.accountID) != nil }
    }

    /// Before reading a single item, name the saved tool and its launcher and ask only for accounts it needs.
    /// The same request deadline covers unlock, refresh, review and delivery.
    private func unlockIfNeeded(_ request: SecretsRunRequest, peer: SecretsPeer, accountIDs: [String],
                                deadline: ContinuousClock.Instant) async throws -> (caller: SecretsCallerIdentity?, authenticated: Bool)? {
        guard let model, accountIDs.allSatisfy({ id in model.accounts.contains { $0.id == id } }) else {
            throw SecretsFailure(String(localized: "A selected key is missing or unavailable. Edit this tool in Secrets and select the key again."))
        }
        guard accountIDs.contains(where: { !model.isUnlocked($0) }) else { return nil }
        let cancelled = SecretsFailure(String(localized: "The launch was denied, cancelled, or expired. No command was started."))
        try await Task.detached(priority: .userInitiated) { try request.launch.verify(request.profile) }.value
        let caller = try peer.caller()
        let count = request.profile.bindings.count
        let apiKeys = request.profile.bindings.allSatisfy { $0.field == .hidden(APIKeyTemplate.keyField) }
        let keys = apiKeys ? (count == 1 ? String(localized: "1 key") : String(localized: "\(count) keys")) : String(localized: "Credentials")
        let launcher = caller.map { Self.display($0.label) } ?? String(localized: "Launcher not verified")
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            ContinuousClock.now < deadline && self?.currentSetup(request, peer: peer) == true
        }
        var authenticated = false
        unlockingID = request.nonce
        defer { unlockingID = nil }
        for id in accountIDs where !model.isUnlocked(id) {
            guard isCurrent() else { throw cancelled }
            let result = await model.requestAccessUnlock(id: request.nonce, accountID: id, title: request.profile.title,
                subtitle: launcher + " · " + keys, deadline: deadline, allowNotch: apiKeys && caller != nil && count == 1,
                isCurrent: isCurrent)
            guard result != .cancelled, model.isUnlocked(id), isCurrent() else { throw cancelled }
            authenticated = result == .authenticated
        }
        guard isCurrent() else { throw cancelled }
        return (caller, authenticated)
    }

    private func item(for binding: SecretsBinding) throws -> VaultItem {
        guard let model, let session = model.session(for: binding.accountID) else {
            throw SecretsFailure(String(localized: "Unlock the selected key's account in Triwarden, then try again."))
        }
        let matches = session.items.filter { $0.id == binding.itemID && !$0.isDeleted && !$0.isArchived && $0.isSupported }
        guard matches.count == 1 else {
            throw SecretsFailure(String(localized: "A selected key is missing or unavailable. Edit this tool in Secrets and select the key again."))
        }
        guard !matches[0].reprompt else {
            throw SecretsFailure(String(localized: "This item requires an additional master-password prompt, which tw run does not yet support. Use a dedicated API credential item with an appropriate policy."))
        }
        return matches[0]
    }

    private func handle(_ request: SecretsRunRequest, peer: SecretsPeer) async {
        func failure(_ message: String) -> SecretsRunResponse { .init(nonce: request.nonce, revision: request.revision, error: message) }
        do {
            try peer.validate()
            try request.profile.validate()
            let catalog = try store.loadAll()
            guard let saved = catalog.first(where: { $0.name == request.profile.name }), saved.enabled, saved == request.profile,
                  try saved.revision() == request.revision else {
                peer.reply(failure("The tool setup changed or is paused. Review it in Secrets and run its saved command again."))
                return
            }
            try store.requireApprovedRevision(confirmation.read(), profiles: catalog)
            try gate.begin(request.nonce)
        } catch { peer.reply(failure(error.localizedDescription)); return }
        defer { gate.finish(request.nonce); complete(nil) }
        let deadline = ContinuousClock.now.advanced(by: Self.approvalTimeout)
        do {
            let accountIDs = Set(request.profile.bindings.map(\.accountID)).sorted()
            let unlock = try await unlockIfNeeded(request, peer: peer, accountIDs: accountIDs, deadline: deadline)
            let watcher = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, let self else { return }
                    if ContinuousClock.now >= deadline || !self.current(request, peer: peer) {
                        self.reset(); return
                    }
                }
            }
            defer { watcher.cancel() }
            let sessions = try accountIDs.map { accountID in
                guard let session = model?.session(for: accountID) else {
                    throw SecretsFailure(String(localized: "Unlock every selected key's account in Triwarden, then try again."))
                }
                return session
            }
            // Online required: no silent cache fallback for the initial slice.
            let refresh = Task {
                for session in sessions { try Task.checkCancellation(); try await session.refresh() }
            }
            refreshWork = refresh
            defer { refreshWork = nil }
            do { try await refresh.value }
            catch { throw SecretsFailure(String(localized: "Couldn't refresh the vault online. No credential was supplied; check the account connection and try again.")) }
            guard ContinuousClock.now < deadline, current(request, peer: peer),
                  sessions.allSatisfy({ model?.session(for: $0.id) === $0 }) else {
                throw SecretsFailure(String(localized: "The request was cancelled, the account locked, or the profile changed."))
            }
            let selected = try request.profile.bindings.map { try item(for: $0) }
            try request.launch.verify(request.profile)
            let caller = try peer.caller()
            if let unlock, unlock.caller != caller {
                throw SecretsFailure(String(localized: "The calling process changed during approval. Run the command again."))
            }
            let fingerprint = try credentialFingerprint(selected, profile: request.profile)
            grants.retain(revision: request.revision, credentialFingerprint: fingerprint, launch: request.launch, tool: request.profile.name)
            let binding = caller.map {
                SecretsGrantBinding(caller: $0, helper: peer.executable.path, revision: request.revision,
                                    credentialFingerprint: fingerprint, launch: request.launch, tool: request.profile.name)
            }
            let cached = unlock == nil ? binding.flatMap { grants.allowed($0) } : nil
            let choice: SecretsGrantDuration?
            if let cached { choice = cached }
            else {
                let credentials = zip(request.profile.bindings, selected).map { binding, item in
                    let account = sessions.first { $0.id == binding.accountID }!.account
                    return Prompt.Credential(name: Self.display(item.name), account: Self.display(account.email + " · " + account.serverSummary),
                                             source: .init(field: binding.field, isAPIKey: item.isAPIKey), variable: binding.variable)
                }
                choice = await requestApproval(Prompt(request: request, credential: credentials[0].name, account: credentials[0].account,
                                                       helper: peer.executable.path, deadline: deadline, caller: caller, credentials: credentials,
                                                       authenticatedOnUnlock: unlock?.authenticated == true))
            }
            guard let choice, ContinuousClock.now < deadline, current(request, peer: peer) else {
                throw SecretsFailure(String(localized: "The launch was denied, cancelled, or expired. No command was started."))
            }
            try peer.validate()
            let latest = try request.profile.bindings.map { try item(for: $0) }
            guard try credentialFingerprint(latest, profile: request.profile) == fingerprint else {
                throw SecretsFailure(String(localized: "The credential changed during approval. Run again to review the current item."))
            }
            let values = try resolvedValues(latest, profile: request.profile)
            try request.launch.verify(request.profile)
            guard try peer.caller() == caller else { throw SecretsFailure(String(localized: "The calling process changed during approval. Run the command again.")) }
            // Cached authorization must still be live at delivery, even if refresh/checks crossed its deadline.
            if let cached, let binding, grants.allowed(binding) != cached {
                throw SecretsFailure(String(localized: "Temporary access expired. Run the command again to approve it."))
            }
            guard current(request, peer: peer), ContinuousClock.now < deadline,
                  cached == nil || binding.map({ grants.allowed($0) == cached }) == true else {
                throw SecretsFailure(String(localized: "The launch was cancelled or temporary access expired before delivery."))
            }
            // Background restarts must not keep an idle vault unlocked indefinitely.
            if cached == nil { model?.noteActivity() }
            // Main actor: lock/reset cannot run between this check and the nonblocking send.
            if peer.reply(.init(nonce: request.nonce, revision: request.revision, values: values)) {
                if cached == nil, let binding { grants.grant(choice, for: binding) }
                checkRotation()
                rotation?.recordDelivery(of: request.profile, revision: request.revision)
                #if DEBUG
                lastDeliveryDuration = choice
                #endif
            } else { reset() }
        } catch {
            gate.cancel()
            grants.reset()
            peer.reply(failure(error.localizedDescription))
        }
    }

    private func requestApproval(_ prompt: Prompt) async -> SecretsGrantDuration? {
        pending = prompt
        return await withCheckedContinuation { continuation in
            answer = continuation
            presentApproval()
        }
    }

    /// This request is never saved or sent over the server. A practice run shares
    /// the normal approval gate and macOS authentication, but never reads or grants access.
    func runPractice() async throws {
        let unavailable = SecretsFailure(String(localized: "The practice tool couldn't start. Reinstall the signed app and try again."))
        let cancelled = SecretsFailure(String(localized: "Practice cancelled. You can try again."))
        let request: SecretsRunRequest
        do {
            request = try await Task.detached(priority: .userInitiated) {
                guard let helper = TerminalHelperInstallation.practiceHelper() else { throw unavailable }
                let profile = SecretsProfile(name: "practice", accountID: "sample", itemID: "sample",
                    field: .hidden("api-key"), variable: PracticeTool.variable, executable: helper.path,
                    arguments: [PracticeTool.argument], directory: helper.deletingLastPathComponent().path,
                    displayName: String(localized: "Practice tool"))
                return try SecretsRunRequest(profile: profile, revision: profile.revision(), launch: .capture(profile))
            }.value
        } catch { throw unavailable }

        guard !Task.isCancelled, model?.isUnlocked == true else { throw cancelled }
        do { try gate.begin(request.nonce) }
        catch {
            throw SecretsFailure(gate.isCoolingDown ? String(localized: "Try again in 10 seconds.")
                : String(localized: "Finish the current approval before starting a practice run."))
        }
        defer { gate.finish(request.nonce) }
        let deadline = ContinuousClock.now.advanced(by: Self.approvalTimeout)
        let prompt = Prompt(request: request, credential: String(localized: "Triwarden practice key"),
                            account: String(localized: "Setup Guide"), helper: request.profile.executable,
                            deadline: deadline, isPractice: true)
        let timeout = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            cancelPractice(request.nonce)
        }
        defer { timeout.cancel() }
        let choice = await withTaskCancellationHandler {
            await requestApproval(prompt)
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelPractice(request.nonce) }
        }
        guard choice == .once, !Task.isCancelled, gate.allows(request.nonce),
              ContinuousClock.now < deadline, model?.isUnlocked == true else { throw cancelled }

        let check = Process()
        check.executableURL = URL(fileURLWithPath: request.launch.executable.path)
        check.currentDirectoryURL = URL(fileURLWithPath: request.launch.directory)
        check.arguments = request.profile.arguments
        check.environment = try PracticeTool.environment()
        check.standardInput = FileHandle.nullDevice
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        do {
            try request.launch.verify(request.profile)
            try check.run()
        } catch { throw unavailable }
        defer { if check.isRunning { check.terminate() } }
        let finishBy = ContinuousClock.now.advanced(by: .seconds(5))
        while check.isRunning, ContinuousClock.now < finishBy {
            try await Task.sleep(for: .milliseconds(40))
        }
        guard !check.isRunning, check.terminationReason == .exit, check.terminationStatus == 0 else {
            throw SecretsFailure(String(localized: "The practice tool didn't receive the sample key. Try again."))
        }
    }

    private func cancelPractice(_ nonce: UUID) {
        guard pending?.isPractice == true, pending?.request.nonce == nonce else { return }
        complete(nil)
    }

    func deny() {
        if pending?.isPractice == true { complete(nil) }
        else { reset() }
    }

    func allow(_ duration: SecretsGrantDuration, for id: UUID) {
        guard let prompt = pending, prompt.request.nonce == id, !authenticating, gate.allows(id) else { return }
        guard ContinuousClock.now < prompt.deadline else { deny(); return }
        guard duration == .once || prompt.caller != nil else { return }
        if prompt.confirmedByUnlock(duration) { complete(duration); return }
        authenticating = true
        let context = LAContext()
        authentication = context
        context.localizedCancelTitle = String(localized: "Deny")
        let reason: String
        switch duration {
        case .once:
            reason = prompt.isPractice ? String(localized: "let the built-in tool check a sample key once")
                : String(localized: "provide the selected credentials to the saved development command once")
        case .tenMinutes: reason = String(localized: "allow the saved development command to use the selected credentials for 10 minutes")
        case .untilLock: reason = String(localized: "allow the saved development command to use the selected credentials until Triwarden locks")
        }
        Task { [weak self] in
            let allowed = (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
                localizedReason: reason)) == true
            guard let self, self.pending?.request.nonce == prompt.request.nonce else { return }
            if allowed && self.gate.allows(prompt.request.nonce) { self.complete(duration) }
            else { self.deny() }
        }
    }

    private func complete(_ duration: SecretsGrantDuration?) {
        model?.notch?.clearRequest(.tool)
        windowRequested = false
        authentication?.invalidate(); authentication = nil
        authenticating = false
        pending = nil
        panel?.orderOut(nil)
        let continuation = answer; answer = nil
        continuation?.resume(returning: duration)
    }

    private func resolvedValues(_ items: [VaultItem], profile: SecretsProfile) throws -> [String: String] {
        guard items.count == profile.bindings.count else { throw SecretsFailure(String(localized: "A selected credential is unavailable.")) }
        var values: [String: String] = [:]
        for (binding, item) in zip(profile.bindings, items) {
            values[binding.variable] = try binding.field.resolve(password: item.password,
                fields: item.customFields.map { SecretField(name: $0.name, value: $0.value, hidden: $0.kind == .hidden) })
        }
        _ = try LaunchPolicy.environment(parent: [:], values: values)
        return values
    }

    private func credentialFingerprint(_ items: [VaultItem], profile: SecretsProfile) throws -> String {
        let values = try resolvedValues(items, profile: profile)
        let scope = zip(profile.bindings, items).map { binding, item in
            [binding.variable, item.name, String(describing: item.revised), values[binding.variable]!]
        }
        let data = try JSONEncoder().encode(scope)
        return HMAC<SHA256>.authenticationCode(for: data, using: fingerprintKey).map { String(format: "%02x", $0) }.joined()
    }

    @ObservationIgnored private var windowRequested = false

    /// A password or custom field needs the full card, even for a single verified request.
    private func presentApproval() {
        guard let prompt = pending, !windowRequested, prompt.request.profile.bindings.count == 1,
              ToolCredentialSource.allowsCompactApproval(prompt.credentials.map(\.source), verifiedLauncher: prompt.caller != nil),
              let notch = model?.notchForApprovals else { showPanel(); return }
        let profile = prompt.request.profile, id = prompt.request.nonce
        notch.present(NotchRequest(id: id, kind: .tool, symbol: ToolGlyph.symbol(profile), title: profile.title,
            subtitle: String(localized: "wants \(prompt.credentials.first?.name ?? prompt.credential)"),
            detail: [ToolLaunchesPane.abbreviated(prompt.request.launch.directory),
                     (model?.sessions.count ?? 0) > 1 ? prompt.credentials.first?.account ?? prompt.account : nil]
                .compactMap { $0 }.joined(separator: " · "),
            deadline: Date.now.addingTimeInterval(NotchStatusController.seconds(ContinuousClock.now.duration(to: prompt.deadline)))) { [weak self] choice in
                guard let self, pending?.request.nonce == id else { return }
                switch choice {
                case .deny: deny()
                case .once, .tenMinutes, .untilLock:
                    model?.notch?.markBusy(id)
                    allow(choice == .once ? .once : choice == .tenMinutes ? .tenMinutes : .untilLock, for: id)
                case .review:
                    windowRequested = true
                    model?.notch?.clearRequest(.tool)
                    showPanel()
                }
            })
    }

    private func showPanel() {
        let practice = pending?.isPractice == true
        if panel == nil || panelIsPractice != practice {
            let minimum: CGFloat = practice ? SecretsApprovalView.practiceHeight : 520
            let height = practice ? minimum : min(720, max(minimum, (NSScreen.main?.visibleFrame.height ?? 800) - 80))
            let panel = SecretsAccessPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: height),
                                styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = String(localized: "Approve credential access")
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.contentMinSize = NSSize(width: 540, height: minimum)
            panel.isReleasedWhenClosed = false
            panel.isFloatingPanel = true
            panel.level = .floating
            // The requester may keep focus; activation is cooperative and isn't guaranteed to succeed.
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            panel.delegate = self
            panel.contentView = NSHostingView(rootView: SecretsApprovalPanelContent(controller: self))
            self.panel = panel
            panelIsPractice = practice
        }
        panel?.center()
        panel?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { deny() }

    static func display(_ value: String) -> String {
        String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format }.prefix(512))
    }
}

private final class SecretsAccessPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

extension SecretsController {
    /// Pin the exact choice for the lifetime of this unlock, even for an item without
    /// a server revision. No vault value or reusable digest enters the sheet or disk.
    struct RotationKey: Equatable {
        let reference: KeyRotation.Reference
        fileprivate let version: HMAC<SHA256>.MAC
    }

    private func rotationItem(_ reference: KeyRotation.Reference) throws -> VaultItem {
        let key = try item(for: .init(accountID: reference.account, itemID: reference.item,
                                      field: .hidden(APIKeyTemplate.keyField), variable: "API_KEY"))
        guard key.isAPIKey else { throw KeyRotation.changed }
        return key
    }

    func rotationKey(_ reference: KeyRotation.Reference) throws -> RotationKey {
        let key = try rotationItem(reference)
        guard let field = key.customFields.first(where: { $0.name == APIKeyTemplate.keyField }) else {
            throw KeyRotation.changed
        }
        let data = try JSONEncoder().encode([key.name, String(describing: key.revised), field.value])
        return RotationKey(reference: reference, version: HMAC<SHA256>.authenticationCode(for: data, using: fingerprintKey))
    }

    func endRotation() {
        rotation = nil
        rotationKeys = []
    }

    func checkRotation() {
        guard let rotation else { return }
        if lastError != nil || !rotation.isCurrent(in: profiles) ||
            !rotationKeys.allSatisfy({ (try? rotationKey($0.reference)) == $0 }) {
            endRotation()
        }
    }

    private func approvedTools() throws -> [SecretsProfile] {
        guard configurationAllowed else { throw KeyRotation.changed }
        guard lastError == nil else {
            throw SecretsFailure(String(localized: "Review the saved tools in Secrets before changing their keys."))
        }
        let existing = try store.loadAll()
        // Even a single affected tool must match its previously approved setup.
        do { try store.requireApprovedRevision(confirmation.read(), profiles: existing) }
        catch { throw SecretsFailure(String(localized: "Review the saved tools in Secrets before changing their keys.")) }
        return existing
    }

    func rotate(_ review: KeyRotation, from source: RotationKey, to replacement: RotationKey) throws {
        let existing = try approvedTools()
        guard source.reference == review.source, try rotationKey(review.source) == source,
              try rotationKey(replacement.reference) == replacement else { throw KeyRotation.changed }
        try KeyRotation.validate(source: rotationItem(review.source), replacement: rotationItem(replacement.reference))
        let updates = try review.replacing(with: replacement.reference, in: existing)
        let progress = KeyRotation.Progress(source: review.source, replacement: replacement.reference, tools: updates)
        try applyRotation(updates, basedOn: existing, progress: progress, keys: [source, replacement])
    }

    func resumeRotatedTool(_ id: String) throws {
        let existing = try approvedTools()
        checkRotation()
        guard var updated = rotation, updated.isCurrent(in: existing) else { throw KeyRotation.changed }
        let tool = try updated.resume(id)
        try applyRotation([tool], basedOn: existing, progress: updated, keys: rotationKeys)
    }

    private func applyRotation(_ updates: [SecretsProfile], basedOn existing: [SecretsProfile],
                               progress: KeyRotation.Progress, keys: [RotationKey]) throws {
        // Check every binding and the combined size limit before changing any settings.
        for tool in updates {
            do { _ = try resolvedValues(tool.bindings.map { try item(for: $0) }, profile: tool) }
            catch { throw SecretsFailure(tool.title + " · " + error.localizedDescription) }
        }
        reset()
        do {
            let revision = try store.replace(updates, basedOn: existing) { [confirmation] in try confirmation.write($0) }
            reload()
            guard lastError == nil, try SecretsProfileStore.revision(of: profiles) == revision,
                  progress.isCurrent(in: profiles) else { throw KeyRotation.changed }
        } catch {
            endRotation()
            reload()
            throw SecretsFailure(String(localized: "Couldn't apply the changes. Check the saved tools and try again."))
        }
        rotationKeys = keys
        rotation = progress
    }

    func useReferenceFile(_ value: Bool, forRotatedTool tool: SecretsProfile) throws {
        checkRotation()
        guard var current = rotation else { throw KeyRotation.changed }
        try current.useReferenceFile(value, for: tool)
        rotation = current
    }

    func exportRotatedReferences(_ tool: SecretsProfile, rotationID: UUID, to url: URL, write: (Data) throws -> Void) throws {
        checkRotation()
        guard var current = rotation, current.id == rotationID,
              try current.isCurrent(in: approvedTools()) else { throw KeyRotation.changed }
        try current.exportReferences(for: tool, to: url, write: write)
        rotation = current
    }

    func confirmRotatedTool(_ id: String, working: Bool) throws {
        checkRotation()
        guard let current = rotation, try current.isCurrent(in: approvedTools()) else { throw KeyRotation.changed }
        rotation?.setConfirmed(working, for: id)
    }
}
