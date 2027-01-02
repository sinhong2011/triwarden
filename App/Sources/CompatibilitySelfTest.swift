#if DEBUG
import AppKit
import AuthenticationServices
import Foundation
import os
import TriCrypto
import VaultwardenAPI

/// Synthetic, offline checks of the shared decoder, the app's mutation boundaries and the menu bar's phase.
@MainActor
enum CompatibilitySelfTest {
    static func runIfRequested() {
        guard CommandLine.arguments.contains("--selftest-compatibility") else { return }
        AccountStore.namespace = "CompatibilitySelfTest"
        AutoFillIdentities.isEnabled = false
        Task {
            var failures = 0
            func check(_ ok: Bool, _ label: String) {
                print(ok ? "PASS" : "FAIL", label)
                if !ok { failures += 1 }
            }
            do {
                let key = try SymmetricKeyPair(combined: Data((0..<64).map(UInt8.init)))
                func enc(_ value: String) throws -> String {
                    try EncString.encrypt(Data(value.utf8), with: key).description
                }
                let blobSync = try JSONSerialization.data(withJSONObject: [
                    "profile": ["id": "user", "email": "user@example.com", "key": ""],
                    "ciphers": [["id": "blob", "type": 1, "name": NSNull(), "data": #"{"format_version":1}"#,
                                 "login": ["password": try enc("not usable")]]] as [[String: Any]]
                ] as [String: Any])
                let blobVault = try VaultDecoder.decode(blobSync, userKey: key)
                check(blobVault.items.first?.kind == .unsupported && blobVault.items.first?.password == nil
                      && blobVault.rawCiphers["blob"] != nil, "opaque sync item stays read-only and out of credentials")
                let sealedBlob = try DataEnvelope.sealBlob(.map([
                    (.text("version"), .text("1")),
                    (.text("content"), .map([
                        (.text("name"), .text("Sealed EU Login")),
                        (.text("notes"), .text("V2 note")),
                        (.text("typeData"), .map([
                            (.text("type"), .text("login")),
                            (.text("username"), .text("eu@example.com")),
                            (.text("password"), .text("s3cr3t")),
                            (.text("uris"), .array([.map([(.text("uri"), .text("https://eu.example.com")), (.text("match"), .null)])])),
                        ])),
                    ])),
                ]), wrappingKey: key)
                let sealedSync = try JSONSerialization.data(withJSONObject: [
                    "profile": ["id": "user", "email": "user@example.com", "key": ""],
                    "ciphers": [["id": "sealed-1", "type": 1, "name": NSNull(), "data": sealedBlob, "favorite": false]] as [[String: Any]]
                ] as [String: Any])
                let sealedVault = try VaultDecoder.decode(sealedSync, userKey: key)
                let sealedItem = sealedVault.items.first
                check(sealedItem?.kind == .login && sealedItem?.name == "Sealed EU Login"
                      && sealedItem?.username == "eu@example.com" && sealedItem?.password == "s3cr3t"
                      && sealedItem?.host == "eu.example.com" && sealedItem?.notes == "V2 note",
                      "V2 sealed cipher blob decodes into a readable login item")
                let editedRaw = try CipherEditor.updatedCipher(raw: sealedVault.rawCiphers["sealed-1"]!,
                                                               edit: CipherEdit(name: "Sealed EU Login 2", password: "new-secret"),
                                                               key: key)
                let editedCipher = try JSONSerialization.jsonObject(with: editedRaw) as! [String: Any]
                let editedSync = try JSONSerialization.data(withJSONObject: [
                    "profile": ["id": "user", "email": "user@example.com", "key": ""],
                    "ciphers": [editedCipher]
                ] as [String: Any])
                let editedItem = try VaultDecoder.decode(editedSync, userKey: key).items.first
                check(editedCipher["name"] is NSNull && editedItem?.name == "Sealed EU Login 2"
                      && editedItem?.password == "new-secret" && editedItem?.passwordHistory.first?.password == "s3cr3t",
                      "editing a V2 sealed cipher re-seals data and keeps history")
                let sendMaterial = try SendCrypto.newKeyMaterial()
                let sendKey = try SendCrypto.key(from: sendMaterial)
                let itemSendBlob = try CipherBlob(kind: .login, edit: CipherEdit(name: "Shared Item", username: "bob", password: "pw")).seal(key: sendKey)
                let itemSendSync = try JSONSerialization.data(withJSONObject: [
                    "profile": ["id": "user", "email": "user@example.com", "key": ""],
                    "ciphers": [] as [Any],
                    "sends": [[
                        "id": "send-item-1", "accessId": "acc1", "type": 2,
                        "name": try EncString.encrypt(Data("Shared Item".utf8), with: sendKey).description,
                        "key": try EncString.encryptBytes(sendMaterial, with: key).description,
                        "data": ["encryptionVersion": 1, "data": itemSendBlob],
                    ] as [String: Any]]
                ] as [String: Any])
                let decodedSend = try VaultDecoder.decode(itemSendSync, userKey: key).sends.first
                check(decodedSend?.kind == .item && decodedSend?.itemFields.contains { $0.value == "bob" } == true
                      && decodedSend?.itemFields.contains { $0.secret && $0.value == "pw" } == true,
                      "Item Send unseals its V2 cipher blob into readable fields")
                let ordered = ["a", "b", "c", "d"].map { VaultItem.Reference(accountID: "work", itemID: $0) }
                let multi = Set(ordered.prefix(3))
                check(VaultItemDrag.itemIDs(dragging: ordered[1], multiSelection: multi, ordered: ordered) == Array(ordered.prefix(3))
                      && VaultItemDrag.count(dragging: ordered[1], multiSelection: multi) == 3,
                      "dragging a multi-selected item carries all selected items in list order")
                check(VaultItemDrag.itemIDs(dragging: ordered[3], multiSelection: multi, ordered: ordered) == [ordered[3]]
                      && VaultItemDrag.count(dragging: ordered[3], multiSelection: multi) == 1,
                      "dragging an unselected item carries only that item")
                let preset = APIKeyTemplate.fields
                check(preset.contains { $0.name == APIKeyTemplate.environmentField && $0.kind == .text && $0.value == "API_KEY" },
                      "new API keys include an explicit default variable")
                var apiEdit = CipherEdit(name: "Synthetic API key")
                apiEdit.customFields = [CustomField(name: APIKeyTemplate.keyField, value: "triwarden-test-only", kind: .hidden),
                                        CustomField(name: APIKeyTemplate.serviceField, value: "Anthropic", kind: .text),
                                        CustomField(name: APIKeyTemplate.environmentField, value: "MY_APP_TOKEN", kind: .text)]
                let apiData = try CipherEditor.newCipher(kind: .secureNote, edit: apiEdit, key: key)
                var apiCipher = try JSONSerialization.jsonObject(with: apiData) as! [String: Any]
                apiCipher["id"] = "api-key-synthetic"
                check(apiCipher["type"] as? Int == 2 && !String(decoding: apiData, as: UTF8.self).contains("triwarden-test-only"),
                      "API key preset uses an encrypted standard Secure Note")
                let apiSync = try JSONSerialization.data(withJSONObject: ["profile": ["id": "synthetic", "email": "test@example.com", "key": ""], "ciphers": [apiCipher]])
                let apiItem = try VaultDecoder.decode(apiSync, userKey: key, accountId: "synthetic").items[0]
                check(apiItem.isAPIKey && apiItem.apiKeyVariable == "MY_APP_TOKEN" && apiItem.fields.contains { $0.secret && $0.value == "triwarden-test-only" },
                      "API key round-trip preserves a custom variable instead of replacing it with the service suggestion")
                var legacyAPI = apiItem
                legacyAPI.customFields.removeAll { $0.name == APIKeyTemplate.environmentField }
                check(legacyAPI.apiKeyVariable == "ANTHROPIC_API_KEY", "older API keys retain their service-based variable fallback")
                var duplicateAPI = apiItem
                duplicateAPI.customFields.append(CustomField(name: APIKeyTemplate.keyField, value: "other", kind: .hidden))
                check(!duplicateAPI.isAPIKey, "ambiguous API key fields are not offered as a preset binding")
                let presetIDs = APIKeyTemplate.primaryFieldIDs(in: apiItem.customFields)
                check(presetIDs.count == 3 && apiItem.customFields.contains { $0.name == APIKeyTemplate.environmentField && presetIDs.contains($0.id) },
                      "the default variable is a primary editor field")
                let extras = duplicateAPI.customFields.filter { !presetIDs.contains($0.id) }
                check(extras.count == 1 && extras[0].value == "other", "duplicate reserved fields remain visible for repair")
                var duplicateVariable = apiItem.customFields
                let extraVariable = CustomField(name: APIKeyTemplate.environmentField, value: "OTHER_TOKEN", kind: .text)
                duplicateVariable.append(extraVariable)
                check(!APIKeyTemplate.primaryFieldIDs(in: duplicateVariable).contains(extraVariable.id),
                      "duplicate variable metadata remains editable under Additional fields")
                var archivedAPI = apiItem; archivedAPI.archived = .now
                var trashedAPI = apiItem; trashedAPI.isDeleted = true
                check(VaultSection.apiKeys.includes(apiItem) && !VaultSection.apiKeys.includes(archivedAPI) && !VaultSection.apiKeys.includes(trashedAPI),
                      "API key navigation respects archive and trash")
                let future: [String: Any] = [
                    "id": "future", "type": 99, "name": try enc("Future item"), "folderId": "folder",
                    "revisionDate": "2026-10-12T00:00:00Z", "favorite": true,
                    // A future type may reuse known keys. None of these may become usable credentials.
                    "notes": try enc("synthetic private note"),
                    "login": ["username": try enc("synthetic user"), "password": try enc("synthetic password"),
                              "totp": try enc("JBSWY3DPEHPK3PXP"), "uris": [["uri": try enc("https://example.com")]]],
                    "fields": [["name": try enc("token"), "value": try enc("synthetic token"), "type": 0]],
                    "future": ["UpperCaseKey": [NSNull(), false, 0, "", "測試"]]
                ]
                let known: [[String: Any]] = try (1...8).map { type in
                    ["id": "known-\(type)", "type": type, "name": try enc("Known \(type)")]
                }
                // A bank account with a property this version doesn't know: shown, kept, and still editable.
                let bank: [String: Any] = ["id": "bank", "type": 6, "name": try enc("Everyday"),
                    "bankAccount": ["bankName": try enc("Maple CU"), "iban": try enc("GB00 0000"), "overdraftLimit": try enc("500")]]
                let data = try JSONSerialization.data(withJSONObject: [
                    "profile": ["id": "synthetic", "email": "synthetic@example.com", "key": ""],
                    "folders": [["id": "folder", "name": try enc("Work")]], "ciphers": known + [bank, future]
                ])
                let decoded = try VaultDecoder.decode(data, userKey: key, accountId: "compatibility")
                let item = decoded.items.first { $0.id == "future" }!
                check(decoded.items.count == 10 && decoded.hiddenCount == 0, "unknown item remains discoverable")
                let bankItem = decoded.items.first { $0.id == "bank" }!
                check(bankItem.kind == .bankAccount && bankItem.username == "Maple CU"
                      && bankItem.fields.contains { $0.value == "GB00 0000" && $0.secret }
                      && bankItem.properties["overdraftLimit"] == "500" && bankItem.fields.contains { $0.label == "Overdraft limit" },
                      "bank account decodes its fields, subtitle and a property added later")
                check(VaultSection.documents.includes(bankItem) && !VaultSection.identities.includes(bankItem)
                      && bankItem.password == nil && bankItem.websites.isEmpty,
                      "bank account lists under Documents and never as a login")
                for kind in [VaultItem.Kind.bankAccount, .driversLicense, .passport] {
                    let keys = DocumentFormLayout.groups(for: kind).flatMap { $0.rows.joined().map(\.key) }
                    check(keys.count == Set(keys).count && Set(keys) == Set(DocumentField.fields(for: kind.documentKind!).map(\.key)),
                          "the \(kind) form lays out every Bitwarden field exactly once")
                }
                check(item.kind == .unsupported && item.unsupportedType == 99 && !item.isSupported,
                      "server type is retained without login fallback")
                check(item.name == "Future item" && item.folderName == "Work" && item.favorite && item.revised != nil,
                      "shared metadata remains readable")
                check(item.username == nil && item.password == nil && item.totp == nil && item.notes == nil &&
                      item.websites.isEmpty && item.fields.isEmpty && item.passkeys.isEmpty && item.attachments.isEmpty,
                      "unknown payload never becomes credentials or visible fields")
                check(decoded.items.filter(\.isSupported).count == 9, "all known item types (1–8) are supported")
                let raw = try JSONSerialization.jsonObject(with: decoded.rawCiphers["future"]!) as! NSDictionary
                check(raw == future as NSDictionary, "raw unknown payload is retained losslessly")

                let account = SavedAccount(id: "compatibility", email: "synthetic@example.com", serverKind: "selfHosted",
                                           serverURL: "https://example.invalid", kdf: .pbkdf2(iterations: 600_000), protectedUserKey: "")
                AccountStore.saveCache(data, account.id)
                defer { AccountStore.erase(account.id) }
                let session = AccountSession(account: account, userKey: key,
                    makeClient: { VaultClient(environment: $0, deviceIdentifier: "synthetic") }, makeSession: { .shared })
                check(session.items.first { $0.id == "future" }?.unsupportedType == 99,
                      "unknown item survives an offline cache reopen")
                try session.requireWritableItems(["known-1", "known-5", "known-6", "known-7", "known-8"])
                let writes: [(String, () async throws -> Void)] = [
                    ("edit", { try await session.update("future", edit: CipherEdit(name: "changed")) }),
                    ("move", { try await session.update("future", edit: CipherEdit(folderId: .some(nil))) }),
                    ("trash", { try await session.trash("future") }),
                    ("restore", { try await session.restore("future") }),
                    ("delete", { try await session.deleteForever("future") }),
                    ("archive", { try await session.archive("future") }),
                    ("unarchive", { try await session.unarchive("future") }),
                    ("share", { try await session.share("future", organizationId: "org", collectionIds: []) }),
                    ("collections", { try await session.setCollections("future", collectionIds: []) }),
                    ("add attachment", { try await session.addAttachment("future", name: "synthetic", contents: Data()) }),
                    ("delete attachment", { try await session.deleteAttachment("future", "attachment") }),
                    ("mixed batch", { try await session.bulk(.trash, ids: ["known-1", "future"]) })
                ]
                for (label, write) in writes {
                    do { try await write(); check(false, "reject \(label)") }
                    catch CipherEditor.CompatibilityError.unsupportedType(99) { check(true, "reject \(label) before a request") }
                    catch { check(false, "reject \(label) with compatibility error") }
                }
                check(AccountStore.loadCache(account.id) == data, "rejected operations leave encrypted cache unchanged")

                let model = AppModel()
                let browser = ForegroundContext(app: "Safari", bundleID: "com.apple.Safari", pid: 0, host: "example.com")
                model.items = (0..<9).map { i in
                    VaultItem(id: "site-\(i)", name: "Example", username: nil, host: nil, password: nil,
                              totp: nil, notes: nil, uris: ["https://other.test", "https://login.example.com"],
                              favorite: false, isDeleted: i == 0, archived: i == 1 ? .now : nil)
                }
                let expectedIDs = (2...7).map { "site-\($0)" }
                check(browser.items(in: model).map(\.id) == expectedIDs, "first six live logins match a secondary URI")
                check(browser.items(in: model).map(\.id) == expectedIDs, "cached front-tab matches preserve order")
                model.items[2].isDeleted = true
                check(browser.items(in: model).first?.id == "site-3", "deleting an item invalidates front-tab matches")
                var other = browser
                other.host = nil
                check(other.items(in: model).isEmpty, "pending tab lookup offers no stale logins")
                other.host = "unrelated.test"
                check(other.items(in: model).isEmpty, "another site cannot reuse front-tab matches")
                model.items = []
                check(model.frontTabMatches == nil && browser.items(in: model).isEmpty, "clearing the vault drops matches")
                model.items = decoded.items
                model.previewUnlocked = true
                model.foreground = browser
                model.foregroundPinned = true
                let palette = QuickSearchController(model: model)
                palette.show()
                let panel = NSApp.windows.first { $0 is QuickSearchPanel && $0.isVisible }
                palette.close()
                check(panel?.isVisible == false, "palette releases the window synchronously")
                palette.show()
                try await Task.sleep(for: .milliseconds(150))
                check(panel?.isVisible == true, "a rapid reopen survives the previous dismissal")
                palette.close()
                model.foregroundPinned = false
                model.foreground = nil
                model.beginEditing(EditRequest(mode: .edit(item)))
                check(model.editing == nil, "edit form cannot open")
                model.beginEditing(EditRequest(mode: .clone(item)))
                check(model.editing == nil, "clone form cannot open")
                await model.bulk(.trash, decoded.items.filter { ["known-1", "future"].contains($0.id) }.map(\.reference))
                await model.toggleFavorite(item)
                await model.setArchived(item, true)
                check(model.items == decoded.items, "mixed batch and single actions cannot optimistically mutate unsupported items")
                check(model.itemContextActions(item).allSatisfy { !$0.enabled }, "context menu offers no unsafe actions")

                // The menu bar follows the window's phase: with nothing signed in there is no vault to unlock.
                model.previewUnlocked = false
                for (label, phase) in [("login", AppModel.Phase.login), ("two-step", .twoFactor(providers: [])),
                                       ("device verification", .deviceVerification), ("SSO password", .ssoPassword)] {
                    model.phase = phase
                    check(model.isSignedOut && !model.isUnlocked && !model.hasOpenVault, "menu bar offers a sign-in while \(label)")
                }
                model.phase = .locked
                check(!model.isSignedOut && !model.isUnlocked && !model.hasOpenVault, "menu bar offers an unlock for a locked vault")
                model.previewUnlocked = true
                model.phase = .login
                check(!model.isSignedOut && model.hasOpenVault, "an open vault is not signed out, even on the login screen")

                // AutoFill PIN unlock (persistent + session bridge).
                let pinAccount = SavedAccount(id: "autofill-pin", email: "pin@example.com", serverKind: "selfHosted",
                                              serverURL: "https://example.invalid", kdf: .pbkdf2(iterations: 600_000), protectedUserKey: "")
                for salt in [nil, "CaseSensitiveABcd1234"] as [String?] {
                    var saved = pinAccount
                    saved.passwordSalt = salt
                    saved.protectedUserKey = try MasterPasswordChange(email: saved.email, newPassword: "fixture",
                                                                      kdf: saved.kdf, userKey: key, salt: salt).protectedUserKey
                    try AccountStore.saveForLogin(saved)
                    check(AccountStore.unlock(saved.id, password: "fixture")?.combined == key.combined,
                          salt == nil ? "offline unlock with legacy email" : "offline unlock with saved server salt")
                }
                try AccountStore.saveForLogin(pinAccount)
                check(AppModel().accounts.contains { $0.id == pinAccount.id },
                      "Settings lists the signed-in account after reloading from disk")
                // Make a regular file occupy the account directory to simulate a refused write.
                var blocked = pinAccount
                blocked.id = UUID().uuidString
                let obstruction = AccountStore.metadataURL(blocked.id)
                try Data().write(to: obstruction)
                defer { try? FileManager.default.removeItem(at: obstruction) }
                do {
                    try AccountStore.saveForLogin(blocked)
                    check(false, "a failed account write must stop sign-in")
                } catch {
                    check(!AccountStore.accounts().contains { $0.id == blocked.id },
                          "a failed account write stops sign-in without a phantom account")
                }
                defer {
                    AccountStore.erase(pinAccount.id)
                    SessionPINBridge.stop()
                }
                let loginCipher: [String: Any] = [
                    "id": "pin-login-1",
                    "type": 1,
                    "name": try enc("Example Login"),
                    "login": [
                        "username": try enc("alex@example.com"),
                        "password": try enc("hunter2-secret"),
                        "uris": [["uri": try enc("https://example.com")]]
                    ]
                ]
                let pinSync = try JSONSerialization.data(withJSONObject: [
                    "profile": ["id": "pin", "email": "pin@example.com", "key": ""],
                    "ciphers": [loginCipher]
                ])
                AccountStore.saveCache(pinSync, pinAccount.id)

                // 1) Persistent PIN in AutoFillState: wrong PIN counts down, right PIN unlocks and fills.
                try AccountStore.enablePIN("2468", userKey: key, persistent: true, pinAccount.id)
                let autoFill = AutoFillState()
                var filled: (String, String)?
                autoFill.completePassword = { filled = ($0, $1) }
                autoFill.begin(mode: .password,
                               services: [ASCredentialServiceIdentifier(identifier: "example.com", type: .domain)],
                               preselect: "pin-login-1")
                autoFill.selectedAccountID = pinAccount.id
                check(autoFill.pinEnabled && !autoFill.unlocked, "AutoFill detects persistent PIN for the selected account")
                await autoFill.unlockWithPIN("1111")
                check(!autoFill.unlocked && (autoFill.error?.contains("4") == true),
                      "AutoFill wrong PIN reports remaining tries")
                await autoFill.unlockWithPIN("2468")
                check(autoFill.unlocked && autoFill.verifiedThisRequest && filled?.0 == "alex@example.com" && filled?.1 == "hunter2-secret",
                      "AutoFill right PIN unlocks the vault and fills the preselected login")

                // 2) Five wrong PINs in AutoFill erase the PIN and disable PIN mode.
                autoFill.begin(mode: .password,
                               services: [ASCredentialServiceIdentifier(identifier: "example.com", type: .domain)],
                               preselect: nil)
                autoFill.selectedAccountID = pinAccount.id
                for _ in 0..<AccountStore.pinAttempts { await autoFill.unlockWithPIN("9999") }
                check(!autoFill.unlocked && !autoFill.pinEnabled && !AccountStore.isPINEnabled(pinAccount.id),
                      "AutoFill turns PIN unlock off after five wrong tries")

                // 3) Session PIN (default, never written to disk) is served over SessionPINBridge to AutoFill.
                try AccountStore.enablePIN("1357", userKey: key, persistent: false, pinAccount.id)
                check(!AccountStore.isPINPersistent(pinAccount.id) && SessionPINBridge.isServerRunning,
                      "session PIN stays off disk and starts the local bridge")
                check(SessionPINBridge.clientHasPIN(pinAccount.id),
                      "AutoFill client sees session PIN while Triwarden is running")
                if case .wrong(let left)? = SessionPINBridge.clientUnlock(pinAccount.id, pin: "0000") {
                    check(left == 4, "session PIN bridge counts wrong tries")
                } else {
                    check(false, "session PIN bridge counts wrong tries")
                }
                if case .unlocked(let openedKey)? = SessionPINBridge.clientUnlock(pinAccount.id, pin: "1357") {
                    check(openedKey.encryptionKey == key.encryptionKey && openedKey.macKey == key.macKey,
                          "session PIN bridge unlocks the exact user key")
                } else {
                    check(false, "session PIN bridge unlocks the exact user key")
                }
                let notifiedErase = OSAllocatedUnfairLock(initialState: false)
                let prevCallback = AccountStore.onSessionPINChange
                AccountStore.onSessionPINChange = { notifiedErase.withLock { $0 = true } }
                defer { AccountStore.onSessionPINChange = prevCallback }
                for _ in 0..<AccountStore.pinAttempts { _ = SessionPINBridge.clientUnlock(pinAccount.id, pin: "0000") }
                check(!AccountStore.isPINEnabled(pinAccount.id) && !SessionPINBridge.isServerRunning && notifiedErase.withLock { $0 },
                      "five wrong session PINs over the bridge erase the PIN, stop the bridge and notify the app")

                // 4) Stopping the bridge (as on app quit) makes the session PIN unavailable.
                try AccountStore.enablePIN("7777", userKey: key, persistent: false, pinAccount.id)
                check(SessionPINBridge.clientHasPIN(pinAccount.id), "re-enabled session PIN is reachable over the bridge")
                SessionPINBridge.stop()
                check(!SessionPINBridge.clientHasPIN(pinAccount.id), "stopping the bridge makes the session PIN unavailable")
            } catch {
                check(false, "synthetic compatibility fixture: \(error)")
            }
            print("Compatibility self-test: \(failures) failure(s)")
            exit(failures == 0 ? 0 : 1)
        }
    }
}
#endif

