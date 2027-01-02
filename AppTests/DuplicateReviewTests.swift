import TriCrypto
import XCTest

final class DuplicateReviewTests: XCTestCase {
    private func login(_ id: String, account: String = "work", password: String? = "sample", code: String? = nil) -> VaultItem {
        VaultItem(id: id, accountId: account, name: "Example", username: "alex", host: "example.org",
                  password: password, totp: code.flatMap(TOTP.init), notes: "notes-\(id)", totpSecret: code,
                  uri: "https://example.org", favorite: false, revised: Date(timeIntervalSince1970: 100))
    }

    func testDuplicateReportIncludesCodeOnlyLoginWithoutChangingPasswordChecks() throws {
        let login = login("a")
        let code = self.login("b", password: nil, code: "JBSWY3DPEHPK3PXP")
        let report = WatchtowerReport(items: [code, login], breaches: nil)
        XCTAssertEqual(report.logins, [login])
        XCTAssertEqual(report.duplicateGroups, [[login, code]])
        XCTAssertEqual(report.issues[.duplicate], [login, code])
        XCTAssertEqual(report.issues[.weak], [login])
        XCTAssertEqual(report.problemCount, 1)
        let review = try XCTUnwrap(DuplicateReview(code, login, generation: 0, session: self))
        XCTAssertTrue(review.defaultRight)
        XCTAssertEqual(review.plan(keepRight: review.defaultRight)?.edit.totp, code.totpSecret)
        XCTAssertEqual(review.plan(keepRight: false)?.blockers, [.missingPassword])
    }

    func testGroupsStayInTheirVaultAndKeepAllChoicesForThreeCopies() {
        let first = login("a"), second = login("b")
        var third = login("c", password: nil)
        third.hasPasskey = true
        third.revised = .now
        let other = login("b", account: "other")
        var shared = login("d"), archived = login("e"), removed = login("f")
        shared.organizationId = "organization"
        archived.archived = .now
        removed.isDeleted = true
        let all = [second, other, first, archived, third, removed, shared]
        let groups = WatchtowerReport.duplicateGroups(all)
        XCTAssertEqual(groups, [[third, first, second]])
        XCTAssertEqual(WatchtowerReport.duplicateGroups(all.reversed()), groups)
        XCTAssertNil(DuplicateReview(first, other, generation: 1, session: self))
        XCTAssertNil(DuplicateReview(first, shared, generation: 1, session: self))
    }

    func testReviewPreservesColumnOrderAndRevealsOnlyTheRequestedField() throws {
        var a = login("a", password: "first")
        a.uriMatches = ["https://example.org": .exact]
        var b = login("b", password: "second", code: "JBSWY3DPEHPK3PXP")
        b.revised = .now
        let review = try XCTUnwrap(DuplicateReview(a, b, generation: 0, session: self))
        XCTAssertTrue(review.defaultRight)
        XCTAssertEqual(review.plan(keepRight: true)?.keeper.id, "b")
        XCTAssertEqual(review.plan(keepRight: false)?.keeper.id, "a")
        XCTAssertNil(review.values(for: .password, revealing: nil))
        XCTAssertNil(review.values(for: .notes, revealing: .password))
        XCTAssertNil(review.values(for: .totp, revealing: .totp))
        XCTAssertNil(review.values(for: .customFields, revealing: .customFields))
        XCTAssertNil(review.values(for: .history, revealing: .history))
        XCTAssertEqual(review.values(for: .password, revealing: .password)?.0, "first")
        XCTAssertEqual(review.values(for: .notes, revealing: .notes)?.1, "notes-b")
        let websites = try XCTUnwrap(review.values(for: .websites, revealing: .websites))
        XCTAssertNotEqual(websites.0, websites.1)
    }

    func testReviewInvalidatedBySameRevisionEditMissingOrAmbiguousCounterpart() throws {
        let a = login("a"), b = login("b")
        let unrelated = login("b", account: "another")
        let review = try XCTUnwrap(DuplicateReview(a, b, generation: 0, session: self))
        XCTAssertTrue(review.current(in: [unrelated, b, a]))
        XCTAssertFalse(review.current(in: [b, a, b]))
        XCTAssertFalse(review.current(in: [a, unrelated]))
        XCTAssertFalse(review.current(in: [a, login("b", password: "changed")]))
        var updated = b
        updated.reprompt = true
        XCTAssertFalse(review.current(in: [a, updated]))
    }

