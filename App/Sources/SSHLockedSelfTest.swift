#if DEBUG
import AppKit
import SSHAgent
import SwiftUI
import TriCrypto
import VaultwardenAPI

/// Issue #251, offline: a git-style signature while the vault is locked. Real `ssh-add` and `ssh-keygen` talk to the
/// production agent service over a temporary socket. The signing checks simulate an external unlock,
/// then the same panel exercises offline password and PIN unlock against isolated accounts.
@MainActor
enum SSHLockedSelfTest {
    static func runIfRequested() {
        guard CommandLine.arguments.contains("--selftest-ssh-locked") else { return }
        AccountStore.namespace = "SSHLockedSelfTest-" + UUID().uuidString
        AutoFillIdentities.isEnabled = false
        let application = NSApplication.shared
        Task { exit(await run() == 0 ? 0 : 1) }
        application.run()
    }

    private static func run() async -> Int {
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            print(ok ? "PASS" : "FAIL", label)
            if !ok { failures += 1 }
        }
        do { try SecretsSelfTest.checkUnlockPolicy(check) }
        catch { check(false, error.localizedDescription) }
        // Signed builds are sandboxed: only the App Group container is writable (and short enough for a socket path).
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AccountStore.appGroup)
            ?? URL(fileURLWithPath: "/tmp")
        let root = base.appending(path: "tl-\(getpid())")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let socket = root.appending(path: "a.sock")
        let env = ["SSH_AUTH_SOCK": socket.path]

        let pair = SSHKeyPair.generateEd25519(comment: "selftest")
        var key = VaultItem(id: "ssh-1", accountId: "acct", kind: .sshKey, name: "GitHub signing",
                            username: nil, host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        key.properties = ["privateKey": pair.privateKey, "publicKey": pair.publicKey]
        let otherPair = SSHKeyPair.generateEd25519(comment: "other")
        var otherKey = VaultItem(id: "ssh-2", accountId: "other", kind: .sshKey, name: "Other signing",
                                 username: nil, host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        otherKey.properties = ["privateKey": otherPair.privateKey, "publicKey": otherPair.publicKey]

        let model = AppModel()
        model.setPreviewAccounts(["acct", "other"].map { id in
            SavedAccount(id: id, email: "\(id)@example.com", serverKind: "selfHosted",
                         serverURL: "https://vault.example.com", kdf: .pbkdf2(iterations: 600_000), protectedUserKey: "")
        })
        let agent = SSHAgentService(model: model, logURL: root.appending(path: "log.json"), allowlistURL: root.appending(path: "allow.json"))
        model.useSSHAgentForSelfTest(agent)
        var mainWindowOpens = 0
        model.openMainWindowAction = { mainWindowOpens += 1 }
        func unlock() { model.items = [key, otherKey]; model.previewUnlocked = true; model.phase = .vault }
        func lock() { agent.reset(); model.items = []; model.previewUnlocked = false; model.phase = .locked }

        unlock()
        agent.start(at: socket)
        check(agent.isRunning, "agent starts on an isolated socket")
        let pubBody = String(pair.publicKey.split(separator: " ")[1])
        let unlockedList = await Snapshot.tool("ssh-add", ["-L"], env: env)
        check(unlockedList.status == 0 && unlockedList.output.contains(pubBody), "unlocked: ssh-add lists the key")
        lock()

        // 1. Listing while locked: the remembered public key, nothing private.
        let lockedList = await Snapshot.tool("ssh-add", ["-L"], env: env)
        check(lockedList.status == 0 && lockedList.output.contains(pubBody), "locked: ssh-add still lists the public key")
        let cacheFile = SSHAgentService.publicKeysURL(for: socket)
        let cached = (try? String(contentsOf: cacheFile, encoding: .utf8)) ?? ""
        check(!cached.isEmpty && !cached.contains("PRIVATE KEY") && !cached.contains(String(pair.privateKey.prefix(60).suffix(20))),
              "remembered keys file holds no private key material")

        let pubFile = root.appending(path: "key.pub")
        try? Data((pair.publicKey + "\n").utf8).write(to: pubFile)
        let otherFile = root.appending(path: "other.pub")
        try? Data((otherPair.publicKey + "\n").utf8).write(to: otherFile)
        let signers = root.appending(path: "signers")
        try? Data("alex \(pair.publicKey)\n".utf8).write(to: signers)
        let message = Data("tree 1234\nauthor alex\n\nsigned while locked\n".utf8)
        func sign(_ file: URL = pubFile) -> Task<(status: Int32, output: String), Never> {
            Task { await Snapshot.tool("ssh-keygen", ["-Y", "sign", "-n", "git", "-f", file.path, "-q"], env: env, stdin: message) }
        }
        func waitFor(_ what: String, _ condition: () -> Bool) async -> Bool {
            for _ in 0..<100 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
            print("  (timed out waiting for \(what))")
            return false
        }

        func showingUnlock() -> Bool {
            guard let request = agent.unlockRequest else { return false }
            return model.accessUnlock.pendingID == request.id
        }

        // 2. Sign while locked → compact unlock → approval (no second Touch ID) → signature.
        let first = sign()
        check(await waitFor("unlock panel", showingUnlock), "locked sign request waits in the access panel")
        let unlockPanel = model.accessUnlock.panel
        check(unlockPanel?.isVisible == true && unlockPanel?.styleMask.contains(.nonactivatingPanel) == true &&
              unlockPanel?.canBecomeMain == false && unlockPanel?.hidesOnDeactivate == false,
              "unlock uses a visible nonactivating panel")
        let unlockID = agent.unlockRequest?.id
        agent.reveal()
        check(agent.unlockRequest?.accountID == "acct" && model.accessUnlock.pendingID == unlockID && mainWindowOpens == 0,
              "revealing the request keeps the same panel and leaves the vault window hidden")
        check(agent.unlockRequest?.keyName == "GitHub signing" && agent.unlockRequest?.via == "ssh-keygen",
              "unlock screen names the key and the tool")
        if let request = agent.unlockRequest { renderBanner(request) }
        let other = await sign(otherFile).value
        check(other.status != 0 && agent.unlockRequest?.waiting == 1 && model.accessUnlock.pendingID == unlockID,
              "a second account cannot join or replace the displayed unlock")
        let second = sign()
        check(await waitFor("second waiter") { agent.unlockRequest?.waiting == 2 }, "a second signature joins the same wait")
        check(model.accessUnlock.pendingID == unlockID && agent.pending == nil, "one unlock, no approval before unlocking")
        unlock()
        check(await waitFor("approval card") { agent.pending != nil }, "after unlock the usual approval appears")
        check(model.accessUnlock.pendingID == nil && unlockPanel?.isVisible == false && mainWindowOpens == 0,
              "unlock panel gives way to approval without opening the vault window")
        check(agent.pending?.confirmedByUnlock == true, "approval knows the unlock already confirmed the owner")
        if let pending = agent.pending { renderCard(pending) }
        if let id = agent.pending?.id { agent.choose(.allow(.once), promptID: id) }
        let signed = await first.value
        let joined = await second.value
        check(signed.status == 0, "the waiting git signature completes after Allow Once (no second Touch ID)")
        check(joined.status == 0, "the joined signature completes too")
        let sigFile = root.appending(path: "sig")
        try? Data(signed.output.utf8).write(to: sigFile)
        let verified = await Snapshot.tool("ssh-keygen", ["-Y", "verify", "-n", "git", "-I", "alex", "-f", signers.path, "-s", sigFile.path],
                                           stdin: message)
        check(verified.status == 0, "the signature verifies against the public key")
        check(agent.unlockRequest == nil, "the unlock line goes away once unlocked")
        check(agent.accessLog.events.first?.outcome == .allowedOnce || agent.accessLog.events.first?.outcome == .reusedTrust,
              "history records the allowed signature")

        agent.accountWillLock("other")
        check(!agent.activeTrusts.isEmpty, "locking another account preserves this key's temporary trust")
        agent.accountWillLock("acct")
        check(agent.activeTrusts.isEmpty, "locking this account ends temporary trust even if a different account stays open")

        // 3. Cancel in the panel refuses the signature and is recorded.
        lock()
        let cancelled = sign()
        check(await waitFor("unlock request", showingUnlock), "locked again: request waits")
        if let unlockID { model.cancelAccessUnlock(id: unlockID) }
        check(showingUnlock(), "a late cancellation from the previous request cannot dismiss this one")
        if let request = agent.unlockRequest { model.cancelAccessUnlock(id: request.id) }
        let refused = await cancelled.value
        check(refused.status != 0, "Cancel refuses the signature")
        check(agent.unlockRequest == nil && agent.accessLog.events.first?.outcome == .denied, "Cancel is recorded as denied")

        // 4. A lock or reset must dismiss the panel and refuse the request, even if the vault then opens immediately.
        let interrupted = sign()
        check(await waitFor("unlock before reset", showingUnlock), "next request opens a fresh panel")
        agent.reset()
        unlock()
        check(await interrupted.value.status != 0 && agent.pending == nil, "reset refuses a waiting signature")
        check(model.accessUnlock.pendingID == nil && agent.unlockRequest == nil && mainWindowOpens == 0,
              "reset closes the unlock panel without bringing the vault forward")

        // 5. Always Allow still asks for Touch ID: not exercised here (it would prompt). Turning the agent off forgets keys.
        lock()
        agent.stop()
        check(!FileManager.default.fileExists(atPath: cacheFile.path), "turning the agent off removes the remembered public keys")
        await AccessUnlockPresentationTest.check(model: model, check: check)
        do { try await checkOfflineUnlock(model, check: check) }
        catch { check(false, "offline unlock fixture: \(error.localizedDescription)") }
        check(mainWindowOpens == 0, "offline unlock leaves the vault window hidden")
        print("SSH locked self-test: \(failures) failure(s)")
        return failures
    }

    private static func checkOfflineUnlock(_ model: AppModel, check: (Bool, String) -> Void) async throws {
        guard AccountStore.namespace.hasPrefix("SSHLockedSelfTest-") else { throw CocoaError(.fileWriteNoPermission) }
        let folder = AccountStore.storageBase.appending(path: AccountStore.namespace)
        defer { try? FileManager.default.removeItem(at: folder) }
        // No server environment, so opening an account never attempts to read a refresh token.
        var target = SavedAccount(id: UUID().uuidString, email: "target@example.com", serverKind: "selfHosted",
                                  serverURL: "https://[", kdf: .pbkdf2(iterations: 600_000), protectedUserKey: "")
        guard target.environment == nil else { throw URLError(.badURL) }
        let key = try SymmetricKeyPair(combined: Data((0..<64).map(UInt8.init)))
        target.protectedUserKey = try MasterPasswordChange(email: target.email, newPassword: "fixture",
                                                           kdf: target.kdf, userKey: key).protectedUserKey
        var other = target
        other.id = UUID().uuidString
        other.email = "other@example.com"
        try AccountStore.saveForLogin(other)
        try AccountStore.saveForLogin(target)
        model.setPreviewAccounts([other, target])
        let accountID = target.id
        func request(_ duration: Duration) async -> AccessUnlockResult {
            await model.requestAccessUnlock(id: UUID(), accountID: accountID, title: "Terminal", subtitle: "Git",
                                            deadline: .now.advanced(by: duration), allowNotch: false) { true }
        }
        let expired = await request(.milliseconds(150))
        check(expired == .cancelled && model.accessUnlock.pending == nil && model.sessions.isEmpty,
              "an expired prompt closes without opening an account")

        enum Attempt { case cancel, password, pin }
        for attempt in [Attempt.cancel, .password, .pin] {
            let pin = attempt == .pin
            if pin { try AccountStore.enablePIN("2468", userKey: key, persistent: true, accountID) }
            let waiting = Task { await request(.seconds(10)) }
            defer { waiting.cancel() }
            for _ in 0..<100 where model.accessUnlock.pending == nil { try await Task.sleep(for: .milliseconds(20)) }
            guard let prompt = model.accessUnlock.pending, prompt.accountID == accountID else {
                check(false, "unlock must ask for the key's account, even when another is selected")
                return
            }
            if attempt == .cancel {
                model.accessUnlock.panel?.performClose(nil)
                _ = await prompt.submit("fixture", pin: false)
                check(await waiting.value == .cancelled && model.sessions.isEmpty, "closing rejects a late password submission")
                continue
            }
            let wrong = await prompt.submit("9999", pin: pin)
            check(wrong != nil && model.accessUnlock.pending === prompt && model.sessions.isEmpty,
                  "wrong \(attempt) keeps the same request open for retry")
            let error = await prompt.submit(pin ? "2468" : "fixture", pin: pin)
            let result = await waiting.value
            check(error == nil && result == .unlocked && model.sessions.map(\.id) == [accountID] && model.accessUnlock.pending == nil,
                  "correct \(attempt) opens only the requested account without device authentication proof")
            model.lock()
        }
    }

    private static var outDir: URL {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TRIWARDEN_SNAPSHOT_DIR"] ?? NSTemporaryDirectory())
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func renderBanner(_ request: SSHUnlockRequest) {
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            Snapshot.render(SSHUnlockBanner(request: request) {}.padding(20).frame(width: 520)
                                .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light),
                            size: CGSize(width: 520, height: 90), appearance: appearance,
                            to: outDir.appending(path: "ssh-unlock-banner-\(name).png"))
        }
    }

    private static func renderCard(_ prompt: SSHPrompt) {
        Snapshot.render(SSHApprovalView(prompt: prompt, deadline: .now.advanced(by: .seconds(52)), pendingCount: 1,
                                        leadsWithUntilLock: false, choose: { _ in }),
                        size: CGSize(width: 560, height: 660), appearance: .aqua,
                        to: outDir.appending(path: "ssh-approval-after-unlock.png"))
    }
}

