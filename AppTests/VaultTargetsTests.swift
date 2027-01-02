import XCTest

final class VaultTargetsTests: XCTestCase {
    private func item(_ account: String, _ id: String = "same", trashed: Bool = true) -> VaultItem {
        .init(id: id, accountId: account, name: account, username: nil, host: nil,
              password: "synthetic-only", totp: nil, notes: nil, favorite: false, isDeleted: trashed)
    }

    func testDuplicateServerIDsNeverExpandTheConfirmedBatchOrChangeItsOwner() throws {
        let a = item("A"), b = item("B"), other = item("B", "other")
        let targets = VaultTargets([b.reference, other.reference, b.reference])
        for vault in [[a, b, other], [other, b, a]] {
            XCTAssertNil(VaultItem.Reference.unique("same", in: vault))
            XCTAssertEqual(VaultTargets([b.reference]).resolve(in: vault), [b])
            XCTAssertEqual(targets.resolve(in: vault, inTrash: true), [b, other])
            XCTAssertEqual(targets.references.count, 2)
            XCTAssertEqual(targets.accounts, ["B": ["same", "other"]])
        }
        let mixed = VaultTargets([a.reference, b.reference])
        XCTAssertEqual(mixed.accounts, ["A": ["same"], "B": ["same"]])
        XCTAssertEqual(mixed.resolve(in: [other, b, a]), [a, b])
    }

    func testRestoredMissingOrAmbiguousItemInvalidatesTheWholeBatch() {
        let a = item("A"), b = item("B"), other = item("B", "other")
        let targets = VaultTargets([b.reference, other.reference])
        for changed in [[a], [a, other], [b, b, other], [item("B", trashed: false), other]] {
            XCTAssertNil(targets.resolve(in: changed, inTrash: true))
        }
        XCTAssertNil(VaultTargets([]).resolve(in: [a]))
        XCTAssertNil(targets.resolve(in: [b, other], inTrash: false))
    }

    func testDragUsesQualifiedSelectionAndEncodesNoCredential() throws {
        let a = item("A").reference, b = item("B").reference, other = item("B", "other").reference
        let selected: Set = [other, b]
        let ordered = [a, b, other]
        XCTAssertEqual(VaultTargets.dragging(a, selection: selected, ordered: ordered), [a])
        let payload = VaultTargets.dragging(b, selection: selected, ordered: ordered)
        XCTAssertEqual(payload, [b, other])
        let data = try JSONEncoder().encode(payload)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("synthetic-only"))
        XCTAssertEqual(try JSONDecoder().decode([VaultItem.Reference].self, from: data), payload)
        XCTAssertThrowsError(try JSONDecoder().decode([VaultItem.Reference].self, from: Data(#"["same"]"#.utf8)))
    }

    func testClosingSourceOrDestinationClearsClonesEditsNewItemsAndDeferredActions() {
        for (source, destination, closing) in [("A", "A", "A"), ("A", "B", "A"), ("A", "B", "B"),
                                              (nil, "A", "A"), (nil, nil, "A"), ("A", "A", nil)] {
            var editor = VaultEditorState<VaultItem>()
            editor.open(item("A"), source: source, destination: destination, previous: item("B").reference)
            editor.dirty = true
            editor.pendingLeave = { XCTFail("stale navigation executed") }
            editor.invalidate(accountID: closing)
            editor.pendingLeave?()
            XCTAssertNil(editor.request)
            XCTAssertNil(editor.previous)
            XCTAssertNil(editor.source)
            XCTAssertNil(editor.destination)
            XCTAssertNil(editor.pendingLeave)
            XCTAssertFalse(editor.dirty)
        }
    }

    func testClosingAnUnrelatedAccountPreservesTheCurrentDraftOnly() {
        var editor = VaultEditorState<VaultItem>()
        editor.open(item("B"), source: "B", destination: "B", previous: item("A").reference)
        editor.dirty = true
        editor.pendingLeave = { XCTFail("stale navigation executed") }
        editor.invalidate(accountID: "A")
        XCTAssertEqual(editor.request, item("B"))
        XCTAssertTrue(editor.dirty)
        XCTAssertNil(editor.previous)
        XCTAssertNil(editor.pendingLeave)
        editor.invalidate(accountID: nil)
        XCTAssertNil(editor.request)
    }
}
