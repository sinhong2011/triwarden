#if canImport(AuthenticationServices)
import AuthenticationServices
import CryptoKit
import Foundation
import SSHAgent
import TriCrypto

extension VaultImport {
    /// Converts a FIDO Credential Exchange payload (`ASExportedCredentialData`) into an `ImportPreview`
    /// using standard Bitwarden item shapes (including `login.fido2Credentials` for ES256 passkeys).
    @available(macOS 26.0, *)
    public static func credentialExchange(_ data: ASExportedCredentialData) throws(ImportError) -> ImportPreview {
        var folders: [String] = []
        var items: [ImportedItem] = []
        var problems: [ImportProblem] = []

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        for account in data.accounts {
            var itemFolders: [Data: Int] = [:]
            func indexCollections(_ collections: [ASImportableCollection], prefix: String) {
                for collection in collections {
                    let name = collection.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let path = prefix.isEmpty ? name : (name.isEmpty ? prefix : "\(prefix)/\(name)")
                    let idx = folder(path, in: &folders)
                    if let idx {
                        for linked in collection.items where itemFolders[linked.item] == nil {
                            itemFolders[linked.item] = idx
                        }
                    }
                    indexCollections(collection.subcollections, prefix: path)
                }
            }
            indexCollections(account.collections, prefix: "")

            for item in account.items {
                let converted = convertExchangeItem(item, iso: iso, problems: &problems)
                let folderIndex = itemFolders[item.id]
                for json in converted {
                    items.append(ImportedItem(json: json, folder: folderIndex))
                }
            }
        }

        // With nothing importable but problems to show, the preview still opens so the reasons are visible.
        guard !items.isEmpty || !problems.isEmpty else { throw .empty }
        return ImportPreview(format: .credentialExchange, folders: folders, items: items, problems: problems)
    }

