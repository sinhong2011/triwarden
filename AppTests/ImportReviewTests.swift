import TriCrypto
import VaultwardenAPI
import XCTest

final class ImportReviewTests: XCTestCase {
    private func fixture() throws -> ImportPreview {
        let csv = CSV.write([
            ["folder", "favorite", "type", "name", "notes", "fields", "login_uri", "login_username", "login_password", "login_totp"],
            ["Old", "", "login", "Shop", "saved", "", "https://shop.example.org", "alex", "old", ""],
            ["Work", "", "login", "Shop", "imported", "", "https://shop.example.org", "alex", "next", ""],
            ["Work", "", "login", "Shop", "imported", "", "https://shop.example.org", "alex", "third", ""],
            ["Personal", "", "login", "New login", "", "", "https://blog.example.org", "kai", "new", ""]
        ])
        return try VaultImport.preview(Data(csv.utf8))
    }

    private func login(_ id: String = "shop") -> VaultItem {
        VaultItem(id: id, accountId: "work", name: "Shop", username: "alex", host: "shop.example.org",
                  password: "old", totp: nil, notes: "saved", uris: ["https://shop.example.org"], favorite: false,
                  folderName: "Old")
    }

    private func passwords(_ items: [ImportedItem]) -> [String] {
        items.compactMap { ($0.json["login"] as? [String: Any])?["password"] as? String }
    }

    func testSwitchingRowsOrClosingAGroupMasksTheDetailsAndPreservesChoices() throws {
        let preview = try fixture()
        var review = ImportReview(preview: preview, existing: [login()], accountID: "work", organizationID: nil)
        var selection = ImportReview.Selection()
        XCTAssertTrue(review.needsList)
        let first = try XCTUnwrap(selection.row(in: review))
        XCTAssertEqual(first.id, 1) // Changes take priority over an identical first entry.
        review.choose(.keepExisting, for: first)
        selection.reveal = .init(reviewID: review.id, rowID: 1, field: .notes, verified: true)
        selection.select(review.comparison.rows[2])
        XCTAssertNil(selection.reveal)
        selection.reveal = .init(reviewID: review.id, rowID: 2, field: .password, verified: true)
        selection.toggle(.changed, in: review)
        XCTAssertNil(selection.reveal)
        XCTAssertEqual(selection.row(in: review)?.id, 0)
        selection.toggle(.identical, in: review)
        XCTAssertNil(selection.row(in: review))
        selection.toggle(.changed, in: review)
        XCTAssertEqual(selection.row(in: review), first)
        XCTAssertEqual(review.choice(for: first), .keepExisting)
        XCTAssertNil(selection.reveal)
    }

    func testOneComparisonNeedsNoListEvenWithOtherNewItemsInFile() throws {
        var preview = try fixture()
        preview.items.removeFirst(2)
        let review = ImportReview(preview: preview, existing: [login()], accountID: "work", organizationID: nil)
        XCTAssertFalse(review.needsList)
        XCTAssertEqual(ImportReview.Selection().row(in: review)?.id, 0)
        XCTAssertEqual(review.included(in: preview).count, 2)
    }

    func testOnlyIndistinguishableRowsShowFilePositions() throws {
        var file = try fixture()
        var second = login("second")
        second.username = "kai"
        let saved = [login(), second]
        let review = ImportReview(preview: file, existing: saved, accountID: "work", organizationID: nil)
        XCTAssertEqual(review.numberedRows, [0, 1, 2])

        var fields = try XCTUnwrap(file.items[1].json["login"] as? [String: Any])
        fields["username"] = "kai"
        file.items[1].json["login"] = fields
        let distinct = ImportReview(preview: file, existing: saved, accountID: "work", organizationID: nil)
        XCTAssertEqual(distinct.groups[.changed]?.map(\.id), [1, 2])
        XCTAssertEqual(distinct.numberedRows, [0, 2])

        file.items.remove(at: 0)
        let unique = ImportReview(preview: file, existing: saved, accountID: "work", organizationID: nil)
        XCTAssertTrue(unique.numberedRows.isEmpty)
    }

