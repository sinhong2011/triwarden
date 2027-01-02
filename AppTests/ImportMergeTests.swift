import TriCrypto
import VaultwardenAPI
import XCTest

final class ImportMergeTests: XCTestCase {
    private typealias Object = [String: Any]
    private typealias Field = ImportMerge.Field
    private typealias Pick = ImportMerge.Pick
    private let site = "https://example.org"
    private let secret = "JBSWY3DPEHPK3PXP"

    private func login(_ password: String? = "old", notes: String? = "local", code: String? = nil) -> VaultItem {
        VaultItem(id: "original", accountId: "account", name: "Example", username: "alex", host: "example.org",
                  password: password, totp: code.flatMap(TOTP.init), notes: notes, totpSecret: code,
                  uri: site, uris: [site], favorite: false)
    }

    private func preview(_ item: Object) throws -> ImportPreview {
        try VaultImport.preview(JSONSerialization.data(withJSONObject: [
            "folders": [["id": "file-folder", "name": "Personal/Bank"]],
            "items": [item]
        ] as Object))
    }

    private func incoming(_ password: String = "new", notes: String = "file", code: String? = nil,
                          sites: [Object]? = nil) throws -> ImportPreview {
        var data: Object = ["username": "alex", "password": password, "uris": sites ?? [["uri": site]]]
        if let code { data["totp"] = code }
        return try preview(["name": "Example", "type": 1, "notes": notes, "login": data])
    }

    private func proposal(_ item: VaultItem, _ preview: ImportPreview, _ choices: [Field: Pick] = [:],
                          folders: [Grouping] = []) -> ImportMerge? {
        let rows = ImportComparison(preview: preview, existing: [item], accountID: item.accountId,
                                    organizationID: item.organizationId).rows
        guard case .changed(let fields) = rows.first?.match else { return nil }
        return ImportMerge(saved: item, incoming: preview.items[0], fields: fields, folders: preview.folders,
                           availableFolders: folders, choices: choices)
    }

    func testMixingSourcesPreviewsTheActualPatchAndNeverRevealsAnotherField() throws {
        let item = login()
        var file = try incoming()
        file.items[0].json["name"] = "New title"
        let pending = try XCTUnwrap(proposal(item, file))
        XCTAssertEqual(pending.unresolved, [.password])
        XCTAssertFalse(pending.ready)
        XCTAssertFalse(pending.verifies(item))
        XCTAssertNil(pending.result(for: .password, revealing: .password))
        XCTAssertFalse(pending.canCombine(.password))
        XCTAssertNil(proposal(item, file, [.password: .both]))
        XCTAssertTrue(pending.canCombine(.notes))
        XCTAssertEqual(pending.result(for: .notes, revealing: .notes), "local\n\nfile")
        XCTAssertNil(pending.result(for: .notes, revealing: .password))
        let selected = try XCTUnwrap(proposal(item, file, [.name: .right, .password: .right, .notes: .left]))
        XCTAssertTrue(selected.ready && selected.hasChanges && selected.replacesPassword)
        XCTAssertEqual(selected.edit, CipherEdit(name: "New title", password: "new"))
        XCTAssertEqual(selected.result(for: .name, revealing: nil), "New title")
        XCTAssertNil(selected.result(for: .password, revealing: .notes))
        XCTAssertNil(selected.source(.left, for: .password, revealing: nil))
        XCTAssertEqual(selected.source(.left, for: .password, revealing: .password), "old")
        XCTAssertEqual(selected.source(.right, for: .password, revealing: .password), "new")
        XCTAssertEqual(selected.result(for: .password, revealing: .password), "new")
        XCTAssertEqual(selected.result(for: .notes, revealing: .notes), "local")
        let unchanged = try XCTUnwrap(proposal(item, file, [.password: .left, .notes: .left]))
        XCTAssertTrue(unchanged.ready)
        XCTAssertFalse(unchanged.hasChanges)
    }

