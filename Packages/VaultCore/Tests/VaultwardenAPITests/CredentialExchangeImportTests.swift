#if canImport(AuthenticationServices)
import AuthenticationServices
import CryptoKit
import Foundation
import Testing
import TriCrypto
@testable import VaultwardenAPI

@Suite struct CredentialExchangeImportTests {
    private func field(_ value: String, type: ASImportableEditableField.FieldType = .string, label: String? = nil) -> ASImportableEditableField {
        ASImportableEditableField(id: nil, fieldType: type, value: value, label: label)
    }

    private func makeItem(
        id: Data,
        title: String,
        favorite: Bool = false,
        scope: ASImportableCredentialScope? = nil,
        credentials: [ASImportableCredential],
        created: Date = Date(timeIntervalSince1970: 1_740_000_000)
    ) -> ASImportableItem {
        ASImportableItem(
            id: id,
            created: created,
            lastModified: created,
            title: title,
            favorite: favorite,
            scope: scope,
            credentials: credentials
        )
    }

    private func wrap(_ items: [ASImportableItem], collections: [ASImportableCollection] = []) -> ASExportedCredentialData {
        let account = ASImportableAccount(
            id: Data([1, 2, 3, 4]),
            userName: "alice",
            email: "alice@example.com",
            collections: collections,
            items: items
        )
        return ASExportedCredentialData(
            accounts: [account],
            formatVersion: .v1,
            exporterRelyingPartyIdentifier: "com.apple.Passwords",
            exporterDisplayName: "Passwords",
            timestamp: Date(timeIntervalSince1970: 1_750_000_000)
        )
    }

    @Test func mergesPasswordPasskeyTOTPAndNote() throws {
        let privateKey = P256.Signing.PrivateKey()
        let credID = Data([0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44])
        let userHandle = Data("user-42".utf8)
        let totpSecret = Data("12345678901234567890".utf8)

        let item = ASImportableItem(
            id: Data([1]),
            created: Date(timeIntervalSince1970: 1_740_000_000),
            lastModified: Date(timeIntervalSince1970: 1_740_000_100),
            title: "GitHub",
            favorite: true,
            scope: ASImportableCredentialScope(urls: [URL(string: "https://github.com/login")!]),
            credentials: [
                .basicAuthentication(.init(userName: field("alice"), password: field("s3cr3t", type: .concealedString))),
                .passkey(.init(
                    credentialID: credID,
                    relyingPartyIdentifier: "github.com",
                    userName: "alice",
                    userDisplayName: "Alice",
                    userHandle: userHandle,
                    key: privateKey.derRepresentation
                )),
                .totp(.init(secret: totpSecret, period: 30, digits: 6, userName: "alice", algorithm: .sha256, issuer: "GitHub")),
                .note(.init(content: field("Recovery info"))),
                .customFields(.init(fields: [field("pin-123", type: .concealedString, label: "Support PIN")])),
            ]
        )

        let preview = try VaultImport.credentialExchange(wrap([item]))
        #expect(preview.format == .credentialExchange)
        #expect(preview.problems.isEmpty)
        #expect(preview.items.count == 1)

        let imported = preview.items[0]
        #expect(imported.type == 1)
        #expect(imported.name == "GitHub")
        #expect(imported.username == "alice")
        #expect(imported.host == "github.com")
        #expect(imported.passkeyCount == 1)
        #expect(imported.json["favorite"] as? Bool == true)
        #expect(imported.json["notes"] as? String == "Recovery info")

        let login = try #require(imported.json["login"] as? [String: Any])
        #expect(login["password"] as? String == "s3cr3t")

        let totpURI = try #require(login["totp"] as? String)
        let parsedTOTP = try #require(TOTP(totpURI))
        #expect(parsedTOTP.secret == totpSecret)
        #expect(parsedTOTP.algorithm == .sha256)
        #expect(parsedTOTP.digits == 6)
        #expect(parsedTOTP.period == 30)

        let fido = try #require((login["fido2Credentials"] as? [[String: Any]])?.first)
        let storedCredID = try #require(fido["credentialId"] as? String)
        #expect(storedCredID.hasPrefix("b64."))
        #expect(Passkey.rawCredentialID(storedCredID) == credID)
        #expect(fido["rpId"] as? String == "github.com")
        #expect(fido["keyAlgorithm"] as? String == "ECDSA")
        #expect(fido["keyCurve"] as? String == "P-256")
        #expect(fido["keyValue"] as? String == privateKey.derRepresentation.base64URLEncoded)
        #expect(fido["userHandle"] as? String == userHandle.base64URLEncoded)
        #expect(fido["counter"] as? String == "0")
        #expect(fido["discoverable"] as? String == "true")

        let fields = try #require(imported.json["fields"] as? [[String: Any]])
        #expect(fields.count == 1)
        #expect(fields[0]["name"] as? String == "Support PIN")
        #expect(fields[0]["type"] as? Int == 1)
    }