    func testChangedLoginsDefaultToKeepBothAndEachChoiceOnlyAffectsOneSourceRow() throws {
        let file = try fixture()
        var review = ImportReview(preview: file, existing: [login()], accountID: "work", organizationID: nil)
        XCTAssertEqual(review.groups[.changed]?.map(\.id), [1, 2])
        XCTAssertEqual(review.groups[.identical]?.map(\.id), [0])
        XCTAssertEqual(passwords(review.included(in: file)), ["next", "third", "new"])
        review.choose(.keepExisting, for: review.comparison.rows[1])
        review.choose(.keepExisting, for: review.comparison.rows[3]) // A new item isn't a conflict.
        XCTAssertEqual(passwords(review.included(in: file)), ["third", "new"])
        review.choose(.keepBoth, for: .identical)
        XCTAssertEqual(passwords(review.included(in: file)), ["old", "third", "new"])
        review.choose(.keepExisting, for: .changed)
        XCTAssertEqual(passwords(review.included(in: file)), ["old", "new"])
        review.choose(.keepBoth, for: review.comparison.rows[1])
        XCTAssertEqual(passwords(review.included(in: file)), ["old", "next", "new"])
    }

    func testSelectedItemsKeepOriginalFoldersForBothEncryptedDestinations() throws {
        let file = try fixture()
        var review = ImportReview(preview: file, existing: [login()], accountID: "work", organizationID: nil)
        review.choose(.keepExisting, for: review.comparison.rows[1])
        let chosen = review.included(in: file)
        XCTAssertEqual(chosen.compactMap(\.folder).map { file.folders[$0] }, ["Work", "Personal"])
        let key = try SymmetricKeyPair(combined: Data(0..<64))
        for shared in [true, false] {
            let body = try shared
                ? VaultImport.organizationRequestBody(items: chosen, collections: file.folders, organizationId: "team", key: key)
                : VaultImport.requestBody(items: chosen, folders: file.folders, key: key)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let ciphers = try XCTUnwrap(json["ciphers"] as? [[String: Any]])
            let groups = try XCTUnwrap(json[shared ? "collections" : "folders"] as? [[String: String]])
            let links = try XCTUnwrap(json[shared ? "collectionRelationships" : "folderRelationships"] as? [[String: Int]])
            XCTAssertEqual(try groups.map { try EncString(XCTUnwrap($0["name"])).decryptString(with: key) }, ["Work", "Personal"])
            XCTAssertEqual(links, [["key": 0, "value": 0], ["key": 1, "value": 1]])
            let values = try ciphers.map { cipher -> String in
                let login = try XCTUnwrap(cipher["login"] as? [String: Any])
                return try EncString(XCTUnwrap(login["password"] as? String)).decryptString(with: key)
            }
            XCTAssertEqual(values, ["third", "new"])
        }
    }

    func testChangedDestinationOrRevisionCannotInheritAnOldSkip() throws {
        let file = try fixture()
        var review = ImportReview(preview: file, existing: [login()], accountID: "work", organizationID: nil)
        review.choose(.keepExisting, for: .changed)
        func refreshed(_ item: VaultItem) -> [String] {
            let next = ImportReview(preview: file, existing: [item], accountID: item.accountId,
                                    organizationID: item.organizationId, previous: review)
            return passwords(next.included(in: file))
        }
        XCTAssertEqual(refreshed(login()), ["new"])
        var home = login(); home.accountId = "home"
        var shared = login(); shared.organizationId = "team"
        var newer = login(); newer.revised = .now
        for item in [home, shared, newer] {
            XCTAssertEqual(refreshed(item), ["next", "third", "new"])
        }
    }

