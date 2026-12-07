#if canImport(AuthenticationServices)
import AuthenticationServices
import CryptoKit
import Foundation
import SSHAgent
import Testing
import TriCrypto
@testable import VaultwardenAPI

/// Import keeps everything an exchange item holds; export carries a vault into Credential Exchange and back.
@Suite struct CredentialExchangeExportTests {
    private func f(_ value: String, _ type: ASImportableEditableField.FieldType = .string) -> ASImportableEditableField {
        .init(id: nil, fieldType: type, value: value, label: nil)
    }
    private func item(_ title: String, _ credentials: [ASImportableCredential]) -> ASImportableItem {
        .init(id: Data(title.utf8), created: Date(timeIntervalSince1970: 1_740_000_000),
              lastModified: Date(timeIntervalSince1970: 1_740_000_000), title: title, credentials: credentials)
    }
    private func wrap(_ items: [ASImportableItem]) -> ASExportedCredentialData {
        .init(accounts: [.init(id: Data([1]), userName: "a", email: "a@example.com", collections: [], items: items)],
              formatVersion: .v1, exporterRelyingPartyIdentifier: "x", exporterDisplayName: "X", timestamp: .now)
    }
    private func card(_ number: String) -> ASImportableCredential {
        .creditCard(.init(number: f(number), fullName: f("Ann Lee"), cardType: nil, verificationNumber: nil, pin: nil,
                          expiryDate: f("2030-04"), validFrom: nil))
    }
    private func json(_ items: [ImportedItem]) -> String { items.map { "\($0.json)" }.joined() }

    // MARK: Import keeps every credential

    @Test func loginAndCardInOneItemBecomeTwoItems() throws {
        let preview = try VaultImport.credentialExchange(wrap([item("Bank", [
            .basicAuthentication(.init(userName: f("ann"), password: f("pw"))), card("4111111111111111"),
            .note(.init(content: f("branch 12"))),
        ])]))
        #expect(preview.items.map(\.type) == [1, 3])
        #expect(preview.problems.isEmpty)
        #expect(json(preview.items).contains("4111111111111111"))
        // The note stays with the first item only.
        #expect(preview.items[0].json["notes"] as? String == "branch 12")
        #expect(preview.items[1].json["notes"] == nil)
        let cardDict = try #require(preview.items[1].json["card"] as? [String: Any])
        #expect(cardDict["expMonth"] as? String == "4" && cardDict["expYear"] as? String == "2030")
    }

    @Test func everyCardInAnItemIsKept() throws {
        let preview = try VaultImport.credentialExchange(wrap([item("Cards", [card("4111111111111111"), card("5500000000000004")])]))
        #expect(preview.items.map(\.type) == [3, 3])
        #expect(json(preview.items).contains("4111111111111111") && json(preview.items).contains("5500000000000004"))
    }

    @Test func cardAndIdentityAreBothKept() throws {
        let preview = try VaultImport.credentialExchange(wrap([item("Me", [
            card("4111111111111111"),
            .personName(.init(title: nil, given: f("Ann"), givenInformal: nil, given2: nil, surnamePrefix: nil,
                              surname: f("Lee"), surname2: nil, credentials: nil, generation: nil)),
        ])]))
        #expect(preview.items.map(\.type) == [3, 4])
        let identity = try #require(preview.items[1].json["identity"] as? [String: Any])
        #expect(identity["firstName"] as? String == "Ann" && identity["lastName"] as? String == "Lee")
    }

    @Test func wifiAndGeneratedPasswordsAreKept() throws {
        let preview = try VaultImport.credentialExchange(wrap([
            item("Home", [.wifi(.init(ssid: f("HomeNet"), networkSecurityType: f("wpa3-personal"), passphrase: f("hunter22", .concealedString)))]),
            item("Spare", [.generatedPassword(.init(password: "Zq9!xx"))]),
        ]))
        #expect(preview.problems.isEmpty)
        #expect(preview.items.map(\.type) == [2, 2])
        let wifiFields = try #require(preview.items[0].json["fields"] as? [[String: Any]])
        #expect(wifiFields.contains { $0["name"] as? String == "Network Name" && $0["value"] as? String == "HomeNet" })
        #expect(wifiFields.contains { $0["name"] as? String == "Password" && $0["type"] as? Int == 1 })
        #expect(json([preview.items[1]]).contains("Zq9!xx"))
    }

