import VaultwardenAPI
import XCTest

final class ItemEditMergeTests: XCTestCase {
    private func key(_ value: String, service: String = "Original") -> VaultItem {
        var item = VaultItem(id: "shared-id", accountId: "work", kind: .note, name: "Service",
                             username: nil, host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        item.customFields = [
            CustomField(name: APIKeyTemplate.keyField, value: value, kind: .hidden),
            CustomField(name: APIKeyTemplate.serviceField, value: service, kind: .text)
        ]
        return item
    }

    private func edit(_ value: String, service: String = "Edited") -> CipherEdit {
        var edit = CipherEdit()
        edit.customFields = key(value, service: service).customFields
        return edit
    }

    func testUpdatingServicePreservesRotatedKeyAndUnrelatedFieldsInNewOrder() {
        var base = key("old")
        base.revised = Date(timeIntervalSince1970: 10)
        var live = key("new")
        live.revised = Date(timeIntervalSince1970: 20)
        live.customFields.reverse()
        live.customFields.append(CustomField(name: "extra", value: "remote", kind: .text))
        guard case .ready(let merged) = ItemEditMerge.resolve(edit("old"), from: base, in: [live]) else {
            return XCTFail("Independent edits should merge")
        }
        live.customFields[0].value = "Edited"
        XCTAssertEqual(merged.customFields, live.customFields)
    }

    func testOverlappingEditsRequireAChoiceAtTheReviewedRevision() {
        let base = key("original-secret")
        let live = key("remote-secret")
        let draft = edit("local-secret")
        guard case .conflict(let conflict) = ItemEditMerge.resolve(draft, from: base, in: [live]) else {
            return XCTFail("Conflict without server revision should be detected")
        }
        XCTAssertFalse(conflict.labels.joined().contains("secret"))
        guard case .ready(let local) = ItemEditMerge.resolve(draft, from: base, in: [live], decision: (conflict, .mine)),
              case .ready(let remote) = ItemEditMerge.resolve(draft, from: base, in: [live], decision: (conflict, .synced)) else {
            return XCTFail("The reviewed decision should be honored")
        }
        XCTAssertEqual(local.customFields, draft.customFields)
        XCTAssertEqual(remote.customFields, edit("remote-secret").customFields)
        var revised = live
        revised.revised = .now
        for update in [revised, key("changed-again")] {
            guard case .conflict = ItemEditMerge.resolve(draft, from: base, in: [update], decision: (conflict, .mine)) else {
                return XCTFail("Another sync requires fresh review")
            }
        }
    }

    func testResolvedConflictNeverCopiesAnotherAccountsValues() {
        let base = key("old")
        var other = key("different-account")
        other.accountId = "other"
        var missing = base
        missing.isDeleted = true
        var changed = base
        changed.organizationId = "new-vault"
        for items in [[other], [base, base], [missing], [changed]] {
            guard case .unavailable = ItemEditMerge.resolve(edit("old"), from: base, in: items) else {
                return XCTFail("Missing, ambiguous, moved or trashed item should block the edit")
            }
        }
        guard case .ready(let merged) = ItemEditMerge.resolve(edit("old"), from: base, in: [other, base]) else {
            return XCTFail("The correct account remains selectable")
        }
        XCTAssertEqual(merged.customFields, edit("old").customFields)
    }

    func testUnrelatedLoginEditSurvivesPasswordConflict() {
        func login(_ password: String) -> VaultItem {
            VaultItem(id: "id", accountId: "work", kind: .login, name: "Site",
                      username: nil, host: nil, password: password, totp: nil, notes: nil, favorite: false)
        }
        let draft = CipherEdit(notes: "local note", password: "local")
        guard case .conflict(let conflict) = ItemEditMerge.resolve(draft, from: login("old"), in: [login("new")]),
              case .ready(let result) = ItemEditMerge.resolve(draft, from: login("old"), in: [login("new")],
                                                               decision: (conflict, .synced)) else {
            return XCTFail("A concurrent password change needs explicit review")
        }
        XCTAssertNil(result.password)
        XCTAssertEqual(result.notes, "local note")
    }

    func testAmbiguousCustomFieldsCannotSilentlyReplaceNewData() {
        let base = key("old")
        var live = key("new")
        live.customFields.append(live.customFields[0])
        guard case .unavailable = ItemEditMerge.resolve(edit("old"), from: base, in: [live]) else {
            return XCTFail("Cannot merge an ambiguous key")
        }
    }
}