    func testRevealIsMaskedByDefaultAndBoundToOneFieldRowReviewAndApproval() throws {
        let file = try fixture()
        var item = login()
        item.reprompt = true
        let review = ImportReview(preview: file, existing: [item], accountID: "work", organizationID: nil)
        let row = review.comparison.rows[1]
        let request = ImportReview.Reveal(reviewID: review.id, rowID: 1, field: .password, verified: false)
        let approved = ImportReview.Reveal(reviewID: review.id, rowID: 1, field: .password, verified: true)
        XCTAssertNil(review.values(for: row, field: .password, reveal: nil, in: file, existing: [item]))
        XCTAssertNil(review.values(for: row, field: .password, reveal: request, in: file, existing: [item]))
        let pair = try XCTUnwrap(review.values(for: row, field: .password, reveal: approved, in: file, existing: [item]))
        XCTAssertEqual(pair.saved, "old")
        XCTAssertEqual(pair.incoming, "next")
        XCTAssertNil(review.values(for: row, field: .notes, reveal: approved, in: file, existing: [item]))
        XCTAssertNil(review.values(for: review.comparison.rows[2], field: .password, reveal: approved, in: file, existing: [item]))
        XCTAssertNil(review.values(for: row, field: .password, reveal: approved, in: file, existing: []))
        let next = ImportReview(preview: file, existing: [item], accountID: "work", organizationID: nil)
        XCTAssertNil(next.values(for: row, field: .password, reveal: approved, in: file, existing: [item]))
        item.revised = .now
        XCTAssertNil(review.values(for: row, field: .password, reveal: approved, in: file, existing: [item]))
    }

    func testUnprotectedNotesAndFoldersCanBeComparedWithoutOpeningThePassword() throws {
        let file = try fixture()
        let saved = [login()]
        let review = ImportReview(preview: file, existing: saved, accountID: "work", organizationID: nil)
        let row = review.comparison.rows[1]
        XCTAssertEqual(row.match, .changed([.password, .notes, .folder]))
        for (field, left, right) in [(ImportComparison.Field.notes, "saved", "imported"), (.folder, "Old", "Work")] {
            let request = ImportReview.Reveal(reviewID: review.id, rowID: row.id, field: field, verified: false)
            XCTAssertNil(review.values(for: row, field: field, reveal: nil, in: file, existing: saved))
            let pair = try XCTUnwrap(review.values(for: row, field: field, reveal: request, in: file, existing: saved))
            XCTAssertEqual(pair.saved, left)
            XCTAssertEqual(pair.incoming, right)
            XCTAssertNil(review.values(for: row, field: .password, reveal: request, in: file, existing: saved))
        }
    }

    func testMatchingAddressesRevealEachRuleOnlyAfterApproval() throws {
        let url = "https://shop.example.org"
        let second = "https://shop.example.org/admin"
        var file = try fixture()
        var item = login()
        item.uris = [url, second]
        item.uriMatches = [url: .host]
        item.reprompt = true
        file.items[0].json["reprompt"] = 1
        var login = try XCTUnwrap(file.items[0].json["login"] as? [String: Any])
        login["uris"] = [["uri": url, "match": URIMatch.exact.rawValue], ["uri": second, "match": URIMatch.never.rawValue]]
        file.items[0].json["login"] = login
        let review = ImportReview(preview: file, existing: [item], accountID: "work", organizationID: nil)
        let row = review.comparison.rows[0]
        XCTAssertEqual(row.match, .changed([.websites]))
        let locked = ImportReview.Reveal(reviewID: review.id, rowID: row.id, field: .websites, verified: false)
        XCTAssertNil(review.values(for: row, field: .websites, reveal: nil, in: file, existing: [item]))
        XCTAssertNil(review.values(for: row, field: .websites, reveal: locked, in: file, existing: [item]))
        let approved = ImportReview.Reveal(reviewID: review.id, rowID: row.id, field: .websites, verified: true)
        let pair = try XCTUnwrap(review.values(for: row, field: .websites, reveal: approved, in: file, existing: [item]))
        XCTAssertEqual(pair.saved, "\(URIMatch.title(.host)) · \(url)\n\(URIMatch.title(.domain)) · \(second)")
        XCTAssertEqual(pair.incoming, "\(URIMatch.title(.exact)) · \(url)\n\(URIMatch.title(.never)) · \(second)")
    }