    func testAddingCodeCanBroadenAutoFillEvenWithoutAddingAWebsiteToKeeper() throws {
        var keeper = login("keeper")
        let code = login("other", password: nil, code: "JBSWY3DPEHPK3PXP")
        let extra = "https://accounts.example.org"
        keeper.uris = ["https://example.org", extra]
        let plan = try XCTUnwrap(DuplicateMerge(keeper: keeper, other: code))
        XCTAssertNil(plan.edit.uris)
        XCTAssertNotNil(plan.edit.totp)
        XCTAssertTrue(DuplicateReview.expandsAutoFill(plan))
        keeper.uriMatches[extra] = .never
        XCTAssertFalse(DuplicateReview.expandsAutoFill(try XCTUnwrap(DuplicateMerge(keeper: keeper, other: code))))
        keeper.uriMatches[extra] = .host
        XCTAssertTrue(DuplicateReview.expandsAutoFill(try XCTUnwrap(DuplicateMerge(keeper: login("other"), other: keeper))))
    }

    func testWebsitePreviewHidesCredentialsPathsTokensAndExpressions() {
        var item = login("keeper")
        let expression = "^https://example.org/private/.*"
        item.uris = ["https://user:private@example.org:444/private?key=private#private", expression]
        item.uriMatches[expression] = .regularExpression
        let preview = DuplicateReview.sitePreview(item)
        XCTAssertTrue(preview.contains("example.org:444"))
        XCTAssertFalse(preview.contains("private"))
        XCTAssertFalse(preview.contains("user"))
        XCTAssertFalse(preview.contains("key="))
    }
}

extension DuplicateReviewTests {
    func testMissingFolderIsNotUnfiledAndRenamingInvalidatesTheReviewedDestination() throws {
        let first = login("a")
        var second = login("b")
        second.folderId = "team"
        let missing = try XCTUnwrap(DuplicateReview(first, second, generation: 1, session: self))
        XCTAssertNotEqual(DuplicateReview.folderLabel(first), DuplicateReview.folderLabel(second))
        XCTAssertNil(try XCTUnwrap(missing.proposal(missing.initial)).ready)

        second.folderName = "Work"
        let review = try XCTUnwrap(DuplicateReview(first, second, generation: 1, session: self))
        let draft = DuplicateReview.Draft(updateRight: true, choices: [.folder: .left])
        let clearing = try XCTUnwrap(review.proposal(draft))
        XCTAssertEqual(clearing.result(for: .folder, revealing: nil), DuplicateReview.folderLabel(first))
        XCTAssertTrue(try XCTUnwrap(clearing.ready).edit.folderId == .some(nil))
        XCTAssertTrue(review.current(in: [first, second]))
        second.folderName = "Renamed"
        XCTAssertFalse(review.current(in: [first, second]))
    }

    func testThreeColumnMergeBlocksConflictingPasswordsAndPreviewsEachFieldIndependently() throws {
        var first = login("a", password: "first")
        first.name = "Personal"
        var second = login("b", password: "second")
        second.name = "Work"
        second.folderId = "team"
        second.folderName = "Team"
        second.uris = ["https://example.org", "https://another.example.org"]
        let review = try XCTUnwrap(DuplicateReview(first, second, generation: 1, session: self))
        var draft = review.initial
        let pending = try XCTUnwrap(review.proposal(draft))
        XCTAssertEqual(pending.unresolved, [.password])
        XCTAssertNil(pending.ready)
        XCTAssertNil(pending.result(for: .password, revealing: .password))
        XCTAssertEqual(pending.result(for: .notes, revealing: .notes), "notes-a\n\nnotes-b")
        XCTAssertNil(pending.result(for: .notes, revealing: .password))
        draft.choices = [.password: .right, .name: .left, .notes: .left, .folder: .right]
        let picked = try XCTUnwrap(review.proposal(draft))
        XCTAssertFalse(picked.canCombine(.password))
        XCTAssertTrue(picked.canCombine(.websites))
        let plan = try XCTUnwrap(picked.ready)
        XCTAssertEqual(plan.keeper.reference, first.reference)
        XCTAssertEqual(plan.edit.password, "second")
        XCTAssertNil(plan.edit.name)
        XCTAssertNil(plan.edit.notes)
        XCTAssertEqual(plan.edit.uris, second.websites)
        XCTAssertEqual(picked.result(for: .name, revealing: nil), "Personal")
        XCTAssertEqual(picked.result(for: .notes, revealing: .notes), "notes-a")
        XCTAssertEqual(picked.result(for: .folder, revealing: nil), "Team")
        XCTAssertNil(picked.result(for: .password, revealing: nil))
        XCTAssertEqual(picked.result(for: .password, revealing: .password), "second")
        XCTAssertTrue(picked.replacesPassword)
        draft.updateRight = true
        let switched = try XCTUnwrap(review.proposal(draft))
        XCTAssertEqual(switched.ready?.keeper.reference, second.reference)
        XCTAssertEqual(switched.ready?.edit.name, "Personal")
        XCTAssertEqual(switched.ready?.edit.notes, "notes-a")
        XCTAssertNil(switched.ready?.edit.password)
        XCTAssertFalse(switched.replacesPassword)
        XCTAssertEqual(switched.result(for: .password, revealing: .password), "second")
        draft.choices[.notes] = .both
        XCTAssertEqual(review.proposal(draft)?.result(for: .notes, revealing: .notes), "notes-b\n\nnotes-a")
        XCTAssertNil(review.proposal(review.initial)?.ready)
    }

