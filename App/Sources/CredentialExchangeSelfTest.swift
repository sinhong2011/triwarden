#if DEBUG
import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import TriCrypto
import VaultwardenAPI

/// Offline + sandboxed XPC self-test for FIDO Credential Exchange (CXP/CXF) import.
@MainActor
enum CredentialExchangeSelfTest {
    static func syntheticExport() -> ASExportedCredentialData {
        let p256Key = P256.Signing.PrivateKey()
        let standaloneKey = P256.Signing.PrivateKey()
        let p384Key = P384.Signing.PrivateKey()
        func field(_ value: String, type: ASImportableEditableField.FieldType = .string, label: String? = nil) -> ASImportableEditableField {
            ASImportableEditableField(id: nil, fieldType: type, value: value, label: label)
        }
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let github = ASImportableItem(
            id: Data("item-github".utf8),
            created: now, lastModified: now,
            title: "GitHub",
            favorite: true,
            scope: ASImportableCredentialScope(urls: [URL(string: "https://github.com/login")!]),
            credentials: [
                .basicAuthentication(.init(userName: field("octocat"), password: field("s3cr3t-pass", type: .concealedString))),
                .passkey(.init(
                    credentialID: Data([0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44]),
                    relyingPartyIdentifier: "github.com",
                    userName: "octocat",
                    userDisplayName: "The Octocat",
                    userHandle: Data("user-42".utf8),
                    key: p256Key.derRepresentation
                )),
                .totp(.init(secret: Data("12345678901234567890".utf8), period: 30, digits: 6, userName: "octocat", algorithm: .sha256, issuer: "GitHub")),
                .note(.init(content: field("Migrated from Apple Passwords"))),
                .customFields(.init(fields: [field("pin-123", type: .concealedString, label: "Support PIN")]))
            ]
        )
        let passkeyOnly = ASImportableItem(
            id: Data("item-passkey-only".utf8),
            created: now, lastModified: now,
            title: "Passkey Demo",
            favorite: false,
            scope: nil,
            credentials: [
                .passkey(.init(
                    credentialID: Data([0x10, 0x20, 0x30, 0x40]),
                    relyingPartyIdentifier: "passkeys.io",
                    userName: "demo@example.com",
                    userDisplayName: "Demo",
                    userHandle: Data("demo-id".utf8),
                    key: standaloneKey.derRepresentation
                ))
            ]
        )
        let badPasskey = ASImportableItem(
            id: Data("item-bad-passkey".utf8),
            created: now, lastModified: now,
            title: "Legacy P-384 Passkey",
            favorite: false,
            scope: nil,
            credentials: [
                .passkey(.init(
                    credentialID: Data([0x99, 0x88]),
                    relyingPartyIdentifier: "legacy.example",
                    userName: "old",
                    userDisplayName: "Old",
                    userHandle: Data("old".utf8),
                    key: p384Key.derRepresentation
                ))
            ]
        )
        let wifi = ASImportableItem(
            id: Data("item-wifi".utf8),
            created: now, lastModified: now,
            title: "Home Wi-Fi",
            favorite: false,
            scope: nil,
            credentials: [.wifi(.init(ssid: field("HomeNet"), networkSecurityType: field("WPA3"), passphrase: field("hunter2", type: .concealedString)))]
        )
        let note = ASImportableItem(
            id: Data("item-note".utf8),
            created: now, lastModified: now,
            title: "Recovery Codes",
            favorite: false,
            scope: nil,
            credentials: [.note(.init(content: field("1111-2222\n3333-4444")))]
        )
        let folder = ASImportableCollection(
            id: Data("col-work".utf8),
            created: now, lastModified: now,
            title: "Work",
            items: [ASImportableLinkedItem(item: github.id, account: Data("acct-1".utf8))]
        )
        let account = ASImportableAccount(
            id: Data("acct-1".utf8),
            userName: "alice@example.com",
            email: "alice@example.com",
            collections: [folder],
            items: [github, passkeyOnly, badPasskey, wifi, note]
        )
        return ASExportedCredentialData(
            accounts: [account],
            formatVersion: .v1,
            exporterRelyingPartyIdentifier: "com.apple.Passwords",
            exporterDisplayName: "Passwords",
            timestamp: now
        )
    }