    func testAnAllIdenticalFileImportsNothingUnlessAnIndividualCopyIsRequested() throws {
        var file = try fixture()
        file.items = [file.items[0], file.items[0]]
        var review = ImportReview(preview: file, existing: [login()], accountID: "work", organizationID: nil)
        XCTAssertTrue(review.included(in: file).isEmpty)
        review.choose(.keepBoth, for: review.comparison.rows[1])
        XCTAssertEqual(review.included(in: file).count, 1)
        review.choose(.keepExisting, for: .identical)
        XCTAssertTrue(review.included(in: file).isEmpty)
    }

    func testCSVTypeLossNeedsAcknowledgementBoundToThisSelectionAndDestination() throws {
        let csv = "name,type,login_uri,fields\nDev,note,,api-key: sample\nOther,note,,PIN: 1234"
        let file = try VaultImport.preview(Data(csv.utf8))
        var key = VaultItem(id: "test", accountId: "work", kind: .note, name: "Dev", username: nil,
                            host: nil, password: nil, totp: nil, notes: nil, favorite: false)
        key.customFields = [.init(name: "api-key", value: "sample", kind: .hidden)]
        var review = ImportReview(preview: file, existing: [key], accountID: "work", organizationID: nil)
        let accepted = try XCTUnwrap(review.changes(in: file))
        XCTAssertEqual(accepted.items.map(\.id), [1])
        XCTAssertTrue(accepted.items[0].hideFields)
        XCTAssertNil(review.readyItems(in: file, accepting: nil))
        XCTAssertEqual(review.readyItems(in: file, accepting: accepted)?.count, 1)
        review.choose(.keepBoth, for: .identical)
        XCTAssertNil(review.readyItems(in: file, accepting: accepted))
        let other = ImportReview(preview: file, existing: [], accountID: "other", organizationID: nil)
        XCTAssertNil(other.readyItems(in: file, accepting: review.changes(in: file)))
    }

    func testMissingCollectionTableNeedsAcknowledgementEvenWhenFolderIDMatches() throws {
        let data = try VaultExport.json(folders: [["id": "same", "name": "Personal"]],
                                        items: [["type": 2, "name": "Note", "collectionIds": ["same"]]])
        let file = try VaultImport.preview(data)
        for destination: String? in [nil, "team"] {
            let review = ImportReview(preview: file, existing: [], accountID: "work", organizationID: destination)
            let changes = try XCTUnwrap(review.changes(in: file))
            XCTAssertTrue(changes.items[0].missingFolders)
            XCTAssertNil(review.readyItems(in: file, accepting: nil))
            let row = try XCTUnwrap(review.readyItems(in: file, accepting: changes)?.first)
            XCTAssertEqual(row.folderIndices, [])
            XCTAssertFalse(row.missingFolders)
        }
    }

    func testTwoSharedFoldersNeedExplicitApprovalOnlyWhenDowngradingToPersonal() throws {
        let data = try VaultExport.json(collections: [["id": "a", "name": "A"], ["id": "b", "name": "B"]],
                                        items: [["type": 2, "name": "Dev", "collectionIds": ["b", "a"]]])
        let file = try VaultImport.preview(data)
        let org = ImportReview(preview: file, existing: [], accountID: "work", organizationID: "team")
        XCTAssertNil(org.changes(in: file))
        XCTAssertEqual(org.readyItems(in: file, accepting: nil)?.first?.folderIndices, [1, 0])
        let mine = ImportReview(preview: file, existing: [], accountID: "work", organizationID: nil)
        let changes = try XCTUnwrap(mine.changes(in: file))
        XCTAssertTrue(changes.items[0].firstFolderOnly)
        XCTAssertNil(mine.readyItems(in: file, accepting: nil))
        XCTAssertEqual(mine.readyItems(in: file, accepting: changes)?.first?.folderIndices, [1])
        XCTAssertEqual(file.items.first?.folderIndices, [1, 0])
    }
}

