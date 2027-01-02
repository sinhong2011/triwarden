import TriCrypto
import VaultwardenAPI
import XCTest

final class ImportComparisonTests: XCTestCase {
    private func login(_ id: String = "login", password: String? = "vault-password", notes: String? = nil) -> VaultItem {
        VaultItem(id: id, accountId: "work", name: "Store", username: "alex", host: "example.org",
                  password: password, totp: nil, notes: notes, uris: ["https://example.org/login"], favorite: false)
    }

    private func chrome(_ rows: [[String]]) throws -> ImportPreview {
        let csv = CSV.write([["name", "url", "username", "password", "note"]] + rows)
        return try VaultImport.preview(Data(csv.utf8))
    }

    private func bitwarden(_ items: [[String: Any]]) throws -> ImportPreview {
        let data = try JSONSerialization.data(withJSONObject: ["encrypted": false, "items": items] as [String: Any])
        return try VaultImport.preview(data)
    }

    private func compare(_ preview: ImportPreview, to items: [VaultItem],
                         account: String = "work", organization: String? = nil) -> [ImportComparison.Row] {
        ImportComparison(preview: preview, existing: items, accountID: account, organizationID: organization).rows
    }

    func testIdenticalAndChangedCSVRowsRetainTheirIndividualFilePositions() throws {
        let preview = try chrome([
            ["Store", "https://example.org/login", "alex", "vault-password", ""],
            ["Store", "https://example.org/login", "alex", "file-password", ""],
            ["Store", "https://example.org/login", "alex", "vault-password", "file-note,\nsecond line"],
            ["Store", "https://example.org/login", "alex", "file-password", "file-note"],
            ["Store", "https://example.org/login", "alex", "file-password", ""]
        ])
        let rows = compare(preview, to: [login()])
        XCTAssertEqual(rows.map(\.id), Array(preview.items.indices))
        XCTAssertEqual(rows.map(\.match), [.identical, .changed([.password]), .changed([.notes]),
                                          .changed([.password, .notes]), .changed([.password])])
        XCTAssertTrue(rows.allSatisfy { $0.existingID == "login" })
        // The comparison can be held by the UI, but should have no copies of either side's secrets.
        for value in ["vault-password", "file-password", "file-note"] {
            XCTAssertFalse(String(reflecting: rows).contains(value))
        }
    }

    func testPasswordComparisonIsByteExactAndDoesNotTrimOrFold() throws {
        let original = "caf\u{E9}"
        let passwords = [original, "cafe\u{301}", "CAFÉ", "café ", ""]
        let preview = try chrome(passwords.map { ["Store", "https://example.org/login", "alex", $0, ""] })
        let rows = compare(preview, to: [login(password: original)])
        XCTAssertEqual(rows.map(\.match), [.identical, .changed([.password]), .changed([.password]),
                                          .changed([.password]), .changed([.password])])
    }

    func testDifferentUsernameOrSiteIsNewAndARenamedLoginIsNotSilentlySkipped() throws {
        let preview = try chrome([
            ["Store", "https://example.org/login", "other", "vault-password", ""],
            ["Store", "https://other.example.org/login", "alex", "vault-password", ""],
            ["商店", "https://example.org/login", "alex", "vault-password", ""]
        ])
        let rows = compare(preview, to: [login()])
        XCTAssertEqual(rows.map(\.match), [.new, .new, .changed([.name])])
        XCTAssertEqual(rows.map(\.existingID), [nil, nil, "login"])
    }

    func testOnlyTheSelectedAccountAndVaultSupplyMatches() throws {
        let preview = try chrome([["Store", "https://example.org/login", "alex", "vault-password", ""]])
        var home = login("same-id")
        home.accountId = "home"
        var team = login("shared")
        team.organizationId = "team"
        var trashed = login("trash")
        trashed.isDeleted = true
        let unrelated = [home, team, trashed]
        XCTAssertEqual(compare(preview, to: unrelated).first?.match, .new)
        XCTAssertEqual(compare(preview, to: unrelated, organization: "other").first?.match, .new)
        XCTAssertEqual(compare(preview, to: unrelated, organization: "team").first?.existingID, "shared")
        let all = unrelated + [login("same-id", password: "different")]
        XCTAssertEqual(compare(preview, to: all).first?.match, .changed([.password]))
        XCTAssertEqual(compare(preview, to: all, account: "home").first?.match, .identical)
    }