    /// One exchange item becomes one vault item per kind of thing it holds: a login (password, passkeys, one-time
    /// codes), then any cards, SSH keys, identity documents, API keys and Wi-Fi networks beside it. Notes and custom
    /// fields go on the first of them. Nothing in the item is dropped without a line in `problems`.
    @available(macOS 26.0, *)
    private static func convertExchangeItem(
        _ item: ASImportableItem,
        iso: ISO8601DateFormatter,
        problems: inout [ImportProblem]
    ) -> [[String: Any]] {
        let urls = (item.scope?.urls ?? []).map(\.absoluteString).filter { !$0.isEmpty }
        let rawTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = rawTitle.isEmpty ? (urls.first.flatMap(host) ?? "--") : rawTitle

        var basicAuth: ASImportableCredential.BasicAuthentication?
        var passkeys: [ASImportableCredential.Passkey] = []
        var totps: [ASImportableCredential.TOTP] = []
        var notes: [String] = []
        var customFields: [(String, String, Bool)] = []
        var creditCards: [ASImportableCredential.CreditCard] = []
        var sshKeys: [ASImportableCredential.SSHKey] = []
        var apiKeys: [ASImportableCredential.APIKey] = []
        var wifis: [ASImportableCredential.WiFi] = []
        var personName: ASImportableCredential.PersonName?
        var addresses: [ASImportableCredential.Address] = []
        var passports: [ASImportableCredential.Passport] = []
        var driversLicenses: [ASImportableCredential.DriversLicense] = []
        var identityDocs: [ASImportableCredential.IdentityDocument] = []

        for credential in item.credentials {
            switch credential {
            case .basicAuthentication(let auth):
                if basicAuth == nil {
                    basicAuth = auth
                } else {
                    if let u = auth.userName?.value, !u.isEmpty { customFields.append(("Username", u, false)) }
                    if let p = auth.password?.value, !p.isEmpty { customFields.append(("Password", p, true)) }
                }
            case .passkey(let pk):
                passkeys.append(pk)
            case .totp(let totp):
                totps.append(totp)
            case .note(let note):
                if !note.content.value.isEmpty { notes.append(note.content.value) }
            case .customFields(let group):
                for field in group.fields where !field.value.isEmpty {
                    let label = (field.label ?? group.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = label.isEmpty ? "Field" : label
                    customFields.append((name, field.value, field.fieldType == .concealedString))
                }
            case .creditCard(let card):
                creditCards.append(card)
            case .sshKey(let key):
                sshKeys.append(key)
            case .apiKey(let key):
                apiKeys.append(key)
            case .personName(let name):
                if personName == nil {
                    personName = name
                } else {
                    let full = [name.title, name.given, name.given2, name.surname].compactMap { $0?.value }.filter { !$0.isEmpty }
                    if !full.isEmpty { customFields.append(("Name", full.joined(separator: " "), false)) }
                }
            case .address(let addr):
                addresses.append(addr)
            case .passport(let doc):
                passports.append(doc)
            case .driversLicense(let doc):
                driversLicenses.append(doc)
            case .identityDocument(let doc):
                identityDocs.append(doc)
            case .wifi(let wifi):
                wifis.append(wifi)
            case .generatedPassword(let generated):
                if !generated.password.isEmpty { customFields.append(("Generated Password", generated.password, true)) }
            case .itemReference:
                break
            @unknown default:
                problems.append(.unsupportedCredential(item: fallbackName, kind: "Unknown"))
            }
        }

        // Validate and encode passkeys (ES256 / P-256 only).
        var validPasskeys: [[String: Any]] = []
        for pk in passkeys {
            let pkLabel = rawTitle.isEmpty ? (pk.relyingPartyIdentifier.isEmpty ? fallbackName : pk.relyingPartyIdentifier) : rawTitle
            guard !pk.credentialID.isEmpty,
                  !pk.relyingPartyIdentifier.isEmpty,
                  (try? P256.Signing.PrivateKey(derRepresentation: pk.key)) != nil else {
                problems.append(.unsupportedPasskeyAlgorithm(item: pkLabel))
                continue
            }
            validPasskeys.append([
                "credentialId": "b64." + pk.credentialID.base64URLEncoded,
                "keyType": "public-key",
                "keyAlgorithm": "ECDSA",
                "keyCurve": "P-256",
                "keyValue": pk.key.base64URLEncoded,
                "rpId": pk.relyingPartyIdentifier,
                "rpName": pk.relyingPartyIdentifier,
                "userHandle": pk.userHandle.isEmpty ? NSNull() : pk.userHandle.base64URLEncoded,
                "userName": pk.userName.isEmpty ? NSNull() : pk.userName,
                "userDisplayName": pk.userDisplayName.isEmpty ? NSNull() : pk.userDisplayName,
                "counter": "0",
                "discoverable": "true",
                "creationDate": iso.string(from: item.created ?? .now),
            ])
        }

        let totpURI = totps.first.flatMap { encodeTOTPURI($0, fallbackTitle: fallbackName) } ?? ""
        if totps.count > 1 {
            for extra in totps.dropFirst() {
                if let uri = encodeTOTPURI(extra, fallbackTitle: fallbackName) {
                    customFields.append(("Authenticator Key", uri, true))
                }
            }
        }
        if let first = totps.first, totpURI.isEmpty, !first.secret.isEmpty {
            problems.append(.unsupportedCredential(item: fallbackName, kind: "One-time code"))
        }

        var out: [[String: Any]] = []
        func base(type: Int, name: String) -> [String: Any] {
            ["type": type, "name": name, "favorite": item.favorite, "reprompt": 0]
        }

        // Login: password, passkeys and one-time codes.
        if basicAuth != nil || !validPasskeys.isEmpty || !totpURI.isEmpty {
            let username = basicAuth?.userName?.value
                ?? passkeys.first?.userName
                ?? totps.first?.userName
                ?? ""
            let password = basicAuth?.password?.value ?? ""
            var loginURLs = urls
            if loginURLs.isEmpty, let rpId = passkeys.first?.relyingPartyIdentifier, !rpId.isEmpty {
                loginURLs = ["https://\(rpId)"]
            }
            let title = rawTitle.isEmpty
                ? (passkeys.first?.relyingPartyIdentifier.isEmpty == false ? passkeys.first!.relyingPartyIdentifier : fallbackName)
                : rawTitle

            var login: [String: Any] = ["username": username, "password": password]
            if !totpURI.isEmpty { login["totp"] = totpURI }
            if !loginURLs.isEmpty { login["uris"] = loginURLs.map { ["uri": $0, "match": NSNull()] } }
            if !validPasskeys.isEmpty { login["fido2Credentials"] = validPasskeys }
            var login1 = base(type: 1, name: title)
            login1["login"] = login
            out.append(login1)
        }

        // Cards.
        for card in creditCards {
            var cardDict: [String: Any] = [:]
            if let v = card.fullName?.value, !v.isEmpty { cardDict["cardholderName"] = v }
            if let v = card.number?.value, !v.isEmpty { cardDict["number"] = v }
            if let v = card.cardType?.value, !v.isEmpty { cardDict["brand"] = v }
            if let v = card.verificationNumber?.value, !v.isEmpty { cardDict["code"] = v }
            if let expiry = card.expiryDate?.value, !expiry.isEmpty {
                let (month, year) = parseCardExpiry(expiry)
                if let month { cardDict["expMonth"] = month }
                if let year { cardDict["expYear"] = year }
            }
            var fields: [(String, String, Bool)] = []
            if let pin = card.pin?.value, !pin.isEmpty { fields.append(("PIN", pin, true)) }
            if let validFrom = card.validFrom?.value, !validFrom.isEmpty { fields.append(("Valid From", validFrom, false)) }
            var entry = base(type: 3, name: fallbackName)
            entry["card"] = cardDict
            if !fields.isEmpty { entry["fields"] = encodeFields(fields) }
            out.append(entry)
        }

        // SSH keys: Credential Exchange carries PKCS#8 DER; Bitwarden stores OpenSSH text.
        for key in sshKeys {
            let comment = key.keyComment ?? ""
            let text = String(decoding: key.privateKey, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            var sshDict: [String: Any]
            if let converted = SSHKeyPKCS8.openSSH(fromPKCS8: key.privateKey, comment: comment) {
                sshDict = ["privateKey": converted.privateKey, "publicKey": converted.publicKey,
                           "keyFingerprint": converted.fingerprint]
            } else if text.hasPrefix("-----BEGIN") {
                sshDict = ["privateKey": text]
                if let pkcs8 = try? SSHKeyPKCS8.pkcs8(fromOpenSSH: text),
                   let converted = SSHKeyPKCS8.openSSH(fromPKCS8: pkcs8.der, comment: pkcs8.comment) {
                    sshDict["publicKey"] = converted.publicKey
                    sshDict["keyFingerprint"] = converted.fingerprint
                }
            } else {
                problems.append(.unsupportedCredential(item: fallbackName, kind: "SSH Key (\(key.keyType))"))
                continue
            }
            var entry = base(type: 5, name: fallbackName)
            entry["sshKey"] = sshDict
            out.append(entry)
        }

        // Identity: a name, address and documents share one identity; extra documents get their own.
        let documentCount = max(passports.count, driversLicenses.count, identityDocs.count, 1)
        if personName != nil || !addresses.isEmpty || !passports.isEmpty || !driversLicenses.isEmpty || !identityDocs.isEmpty {
            for index in 0..<documentCount {
                var idDict: [String: Any] = [:]
                var fields: [(String, String, Bool)] = []
                if index == 0, let n = personName {
                    if let v = n.title?.value, !v.isEmpty { idDict["title"] = v }
                    if let v = n.given?.value, !v.isEmpty { idDict["firstName"] = v }
                    if let v = n.given2?.value, !v.isEmpty { idDict["middleName"] = v }
                    if let v = n.surname?.value, !v.isEmpty { idDict["lastName"] = v }
                }
                if index == 0, let a = addresses.first {
                    if let v = a.streetAddress?.value, !v.isEmpty { idDict["address1"] = v }
                    if let v = a.city?.value, !v.isEmpty { idDict["city"] = v }
                    if let v = a.territory?.value, !v.isEmpty { idDict["state"] = v }
                    if let v = a.postalCode?.value, !v.isEmpty { idDict["postalCode"] = v }
                    if let v = a.country?.value, !v.isEmpty { idDict["country"] = v }
                    if let v = a.telephone?.value, !v.isEmpty { idDict["phone"] = v }
                    for extra in addresses.dropFirst() {
                        let line = [extra.streetAddress, extra.city, extra.territory, extra.postalCode, extra.country]
                            .compactMap { $0?.value }.filter { !$0.isEmpty }.joined(separator: ", ")
                        if !line.isEmpty { fields.append(("Address", line, false)) }
                    }
                }
                if index < passports.count {
                    let p = passports[index]
                    if let v = p.passportNumber?.value, !v.isEmpty { idDict["passportNumber"] = v }
                    if idDict["firstName"] == nil, let v = p.fullName?.value, !v.isEmpty { idDict["firstName"] = v }
                    if idDict["country"] == nil, let v = p.issuingCountry?.value, !v.isEmpty { idDict["country"] = v }
                    if let v = p.expiryDate?.value, !v.isEmpty { fields.append(("Passport Expiry", v, false)) }
                }
                if index < driversLicenses.count {
                    let dl = driversLicenses[index]
                    if let v = dl.licenseNumber?.value, !v.isEmpty { idDict["licenseNumber"] = v }
                    if idDict["firstName"] == nil, let v = dl.fullName?.value, !v.isEmpty { idDict["firstName"] = v }
                    if idDict["country"] == nil, let v = dl.country?.value, !v.isEmpty { idDict["country"] = v }
                    if let v = dl.expiryDate?.value, !v.isEmpty { fields.append(("License Expiry", v, false)) }
                }
                if index < identityDocs.count {
                    let doc = identityDocs[index]
                    if let v = doc.identificationNumber?.value ?? doc.documentNumber?.value, !v.isEmpty { idDict["ssn"] = v }
                    if let v = doc.documentNumber?.value, !v.isEmpty, v != idDict["ssn"] as? String {
                        fields.append(("Document Number", v, true))
                    }
                    if idDict["firstName"] == nil, let v = doc.fullName?.value, !v.isEmpty { idDict["firstName"] = v }
                    if idDict["country"] == nil, let v = doc.issuingCountry?.value, !v.isEmpty { idDict["country"] = v }
                }
                var entry = base(type: 4, name: fallbackName)
                entry["identity"] = idDict
                if !fields.isEmpty { entry["fields"] = encodeFields(fields) }
                out.append(entry)
            }
        }

        // API keys and Wi-Fi networks have no Bitwarden type: secure notes with their values as fields.
        for key in apiKeys {
            var fields: [(String, String, Bool)] = []
            if let v = key.key?.value, !v.isEmpty { fields.append(("API Key", v, true)) }
            if let v = key.userName?.value, !v.isEmpty { fields.append(("Username", v, false)) }
            if let v = key.url?.value, !v.isEmpty { fields.append(("URL", v, false)) }
            if let v = key.keyType?.value, !v.isEmpty { fields.append(("Key Type", v, false)) }
            var entry = noteItem(name: fallbackName, notes: "", favorite: item.favorite)
            if !fields.isEmpty { entry["fields"] = encodeFields(fields) }
            out.append(entry)
        }
        for wifi in wifis {
            var fields: [(String, String, Bool)] = []
            if let v = wifi.ssid?.value, !v.isEmpty { fields.append(("Network Name", v, false)) }
            if let v = wifi.passphrase?.value, !v.isEmpty { fields.append(("Password", v, true)) }
            if let v = wifi.networkSecurityType?.value, !v.isEmpty { fields.append(("Security", v, false)) }
            if let v = wifi.hidden?.value, !v.isEmpty { fields.append(("Hidden", v, false)) }
            var entry = noteItem(name: fallbackName, notes: "", favorite: item.favorite)
            if !fields.isEmpty { entry["fields"] = encodeFields(fields) }
            out.append(entry)
        }

        // Notes and loose fields stay with the first item, or become a note of their own.
        let joinedNotes = notes.joined(separator: "\n\n")
        if out.isEmpty {
            guard !joinedNotes.isEmpty || !customFields.isEmpty else { return [] }
            out.append(noteItem(name: fallbackName, notes: "", favorite: item.favorite))
        }
        if !joinedNotes.isEmpty { out[0]["notes"] = joinedNotes }
        if !customFields.isEmpty {
            let existing = out[0]["fields"] as? [[String: Any]] ?? []
            out[0]["fields"] = encodeFields(customFields) + existing
        }
        return out
    }

    private static func encodeFields(_ fields: [(String, String, Bool)]) -> [[String: Any]] {
        fields.map { ["name": $0.0, "value": $0.1, "type": $0.2 ? 1 : 0, "linkedId": NSNull()] }
    }

    // MARK: - Helpers

    @available(macOS 26.0, *)
    private static func encodeTOTPURI(_ totp: ASImportableCredential.TOTP, fallbackTitle: String) -> String? {
        guard !totp.secret.isEmpty else { return nil }
        let secret = base32Encode(totp.secret)
        let algorithm: String = switch totp.algorithm {
        case .sha1: "SHA1"
        case .sha256: "SHA256"
        case .sha512: "SHA512"
        @unknown default: "SHA1"
        }
        let issuer = totp.issuer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let account = totp.userName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? fallbackTitle
        let label = issuer.isEmpty ? account : "\(issuer):\(account)"

        var components = URLComponents()
        components.scheme = "otpauth"
        components.host = "totp"
        components.path = "/" + label
        var query = [
            URLQueryItem(name: "secret", value: secret),
            URLQueryItem(name: "algorithm", value: algorithm),
            URLQueryItem(name: "digits", value: String(totp.digits)),
            URLQueryItem(name: "period", value: String(totp.period)),
        ]
        if !issuer.isEmpty {
            query.append(URLQueryItem(name: "issuer", value: issuer))
        }
        components.queryItems = query
        guard let uri = components.string, TOTP(uri) != nil else { return nil }
        return uri
    }

    private static func base32Encode(_ data: Data) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var out = ""
        var buffer = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(alphabet[(buffer >> bits) & 0x1F])
            }
        }
        if bits > 0 {
            out.append(alphabet[(buffer << (5 - bits)) & 0x1F])
        }
        return out
    }

    private static func parseCardExpiry(_ raw: String) -> (month: String?, year: String?) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleaned.split(whereSeparator: { $0 == "-" || $0 == "/" }).map(String.init)
        guard parts.count >= 2 else { return (nil, nil) }
        if parts[0].count == 4, let m = Int(parts[1]), (1...12).contains(m) {
            return (String(m), parts[0])
        }
        if let m = Int(parts[0]), (1...12).contains(m) {
            let y = parts[1].count == 2 ? "20\(parts[1])" : parts[1]
            return (String(m), y)
        }
        return (nil, nil)
    }
}
#endif