extension ImportReviewTests {
    func testMergeReservesOneSavedTargetAndNeverEnqueuesACopyOfThatRow() throws {
        let file = try fixture(), saved = login()
        var review = ImportReview(preview: file, existing: [saved], accountID: "work", organizationID: nil, generation: 7)
        let rows = review.comparison.rows
        // Bulk actions and the two-way picker cannot manufacture an unchecked update.
        review.choose(.merge, for: .changed)
        XCTAssertFalse(review.hasDrafts)
        XCTAssertFalse(review.merge(rows[0], picks: [:], in: file, saved: saved, folders: [], verified: false))
        XCTAssertFalse(review.merge(rows[3], picks: [:], in: file, saved: saved, folders: [], verified: false))
        XCTAssertTrue(review.merge(rows[1], picks: [:], in: file, saved: saved, folders: [], verified: false))
        XCTAssertEqual(review.pending, [1])
        XCTAssertEqual(review.choice(for: rows[1]), .merge)
        XCTAssertNil(review.readyItems(in: file, accepting: nil))
        XCTAssertNil(review.updates(in: file, existing: [saved], folders: [], generation: 7))
        XCTAssertTrue(review.claimedByAnotherRow(rows[2]))
        XCTAssertFalse(review.merge(rows[2], picks: [.password: .right], in: file, saved: saved, folders: [], verified: false))
        XCTAssertTrue(review.merge(rows[1], picks: [.password: .right, .notes: .left],
                                   in: file, saved: saved, folders: [], verified: false))
        let plans = try XCTUnwrap(review.updates(in: file, existing: [saved], folders: [], generation: 7))
        XCTAssertEqual(review.updateCount, 1)
        XCTAssertEqual(plans.map(\.saved.id), [saved.id])
        XCTAssertEqual(plans.first?.edit, CipherEdit(password: "next"))
        XCTAssertEqual(passwords(try XCTUnwrap(review.readyItems(in: file, accepting: nil))), ["third", "new"])
        review.choose(.keepExisting, for: rows[1])
        XCTAssertFalse(review.claimedByAnotherRow(rows[2]))
        XCTAssertTrue(review.picks(for: rows[1]).isEmpty)
        XCTAssertTrue(review.merge(rows[2], picks: [.password: .right], in: file, saved: saved, folders: [], verified: false))
        review.choose(.keepBoth, for: .changed)
        XCTAssertFalse(review.hasDrafts)
        XCTAssertEqual(passwords(review.included(in: file)), ["next", "third", "new"])
    }

    func testProtectedMergeRequiresApprovalAndCannotOutliveOriginalReview() throws {
        let file = try fixture()
        var saved = login()
        saved.reprompt = true
        var review = ImportReview(preview: file, existing: [saved], accountID: "work", organizationID: nil, generation: 2)
        let row = review.comparison.rows[1]
        XCTAssertFalse(review.merge(row, picks: [.password: .right], in: file, saved: saved, folders: [], verified: false))
        var other = saved
        other.accountId = "home"
        XCTAssertFalse(review.merge(row, picks: [:], in: file, saved: other, folders: [], verified: true))
        XCTAssertTrue(review.merge(row, picks: [.password: .right], in: file, saved: saved, folders: [], verified: true))
        XCTAssertNil(review.updates(in: file, existing: [saved], folders: [], generation: 3))
        XCTAssertNil(review.updates(in: file, existing: [saved, saved], folders: [], generation: 2))
        XCTAssertNil(review.updates(in: file, existing: [other], folders: [], generation: 2))
        let next = ImportReview(preview: file, existing: [saved], accountID: "work", organizationID: nil,
                                generation: 3, previous: review)
        XCTAssertFalse(next.hasDrafts)
        XCTAssertEqual(next.choice(for: row), .keepExisting)
        XCTAssertFalse(passwords(next.included(in: file)).contains("next"))
    }