/// Part of --selftest-ssh-locked. Use only its isolated account and process-local preferences.
@MainActor
enum AccessUnlockPresentationTest {
    static func check(model: AppModel, check: (Bool, String) -> Void) async {
        guard let account = model.accounts.first, !model.isUnlocked else {
            check(false, "presentation test requires a locked sample account")
            return
        }
        let defaults = UserDefaults.standard
        let original = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        func setDomain(_ domain: [String: Any]) {
            defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            defaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        }
        defer { setDomain(original) }
        setDomain(original.merging([Pref.approvalStyle: "notch"]) { _, new in new })
        model.enableNotchForSelfTest()
        let id = UUID()
        let result = Task {
            await model.requestAccessUnlock(id: id, accountID: account.id, title: "Terminal",
                subtitle: String(localized: "wants to sign with \("GitHub development")"), deadline: .now.advanced(by: .seconds(20)),
                allowNotch: true, isCurrent: { true })
        }
        try? await Task.sleep(for: .milliseconds(400))
        check(model.notch?.revealUnlock(id: id) == true && model.accessUnlock.panel == nil,
              "notch handles a locked request without a vault or approval window")
        if let prompt = model.accessUnlock.pending, let directory = ProcessInfo.processInfo.environment["TRIWARDEN_SNAPSHOT_DIR"] {
            let state = NotchStatusState()
            state.present = true
            state.expanded = true
            state.request = NotchRequest(id: id, kind: .unlock, symbol: "lock.fill", title: prompt.title,
                subtitle: prompt.subtitle, detail: prompt.accountLabel, deadline: .now.addingTimeInterval(45), unlock: prompt) { _ in }
            let folder = URL(fileURLWithPath: directory)
            Snapshot.render(NotchStatusView(state: state), size: CGSize(width: 480, height: 280), appearance: .aqua,
                            to: folder.appending(path: "access-unlock-notch.png"))
            Snapshot.render(AccessUnlockCard(prompt: prompt), size: CGSize(width: 428, height: 212), appearance: .aqua,
                            to: folder.appending(path: "access-unlock-window.png"))
        }
        setDomain(original.merging([Pref.approvalStyle: "window"]) { _, new in new })
        try? await Task.sleep(for: .milliseconds(300))
        check(model.notch?.revealUnlock(id: id) == false && model.accessUnlock.panel?.isVisible == true &&
              model.accessUnlock.pendingID == id, "changing presentation moves the same request into a small window")
        model.accessUnlock.panel?.performClose(nil)
        check(model.accessUnlock.pendingID == nil, "the window close button dismisses the pending unlock")
        if model.accessUnlock.pendingID != nil { model.cancelAccessUnlock(id: id) }
        let outcome = await result.value
        check(outcome == .cancelled && model.accessUnlock.pendingID == nil && !model.isUnlocked,
              "closing compact unlock leaves the account locked")
    }
}
#endif
