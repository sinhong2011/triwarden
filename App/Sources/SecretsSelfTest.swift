#if DEBUG
import AppKit
import Foundation
import SecretsAgent
import SwiftUI

/// Actual Data Protection Keychain and native controller configuration checks.
/// Every file and Keychain service is isolated; this never opens or migrates a real credential.
@MainActor
enum SecretsSelfTest {
    private static var practice: Bool { CommandLine.arguments.contains("--selftest-practice") }

    static func prepareModelIfRequested() {
        guard practice || CommandLine.arguments.contains("--selftest-secrets") || SecretsOnlineSelfTest.requested else { return }
        AccountStore.namespace = "SecretsSelfTest-" + UUID().uuidString
        AutoFillIdentities.isEnabled = false
    }

    static func runIfRequested() {
        guard practice || CommandLine.arguments.contains("--selftest-secrets") else { return }
        guard AccountStore.namespace.hasPrefix("SecretsSelfTest-") else {
            print("FAIL account storage must be isolated before AppModel construction")
            exit(1)
        }
        Task {
            if practice { exit(await checkPractice()) }
            let identifier = UUID().uuidString
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("SecretsSelfTest-" + identifier)
            let confirmation = SecretsProfileConfirmation(service: "io.github.sinhong2011.triwarden.secrets.selftest." + identifier)
            let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AccountStore.appGroup)
                ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let accounts = base.appendingPathComponent(AccountStore.namespace)
            var failures = await runChecks(root: root, accounts: accounts, confirmation: confirmation)
            // runChecks must return normally so its cleanup runs before process termination.
            if !FileManager.default.fileExists(atPath: root.path),
               !FileManager.default.fileExists(atPath: accounts.path), confirmation.read() == nil {
                print("PASS isolated files and Keychain record cleaned before process exit")
            } else {
                print("FAIL self-test cleanup")
                failures += 1
            }
            print("Secrets native self-test: \(failures) failure(s)")
            exit(failures == 0 ? 0 : 1)
        }
    }

    /// No real account, server, or authentication. Verify the bundled recipient separately,
    /// then exercise the guide through its actual approval window up to denial and cancellation.
    private static func checkPractice() async -> Int32 {
        var failures = 0
        func check(_ value: Bool, _ label: String) {
            print(value ? "PASS" : "FAIL", label)
            if !value { failures += 1 }
        }
        do {
            guard let helper = TerminalHelperInstallation.practiceHelper() else {
                throw SecretsFailure("Could not verify the bundled practice helper.")
            }
            let practice = try PracticeTool.environment()
            let cases: [(String, [String: String], [String], Int32)] = [
                ("dummy key", practice, [], 0),
                ("missing key", [:], [], 1),
                ("incorrect key", [PracticeTool.variable: "wrong-test-value"], [], 1),
                ("extra argument", practice, ["status"], 64)
            ]
            for (scenario, environment, extra, expected) in cases {
                let probe = Process(), output = Pipe()
                probe.executableURL = helper
                probe.arguments = [PracticeTool.argument] + extra
                probe.environment = environment
                probe.standardOutput = output
                probe.standardError = output
                try probe.run()
                let printed = output.fileHandleForReading.readDataToEndOfFile()
                probe.waitUntilExit()
                check(probe.terminationReason == .exit && probe.terminationStatus == expected && printed.isEmpty,
                      "practice helper returns only the expected exit status for \(scenario)")
            }

            let model = AppModel()
            model.previewUnlocked = true
            model.phase = .vault
            let controller = model.secrets!
            for cancel in [false, true] {
                let trial = Task { try await controller.runPractice() }
                let deadline = ContinuousClock.now.advanced(by: .seconds(15))
                while controller.pending == nil && .now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard let prompt = controller.pending else {
                    trial.cancel()
                    throw SecretsFailure("Practice never reached approval.")
                }
                check(prompt.isPractice && prompt.caller == nil && prompt.request.profile.variable == PracticeTool.variable
                      && prompt.request.profile.arguments == [PracticeTool.argument] && prompt.request.profile.executable == helper.path,
                      "only the built-in tool can receive the sample once")
                if !cancel, let path = ProcessInfo.processInfo.environment["TRIWARDEN_SNAPSHOT_DIR"] {
                    for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                        Snapshot.render(SecretsApprovalView(prompt: prompt, deny: {}, allow: { _ in })
                            .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light),
                            size: CGSize(width: 600, height: SecretsApprovalView.practiceHeight), appearance: appearance,
                            to: URL(fileURLWithPath: path).appendingPathComponent("practice-" + name + ".png"))
                    }
                }
                if cancel { trial.cancel() } else { controller.deny() }
                do { try await trial.value; check(false, "practice unexpectedly succeeded") }
                catch {
                    check(controller.pending == nil && !controller.authenticating && controller.activeGrantCount == 0
                          && controller.profiles.isEmpty && model.items.isEmpty,
                          cancel ? "closing the guide cancels only the exercise" : "denying practice leaves no access or saved data")
                }
            }
        } catch { check(false, error.localizedDescription) }
        return failures == 0 ? 0 : 1
    }

    /// Run these approval rules on ad-hoc builds too, with no Keychain access.
    static func checkUnlockPolicy(_ check: (Bool, String) -> Void) throws {
        let scope = UUID().uuidString
        let profile = SecretsProfile(name: "canary", accountID: scope, itemID: "sample", field: .hidden("api-key"),
                                     variable: "API_KEY", executable: "/usr/bin/true", arguments: [], directory: "/tmp")
        let caller = SecretsCallerIdentity(pid: 42, uid: 501, startedSeconds: 1, startedMicros: 2,
                                           codeHash: Data([3]), path: "/bin/zsh")
        func approval(_ profile: SecretsProfile) throws -> SecretsController.Prompt {
            let request = try SecretsRunRequest(profile: profile, revision: profile.revision(), launch: .capture(profile))
            return .init(request: request, credential: "sample", account: "test", helper: "tw",
                         deadline: .now.advanced(by: .seconds(15)), caller: caller)
        }
        var prompt = try approval(profile)
        check(!prompt.confirmedByUnlock(.once), "an ordinary unlock still requires the macOS owner check")
        prompt.authenticatedOnUnlock = true
        check(prompt.confirmedByUnlock(.once) && !prompt.confirmedByUnlock(.tenMinutes) && !prompt.confirmedByUnlock(.untilLock),
              "an owner check for this launch applies only to Allow Once")
        var practice = prompt
        practice.isPractice = true
        check(!practice.confirmedByUnlock(.once), "practice still requires its own owner check")
        prompt.caller = nil
        var multiple = profile
        multiple.additionalBindings = [.init(accountID: scope, itemID: "other", field: .password, variable: "OTHER_KEY")]
        var multi = try approval(multiple)
        multi.authenticatedOnUnlock = true
        check(!prompt.confirmedByUnlock(.once) && !multi.confirmedByUnlock(.once),
              "unknown launchers and multi-key requests still require a separate owner check")
    }

    /// Real bundled CLI and socket, with an intentionally empty account and no stored credential or biometrics.
    private static func checkLockedRun(confirmation: SecretsProfileConfirmation, check: (Bool, String) -> Void) async throws {
        let scope = UUID().uuidString
        let root = SecretsProfileStore.shared.directory.deletingLastPathComponent().appending(path: "S" + scope.prefix(8))
        guard mkdir(root.path, 0o700) == 0 else { throw SecretsFailure("Couldn't create an isolated tool folder.") }
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(scope.utf8).write(to: root.appending(path: "test-id"))
        let store = SecretsProfileStore(directory: root.appending(path: "p"))
        let model = AppModel(secretsFactory: { SecretsController(model: $0, store: store, confirmation: confirmation) })
        model.setPreviewAccounts([SavedAccount(id: scope, email: "test@example.com", serverKind: "selfHosted",
            serverURL: "https://vault.example.com", kdf: .pbkdf2(iterations: 600_000), protectedUserKey: "")])
        model.phase = .locked
        var mainWindowOpens = 0
        model.openMainWindowAction = { mainWindowOpens += 1 }
        let controller = model.secrets!
        let profile = SecretsProfile(name: "canary", accountID: scope, itemID: "sample", field: .hidden("api-key"),
                                     variable: "API_KEY", executable: "/usr/bin/true", arguments: [], directory: root.path)
        try controller.save(profile)
        defer { try? controller.remove(profile.name) }
        if let error = controller.lastError { throw SecretsFailure(error) }

        let child = Process()
        child.executableURL = Bundle.main.bundleURL.appending(path: "Contents/MacOS/tw")
        child.arguments = ["--selftest-secrets-run", scope]
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let startBy = ContinuousClock.now.advanced(by: .seconds(15))
        while child.isRunning, model.accessUnlock.pendingID == nil, .now < startBy {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let id = model.accessUnlock.pendingID else { throw SecretsFailure("The locked launch did not request unlock.") }
        controller.allow(.once, for: id)
        check(controller.pending == nil && !controller.authenticating && mainWindowOpens == 0 && child.isRunning,
              "locked launch waits for unlock without opening the main window or offering approval")
        child.terminate()
        let finishBy = ContinuousClock.now.advanced(by: .seconds(5))
        while (child.isRunning || controller.unlockingID != nil), .now < finishBy {
            try await Task.sleep(for: .milliseconds(50))
        }
        check(!child.isRunning && child.terminationStatus != 0 && model.accessUnlock.pendingID == nil &&
              controller.unlockingID == nil && controller.pending == nil && controller.activeGrantCount == 0 &&
              !model.isUnlocked && mainWindowOpens == 0, "disconnect dismisses tool unlock without granting access")
    }

    private static func runChecks(root: URL, accounts: URL, confirmation: SecretsProfileConfirmation) async -> Int {
        var failures = 0
        func check(_ value: Bool, _ label: String) {
            print(value ? "PASS" : "FAIL", label)
            if !value { failures += 1 }
        }
        let store = SecretsProfileStore(directory: root.appendingPathComponent("profile"))
        defer {
            try? confirmation.delete()
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: accounts)
        }
        do {
            let model = AppModel()
            check(model.accounts.isEmpty && AccountStore.namespace.hasPrefix("SecretsSelfTest-"), "initial account access uses an isolated empty namespace")
            let original = SecretsProfile(name: "selftest", accountID: "synthetic", itemID: "synthetic",
                field: .hidden("api-key"), variable: "API_KEY", executable: "/usr/bin/true", arguments: [], directory: "/tmp", enabled: false)
            check(confirmation.read() == nil, "isolated Keychain service starts empty")
            let native = SecretsController(model: model, store: store, confirmation: confirmation)
            try native.save(original)
            check(try store.load() == original, "native save writes only the isolated profile")
            check(confirmation.read() == (try original.revision()), "native save pins the exact revision in Data Protection Keychain")
            check(native.profiles == [original] && native.lastError == nil, "native configuration reload succeeds")
            let cli = Process()
            cli.executableURL = Bundle.main.bundleURL.appending(path: "Contents/MacOS/tw")
            cli.arguments = ["--selftest-secrets-keychain", confirmation.service]
            cli.standardOutput = FileHandle.nullDevice
            cli.standardError = FileHandle.nullDevice
            try cli.run()
            cli.waitUntilExit()
            check(cli.terminationStatus == 0, "bundled CLI cannot read or overwrite the App's existing profile confirmation")
            check(confirmation.read() == (try original.revision()), "CLI denial leaves the protected revision unchanged")

            for (scope, message) in [("../Secrets", "Expected a self-test UUID."),
                                      (UUID().uuidString, "The isolated self-test marker is missing.")] {
                let probe = Process(), errors = Pipe()
                probe.executableURL = cli.executableURL
                probe.arguments = ["--selftest-secrets-run", scope]
                probe.standardOutput = FileHandle.nullDevice
                probe.standardError = errors
                try probe.run(); probe.waitUntilExit()
                let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                check(probe.terminationStatus == 64 && text.contains(message), "CLI diagnostic rejects unowned scope: " + message)
            }

            let reopened = SecretsController(model: model, store: store, confirmation: confirmation)
            check(reopened.profiles == [original], "new controller retains the saved account, item and field")
            var changed = original
            changed.arguments = ["changed"]
            try store.save(changed)
            do { try changed.requireApprovedRevision(confirmation.read()); check(false, "external edit rejected") }
            catch { check(true, "external edit rejected by protected revision pin") }

            changed.enabled = true
            try store.save(changed)
            let tampered = SecretsController(model: model, store: store, confirmation: confirmation)
            check(tampered.lastError != nil && !FileManager.default.fileExists(atPath: store.socketURL.path),
                  "unconfirmed enabled profile cannot start the native server")
            changed.enabled = false
            try native.save(changed)
            check(confirmation.read() == (try changed.revision()), "native resave updates the same Keychain record")

            var other = original; other.name = "second-tool"
            other.additionalBindings = [.init(accountID: "synthetic", itemID: "second-key", field: .hidden("api-key"), variable: "SECOND_KEY")]
            try native.save(other)
            check(try store.loadAll().count == 2 && store.load(named: changed.name) == changed,
                  "saving another tool preserves the first and its exact binding")
            check(confirmation.read() == (try store.revision()), "Keychain pin covers the complete tool catalog")
            var editedOutside = other; editedOutside.arguments = ["unreviewed"]
            try store.save(editedOutside)
            do { try native.save(changed); check(false, "saving one tool must not approve external changes to another") }
            catch { check(confirmation.read() != (try store.revision()), "unreviewed changes to another tool are never repinned") }
            try store.save(other)
            try native.remove(other.name)
            check(try store.load() == changed && native.profiles.count == 1, "removing one setup preserves the other tool")

            let disabled = SecretsController(model: model, start: false, store: store, confirmation: confirmation)
            do { try disabled.save(original); check(false, "demo cannot save") }
            catch { check(try store.load() == changed, "disabled/demo controller cannot modify the profile") }

            let denied = SecretsProfileConfirmation(service: confirmation.service + ".denied",
                accessGroup: "INVALID.io.github.triwarden.secrets.selftest")
            do { try denied.write("synthetic-revision"); check(false, "unauthorized group rejected") }
            catch { check(denied.read() == nil, "invalid Keychain access group fails closed without fallback") }

            try confirmation.delete()
            check(confirmation.read() == nil, "isolated Keychain record is deleted")
            do { try changed.requireApprovedRevision(confirmation.read()); check(false, "missing pin rejected") }
            catch { check(true, "missing confirmation fails closed") }
            try checkUnlockPolicy(check)
            try await checkLockedRun(confirmation: confirmation, check: check)
        } catch {
            check(false, "native secrets self-test: \(error.localizedDescription)")
        }
        return failures
    }
}
#endif
