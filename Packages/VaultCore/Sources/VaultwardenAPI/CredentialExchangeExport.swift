#if canImport(AuthenticationServices)
import AuthenticationServices
import CryptoKit
import Foundation
import SSHAgent
import TriCrypto

/// Builds a FIDO Credential Exchange payload (`ASExportedCredentialData`) from the decrypted Bitwarden export shapes
/// (`VaultExport.plainVault` / `organizationVault`), for moving items straight into another password manager.
public enum CredentialExchangeExport {
    /// An item, or part of one, that the receiving app won't get, and why.
    public struct Skipped: Sendable, Equatable {
        public let item: String
        public let reason: String
    }

    @available(macOS 26.0, *)
    public struct Result {
        public let data: ASExportedCredentialData
        public let itemCount: Int
        public let skipped: [Skipped]
    }

    public static let exporterIdentifier = "io.github.sinhong2011.triwarden"

    /// - Parameters:
    ///   - groups: folders (`id`, `name`) or an organization's collections.
    ///   - items: export items; folder membership is read from `folderId`, collection membership from `collectionIds`.
    @available(macOS 26.0, *)
    public static func data(groups: [[String: Any]], items: [[String: Any]], accountId: String, email: String,
                            userName: String? = nil, now: Date = .now) -> Result {
        var skipped: [Skipped] = []
        var exported: [ASImportableItem] = []
        var members: [String: [ASImportableLinkedItem]] = [:]

        for dict in items {
            guard let item = convert(dict, skipped: &skipped) else { continue }
            exported.append(item)
            var groupIDs: [String] = []
            if let folder = dict["folderId"] as? String { groupIDs.append(folder) }
            groupIDs += dict["collectionIds"] as? [String] ?? []
            for id in groupIDs { members[id, default: []].append(ASImportableLinkedItem(item: item.id)) }
        }

        let collections: [ASImportableCollection] = groups.compactMap { group in
            guard let id = group["id"] as? String, let name = group["name"] as? String,
                  let linked = members[id], !linked.isEmpty else { return nil }
            return ASImportableCollection(id: identifier(id), created: nil, lastModified: nil, title: name, items: linked)
        }

        let account = ASImportableAccount(id: identifier(accountId), userName: userName ?? email, email: email,
                                          collections: collections, items: exported)
        let data = ASExportedCredentialData(accounts: [account], formatVersion: .v1,
                                            exporterRelyingPartyIdentifier: exporterIdentifier,
                                            exporterDisplayName: "Triwarden", timestamp: now)
        return Result(data: data, itemCount: exported.count, skipped: skipped)
    }

    // MARK: - Items