    func testAnyExactMatchWinsRegardlessOfVaultOrdering() throws {
        let preview = try chrome([["Store", "https://example.org/login", "alex", "vault-password", ""]])
        let items = [login("old", password: "different"), login("exact"), login("annotated", notes: "vault-note")]
        for order in [items, Array(items.reversed())] {
            let row = try XCTUnwrap(compare(preview, to: order).first)
            XCTAssertEqual(row.match, .identical)
            XCTAssertEqual(row.existingID, "exact")
        }
    }

    func testCaseOnlyTitleChangeStillFindsTheLoginAndPrefersAnExactTitle() throws {
        let preview = try chrome([["STORE", "https://example.org/login", "alex", "vault-password", ""]])
        let similar = login("a")
        var exact = login("b")
        exact.name = "STORE"
        XCTAssertEqual(compare(preview, to: [similar]).first?.match, .changed([.name]))
        let match = try XCTUnwrap(compare(preview, to: [similar, exact]).first)
        XCTAssertEqual(match.match, .identical)
        XCTAssertEqual(match.existingID, "b")
    }

    func testActiveCopyIsPreferredAndItsRevisionTracksChangesAfterReview() throws {
        let preview = try chrome([["Store", "https://example.org/login", "alex", "file-password", ""]])
        var archived = login("a")
        archived.archived = .now
        var active = login("b")
        active.revised = Date(timeIntervalSince1970: 100)
        let row = try XCTUnwrap(compare(preview, to: [archived, active]).first)
        XCTAssertEqual(row.existingID, "b")
        XCTAssertEqual(row.revision, active.revised)
        active.revised = Date(timeIntervalSince1970: 200)
        XCTAssertNotEqual(compare(preview, to: [active, archived]), [row])
        XCTAssertEqual(compare(preview, to: [archived]).first?.existingID, "a")
    }

    func testBitwardenJSONCodeSecondaryWebsiteAndHiddenFieldsAreNotIdentical() throws {
        let loginData: [String: Any] = ["username": "alex", "password": "vault-password",
                                       "uris": [["uri": "https://example.org/login"]]]
        let original: [String: Any] = ["type": 1, "name": "Store", "login": loginData]
        var withCode = original
        withCode["login"] = loginData.merging(["totp": "JBSWY3DPEHPK3PXP"]) { _, new in new }
        var withSite = original
        let sites = [["uri": "https://example.org/login"], ["uri": "https://shop.example.org"]]
        withSite["login"] = loginData.merging(["uris": sites]) { _, new in new }
        var withField = original
        withField["fields"] = [["type": 1, "name": "Recovery", "value": "hidden-value"] as [String: Any]]
        let rows = compare(try bitwarden([original, withCode, withSite, withField]), to: [login()])
        XCTAssertEqual(rows.map(\.match), [.identical, .changed([.totp]), .changed([.websites]), .changed([.customFields])])
        XCTAssertFalse(String(reflecting: rows).contains("hidden-value"))
    }

    func testPasskeyIDsMatchAcrossEncodingsButMustAllBelongToOneItem() throws {
        let guid = "00010203-0405-0607-0809-0a0b0c0d0e0f"
        let encoded = "b64.AAECAwQFBgcICQoLDA0ODw"
        let other = "b64.AQIDBA"
        func entry(_ ids: [String]) -> [String: Any] {
            let details: [String: Any] = ["username": "alex", "uris": [["uri": "https://example.org/login"]],
                                           "fido2Credentials": ids.map { ["credentialId": $0] }]
            return ["type": 1, "name": "Store", "login": details]
        }
        let preview = try bitwarden([entry([encoded]), entry([other]), entry([encoded, other])])
        var first = login("first")
        first.passkeys = [PasskeyCredential(credentialId: guid, keyValue: "unused", rpId: "example.org")]
        var second = login("second")
        second.passkeys = [PasskeyCredential(credentialId: other, keyValue: "unused", rpId: "example.org")]
        XCTAssertEqual(compare(preview, to: [first]).map(\.match), [.likelyDuplicate, .new, .new])
        let both = compare(preview, to: [first, second])
        XCTAssertEqual(both.map(\.match), [.likelyDuplicate, .likelyDuplicate, .new])
        XCTAssertEqual(both.map(\.existingID), ["first", "second", nil])
    }

    func testKnownPasskeyDoesNotHideChangedLoginDataInTheSameEntry() throws {
        let id = "b64.AAECAwQFBgcICQoLDA0ODw"
        var saved = login()
        saved.passkeys = [PasskeyCredential(credentialId: id, keyValue: "unused", rpId: "example.org")]
        let details: [String: Any] = ["fido2Credentials": [["credentialId": id]], "password": "changed"]
        let preview = try bitwarden([["name": "Imported store", "type": 1, "login": details, "notes": "file-note"]])
        let row = try XCTUnwrap(compare(preview, to: [saved]).first)
        XCTAssertEqual(row.existingID, "login")
        XCTAssertEqual(row.match, .changed([.password, .notes]))
    }