    @Test func passkeyOnlySynthesizesURLAndTitle() throws {
        let key = P256.Signing.PrivateKey()
        let item = makeItem(
            id: Data([2]),
            title: "",
            credentials: [
                .passkey(.init(
                    credentialID: Data([1, 2, 3, 4]),
                    relyingPartyIdentifier: "passkeys.example",
                    userName: "bob@example.com",
                    userDisplayName: "Bob",
                    userHandle: Data([9, 8]),
                    key: key.derRepresentation
                ))
            ]
        )

        let preview = try VaultImport.credentialExchange(wrap([item]))
        #expect(preview.items.count == 1)
        #expect(preview.items[0].name == "passkeys.example")
        #expect(preview.items[0].host == "passkeys.example")
        #expect(preview.items[0].username == "bob@example.com")
        #expect(preview.items[0].passkeyCount == 1)
    }

    @Test func reportsUnsupportedPasskeyAlgorithmWithoutSilentDrop() throws {
        let ed25519 = Curve25519.Signing.PrivateKey()
        let passkeyOnlyBad = makeItem(
            id: Data([3]),
            title: "Ed25519 Site",
            credentials: [
                .passkey(.init(
                    credentialID: Data([1, 2, 3]),
                    relyingPartyIdentifier: "ed.example",
                    userName: "alice",
                    userDisplayName: "Alice",
                    userHandle: Data([1]),
                    key: ed25519.rawRepresentation
                ))
            ]
        )
        let passwordPlusBadPasskey = makeItem(
            id: Data([4]),
            title: "Hybrid Site",
            credentials: [
                .basicAuthentication(.init(userName: field("alice"), password: field("pw", type: .concealedString))),
                .passkey(.init(
                    credentialID: Data([4, 5, 6]),
                    relyingPartyIdentifier: "hybrid.example",
                    userName: "alice",
                    userDisplayName: "Alice",
                    userHandle: Data([2]),
                    key: Data("not-a-p256-key".utf8)
                ))
            ]
        )

        let preview = try VaultImport.credentialExchange(wrap([passkeyOnlyBad, passwordPlusBadPasskey]))
        #expect(preview.items.count == 1)
        #expect(preview.items[0].name == "Hybrid Site")
        #expect(preview.items[0].passkeyCount == 0)
        #expect(preview.problems == [
            .unsupportedPasskeyAlgorithm(item: "Ed25519 Site"),
            .unsupportedPasskeyAlgorithm(item: "Hybrid Site"),
        ])
    }

    @Test func mapsNestedCollectionsCardsNotesAndWifi() throws {
        let itemID = Data([10])
        let subID = Data([11])
        let noteItem = makeItem(
            id: itemID,
            title: "Secret Note",
            credentials: [.note(.init(content: field("Hello vault")))]
        )
        let cardItem = makeItem(
            id: subID,
            title: "Corporate Visa",
            credentials: [.creditCard(.init(
                number: field("4111111111111111", type: .concealedString),
                fullName: field("Alice Smith"),
                cardType: field("Visa"),
                verificationNumber: field("123", type: .concealedString),
                pin: field("9999", type: .concealedString),
                expiryDate: field("2028-09", type: .yearMonth),
                validFrom: nil
            ))]
        )
        let wifiItem = makeItem(
            id: Data([12]),
            title: "Office Wi-Fi",
            credentials: [.wifi(.init(ssid: field("Office"), networkSecurityType: field("WPA3"), passphrase: field("pw", type: .concealedString)))]
        )

        let sub = ASImportableCollection(
            id: Data([101]),
            created: nil,
            lastModified: nil,
            title: "Finance",
            items: [.init(item: subID)]
        )
        let root = ASImportableCollection(
            id: Data([100]),
            created: nil,
            lastModified: nil,
            title: "Work",
            items: [.init(item: itemID)],
            subcollections: [sub]
        )

        let preview = try VaultImport.credentialExchange(wrap([noteItem, cardItem, wifiItem], collections: [root]))
        #expect(preview.folders == ["Work", "Work/Finance"])
        #expect(preview.items.count == 3)
        #expect(preview.items[0].type == 2 && preview.items[0].folder == 0)
        #expect(preview.items[1].type == 3 && preview.items[1].folder == 1)

        let card = try #require(preview.items[1].json["card"] as? [String: Any])
        #expect(card["cardholderName"] as? String == "Alice Smith")
        #expect(card["expMonth"] as? String == "9")
        #expect(card["expYear"] as? String == "2028")
        // Wi-Fi has no Bitwarden type: it arrives as a secure note holding the network and its password.
        #expect(preview.problems.isEmpty)
        #expect(preview.items[2].type == 2 && preview.items[2].name == "Office Wi-Fi")
        let wifiFields = preview.items[2].json["fields"] as? [[String: Any]] ?? []
        #expect(wifiFields.contains { $0["name"] as? String == "Password" && $0["value"] as? String == "pw" && $0["type"] as? Int == 1 })
    }

    @Test func fido2CredentialsEncryptAndDecryptCleanly() throws {
        let key = P256.Signing.PrivateKey()
        let item = makeItem(
            id: Data([20]),
            title: "Example",
            credentials: [
                .passkey(.init(
                    credentialID: Data([1, 2, 3, 4]),
                    relyingPartyIdentifier: "example.com",
                    userName: "alice",
                    userDisplayName: "Alice",
                    userHandle: Data([5, 6]),
                    key: key.derRepresentation
                ))
            ]
        )

        let preview = try VaultImport.credentialExchange(wrap([item]))
        let vaultKey = try SymmetricKeyPair(combined: Data(repeating: 0x42, count: 64))
        let encrypted = try #require(try CipherFields.encrypt(preview.items[0].json, key: vaultKey) as? [String: Any])
        let encLogin = try #require(encrypted["login"] as? [String: Any])
        let encFido = try #require((encLogin["fido2Credentials"] as? [[String: Any]])?.first)

        // creationDate stays plain; secret fields are encrypted EncStrings.
        #expect((encFido["creationDate"] as? String)?.contains("T") == true)
        #expect((encFido["keyValue"] as? String)?.hasPrefix("2.") == true)
        #expect((encFido["credentialId"] as? String)?.hasPrefix("2.") == true)

        let decrypted = try #require(CipherFields.decrypt(encrypted, key: vaultKey) as? [String: Any])
        let decLogin = try #require(decrypted["login"] as? [String: Any])
        let decFido = try #require((decLogin["fido2Credentials"] as? [[String: Any]])?.first)
        #expect(decFido["keyValue"] as? String == key.derRepresentation.base64URLEncoded)
        #expect(decFido["rpId"] as? String == "example.com")
    }
}
#endif