    @available(macOS 26.0, *)
    private static func convert(_ d: [String: Any], skipped: inout [Skipped]) -> ASImportableItem? {
        let name = (d["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "--"
        var credentials: [ASImportableCredential] = []
        var extra: [ASImportableEditableField] = []

        switch d["type"] as? Int {
        case 1:
            let login = d["login"] as? [String: Any] ?? [:]
            let username = string(login["username"])
            let password = string(login["password"])
            if !username.isEmpty || !password.isEmpty {
                credentials.append(.basicAuthentication(.init(
                    userName: username.isEmpty ? nil : field(username),
                    password: password.isEmpty ? nil : field(password, .concealedString))))
            }
            for passkey in login["fido2Credentials"] as? [[String: Any]] ?? [] {
                let rp = string(passkey["rpId"])
                guard let id = Passkey.rawCredentialID(string(passkey["credentialId"])), !id.isEmpty, !rp.isEmpty,
                      let key = Data(base64URL: string(passkey["keyValue"])),
                      (try? P256.Signing.PrivateKey(derRepresentation: key)) != nil else {
                    skipped.append(.init(item: name, reason: "passkey couldn't be read"))
                    continue
                }
                credentials.append(.passkey(.init(
                    credentialID: id, relyingPartyIdentifier: rp,
                    userName: string(passkey["userName"]), userDisplayName: string(passkey["userDisplayName"]),
                    userHandle: Data(base64URL: string(passkey["userHandle"])) ?? Data(), key: key)))
            }
            let totp = string(login["totp"])
            if !totp.isEmpty {
                if let parsed = TOTP(totp) {
                    let issuer = URLComponents(string: totp)?.queryItems?.first { $0.name.lowercased() == "issuer" }?.value
                    let algorithm: ASImportableCredential.TOTP.Algorithm = switch parsed.algorithm {
                    case .sha1: .sha1
                    case .sha256: .sha256
                    case .sha512: .sha512
                    }
                    credentials.append(.totp(.init(secret: parsed.secret, period: UInt16(clamping: parsed.period),
                                                   digits: UInt16(clamping: parsed.digits),
                                                   userName: username.isEmpty ? nil : username,
                                                   algorithm: algorithm, issuer: issuer)))
                } else {
                    // Steam and other formats a generic authenticator can't read: kept as text.
                    extra.append(field(totp, .concealedString, label: "Authenticator Key"))
                }
            }
        case 2:
            break
        case 3:
            let c = d["card"] as? [String: Any] ?? [:]
            let month = string(c["expMonth"]), year = string(c["expYear"])
            var expiry: ASImportableEditableField?
            if let m = Int(month), (1...12).contains(m), year.count == 4 {
                expiry = field(String(format: "%@-%02d", year, m), .yearMonth)
            } else if !month.isEmpty || !year.isEmpty {
                extra.append(field([month, year].filter { !$0.isEmpty }.joined(separator: "/"), label: "Expiration"))
            }
            credentials.append(.creditCard(.init(
                number: optional(c["number"], .concealedString), fullName: optional(c["cardholderName"]),
                cardType: optional(c["brand"]), verificationNumber: optional(c["code"], .concealedString),
                pin: nil, expiryDate: expiry, validFrom: nil)))
        case 4:
            let i = d["identity"] as? [String: Any] ?? [:]
            if ["title", "firstName", "middleName", "lastName"].contains(where: { !string(i[$0]).isEmpty }) {
                credentials.append(.personName(.init(
                    title: optional(i["title"]), given: optional(i["firstName"]), givenInformal: nil,
                    given2: optional(i["middleName"]), surnamePrefix: nil, surname: optional(i["lastName"]),
                    surname2: nil, credentials: nil, generation: nil)))
            }
            let street = ["address1", "address2", "address3"].map { string(i[$0]) }.filter { !$0.isEmpty }.joined(separator: "\n")
            if !street.isEmpty || ["city", "state", "postalCode", "country", "phone"].contains(where: { !string(i[$0]).isEmpty }) {
                credentials.append(.address(.init(
                    streetAddress: street.isEmpty ? nil : field(street), postalCode: optional(i["postalCode"]),
                    city: optional(i["city"]), territory: optional(i["state"]), country: optional(i["country"]),
                    telephone: optional(i["phone"]))))
            }
            if !string(i["passportNumber"]).isEmpty {
                credentials.append(.passport(.init(
                    issuingCountry: nil, passportType: nil, passportNumber: optional(i["passportNumber"], .concealedString),
                    nationalIdentificationNumber: nil, nationality: nil, fullName: nil, birthDate: nil, birthPlace: nil,
                    sex: nil, issueDate: nil, expiryDate: nil, issuingAuthority: nil)))
            }
            if !string(i["licenseNumber"]).isEmpty {
                credentials.append(.driversLicense(.init(
                    fullName: nil, birthDate: nil, issueDate: nil, expiryDate: nil, issuingAuthority: nil, territory: nil,
                    country: nil, licenseNumber: optional(i["licenseNumber"], .concealedString), licenseClass: nil)))
            }
            if !string(i["ssn"]).isEmpty {
                credentials.append(.identityDocument(.init(
                    issuingCountry: nil, documentNumber: nil, identificationNumber: optional(i["ssn"], .concealedString),
                    nationality: nil, fullName: nil, birthDate: nil, birthPlace: nil, sex: nil, issueDate: nil,
                    expiryDate: nil, issuingAuthority: nil)))
            }
            for (key, label, type) in [("email", "Email", ASImportableEditableField.FieldType.email),
                                       ("username", "Username", .string), ("company", "Company", .string)] {
                let value = string(i[key])
                if !value.isEmpty { extra.append(field(value, type, label: label)) }
            }
        case 5:
            let s = d["sshKey"] as? [String: Any] ?? [:]
            if let converted = try? SSHKeyPKCS8.pkcs8(fromOpenSSH: string(s["privateKey"])) {
                credentials.append(.sshKey(.init(keyType: converted.keyType, privateKey: converted.der,
                                                 keyComment: converted.comment.isEmpty ? nil : converted.comment,
                                                 creationDate: nil, expiryDate: nil, keyGenerationSource: nil)))
            } else {
                skipped.append(.init(item: name, reason: "SSH key couldn't be converted"))
                return nil
            }
        case 6:
            let b = d["bankAccount"] as? [String: Any] ?? [:]
            for f in DocumentField.bankAccount {
                let value = string(b[f.key])
                if !value.isEmpty { extra.append(field(value, f.secret ? .concealedString : .string, label: f.label)) }
            }
        case 7:
            let l = d["driversLicense"] as? [String: Any] ?? [:]
            let full = ["firstName", "middleName", "lastName"].map { string(l[$0]) }.filter { !$0.isEmpty }.joined(separator: " ")
            credentials.append(.driversLicense(.init(
                fullName: full.isEmpty ? nil : field(full), birthDate: optional(l["dateOfBirth"]),
                issueDate: optional(l["issueDate"]), expiryDate: optional(l["expirationDate"]),
                issuingAuthority: optional(l["issuingAuthority"]), territory: optional(l["issuingState"]),
                country: optional(l["issuingCountry"]), licenseNumber: optional(l["licenseNumber"], .concealedString),
                licenseClass: optional(l["licenseClass"]))))
        case 8:
            let p = d["passport"] as? [String: Any] ?? [:]
            let full = ["givenName", "surname"].map { string(p[$0]) }.filter { !$0.isEmpty }.joined(separator: " ")
            credentials.append(.passport(.init(
                issuingCountry: optional(p["issuingCountry"]), passportType: optional(p["passportType"]),
                passportNumber: optional(p["passportNumber"], .concealedString),
                nationalIdentificationNumber: optional(p["nationalIdentificationNumber"], .concealedString),
                nationality: optional(p["nationality"]), fullName: full.isEmpty ? nil : field(full),
                birthDate: optional(p["dateOfBirth"]), birthPlace: optional(p["birthPlace"]), sex: optional(p["sex"]),
                issueDate: optional(p["issueDate"]), expiryDate: optional(p["expirationDate"]),
                issuingAuthority: optional(p["issuingAuthority"]))))
        default:
            skipped.append(.init(item: name, reason: "unsupported item type"))
            return nil
        }

        let notes = string(d["notes"])
        if !notes.isEmpty { credentials.append(.note(.init(content: field(notes)))) }
        for f in d["fields"] as? [[String: Any]] ?? [] {
            let label = string(f["name"])
            let value = string(f["value"])
            switch f["type"] as? Int {
            case 1: extra.append(field(value, .concealedString, label: label))
            case 2: extra.append(field(value, .boolean, label: label))
            case 3: continue // linked to another property of the item, which is exported itself
            default: extra.append(field(value, label: label))
            }
        }
        if !extra.isEmpty { credentials.append(.customFields(.init(fields: extra))) }

        let urls = ((d["login"] as? [String: Any])?["uris"] as? [[String: Any]] ?? [])
            .compactMap { URL(string: string($0["uri"])) }.filter { $0.scheme != nil }
        let id = identifier(string(d["id"]).isEmpty ? UUID().uuidString : string(d["id"]))
        let created = date(d["creationDate"]) ?? .now
        let item = ASImportableItem(
            id: id, created: created, lastModified: date(d["revisionDate"]) ?? created, title: name,
            favorite: d["favorite"] as? Bool ?? false, scope: urls.isEmpty ? nil : ASImportableCredentialScope(urls: urls),
            credentials: credentials)
        return item
    }

    // MARK: - Helpers

    private static func string(_ value: Any?) -> String {
        switch value {
        case let s as String: s
        case let n as NSNumber: n.stringValue
        default: ""
        }
    }

    @available(macOS 26.0, *)
    private static func field(_ value: String, _ type: ASImportableEditableField.FieldType = .string,
                              label: String? = nil) -> ASImportableEditableField {
        ASImportableEditableField(id: nil, fieldType: type, value: value, label: label?.isEmpty == true ? nil : label)
    }

    @available(macOS 26.0, *)
    private static func optional(_ value: Any?, _ type: ASImportableEditableField.FieldType = .string) -> ASImportableEditableField? {
        let text = string(value)
        return text.isEmpty ? nil : field(text, type)
    }

    /// A UUID's 16 bytes, or the text itself for ids that aren't UUIDs.
    private static func identifier(_ id: String) -> Data {
        guard let uuid = UUID(uuidString: id) else { return Data(id.utf8) }
        return withUnsafeBytes(of: uuid.uuid) { Data($0) }
    }

    private static func date(_ value: Any?) -> Date? {
        let text = string(value)
        guard !text.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: text) { return d }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: text)
    }
}
#endif