    func testConflictingRulesNeedExplicitSelectionAndScopeFollowsChosenCredential() throws {
        let first = login("a", password: "first")
        var second = login("b", password: "second")
        second.uriMatches = ["https://example.org": .never]
        second.username = "Alex"
        let review = try XCTUnwrap(DuplicateReview(first, second, generation: 2, session: self))
        var draft = review.initial
        let pending = try XCTUnwrap(review.proposal(draft))
        XCTAssertEqual(pending.unresolved, [.username, .password, .websites])
        XCTAssertFalse(pending.canCombine(.websites))
        XCTAssertNil(pending.result(for: .websites, revealing: .websites))
        draft.choices = [.username: .left, .password: .right]
        XCTAssertNil(review.proposal(draft)?.ready)
        draft.choices[.websites] = .left
        let broader = try XCTUnwrap(review.proposal(draft)?.ready)
        XCTAssertTrue(DuplicateReview.expandsAutoFill(broader))
        draft.choices[.websites] = .right
        let narrower = try XCTUnwrap(review.proposal(draft)?.ready)
        XCTAssertFalse(DuplicateReview.expandsAutoFill(narrower))
        XCTAssertEqual(narrower.edit.uriMatches, second.uriMatches)
        draft.choices[.websites] = .both
        XCTAssertNil(review.proposal(draft)?.ready)
    }

    func testAutomaticChoicesPreserveOnlyPasswordCodeAndStrongerProtectionInBothDirections() throws {
        var password = login("a")
        password.reprompt = true
        let code = login("b", password: nil, code: "JBSWY3DPEHPK3PXP")
        let review = try XCTUnwrap(DuplicateReview(password, code, generation: 1, session: self))
        for destination in [false, true] {
            let draft = DuplicateReview.Draft(updateRight: destination, choices: [.password: .right, .totp: .left, .reprompt: .right])
            let result = try XCTUnwrap(review.proposal(draft))
            XCTAssertFalse(result.canChoose(.password))
            XCTAssertFalse(result.canChoose(.totp))
            XCTAssertFalse(result.canChoose(.reprompt))
            let plan = try XCTUnwrap(result.ready)
            XCTAssertEqual(plan.edit.password ?? plan.keeper.password, password.password)
            XCTAssertEqual(plan.edit.totp ?? plan.keeper.totpSecret, code.totpSecret)
            XCTAssertTrue(plan.edit.reprompt ?? plan.keeper.reprompt)
            XCTAssertNotEqual(result.result(for: .totp, revealing: .totp), code.totpSecret)
        }
    }

    func testChangingFieldDecisionsCannotBypassAnUnsafePair() throws {
        let left = login("a", code: "JBSWY3DPEHPK3PXP")
        let right = login("b", code: "MZXW6YTBOI")
        let review = try XCTUnwrap(DuplicateReview(left, right, generation: 1, session: self))
        for pick in [DuplicateReview.Pick.left, .right, .both] {
            let draft = DuplicateReview.Draft(updateRight: false, choices: [.totp: pick, .notes: pick])
            let result = try XCTUnwrap(review.proposal(draft))
            XCTAssertNil(result.ready)
            XCTAssertTrue(result.plan.blockers.contains(.code))
            XCTAssertNil(result.result(for: .notes, revealing: .notes))
        }
    }
}