    @Test func onlyUnusableItemsStillOpenThePreviewWithReasons() throws {
        let rsaPasskey = ASImportableCredential.passkey(.init(
            credentialID: Data([1, 2]), relyingPartyIdentifier: "example.com", userName: "u", userDisplayName: "",
            userHandle: Data(), key: P384.Signing.PrivateKey().derRepresentation))
        let preview = try VaultImport.credentialExchange(wrap([item("Old", [rsaPasskey])]))
        #expect(preview.items.isEmpty)
        #expect(preview.problems == [.unsupportedPasskeyAlgorithm(item: "Old")])
        #expect(throws: ImportError.empty) { try VaultImport.credentialExchange(wrap([])) }
    }

    @Test func sshKeysArriveAsOpenSSH() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pkcs8 = Data([0x30, 0x2E, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]) + key.rawRepresentation
        let preview = try VaultImport.credentialExchange(wrap([item("Deploy", [
            .sshKey(.init(keyType: "ssh-ed25519", privateKey: pkcs8, keyComment: "deploy@ci",
                          creationDate: nil, expiryDate: nil, keyGenerationSource: nil)),
            .sshKey(.init(keyType: "ssh-dss", privateKey: Data([1, 2, 3]), keyComment: nil,
                          creationDate: nil, expiryDate: nil, keyGenerationSource: nil)),
        ])]))
        #expect(preview.items.map(\.type) == [5])
        #expect(preview.problems == [.unsupportedCredential(item: "Deploy", kind: "SSH Key (ssh-dss)")])
        let ssh = try #require(preview.items[0].json["sshKey"] as? [String: Any])
        let pem = try #require(ssh["privateKey"] as? String)
        let parsed = try SSHPrivateKey(pem: pem)
        #expect(parsed.publicBlob.suffix(32) == key.publicKey.rawRepresentation)
        #expect(parsed.comment == "deploy@ci")
        #expect(ssh["publicKey"] as? String == parsed.authorizedKey)
        #expect(ssh["keyFingerprint"] as? String == parsed.fingerprint)
    }

    // MARK: Export

    @Test func exportsAVaultThatImportsBackUnchanged() throws {
        let passkey = P256.Signing.PrivateKey()
        let credentialGUID = "0f8a3b1c-2d4e-4f60-8a7b-9c0d1e2f3a4b"
        let ssh = SSHKeyPair.generateEd25519(comment: "me@mac")
        let folderID = "7d6c5b4a-3928-4716-a5b4-c3d2e1f00918"
        let items: [[String: Any]] = [
            ["id": "11111111-1111-4111-8111-111111111111", "type": 1, "name": "GitHub", "favorite": true,
             "folderId": folderID, "notes": "recovery in safe",
             "fields": [["name": "PIN", "value": "1234", "type": 1], ["name": "Linked", "value": NSNull(), "type": 3, "linkedId": 100]],
             "creationDate": "2025-01-02T03:04:05.000Z", "revisionDate": "2025-02-03T04:05:06.000Z",
             "login": ["username": "octo", "password": "s3cret",
                       "totp": "otpauth://totp/GitHub:octo?secret=JBSWY3DPEHPK3PXP&algorithm=SHA256&digits=8&period=60&issuer=GitHub",
                       "uris": [["uri": "https://github.com/login", "match": NSNull()]],
                       "fido2Credentials": [["credentialId": credentialGUID, "keyType": "public-key", "keyAlgorithm": "ECDSA",
                                             "keyCurve": "P-256", "keyValue": passkey.derRepresentation.base64URLEncoded,
                                             "rpId": "github.com", "userHandle": Data("u-1".utf8).base64URLEncoded,
                                             "userName": "octo", "userDisplayName": "Octo Cat", "counter": "0",
                                             "discoverable": "true", "creationDate": "2025-01-02T03:04:05.000Z"]]]],
            ["id": "22222222-2222-4222-8222-222222222222", "type": 3, "name": "Visa",
             "card": ["cardholderName": "Ann Lee", "number": "4111111111111111", "code": "123", "brand": "Visa",
                      "expMonth": "4", "expYear": "2030"]],
            ["id": "33333333-3333-4333-8333-333333333333", "type": 4, "name": "Me",
             "identity": ["firstName": "Ann", "lastName": "Lee", "address1": "1 Main St", "city": "Springfield",
                          "postalCode": "12345", "country": "US", "email": "ann@example.com", "passportNumber": "P123"]],
            ["id": "44444444-4444-4444-8444-444444444444", "type": 5, "name": "Laptop key",
             "sshKey": ["privateKey": ssh.privateKey, "publicKey": ssh.publicKey, "keyFingerprint": ssh.fingerprint]],
            ["id": "55555555-5555-4555-8555-555555555555", "type": 2, "name": "Wi-Fi codes", "notes": "guest: abc",
             "secureNote": ["type": 0]],
            ["id": "66666666-6666-4666-8666-666666666666", "type": 5, "name": "Broken key",
             "sshKey": ["privateKey": "not a key"]],
        ]
        let result = CredentialExchangeExport.data(
            groups: [["id": folderID, "name": "Work"]], items: items, accountId: "acct-1", email: "ann@example.com")
        #expect(result.itemCount == 5)
        #expect(result.skipped == [.init(item: "Broken key", reason: "SSH key couldn't be converted")])
        #expect(result.data.exporterRelyingPartyIdentifier == CredentialExchangeExport.exporterIdentifier)
        let account = try #require(result.data.accounts.first)
        #expect(account.collections.map(\.title) == ["Work"])
        #expect(account.collections.first?.items.count == 1)

        // The payload survives encoding, as the system passes it on.
        let encoded = try JSONEncoder().encode(result.data)
        let decoded = try JSONDecoder().decode(ASExportedCredentialData.self, from: encoded)

        let preview = try VaultImport.credentialExchange(decoded)
        #expect(preview.problems.isEmpty)
        #expect(preview.folders == ["Work"])
        let byName = Dictionary(grouping: preview.items, by: \.name)

        let github = try #require(byName["GitHub"]?.first)
        #expect(github.folder == 0)
        #expect(github.json["favorite"] as? Bool == true)
        #expect(github.json["notes"] as? String == "recovery in safe")
        let login = try #require(github.json["login"] as? [String: Any])
        #expect(login["username"] as? String == "octo" && login["password"] as? String == "s3cret")
        let totpURI = try #require(login["totp"] as? String)
        let totp = try #require(TOTP(totpURI))
        #expect(totp.digits == 8 && totp.period == 60 && totp.algorithm == .sha256)
        #expect(totp.secret == TOTP("JBSWY3DPEHPK3PXP")?.secret)
        #expect((login["uris"] as? [[String: Any]])?.first?["uri"] as? String == "https://github.com/login")
        let fido = try #require((login["fido2Credentials"] as? [[String: Any]])?.first)
        #expect(Passkey.rawCredentialID(fido["credentialId"] as? String ?? "") == Passkey.rawCredentialID(credentialGUID))
        #expect(fido["keyValue"] as? String == passkey.derRepresentation.base64URLEncoded)
        #expect(fido["userHandle"] as? String == Data("u-1".utf8).base64URLEncoded)
        let fields = github.json["fields"] as? [[String: Any]] ?? []
        #expect(fields.count == 1 && fields[0]["name"] as? String == "PIN" && fields[0]["type"] as? Int == 1)

        let visa = try #require(byName["Visa"]?.first?.json["card"] as? [String: Any])
        #expect(visa["number"] as? String == "4111111111111111" && visa["code"] as? String == "123")
        #expect(visa["expMonth"] as? String == "4" && visa["expYear"] as? String == "2030")

        let me = try #require(byName["Me"]?.first)
        let identity = try #require(me.json["identity"] as? [String: Any])
        #expect(identity["firstName"] as? String == "Ann" && identity["address1"] as? String == "1 Main St")
        #expect(identity["passportNumber"] as? String == "P123")
        #expect((me.json["fields"] as? [[String: Any]])?.contains { $0["value"] as? String == "ann@example.com" } == true)

        let laptop = try #require(byName["Laptop key"]?.first?.json["sshKey"] as? [String: Any])
        #expect(laptop["keyFingerprint"] as? String == ssh.fingerprint)
        #expect(laptop["publicKey"] as? String == ssh.publicKey)

        #expect(byName["Wi-Fi codes"]?.first?.json["notes"] as? String == "guest: abc")
    }
}
#endif