    func testCompatibleSitesAndConflictingRulesTrackThePasswordOriginAndMaskTokens() throws {
        let item = login()
        let address = "https://second.example.org/account?token=private"
        let file = try incoming(sites: [["uri": site], ["uri": address, "match": URIMatch.host.rawValue]])
        let both = try XCTUnwrap(proposal(item, file, [.password: .left, .websites: .both]))
        XCTAssertTrue(both.expandsAutoFill)
        XCTAssertTrue(both.canCombine(.websites))
        XCTAssertEqual(both.edit.uris, [site, address])
        XCTAssertEqual(both.edit.uriMatches, [address: .host])
        XCTAssertFalse(try XCTUnwrap(both.result(for: .websites, revealing: nil)).contains("private"))
        XCTAssertTrue(try XCTUnwrap(both.result(for: .websites, revealing: .websites)).contains("private"))
        XCTAssertFalse(try XCTUnwrap(proposal(item, file, [.password: .right])).expandsAutoFill)

        let conflicting = try incoming(sites: [["uri": site, "match": URIMatch.never.rawValue]])
        let pending = try XCTUnwrap(proposal(item, conflicting, [.password: .right]))
        XCTAssertEqual(pending.unresolved, [.websites])
        XCTAssertFalse(pending.canCombine(.websites))
        XCTAssertNil(proposal(item, conflicting, [.websites: .both]))
        let adopt = try XCTUnwrap(proposal(item, conflicting, [.password: .right, .websites: .left]))
        XCTAssertTrue(adopt.expandsAutoFill)
        let restricted = try XCTUnwrap(proposal(item, conflicting, [.password: .right, .websites: .right]))
        XCTAssertFalse(restricted.expandsAutoFill)
        XCTAssertEqual(restricted.edit.uriMatches, [site: .never])
    }

    func testMissingFileValuesCannotErasePasswordNotesCodeOrLowerProtection() throws {
        // An SSH login and a file row with no address both have no web
        // host. Thus the two can match despite the file omitting the URI.
        let item = VaultItem(id: "script", accountId: "work", name: "Example", username: "alex", host: nil,
                             password: "old", totp: TOTP(secret), notes: "local", totpSecret: secret,
                             uri: "ssh://example.org", favorite: false, reprompt: true)
        let file = try incoming("", notes: "", sites: [])
        let keep = try XCTUnwrap(proposal(item, file))
        XCTAssertTrue(keep.ready)
        XCTAssertFalse(keep.hasChanges)
        for field in [Field.password, .notes, .websites, .reprompt, .totp] {
            XCTAssertFalse(keep.canChoose(field))
            XCTAssertNil(proposal(item, file, [field: .right]))
        }
        XCTAssertNotEqual(keep.result(for: .totp, revealing: .totp), secret)
        var additions = try incoming(code: secret)
        additions.items[0].json["reprompt"] = 1
        let extra = try XCTUnwrap(proposal(login(nil, notes: nil), additions))
        XCTAssertTrue(extra.ready)
        XCTAssertEqual(extra.edit.totp, secret)
        XCTAssertEqual(extra.edit.reprompt, true)
        XCTAssertEqual(extra.edit.password, "new")
        XCTAssertFalse(extra.replacesPassword)
        XCTAssertEqual(extra.edit.notes, "file")
    }

    func testCannotForceAStalePairOrImportAnUnrepresentableLogin() throws {
        let item = login()
        let changed = try incoming()
        XCTAssertNil(ImportMerge(saved: item, incoming: changed.items[0], fields: [.notes],
                                 folders: [], availableFolders: [], choices: [:]))
        var wrong = item
        wrong.username = "another"
        XCTAssertNil(ImportMerge(saved: wrong, incoming: changed.items[0], fields: [.password, .notes, .username],
                                 folders: [], availableFolders: [], choices: [:]))
        var protected = item
        protected.hasPasskey = true
        XCTAssertNil(proposal(protected, changed))
        protected.hasPasskey = false
        protected.hasUnreadableTOTP = true
        XCTAssertNil(proposal(protected, changed))
        XCTAssertNil(proposal(login(code: secret), try incoming(code: "MZXW6YTBOI")))
        XCTAssertNil(proposal(item, try incoming(code: "123456")))
        XCTAssertNil(proposal(item, try incoming(sites: [["uri": site, "match": 99]])))
        XCTAssertNil(proposal(item, try incoming(sites: [["uri": site], ["uri": site, "match": 3]])))
        XCTAssertNil(proposal(item, try incoming(sites: [["uri": site + " "]])))
    }

    func testFolderRequiresOneExistingWritablePathOnThisAccountAndNeverChangesSharing() throws {
        let file = try preview(["name": "Example", "type": 1, "folderId": "file-folder",
                                "login": ["username": "alex", "password": "new", "uris": [["uri": site]]] as Object])
        var item = login()
        item.folderId = "prior-folder"
        item.folderName = "Before"
        let path = "Personal/Bank"
        let target = Grouping(id: "real-folder", name: path, accountId: "account", canWrite: true)
        let other = Grouping(id: "other-folder", name: path, accountId: "other", canWrite: true)
        for folders in [[], [other], [target, target], [Grouping(id: "private", name: path, accountId: "account")]] {
            let plan = try XCTUnwrap(proposal(item, file, [.password: .right], folders: folders))
            XCTAssertTrue(plan.ready)
            XCTAssertFalse(plan.canChoose(.folder))
            XCTAssertNil(plan.destinationFolder)
            XCTAssertTrue(plan.edit.folderId == nil)
            XCTAssertEqual(plan.result(for: .folder, revealing: nil), "Before")
        }
        let picked = try XCTUnwrap(proposal(item, file, [.folder: .right], folders: [target, other]))
        XCTAssertEqual(picked.destinationFolder, target)
        XCTAssertTrue(picked.edit.folderId == .some("real-folder"))
        XCTAssertEqual(picked.result(for: .folder, revealing: nil), path)
        item.organizationId = "shared"
        item.collectionIds = ["private"]
        let shared = try XCTUnwrap(proposal(item, file, [.password: .right], folders: [target]))
        XCTAssertTrue(shared.ready)
        XCTAssertFalse(shared.canChoose(.folder))
        XCTAssertTrue(shared.edit.folderId == nil)
        XCTAssertEqual(shared.picks[.details], .left)
    }