#if DEBUG
/// AppModel integration checks, with no configured server or user accounts.
@MainActor
enum VaultBoundarySelfTest {
    static func runIfRequested() {
        guard CommandLine.arguments.contains("--selftest-vault-boundaries") else { return }
        AccountStore.namespace = "VaultBoundarySelfTest-" + UUID().uuidString
        AutoFillIdentities.isEnabled = false
        Task {
            var failures = 0
            func check(_ condition: Bool, _ label: String) {
                print(condition ? "PASS" : "FAIL", label)
                if !condition { failures += 1 }
            }
            let root = AccountStore.metadataURL("fixture").deletingLastPathComponent()
            let model = AppModel()
            model.previewUnlocked = true
            let left = UUID().uuidString, right = UUID().uuidString
            func item(_ account: String, _ id: String = "same") -> VaultItem {
                VaultItem(id: id, accountId: account, name: "Sample", username: nil, host: nil,
                          password: "synthetic-only", totp: nil, notes: nil, favorite: false, isDeleted: true)
            }
            var a = item(left), b = item(right)
            let other = item(right, "other")
            for order in [[a, b, other], [other, b, a]] {
                model.items = order
                model.selectedReference = b.reference
                check(model.selectedItem == b, "details show the selected account")
                let targets = [b.reference, other.reference]
                model.confirmBulk(.delete, targets)
                let request = model.confirming
                model.confirming = nil
                await request?.run()
                check(request != nil && model.items == [a], "deleting B's two records leaves A unchanged")
                model.items = order
                model.confirmBulk(.delete, targets)
                let stale = model.confirming
                model.confirming = nil
                model.items[model.items.firstIndex { $0.reference == b.reference }!].isDeleted = false
                let before = model.items
                await stale?.run()
                check(stale != nil && model.items == before, "a restored target cancels the entire delete")
            }
            a.isDeleted = false
            b.isDeleted = false
            @MainActor func fixture(_ id: String) throws -> AccountSession {
                let account = SavedAccount(id: id, email: "sample@example.invalid", serverKind: "selfHosted",
                                           serverURL: "https://example.invalid", kdf: .pbkdf2(iterations: 600_000), protectedUserKey: "")
                return AccountSession(account: account, userKey: try SymmetricKeyPair(combined: Data(repeating: 2, count: 64)),
                                      makeClient: { _ in preconditionFailure("offline only") }, makeSession: { .shared })
            }
            func send(_ account: String) -> SendItem {
                SendItem(id: "shared", accountId: account, accessId: "access", kind: .text, name: "Sample", notes: nil,
                         text: "synthetic-only", hideText: true, fileName: nil, sizeName: nil, keyMaterial: Data(count: 16),
                         accessCount: 0, maxAccessCount: nil, hasPassword: true, disabled: false,
                         deletionDate: .now.addingTimeInterval(3600), expirationDate: nil)
            }
            var draft = SendDraft(name: "Sample", content: .text("synthetic-only", hidden: true),
                                  deletionDate: .now.addingTimeInterval(3600))
            draft.password = "sample-passphrase"
            let link = URL(string: "https://example.invalid/#/send/access")
            do {
                for mode in [EditItemSheet.Mode.edit(a), .clone(a), .edit(b), .clone(b)] {
                    for event in ["lock", "sign out", "lock all"] {
                        model.installBoundarySessions(try [fixture(left), fixture(right)])
                        model.items = [a, b, other]
                        let source = mode == .edit(a) || mode == .clone(a) ? a : b
                        model.shareItemByLink(source)
                        let sendRequest = model.newSendNonce
                        check(model.newSendPrefill?.accountId == source.accountId &&
                              model.sendDestinationAccountID == source.accountId, "Send starts with its item's account")
                        // A's prefill remains tied to A even when the user chooses to share through B.
                        model.sendDestinationAccountID = right
                        let openSessions = model.sessions
                        model.installBoundarySessions([])
                        model.beginEditing(EditRequest(mode: mode, prefill: .init(password: "synthetic-only")))
                        let original = model.editing?.id
                        model.newItemFormDirty = true
                        var ran = false
                        model.leaveNewItemForm { ran = true }
                        model.confirmBulk(.delete, [other.reference])
                        let stale = model.confirming
                        check(original != nil && stale != nil && model.pendingLeave != nil, "created pending actions")
                        model.installBoundarySessions(openSessions)
                        let published = await model.createSend(draft, accountId: right, requestID: sendRequest) { session, _ in
                            check(session.id == right, "Send targets the chosen destination")
                            switch event {
                            case "lock": model.lock(left)
                            case "sign out": model.logOut(left)
                            default: model.lock(animated: true)
                            }
                            return link
                        }
                        let keep = event != "lock all" && (mode == .edit(b) || mode == .clone(b))
                        check(published == keep && (sendRequest == model.newSendNonce) == keep &&
                              model.composingSend == keep && model.newSendPrefill?.accountId == (keep ? right : nil) &&
                              model.createdSend?.passphrase == (keep ? draft.password : nil),
                              "\(event) invalidates only the affected Send prefill and completion")
                        model.closeSendComposer()
                        model.createdSend = nil
                        check(model.editing?.id == (keep ? original : nil) && model.newItemFormDirty == keep,
                              "\(event) preserves only the unrelated draft")
                        model.installBoundarySessions([])
                        model.items = [b, other]
                        await stale?.run()
                        check(!ran && model.pendingLeave == nil && model.confirming == nil && model.items == [b, other],
                              "old navigation and deletion cannot run after \(event)")
                        model.closeNewItemForm()
                    }
                }
                model.installBoundarySessions(try [fixture(left), fixture(right)])
                model.sends = [send(left), send(right)]
                model.selectedSendReference = send(right).reference
                check(model.selectedSend?.accountId == right, "identical Send IDs select the intended account")
                model.editSend(send(right))
                let editRequest = model.newSendNonce
                model.lock(left)
                check(model.editingSend?.accountId == right && model.newSendNonce == editRequest, "unrelated Send edit survives")
                var dispatched = false
                for missing in [left, nil] {
                    _ = await model.createSend(draft, accountId: missing) { _, _ in dispatched = true; return link }
                }
                check(!dispatched && model.createdSend == nil, "missing Send destination never falls back to another account")
                model.installBoundarySessions(try [fixture(left), fixture(right)])
                model.logOut(right)
                check(model.editingSend == nil && model.newSendNonce != editRequest, "logout clears the matching Send edit")
                model.installBoundarySessions(try [fixture(left), fixture(right)])
                model.items = [a, b]
                model.shareItemByLink(a)
                model.sendDestinationAccountID = right
                let old = model.newSendNonce
                let created = await model.createSend(draft, accountId: right, requestID: old) { _, _ in link }
                check(created && model.createdSend?.accountIDs == [left, right], "Send result belongs to source and destination")
                model.closeSendComposer()
                model.lock(left)
                check(model.createdSend == nil, "locking the source drops the one-time link and passphrase")
                model.installBoundarySessions(try [fixture(left), fixture(right)])
                model.composeNewSend(accountIDs: [right])
                _ = await model.createSend(draft, accountId: right, requestID: old) { _, _ in dispatched = true; return link }
                check(!dispatched && model.createdSend == nil, "a stale Send callback cannot target a new composer")
                model.lock(right)
                check(!model.composingSend && model.sendDestinationAccountID == nil, "locking a blank Send destination clears it")
            } catch { check(false, "offline session fixture") }
            do { try await DuplicateFixtureServer.exercise(check: check) }
            catch { check(false, "offline duplicate login fixture") }
            if root.lastPathComponent == AccountStore.namespace { try? FileManager.default.removeItem(at: root) }
            print("Vault boundary self-test: \(failures) failure(s)")
            exit(failures == 0 ? 0 : 1)
        }
    }
}

