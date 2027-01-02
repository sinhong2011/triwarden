#if DEBUG
import AppKit
import TriCrypto
import Foundation
import VaultwardenAPI

/// `--selftest-cloud us|eu` — the self-test against the official Bitwarden cloud, run by a person from
/// their own terminal (`make selftest-cloud`). The account comes from BITWARDEN_ACCOUNT / BITWARDEN_PASSWORD
/// in the environment, never from arguments; emailed device codes and 2FA codes are read from the terminal.
/// Use an empty account made for testing: items are created and deleted.
@MainActor
enum CloudSelfTest {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest-cloud") else { return }
        let region = i + 1 < args.count ? args[i + 1] : "us"
        let env = ProcessInfo.processInfo.environment
        guard let email = env["BITWARDEN_ACCOUNT"], let password = env["BITWARDEN_PASSWORD"], !email.isEmpty, !password.isEmpty else {
            print("Set BITWARDEN_ACCOUNT and BITWARDEN_PASSWORD (e.g. in .env, used by `make selftest-cloud`).")
            exit(64)
        }
        if args.contains("--import-merge") {
            guard region == "us" || region == "eu" else { exit(64) }
            AccountStore.namespace = "CloudImport-" + UUID().uuidString
            AutoFillIdentities.isEnabled = false
            Task {
                let success = await runImport(region: region, email: email, password: password)
                exit(success ? 0 : 1)
            }
            return
        }
        AccountStore.namespace = "SelfTestCloud"
        AutoFillIdentities.isEnabled = false
        Task {
            var failures = 0
            func check(_ ok: Bool, _ what: String) { print(ok ? "PASS" : "FAIL", what); if !ok { failures += 1 } }
            func ask(_ prompt: String) async -> String {
                print(prompt, terminator: " ")
                fflush(stdout)
                return await Task.detached { readLine() ?? "" }.value.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let model = AppModel()
            for account in model.accounts { model.logOut(account.id) }
            model.serverKind = region == "eu" ? .bitwardenEU : .bitwardenUS
            model.email = email
            print("Logging in to \(model.serverKind == .bitwardenEU ? "bitwarden.eu" : "bitwarden.com")…")
            await model.login(password: password)
            if model.phase.id == AppModel.Phase.deviceVerification.id {
                await model.login(password: password, code: await ask("Bitwarden emailed a verification code. Enter it:"))
            }
            if model.phase.id == AppModel.Phase.twoFactor(providers: []).id {
                await model.login(password: password, code: await ask("Two-step login code from your authenticator app:"))
            }
            check(model.isUnlocked, "login, key derivation and sync \(model.errorMessage ?? "")")
            guard model.isUnlocked, let accountId = model.sessions.first?.id else {
                print("SELFTEST FAILED (cannot continue without a session)")
                exit(1)
            }
            print("  vault has \(model.items.count) item(s), \(model.folders.count) folder(s)")

            // Items
            let tag = "triwarden-selftest-\(Int(Date().timeIntervalSince1970))"
            let created = await model.createItem(.login, edit: CipherEdit(name: tag, username: "test", password: "pw-1",
                                                                         totp: "JBSWY3DPEHPK3PXP", uri: "https://example.com"))
            var item = model.items.first { $0.name == tag }
            check(created && item?.totp != nil && item?.host == "example.com", "create login (TOTP, website)")
            if let id = item?.id {
                let edited = await model.updateItem(id, edit: CipherEdit(password: "pw-2"))
                item = model.items.first { $0.id == id }
                check(edited && item?.password == "pw-2" && item?.username == "test", "edit keeps untouched fields")
                if let it = item { await model.toggleFavorite(it) }
                check(model.items.first { $0.id == id }?.favorite == true, "favorite")
                if let it = model.items.first(where: { $0.id == id }) { await model.trash(it) }
                check(model.items.first { $0.id == id }?.isDeleted == true, "move to Trash")
                if let it = model.items.first(where: { $0.id == id }) { await model.restore(it) }
                check(model.items.first { $0.id == id }?.isDeleted == false, "restore")
            }
            var card = CipherEdit(name: tag + "-card")
            card.properties = ["cardholderName": "Test", "number": "4111111111111111", "code": "123"]
            card.customFields = [CustomField(name: "PIN", value: "0000", kind: .hidden)]
            _ = await model.createItem(.card, edit: card)
            let cardItem = model.items.first { $0.name == tag + "-card" }
            check(cardItem?.properties["number"] == "4111111111111111" && cardItem?.customFields.count == 1, "card with custom field")

            // Passkey stored on a login.
            let hash = Data(repeating: 1, count: 32)
            if let reg = try? Passkey.register(rpId: "example.com", userName: "test", userHandle: Data("t".utf8), clientDataHash: hash) {
                var edit = CipherEdit(name: tag + "-passkey", username: "test", uri: "https://example.com")
                edit.passkey = reg.credential
                _ = await model.createItem(.login, edit: edit)
                let pk = model.items.first { $0.name == tag + "-passkey" }?.passkeys.first
                check(pk.flatMap { try? Passkey.assert($0, clientDataHash: hash) }?.credentialID == reg.credentialID, "passkey saved and signs")
            }
            // Passkey added to a login you already have, as AutoFill's "Save to" does, and still there after a sync.
            _ = await model.createItem(.login, edit: CipherEdit(name: tag + "-existing", username: "test", password: "pw-1",
                                                                uri: "https://www.example.org"))
            if let existing = model.items.first(where: { $0.name == tag + "-existing" }),
               let reg = try? Passkey.register(rpId: "example.org", userName: "test", userHandle: Data("u".utf8), clientDataHash: hash) {
                var edit = CipherEdit()
                edit.passkey = reg.credential
                let updated = await model.updateItem(existing.id, edit: edit)
                try? await model.refresh()
                let after = model.items.first { $0.id == existing.id }
                check(updated && after?.password == "pw-1"
                      && after?.passkeys.first.flatMap { try? Passkey.assert($0, clientDataHash: hash) }?.credentialID == reg.credentialID,
                      "passkey added to an existing login")
            }

            // Folder
            let folderID = await model.createFolder(name: tag, accountId: accountId)
            check(folderID != nil && model.folders.contains { $0.name == tag }, "create folder")
            if let folderID { await model.deleteFolder(folderID) }

            // Send
            let sent = await model.createSend(SendDraft(name: tag, content: .text("hello", hidden: false),
                                                        deletionDate: .now.addingTimeInterval(3_600)), accountId: accountId)
            let send = model.sends.first { $0.name == tag }
            check(sent && send != nil, "Send: create")
            if let send { await model.deleteSend(send) }

            // Attachment (needs Premium on the cloud).
            if let note = model.items.first(where: { $0.name == tag }) {
                let file = FileManager.default.temporaryDirectory.appending(path: "\(tag).txt")
                try? Data("attachment".utf8).write(to: file)
                let attached = await model.addAttachments([file], to: note)
                try? FileManager.default.removeItem(at: file)
                if attached, let a = model.items.first(where: { $0.id == note.id })?.attachments.first {
                    await model.previewAttachment(a, of: note)
                    check(model.previewURL.flatMap { try? Data(contentsOf: $0) } == Data("attachment".utf8), "attachment upload + download")
                } else {
                    print("SKIP attachment (\(model.toast ?? "not available") — free accounts can't add attachments)")
                }
            }

            // Clean up everything we made.
            for it in model.items where it.name.hasPrefix(tag) { await model.deleteForever(it) }
            check(!model.items.contains { $0.name.hasPrefix(tag) }, "clean up test items")

            // Lock, offline unlock, resume with refresh token.
            model.lock()
            await model.unlock(password: password, accountId: accountId)
            check(model.isUnlocked, "offline unlock with the master password")
            try? await model.refresh()
            check(model.errorMessage == nil, "re-sync with the stored session")
            model.logOut(accountId)
            check(AccountStore.load(accountId) == nil && AccountStore.refreshToken(accountId) == nil, "log out erases account and token")
            for rejection in AppModel.serverRejections { check(false, rejection) }

            print(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
            exit(failures == 0 ? 0 : 1)
        }
    }
}

/// Opt-in integration test against the configured Bitwarden test account.
/// Use the native session and encrypted import paths without saving a login,
/// a refresh token or any decrypted fields in the user's app profile.
private extension CloudSelfTest {
    static func verificationCode(device: Bool) throws -> String {
        print(device ? "VERIFY DEVICE" : "VERIFY AUTHENTICATOR")
        fflush(stdout)
        let alert = NSAlert()
        alert.messageText = "Bitwarden · Triwarden import test"
        alert.informativeText = device ? "Enter the verification code emailed by Bitwarden." :
            "Enter the two-step login code from your authenticator."
        let input = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn, !input.stringValue.isEmpty else { throw CancellationError() }
        return input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func signIn(_ client: VaultClient, email: String, password: String) async throws -> VaultClient.LoginResult {
        do { return try await client.loginDetailed(email: email, password: password) }
        catch APIError.newDeviceVerificationRequired {
            let code = try verificationCode(device: true)
            return try await client.loginDetailed(email: email, password: password, newDeviceOTP: code)
        } catch APIError.twoFactorRequired(let providers) where providers.contains("0") {
            let code = try verificationCode(device: false)
            return try await client.loginDetailed(email: email, password: password, twoFactor: ("0", code))
        }
    }

    static func runImport(region: String, email: String, password: String) async -> Bool {
        let directory = AccountStore.storageBase.appending(path: AccountStore.namespace)
        defer { try? FileManager.default.removeItem(at: directory) }
        let http = URLSession(configuration: .ephemeral)
        defer { http.invalidateAndCancel() }
        let client = VaultClient(environment: region == "eu" ? .bitwardenEU : .bitwardenUS,
                                 deviceIdentifier: Connection.deviceIdentifier, session: http)
        var stage = "cloud sign-in"
        do {
            let login = try await signIn(client, email: email, password: password)
            let account = SavedAccount(id: UUID().uuidString, email: email,
                                       serverKind: region == "eu" ? "bitwardenEU" : "bitwardenUS", serverURL: "",
                                       kdf: login.kdf, passwordSalt: login.salt, protectedUserKey: login.protectedUserKey)
            let session = AccountSession(account: account, userKey: login.userKey, client: client,
                                         makeClient: { _ in client }, makeSession: { http })
            defer { session.close() }
            stage = "initial sync"
            try await session.refresh()
            print("PASS cloud login and encrypted sync")
            return await exerciseImport(session)
        } catch APIError.captchaRequired { print("FAIL cloud sign-in requires a CAPTCHA") }
        catch APIError.twoFactorRequired { print("FAIL cloud sign-in requires another second factor") }
        catch APIError.http(let status, _) { print("FAIL \(stage), HTTP \(status)") }
        catch is CancellationError { print("CANCELLED \(stage)") }
        catch { print("FAIL \(stage)") }
        return false
    }

    static func exerciseImport(_ session: AccountSession) async -> Bool {
        let tag = "triwarden-import-" + UUID().uuidString.lowercased()
        let copy = tag + "-copy"
        let host = tag + ".invalid"
        let site = "https://" + host, extra = site + "/login"
        let initial = Set(session.items.map(\.id))
        func owned(_ item: VaultItem) -> Bool {
            !initial.contains(item.id) && item.accountId == session.id && item.organizationId == nil &&
                item.kind == .login && [tag, copy].contains(item.name) && item.username == tag && item.host == host
        }
        struct CheckFailed: Error {}
        var success = false
        var stage = "create isolated login"
        do {
            let id = try await session.create(.login, edit: CipherEdit(name: tag, notes: "Vault side", username: tag,
                                                                      password: "first-only", uri: site))
            try await session.reloadSavedItem(id)
            guard let saved = session.items.first(where: { $0.id == id && owned($0) }) else { throw CheckFailed() }
            stage = "import permissions"
            guard session.canCompareImport(saved), session.canMergeImport(saved) else { throw CheckFailed() }
            print("PASS created and verified dedicated test login")
            let csv = CSV.write([["name", "url", "username", "password", "note"],
                                 [tag + "-file", extra, tag, "file-only", "File side"],
                                 [tag, site, tag, "first-only", "Vault side"],
                                 [copy, site, tag, "copy-only", "Copy side"]])
            stage = "preview and conflict detection"
            let file = try session.previewImport(Data(csv.utf8), password: nil)
            var review = ImportReview(preview: file, existing: session.items, accountID: session.id, organizationID: nil,
                                      generation: session.comparisonGeneration)
            let rows = review.comparison.rows
            guard rows.count == 3, rows.allSatisfy({ $0.existingID == id }), rows[1].match == .identical,
                  review.merge(rows[0], picks: [:], in: file, saved: saved, folders: session.folders, verified: false),
                  review.pending == [0], review.readyItems(in: file, accepting: nil) == nil else { throw CheckFailed() }
            print("PASS unresolved password stops a mixed import")
            stage = "prepare reviewed update and separate copy"
            guard review.merge(rows[0], picks: [.name: .left, .password: .right, .notes: .both, .websites: .both],
                               in: file, saved: saved, folders: session.folders, verified: false),
                  let edits = review.updates(in: file, existing: session.items, folders: session.folders,
                                             generation: session.comparisonGeneration),
                  edits.count == 1, edits[0].saved.id == id,
                  let adds = review.readyItems(in: file, accepting: nil), adds.map(\.name) == [copy] else { throw CheckFailed() }
            let add = try session.prepareImport(adds, folders: file.folders, organizationId: nil)
            stage = "deliver import"
            let outcome = try await ImportReview.deliver(updates: edits.count, additions: adds.count, isCurrent: { true }) {
                await ImportMergeSave.run(edits, in: session, organizationID: nil, isCurrent: { true })
            } add: { try await add() }
            guard outcome == .done(synced: true) else {
                print("FAIL import result: \(outcome)")
                if let read = session.items.first(where: { $0.id == id && owned($0) }) {
                    let checks = [
                        ("verification", edits[0].verifies(read)),
                        ("access", session.canMergeImport(read)),
                        ("revision", read.revised != nil && read.revised != saved.revised),
                        ("created", read.created == saved.created),
                        ("password", read.password == "file-only"),
                        ("notes", read.notes == "Vault side\n\nFile side"),
                        ("sites", read.websites == [site, extra]),
                        ("rules", read.uriMatches == (edits[0].edit.uriMatches ?? saved.uriMatches)),
                        ("history", read.passwordHistory.map(\.password) == ["first-only"]),
                        ("history date", read.passwordRevised != nil && read.passwordRevised == read.passwordHistory.first?.date),
                    ]
                    for (field, matches) in checks where !matches { print("FAIL readback: \(field)") }
                    if read.websites != [site, extra] {
                        print("FAIL site counts: \(edits[0].edit.uris?.count ?? 0) planned, \(read.websites.count) saved, original \(read.websites.contains(site)), added \(read.websites.contains(extra))")
                    }
                }
                throw CheckFailed()
            }
            stage = "independent sync and readback"
            try await session.refresh()
            let items = session.items.filter(owned)
            guard items.count == 2, let merged = items.first(where: { $0.id == id }),
                  merged.name == tag, merged.password == "file-only", merged.notes == "Vault side\n\nFile side",
                  merged.websites == [site, extra], merged.passwordHistory.map(\.password) == ["first-only"],
                  let separate = items.first(where: { $0.name == copy }), separate.password == "copy-only",
                  separate.notes == "Copy side", !merged.isDeleted, !separate.isDeleted else { throw CheckFailed() }
            print("PASS one update, one copy, one skip, original ID, combined notes, websites and password history")
            stage = "duplicate review"
            guard let pair = DuplicateReview(merged, separate, generation: session.comparisonGeneration, session: session),
                  let plan = pair.proposal(.init(updateRight: false, choices: [.name: .left, .password: .left, .notes: .both]))?.ready
            else { throw CheckFailed() }
            stage = "duplicate permissions"
            guard session.canMergeLogin(merged), session.canMergeLogin(separate) else { throw CheckFailed() }
            stage = "duplicate write"
            let receipt = await DuplicateSave.save(plan, in: session, isCurrent: { true })
            switch receipt {
            case .verified: break
            case .changed: stage = "duplicate changed"; throw CheckFailed()
            case .unavailable: stage = "duplicate unavailable"; throw CheckFailed()
            case .unconfirmed: stage = "duplicate unconfirmed"; throw CheckFailed()
            case .failed: throw CheckFailed()
            case .unverified: stage = "duplicate readback"; throw CheckFailed()
            }
            stage = "independent duplicate readback"
            try await session.refresh()
            guard session.items.contains(where: { $0.id == id && $0.notes == "Vault side\n\nFile side\n\nCopy side" && $0.websites == [site, extra] }),
                  session.items.contains(where: { $0.id == separate.id && !$0.isDeleted }) else { throw CheckFailed() }
            print("PASS Watchtower merge and separate copy preserved")
            success = true
        } catch APIError.http(let status, _) { print("FAIL \(stage), HTTP \(status)") }
        catch { print("FAIL \(stage)") }

        // Recover a just-created copy even when the import response was lost.
        // Never clean by prefix, account-wide counts, or a name alone.
        do {
            try await session.refresh()
            for item in session.items.filter(owned) { try await session.deleteForever(item.id) }
            try await session.refresh()
            guard !session.items.contains(where: owned) else { throw CheckFailed() }
            print("PASS test records removed and cleanup verified by sync")
        } catch {
            print("FAIL check test records named \(tag) and \(copy)")
            return false
        }
        return success
    }
}
#endif