    func testOrdinaryLoginIsNotIdenticalWhenOnlyTheSavedLoginHasAPasskey() throws {
        var saved = login()
        saved.hasPasskey = true
        let preview = try chrome([
            ["Store", "https://example.org/login", "alex", "vault-password", ""],
            ["Store", "https://example.org/login", "alex", "new-password", ""]
        ])
        XCTAssertEqual(compare(preview, to: [saved]).map(\.match), [.changed([.passkey]), .changed([.password, .passkey])])
    }

    func testNoteComparesContentIndependentlyOfItsDisplaySubtitle() throws {
        let preview = try bitwarden([["name": "Store", "type": 2, "notes": "note text"]])
        let note = VaultItem(id: "note", accountId: "work", kind: .note, name: "Store", username: nil,
                             host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        var card = note
        card.kind = .card
        XCTAssertEqual(compare(preview, to: [note]).first?.match, .changed([.notes]))
        XCTAssertEqual(compare(preview, to: [card]).first?.match, .new)
        let same = VaultItem(id: "same", accountId: "work", kind: .note, name: "Store", username: "note text",
                             host: nil, password: nil, totp: nil, notes: "note text", favorite: false)
        let review = ImportReview(preview: preview, existing: [note, same], accountID: "work", organizationID: nil)
        XCTAssertEqual(review.comparison.rows.first?.existingID, "same")
        XCTAssertTrue(review.included(in: preview).isEmpty)
    }

    func testSameNameAPIKeysKeepTheDifferentValueAndMaskItDuringReview() throws {
        func key(_ value: String) -> [String: Any] {
            ["type": 2, "name": "Dev", "fields": [["name": "api-key", "type": 1, "value": value] as [String: Any]]]
        }
        var saved = VaultItem(id: "key", accountId: "work", kind: .note, name: "Dev", username: nil,
                              host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        saved.customFields = [.init(name: "api-key", value: "old-secret", kind: .hidden)]
        saved.reprompt = true
        var original = key("old-secret"), rotated = key("new-secret")
        original["reprompt"] = 1
        rotated["reprompt"] = 1
        let file = try bitwarden([original, rotated, ["name": "Another", "type": 2]])
        let review = ImportReview(preview: file, existing: [saved], accountID: "work", organizationID: nil)
        XCTAssertEqual(review.comparison.rows.map(\.match), [.identical, .changed([.apiKey]), .new])
        XCTAssertEqual(review.included(in: file).map(\.name), ["Dev", "Another"])
        XCTAssertFalse(String(reflecting: review).contains("-secret"))
        let row = review.comparison.rows[1]
        let reveal = ImportReview.Reveal(reviewID: review.id, rowID: row.id, field: .apiKey, verified: false)
        XCTAssertNil(review.values(for: row, field: .apiKey, reveal: reveal, in: file, existing: [saved]))
        let approved = ImportReview.Reveal(reviewID: review.id, rowID: row.id, field: .apiKey, verified: true)
        let values = try XCTUnwrap(review.values(for: row, field: .apiKey, reveal: approved, in: file, existing: [saved]))
        XCTAssertEqual(values.saved, "old-secret")
        XCTAssertEqual(values.incoming, "new-secret")
    }

    func testCardsIdentitiesAndSSHKeysUsePropertiesInsteadOfSubtitle() throws {
        for (kind, object, property) in [(VaultItem.Kind.card, "card", "number"), (.identity, "identity", "email"),
                                          (.sshKey, "sshKey", "privateKey"), (.passport, "passport", "passportNumber")] {
            var saved = VaultItem(id: "one", accountId: "work", kind: kind, name: "Store", username: "Display",
                                  host: nil, password: nil, totp: nil, notes: nil, favorite: false)
            saved.properties = [property: "first"]
            let file = try bitwarden([["type": kind.rawValue, "name": "Store", object: [property: "first"]],
                                      ["type": kind.rawValue, "name": "Store", object: [property: "different"]]])
            let review = ImportReview(preview: file, existing: [saved], accountID: "work", organizationID: nil)
            XCTAssertEqual(review.comparison.rows.map(\.match), [.identical, .changed([.property(property)])])
            XCTAssertEqual(review.included(in: file).count, 1)
        }
    }
}