/// Only installed on the private URLSession below. Return the actual encrypted
/// PUT body on subsequent reads, so the round trip goes through AccountSession.
private final class DuplicateFixtureServer: URLProtocol, @unchecked Sendable {
    struct Store: Sendable {
        var ciphers: [String: Data] = [:]
        var writes: [String] = []
    }
    static let store = OSAllocatedUnfairLock(initialState: Store())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private var body: Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { return n == 0 ? data : nil }
            data.append(contentsOf: buffer.prefix(n))
        }
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let response: Data? = Self.store.withLock { store in
            if request.httpMethod == "GET", url.lastPathComponent == "details" {
                return store.ciphers[url.deletingLastPathComponent().lastPathComponent]
            }
            guard request.httpMethod == "PUT" else { return nil }
            store.writes.append(url.path)
            if url.path == "/api/ciphers/keeper", let data = body,
               var raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               raw["lastKnownRevisionDate"] as? String == "2026-01-01T00:00:00Z" {
                raw["revisionDate"] = "2026-01-02T00:00:00Z"
                store.ciphers["keeper"] = try? JSONSerialization.data(withJSONObject: raw)
            } else if url.path == "/api/ciphers/source/delete", let data = store.ciphers["source"],
                      var raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                raw["deletedDate"] = "2026-01-02T00:00:01Z"
                store.ciphers["source"] = try? JSONSerialization.data(withJSONObject: raw)
            } else { return nil }
            return Data("{}".utf8)
        }
        let reply = HTTPURLResponse(url: url, statusCode: response == nil ? 400 : 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        if let response { client?.urlProtocol(self, didLoad: response) }
        client?.urlProtocolDidFinishLoading(self)
    }

    @MainActor static func exercise(check: (Bool, String) -> Void) async throws {
        precondition(AccountStore.namespace.hasPrefix("VaultBoundarySelfTest-"))
        let key = try SymmetricKeyPair(combined: Data(repeating: 3, count: 64))
        let code = "JBSWY3DPEHPK3PXP"
        let site = "https://example.invalid", workSite = site + "/work"
        let keeper = CipherEdit(name: "Example", notes: "keeper", username: "alex", password: "test-only", uri: site)
        let codeOnly = CipherEdit(name: "Example", notes: "source", username: "alex", totp: code, uri: site)
        var work = CipherEdit(name: "Work", notes: "source", username: "Alex", password: "test-work",
                              favorite: true, folderId: "work")
        work.uris = [workSite]
        work.uriMatches = [workSite: .exact]
        // The import has only one stored target. A different account name in
        // the second cipher also catches any accidental edit of that neighbor.
        let unrelated = CipherEdit(name: "Other", username: "other", password: "unchanged", uri: site)
        let scenarios: [(CipherEdit, [ImportComparison.Field: DuplicateMerge.Choice]?)] = [
            (codeOnly, [:]),
            (work, [.name: .other, .username: .keeper, .password: .other, .favorite: .keeper,
                    .folder: .other, .notes: .keeper, .websites: .both]),
            (unrelated, nil)
        ]
        let folder = ["id": "work", "name": try EncString.encrypt(Data("Work".utf8), with: key).description]

        // Each run gets its own account, cache and server state, reusing the
        // same IDs to catch any leaked revisions or previous trash operations.
        for (source, selections) in scenarios {
            defer { store.withLock { $0 = Store() } }
            let account = SavedAccount(id: UUID().uuidString, email: "alex@example.invalid", serverKind: "selfHosted",
                                       serverURL: "https://vault.invalid", kdf: .pbkdf2(iterations: 600_000), protectedUserKey: "")
            let rows: [[String: Any]] = try [("keeper", keeper), ("source", source)].map { id, edit in
                let encrypted = try CipherEditor.newCipher(kind: .login, edit: edit, key: key)
                var raw = try JSONSerialization.jsonObject(with: encrypted) as! [String: Any]
                raw["id"] = id
                raw["revisionDate"] = "2026-01-01T00:00:00Z"
                let data = try JSONSerialization.data(withJSONObject: raw)
                store.withLock { $0.ciphers[id] = data }
                return raw
            }
            let profile = ["id": account.id, "email": account.email, "key": ""]
            let sync: [String: Any] = ["profile": profile, "ciphers": rows, "folders": [folder]]
            AccountStore.saveCache(try JSONSerialization.data(withJSONObject: sync), account.id)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DuplicateFixtureServer.self]
            let http = URLSession(configuration: config)
            defer { http.invalidateAndCancel() }
            let client = VaultClient(environment: account.environment!, deviceIdentifier: "test", session: http)
            let session = AccountSession(account: account, userKey: key, client: client,
                                         makeClient: { _ in client }, makeSession: { http })
            defer { session.close() }
            guard let selections else {
                let csv = CSV.write([["name", "url", "username", "password", "note"],
                                     ["File", workSite, "alex", "from-file", "incoming"]])
                let preview = try session.previewImport(Data(csv.utf8), password: nil)
                let generation = session.comparisonGeneration
                var review = ImportReview(preview: preview, existing: session.items, accountID: account.id,
                                          organizationID: nil, generation: generation)
                guard let row = review.comparison.rows.first,
                      let saved = review.existingItem(for: row, in: session.items),
                      session.canCompareImport(saved), session.canMergeImport(saved),
                      review.merge(row, picks: [.name: .left, .password: .right, .notes: .both, .websites: .both],
                                   in: preview, saved: saved, folders: session.folders, verified: false),
                      let updates = review.updates(in: preview, existing: session.items,
                                                   folders: session.folders, generation: generation) else {
                    check(false, "import conflict resolution")
                    continue
                }
                check(updates.count == 1 && review.included(in: preview).isEmpty, "a merged row is never imported as a copy")
                let result = await ImportMergeSave.run(updates, in: session, organizationID: nil, isCurrent: { true })
                let item = session.items.first { $0.id == "keeper" }
                check(result == .completed && item?.name == "Example" && item?.notes == "keeper\n\nincoming"
                      && item?.password == "from-file" && item?.passwordHistory.map(\.password) == ["test-only"]
                      && item?.websites == [site, workSite], "encrypted import merge verifies all reviewed field choices")
                check(store.withLock { $0.writes } == ["/api/ciphers/keeper"]
                      && session.items.count == 2 && session.items.allSatisfy { !$0.isDeleted },
                      "import only patches the reviewed cipher without trashing or creating another")
                continue
            }
            let group = WatchtowerReport.duplicateGroups(session.items).first ?? []
            guard let a = group.first(where: { $0.id == "keeper" }), let b = group.first(where: { $0.id == "source" }),
                  let plan = DuplicateMerge(keeper: a, other: b, choices: selections) else {
                check(false, "duplicate login scope")
                continue
            }
            check(session.canCompareLogin(a) && session.canCompareLogin(b), "both duplicate logins can be compared")
            guard case .verified(let proof) = await DuplicateSave.save(plan, in: session, isCurrent: { true }),
                  let saved = session.items.first(where: { $0.id == a.id }) else {
                check(false, selections.isEmpty ? "encrypted merge and verified readback" : "encrypted field choices and verified readback")
                continue
            }
            if selections.isEmpty {
                check(saved.totpSecret == code && saved.notes == "keeper\n\nsource" && saved.password == "test-only",
                      "the code-only login supplies the setup key without replacing the password")
            } else {
                check(saved.name == "Work" && saved.username == "alex" && saved.notes == "keeper" && !saved.favorite &&
                      saved.folderId == "work" && saved.websites == [site, workSite] && saved.uriMatches == [workSite: .exact],
                      "the saved login reflects each field choice and both website rules")
                check(saved.password == "test-work" && saved.passwordHistory.map(\.password) == ["test-only"] &&
                      saved.passwordRevised != nil && saved.passwordRevised == saved.passwordHistory.first?.date,
                      "the chosen password replaces the old one and records it in history")
            }
            check(session.items.allSatisfy { !$0.isDeleted } && store.withLock { $0.writes } == ["/api/ciphers/keeper"],
                  "only the keeper is updated before separate trash confirmation")
            let result = await proof.moveToTrash(plan, in: session, isCurrent: { true }) { try? await session.trash($0.id) }
            check(result == .submitted && session.items.filter(\.isDeleted).map(\.id) == ["source"] &&
                  store.withLock { $0.writes } == ["/api/ciphers/keeper", "/api/ciphers/source/delete"],
                  "confirmation only moves the other login to Trash")
        }
    }
}
#endif