    func testAllSavedValuesResultInNoWritesAndCanBeReopenedFromCollapsedGroup() throws {
        var file = try fixture()
        file.items = [file.items[1]]
        let saved = login()
        var review = ImportReview(preview: file, existing: [saved], accountID: "work", organizationID: nil)
        let row = review.comparison.rows[0]
        XCTAssertTrue(review.merge(row, picks: [.password: .left, .notes: .left],
                                   in: file, saved: saved, folders: [], verified: false))
        XCTAssertEqual(review.updateCount, 0)
        XCTAssertTrue(review.pending.isEmpty)
        XCTAssertTrue(try XCTUnwrap(review.readyItems(in: file, accepting: nil)).isEmpty)
        XCTAssertTrue(try XCTUnwrap(review.updates(in: file, existing: [saved], folders: [], generation: 0)).isEmpty)
        var selection = ImportReview.Selection()
        selection.toggle(.changed, in: review)
        XCTAssertNil(selection.row(in: review))
        selection.select(row)
        XCTAssertEqual(selection.row(in: review), row)
        XCTAssertFalse(selection.collapsed.contains(.changed))
    }

    @MainActor
    func testInterruptedMergeDoesNotDeliverAnyPendingCopies() async throws {
        let result = try await ImportReview.deliver(updates: 3, additions: 4, isCurrent: { true }) {
            .interrupted(confirmed: 1, uncertain: 1)
        } add: {
            XCTFail("Copy batch ran after an uncertain merge")
            return true
        }
        XCTAssertEqual(result, .interrupted(confirmed: 1, uncertain: 1, notSent: 5))
        var current = true
        let locked = try await ImportReview.deliver(updates: 1, additions: 2, isCurrent: { current }) {
            current = false
            return .completed
        } add: {
            XCTFail("Submitted after locking")
            return true
        }
        XCTAssertEqual(locked, .interrupted(confirmed: 1, uncertain: 0, notSent: 2))
    }

    @MainActor
    func testMixedDeliveryCountsConfirmedUpdatesAndDoesNotRetryUncertainCopyBatch() async throws {
        var writes = 0
        let result = try await ImportReview.deliver(updates: 2, additions: 6, isCurrent: { true }) {
            writes += 1
            return .completed
        } add: {
            try await ImportDelivery.send([(Data(), 1), (Data(), 2), (Data(), 3)]) { _ in
                writes += 1
                if writes == 3 { throw CancellationError() }
            }
            return true
        }
        XCTAssertEqual(writes, 3)
        XCTAssertEqual(result, .interrupted(confirmed: 3, uncertain: 2, notSent: 3))
        let updatesOnly = try await ImportReview.deliver(updates: 1, additions: 0, isCurrent: { true }) {
            .completed
        } add: {
            XCTFail("Updates alone must never call the import endpoint")
            return false
        }
        XCTAssertEqual(updatesOnly, .done(synced: true))
    }
}

extension ImportReviewTests {
    func testAnAmbiguousMatchCannotOverwriteWhicheverSavedItemSortsFirst() throws {
        var file = try fixture()
        file.items = [file.items[1]]
        let first = login("a"), second = login("b")
        for order in [[first, second], [second, first]] {
            var review = ImportReview(preview: file, existing: order, accountID: "work", organizationID: nil)
            let row = review.comparison.rows[0]
            XCTAssertEqual(review.comparison.ambiguous, [0])
            XCTAssertFalse(review.merge(row, picks: [.password: .right], in: file, saved: first, folders: [], verified: false))
            XCTAssertEqual(review.choice(for: row), .keepBoth)
            review.choose(.keepExisting, for: row)
            XCTAssertTrue(review.included(in: file).isEmpty)
        }

        var renamed = second
        renamed.name = "Old"
        func comparison() -> ImportComparison {
            ImportComparison(preview: file, existing: [first, renamed], accountID: "work", organizationID: nil)
        }
        XCTAssertTrue(comparison().ambiguous.isEmpty) // One exact title wins over the website fallback.
        file.items[0].json["name"] = "Another title"
        XCTAssertEqual(comparison().ambiguous, [0])
        renamed.archived = .now
        XCTAssertTrue(comparison().ambiguous.isEmpty)
    }
}