    static func runIfRequested() {
        guard CommandLine.arguments.contains("--selftest-cxf") else { return }
        AccountStore.namespace = "CredentialExchangeSelfTest"
        AutoFillIdentities.isEnabled = false
        Task {
            var failures = 0
            func check(_ ok: Bool, _ label: String) {
                print(ok ? "PASS" : "FAIL", label)
                if !ok { failures += 1 }
            }

            // 1. Real sandboxed XPC connectivity to AuthenticationServicesAgent.CredentialExchange.
            do {
                let manager = ASCredentialImportManager()
                _ = try await manager.importCredentials(token: UUID())
                check(false, "random token should not return credentials")
            } catch {
                let ns = error as NSError
                print("INFO ASCredentialImportManager(random token) => \(ns.domain) code=\(ns.code): \(ns.localizedDescription)")
                let xpcBlocked = ns.domain == NSCocoaErrorDomain && ns.code == 4099
                check(!xpcBlocked, "sandboxed Triwarden.app can reach AuthenticationServicesAgent.CredentialExchange XPC")
            }

            // 2. AppDelegate cold-start NSUserActivity handling & token deduplication.
            let delegate = AppDelegate()
            let token = UUID()
            let activity = NSUserActivity(activityType: ASCredentialExchangeActivity)
            activity.userInfo = [ASCredentialImportToken: token]
            let accepted = delegate.application(NSApplication.shared, continue: activity, restorationHandler: { _ in })
            check(accepted, "AppDelegate accepts ASCredentialExchangeActivity with UUID token")
            let badActivity = NSUserActivity(activityType: "com.example.other")
            let rejected = delegate.application(NSApplication.shared, continue: badActivity, restorationHandler: { _ in })
            check(!rejected, "AppDelegate rejects unrelated NSUserActivity types")

            // 3. Full CXF -> VaultImport -> Bitwarden EncString requestBody -> VaultDecoder round-trip.
            do {
                let exported = syntheticExport()
                let preview = try VaultImport.credentialExchange(exported)
                check(preview.format == .credentialExchange, "preview format is .credentialExchange")
                check(preview.items.count == 4, "4 importable items (GitHub, Passkey Demo, Wi-Fi note, Recovery Codes); got \(preview.items.count)")
                check(preview.problems.count == 1, "1 skipped-item problem (P-384 passkey); got \(preview.problems.count)")
                check(preview.folders == ["Work"], "Work folder preserved")

                let key = try SymmetricKeyPair(combined: Data((0..<64).map(UInt8.init)))
                let body = try VaultImport.requestBody(items: preview.items, folders: preview.folders, key: key)
                let req = try JSONSerialization.jsonObject(with: body) as! [String: Any]
                let reqFolders = (req["folders"] as? [[String: Any]] ?? []).enumerated().map { idx, f in
                    ["id": "folder-\(idx)", "name": f["name"] ?? ""]
                }
                let rawCiphers = req["ciphers"] as? [[String: Any]] ?? []
                let relationships = req["folderRelationships"] as? [[String: Any]] ?? []
                var folderByIndex: [Int: String] = [:]
                for rel in relationships {
                    if let ci = rel["key"] as? Int, let fi = rel["value"] as? Int {
                        folderByIndex[ci] = "folder-\(fi)"
                    }
                }
                let syncCiphers: [[String: Any]] = rawCiphers.enumerated().map { idx, c in
                    var copy = c
                    copy["id"] = "cxf-\(idx)"
                    if let fid = folderByIndex[idx] { copy["folderId"] = fid }
                    return copy
                }
                let syncJSON = try JSONSerialization.data(withJSONObject: [
                    "profile": ["id": "cxf-test", "email": "alice@example.com", "key": ""],
                    "folders": reqFolders,
                    "ciphers": syncCiphers
                ])
                let decoded = try VaultDecoder.decode(syncJSON, userKey: key, accountId: "cxf-test")
                check(decoded.items.count == 4, "VaultDecoder decoded all 4 encrypted CXF ciphers")
                let gh = decoded.items.first { $0.name == "GitHub" }
                check(gh?.username == "octocat" && gh?.password == "s3cr3t-pass", "GitHub login username/password survived encryption")
                check(gh?.passkeys.count == 1 && gh?.passkeys.first?.rpId == "github.com", "GitHub ES256 passkey survived encryption")
                check(gh?.passkeys.first?.credentialId.hasPrefix("b64.") == true, "Passkey credentialId uses Bitwarden b64. prefix")
                check(gh?.totp != nil, "GitHub TOTP survived encryption and parsed as TOTP")
                check(gh?.notes == "Migrated from Apple Passwords", "GitHub note survived encryption")
                check(gh?.folderId == "folder-0", "GitHub folder relationship survived encryption")
                let pkOnly = decoded.items.first { $0.name == "Passkey Demo" }
                check(pkOnly?.uris.first == "https://passkeys.io" && pkOnly?.passkeys.count == 1, "Standalone passkey auto-filled https://<rpId>")
            } catch {
                check(false, "CXF round-trip threw error: \(error)")
            }

            // 4. Export: vault items -> CXF (encoded as the system passes it) -> import again.
            do {
                let preview = try VaultImport.credentialExchange(syntheticExport())
                let items = preview.items.map { item -> [String: Any] in
                    var json = item.json
                    json["id"] = UUID().uuidString
                    if let folder = item.folder { json["folderId"] = "folder-\(folder)" }
                    return json
                }
                let groups = preview.folders.enumerated().map { ["id": "folder-\($0.offset)", "name": $0.element] }
                let result = CredentialExchangeExport.data(groups: groups, items: items, accountId: "cxf-test",
                                                           email: "alice@example.com")
                check(result.itemCount == 4 && result.skipped.isEmpty, "export converted all 4 items; got \(result.itemCount)")
                let wire = try JSONEncoder().encode(result.data)
                let back = try VaultImport.credentialExchange(try JSONDecoder().decode(ASExportedCredentialData.self, from: wire))
                check(back.items.count == 4 && back.problems.isEmpty, "exported payload imports back as 4 items")
                check(back.folders == ["Work"], "exported folder comes back")
                let gh = back.items.first { $0.name == "GitHub" }
                check(gh?.passkeyCount == 1 && gh?.username == "octocat", "exported GitHub login keeps its passkey")
            } catch {
                check(false, "CXF export round-trip threw error: \(error)")
            }

            print(failures == 0 ? "ALL PASS" : "FAILED: \(failures)")
            exit(failures == 0 ? 0 : 1)
        }
    }
}
#endif