    func testMissingFolderIsUnavailableAndHistoryShowsOnlyCountsAfterReplacement() throws {
        var item = login()
        item.folderId = "before"
        item.folderName = "Before"
        item.passwordHistory = [.init(password: "local-history", date: nil)]
        let file = try preview(["name": "Example", "type": 1, "folderId": "missing", "favorite": true,
                                "passwordHistory": [["password": "file-history"]],
                                "login": ["username": "alex", "password": "new", "uris": [["uri": site]]] as Object])
        let plan = try XCTUnwrap(proposal(item, file, [.password: .right, .favorite: .left]))
        XCTAssertTrue(plan.ready)
        XCTAssertFalse(plan.canChoose(.folder))
        XCTAssertEqual(plan.source(.right, for: .folder, revealing: nil), String(localized: "Unavailable"))
        XCTAssertEqual(plan.result(for: .folder, revealing: nil), "Before")
        XCTAssertEqual(plan.source(.right, for: .history, revealing: .history), "1")
        XCTAssertEqual(plan.result(for: .history, revealing: .history), "2")
        XCTAssertEqual(plan.edit, CipherEdit(password: "new"))
    }

    func testUpdatingAPIKeyOnlyPatchesOneHiddenSlotAndRequiresByteExactReadback() throws {
        var item = VaultItem(id: "key", accountId: "work", kind: .note, name: "Example", username: nil,
                             host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        item.customFields = APIKeyTemplate.fields
        item.customFields[0].value = "old"
        item.customFields[1].value = "saved-service"
        let key = "cafe\u{301}"
        let fields: [Object] = [["name": APIKeyTemplate.keyField, "value": key, "type": 1],
                                ["name": APIKeyTemplate.serviceField, "value": "incoming-service", "type": 0]]
        let file = try preview(["name": "Example", "type": 2, "fields": fields])
        XCTAssertEqual(proposal(item, file)?.unresolved, [.apiKey])
        let selected = try XCTUnwrap(proposal(item, file, [.apiKey: .right]))
        XCTAssertNil(selected.result(for: .apiKey, revealing: nil))
        XCTAssertEqual(selected.result(for: .apiKey, revealing: .apiKey), key)
        XCTAssertFalse(selected.canChoose(.customFields))
        var saved = item
        saved.customFields = try XCTUnwrap(selected.edit.customFields)
        XCTAssertEqual(saved.customFields[1].value, "saved-service")
        XCTAssertTrue(selected.verifies(saved))
        XCTAssertFalse(DuplicateMerge.unchanged(item, saved))
        saved.customFields[0].value = "caf\u{e9}"
        XCTAssertFalse(selected.verifies(saved))
        item.customFields.append(item.customFields[0])
        XCTAssertNil(proposal(item, file, [.apiKey: .right]))
    }

    func testCardPropertiesRemainIndependentAndMissingPropertiesStayInVault() throws {
        var item = VaultItem(id: "card", accountId: "work", kind: .card, name: "Card", username: nil,
                             host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        item.properties = ["number": "old", "code": "old-code", "brand": "existing"]
        let file = try preview(["name": "Card", "type": 3, "card": ["number": "new", "code": "file-code"]])
        let plan = try XCTUnwrap(proposal(item, file, [.property("number"): .right, .property("code"): .left]))
        XCTAssertTrue(plan.ready)
        XCTAssertEqual(plan.edit.properties, ["number": "new"])
        XCTAssertNil(plan.result(for: .property("number"), revealing: .property("code")))
        XCTAssertEqual(plan.result(for: .property("number"), revealing: .property("number")), "new")
        XCTAssertFalse(plan.canChoose(.property("brand")))
        XCTAssertFalse(plan.verifies(item))
        item.properties["number"] = "new"
        XCTAssertTrue(plan.verifies(item))
        item.properties.removeValue(forKey: "brand")
        XCTAssertFalse(plan.verifies(item))
    }
}
