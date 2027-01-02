import TriCrypto
import VaultwardenAPI
import XCTest

final class DuplicateMergeTests: XCTestCase {
    private let site = "https://example.org"
    private let secret = "JBSWY3DPEHPK3PXP"
    private let link = "otpauth://totp/Example:alex?secret=JBSWY3DPEHPK3PXP&algorithm=SHA256&digits=8&period=60"

    private func login(_ id: String, user: String? = "alex", host: String = "example.org",
                       password: String? = "sample", code: String? = nil, notes: String? = nil) -> VaultItem {
        let uri = "https://" + host
        return VaultItem(id: id, accountId: "work", name: "Example", username: user, host: host,
                         password: password, totp: code.flatMap(TOTP.init), notes: notes, totpSecret: code,
                         uri: uri, uris: [uri], favorite: false)
    }

    private func plan(_ a: VaultItem, _ b: VaultItem,
                      _ choices: [ImportComparison.Field: DuplicateMerge.Choice] = [:]) throws -> DuplicateMerge {
        try XCTUnwrap(DuplicateMerge(keeper: a, other: b, choices: choices))
    }

    func testRejectsSelfCrossVaultAndIneligibleLoginsInBothDirections() {
        let a = login("a")
        var home = login("b"), shared = home, archived = home, trash = home, card = home
        home.accountId = "home"
        shared.organizationId = "team"
        archived.archived = .now
        trash.isDeleted = true
        card.kind = .card
        for b in [a, home, shared, archived, trash, card, login("b", host: "other.org"),
                  login("b", user: nil), login("b", user: "kai"), login("b", password: nil)] {
            XCTAssertNil(DuplicateMerge(keeper: a, other: b))
            XCTAssertNil(DuplicateMerge(keeper: b, other: a))
        }
        var secondTeam = a
        secondTeam.organizationId = "other-team"
        XCTAssertNil(DuplicateMerge(keeper: shared, other: secondTeam))
    }

    func testChangingKeeperPreservesTheSelectedNameUsernamePasswordFolderAndHistory() throws {
        var a = login("a", password: "café")
        a.folderId = "personal"
        a.passwordHistory = [.init(password: "earlier", date: nil)]
        var b = login("b", user: "Alex", host: "www.example.org", password: "cafe\u{301}")
        b.name = "Another name"
        b.folderId = "work"
        for merge in [try plan(a, b), try plan(b, a)] {
            XCTAssertTrue(merge.blockers.isEmpty)
            XCTAssertEqual(Set(merge.differences), [.name, .username, .password, .folder, .history, .websites])
            XCTAssertNil(merge.edit.name)
            XCTAssertNil(merge.edit.username)
            XCTAssertNil(merge.edit.password)
            XCTAssertTrue(merge.edit.folderId == nil)
            var saved = merge.keeper
            saved.uris = try XCTUnwrap(merge.edit.uris)
            XCTAssertTrue(merge.verifies(saved))
            XCTAssertFalse(merge.verifies(merge.other))
        }
    }

    func testWebsiteUnionRetainsOrderEffectiveRulesAndByteDistinctAddresses() throws {
        let first = site + "/café", second = site + "/cafe\u{301}", extra = "https://support.example.org"
        var a = login("a"), b = login("b")
        a.uris += [first]
        a.uriMatches = [first: .exact]
        b.uris += [second, extra, extra]
        b.uriMatches = [site: .domain, second: .exact, extra: .never]
        let merge = try plan(a, b)
        XCTAssertTrue(merge.blockers.isEmpty)
        XCTAssertEqual(merge.edit.uris?.map { Data($0.utf8) }, [site, first, second, extra].map { Data($0.utf8) })
        XCTAssertEqual(merge.edit.uriMatches, [first: .exact, extra: .never])
        a.uris = try XCTUnwrap(merge.edit.uris)
        a.uriMatches = try XCTUnwrap(merge.edit.uriMatches)
        XCTAssertTrue(merge.verifies(a))
        XCTAssertNil(try plan(a, b).edit.uris)
        a.uriMatches[extra] = .host
        XCTAssertFalse(merge.verifies(a))
        XCTAssertEqual(try plan(a, b).blockers, [.websiteRules])
    }

    func testConflictingRulesAndAddressesTheEditorWouldTrimKeepBoth() throws {
        let a = login("a")
        var b = login("b", notes: "new")
        b.uriMatches = [site: .exact]
        let merge = try plan(a, b)
        XCTAssertEqual(merge.differences, [.notes, .websites])
        XCTAssertEqual(merge.blockers, [.websiteRules])
        XCTAssertEqual(merge.edit, CipherEdit())
        b.uriMatches = [:]
        b.uris.append("  https://other.example.org")
        XCTAssertEqual(try plan(a, b).blockers, [.websiteRules])
    }

    func testNotesPreserveWhitespaceAndDoNotRepeatAfterKeepingBoth() throws {
        let first = "café  ", second = "cafe\u{301}  "
        let a = login("a", notes: first), b = login("b", notes: second)
        let combined = first + "\n\n" + second
        let merge = try plan(a, b)
        XCTAssertEqual(Array(try XCTUnwrap(merge.edit.notes).utf8), Array(combined.utf8))
        XCTAssertFalse(merge.verifies(a))
        let saved = login("a", notes: combined)
        XCTAssertTrue(merge.verifies(saved))
        XCTAssertNil(try plan(saved, b).edit.notes)
        XCTAssertNil(try plan(login("a", notes: combined + "\n\nthird"), b).edit.notes)
        XCTAssertEqual(try plan(b, saved).edit.notes, combined)
        XCTAssertEqual(try plan(login("a"), b).edit.notes, second)
        XCTAssertEqual(try plan(login("a", notes: "prefix-only"), login("b", notes: "prefix")).edit.notes,
                       "prefix-only\n\nprefix")
    }

    func testCodeOnlyDuplicateKeepsTheOnlyPasswordAndPreservesFullSetupLink() throws {
        let a = login("a"), b = login("b", password: nil, code: link)
        let merge = try plan(a, b)
        XCTAssertTrue(merge.blockers.isEmpty)
        XCTAssertEqual(merge.edit, CipherEdit(totp: link))
        XCTAssertTrue(merge.verifies(login("a", code: link)))
        XCTAssertFalse(merge.verifies(login("a", code: secret)))
        XCTAssertFalse(merge.verifies(a))
        let opposite = try plan(b, a)
        XCTAssertEqual(opposite.blockers, [.missingPassword])
        XCTAssertEqual(opposite.edit, CipherEdit())
        XCTAssertFalse(opposite.verifies(b))
        let both = try plan(login("a", password: nil, code: link), b)
        XCTAssertTrue(both.blockers.isEmpty)
        XCTAssertNil(both.edit.totp)
        XCTAssertNil(try plan(login("a", code: link), login("b")).edit.totp)
    }

    func testDifferentKeyOrScheduleOrUnreadableCodeCannotBeMerged() throws {
        let a = login("a", code: secret)
        var unreadable = login("b"), missingRaw = login("b", code: secret)
        unreadable.hasUnreadableTOTP = true
        missingRaw.totpSecret = nil
        for b in [unreadable, missingRaw, login("b", code: "invalid!"), login("b", code: "MZXW6YTBOI"),
                  login("b", code: "otpauth://totp/Example?secret=\(secret)&period=60"),
                  login("b", code: "otpauth://totp/Example?secret=\(secret)&digits=8"),
                  login("b", code: "otpauth://totp/Example?secret=\(secret)&algorithm=SHA512"),
                  login("b", code: "otpauth://hotp/Example?secret=\(secret)")] {
            for merge in [try plan(a, b), try plan(b, a)] {
                XCTAssertEqual(merge.blockers, [.code])
                XCTAssertEqual(merge.edit, CipherEdit())
                XCTAssertFalse(merge.verifies(merge.keeper))
            }
        }
        let same = try plan(a, login("b", code: "otpauth://totp/Label?secret=\(secret)"))
        XCTAssertTrue(same.blockers.isEmpty)
        XCTAssertNil(same.edit.totp)
    }

    func testPasskeyFlagDecodedPasskeyAndAttachmentEachProtectBothSides() throws {
        let a = login("a", notes: "keep")
        var flagged = login("b", password: nil), decoded = login("b"), attached = login("b")
        flagged.hasPasskey = true
        decoded.passkeys = [.init(credentialId: "id", keyValue: "example", rpId: "example.org")]
        attached.attachments = [.init(id: "file", fileName: "sample", size: 1, sizeName: "1 B",
                                      fileKey: try SymmetricKeyPair(combined: Data(repeating: 1, count: 64)))]
        for b in [flagged, decoded, attached] {
            for merge in [try plan(a, b), try plan(b, a)] {
                XCTAssertTrue(merge.blockers.contains(b.attachments.isEmpty ? .passkey : .attachment))
                XCTAssertEqual(merge.edit, CipherEdit())
                XCTAssertFalse(merge.verifies(merge.keeper))
            }
        }
    }

    func testMatchingSharedCollectionsAreOrderIndependentAndProtectionOnlyIncreases() throws {
        var a = login("a"), b = login("b")
        a.organizationId = "team"
        b.organizationId = "team"
        a.collectionIds = ["one", "two"]
        b.collectionIds = ["two", "one"]
        b.favorite = true
        b.reprompt = true
        let merge = try plan(a, b)
        XCTAssertTrue(merge.blockers.isEmpty)
        XCTAssertEqual(merge.edit.reprompt, true)
        XCTAssertEqual(merge.edit.favorite, true)
        XCTAssertEqual(try plan(b, a).edit, CipherEdit())
        XCTAssertFalse(merge.verifies(a))
        a.favorite = true
        XCTAssertFalse(merge.verifies(a))
        a.reprompt = true
        XCTAssertTrue(merge.verifies(a))
        a.collectionIds = ["one"]
        XCTAssertFalse(merge.verifies(a))
        XCTAssertEqual(try plan(a, b).blockers, [.collections])
        XCTAssertEqual(try plan(b, a).blockers, [.collections])
    }

    func testCustomFieldIdentityUsesContentNotTransientUUIDAndNeverDropsUniqueValues() throws {
        var a = login("a"), b = login("b")
        a.customFields = [.init(name: "PIN", value: "café", kind: .hidden)]
        XCTAssertTrue(try plan(a, b).blockers.isEmpty)
        XCTAssertEqual(try plan(b, a).blockers, [.customFields])
        b.customFields = [.init(name: "PIN", value: "café", kind: .hidden)]
        XCTAssertTrue(try plan(a, b).blockers.isEmpty)
        b.customFields[0].value = "cafe\u{301}"
        XCTAssertEqual(try plan(a, b).blockers, [.customFields])
        b.customFields[0] = .init(name: "PIN", value: "café", kind: .text)
        XCTAssertEqual(try plan(a, b).blockers, [.customFields])
        b.customFields[0].kind = .linked
        a.customFields = b.customFields
        XCTAssertEqual(try plan(a, b).blockers, [.customFields])
    }

    func testReadBackAndConcurrentChangesUseExactContentEvenWithoutRevisionDates() throws {
        var a = login("a", password: "café")
        a.customFields = [.init(name: "Private", value: "café", kind: .hidden)]
        let merge = try plan(a, login("b"))
        var refreshed = a
        refreshed.reuseCount = 5
        refreshed.customFields[0].id = UUID()
        XCTAssertTrue(DuplicateMerge.unchanged(a, refreshed))
        refreshed.revised = .now
        XCTAssertFalse(DuplicateMerge.unchanged(a, refreshed))
        XCTAssertTrue(merge.verifies(refreshed))
        let changes: [(inout VaultItem) -> Void] = [
            { $0.accountId = "home" }, { $0.organizationId = "team" }, { $0.collectionIds = ["group"] },
            { $0.name = "Changed" }, { $0.username = "Alex" }, { $0.folderId = "changed" },
            { $0.customFields[0].value = "cafe\u{301}" }, { $0.uriMatches = ["https://example.org": .never] },
            { $0.hasUnreadableTOTP = true }, { $0.hasPasskey = true }, { $0.isDeleted = true },
            { $0.archived = .now }, { $0.reprompt = true }, { $0.kind = .card },
            { $0.passwordHistory = [.init(password: "previous", date: nil)] }
        ]
        for change in changes {
            var current = a
            change(&current)
            XCTAssertFalse(DuplicateMerge.unchanged(a, current))
            XCTAssertFalse(merge.verifies(current))
        }
        var normalized = login("a", password: "cafe\u{301}")
        normalized.customFields = a.customFields
        XCTAssertFalse(DuplicateMerge.unchanged(a, normalized))
        XCTAssertFalse(merge.verifies(normalized))
    }

    func testIndependentChoicesSupportClearingNotesAndChangingFolderWithoutWeakeningProtection() throws {
        var a = login("a", notes: "first")
        a.favorite = true
        var b = login("b", user: "Alex", password: "different", code: link)
        b.name = "Example Work"
        b.folderId = "work-folder"
        b.reprompt = true
        let merge = try plan(a, b, [.name: .keeper, .username: .other, .password: .keeper, .favorite: .other,
                                    .folder: .other, .notes: .other, .totp: .keeper, .reprompt: .keeper])
        XCTAssertTrue(merge.blockers.isEmpty)
        var patch = CipherEdit(notes: "", username: "Alex", totp: link, favorite: false, folderId: .some("work-folder"))
        patch.reprompt = true
        XCTAssertEqual(merge.edit, patch)
        var saved = login("a", user: "Alex", code: link)
        saved.folderId = "work-folder"
        saved.reprompt = true
        XCTAssertTrue(merge.verifies(saved))
        saved.reprompt = false
        XCTAssertFalse(merge.verifies(saved))

        let reverse = try plan(b, a, [.name: .other, .username: .keeper, .password: .keeper, .favorite: .keeper,
                                      .folder: .keeper, .notes: .keeper, .totp: .other, .reprompt: .other])
        XCTAssertEqual(reverse.edit, CipherEdit(name: a.name))
        b.name = a.name
        XCTAssertTrue(reverse.verifies(b))
    }

    func testExplicitWebsiteChoiceResolvesDifferentRulesWhileBothStillBlocks() throws {
        var a = login("a", notes: "first"), b = login("b", notes: "second")
        a.uriMatches[site] = .never
        b.uriMatches[site] = .exact
        let both = try plan(a, b, [.websites: .both, .notes: .other])
        XCTAssertEqual(both.blockers, [.websiteRules])
        XCTAssertEqual(both.edit, CipherEdit())

        let left = try plan(a, b, [.websites: .keeper, .notes: .both])
        XCTAssertTrue(left.blockers.isEmpty)
        XCTAssertEqual(left.edit, CipherEdit(notes: "first\n\nsecond"))
        let right = try plan(a, b, [.websites: .other, .notes: .keeper])
        XCTAssertTrue(right.blockers.isEmpty)
        XCTAssertEqual(right.edit.uris, [site])
        XCTAssertEqual(right.edit.uriMatches, [site: .exact])
        XCTAssertFalse(right.verifies(a))
        a.uriMatches = b.uriMatches
        XCTAssertTrue(right.verifies(a))

        b.uris.append(site + "/extra")
        let mixed = try plan(a, b, [.websites: .both, .notes: .other])
        XCTAssertEqual(mixed.edit.uris, b.uris)
        XCTAssertEqual(mixed.edit.notes, "second")
    }

    func testChoicesCannotDiscardOnlyPasswordOrBypassConflictAndScopeChecks() throws {
        let a = login("a")
        var b = login("b", password: nil, code: link)
        let choices: [ImportComparison.Field: DuplicateMerge.Choice] = [
            .password: .other, .notes: .keeper, .websites: .other,
            .totp: .keeper, .customFields: .keeper, .passkey: .keeper
        ]
        XCTAssertEqual(try plan(a, b, choices).blockers, [.missingPassword])
        XCTAssertEqual(try plan(b, a, [.password: .keeper]).blockers, [.missingPassword])
        XCTAssertEqual(try plan(b, a, choices).edit, CipherEdit(password: a.password))
        b.hasPasskey = true
        b.customFields = [.init(name: "Private", value: "value", kind: .hidden)]
        b.collectionIds = ["private"]
        let blocked = try plan(login("a", code: secret), b, choices)
        XCTAssertEqual(Set(blocked.blockers), [.missingPassword, .code, .passkey, .customFields, .collections])
        XCTAssertEqual(blocked.edit, CipherEdit())
        b.organizationId = "elsewhere"
        XCTAssertNil(DuplicateMerge(keeper: a, other: b, choices: choices))
    }

    private typealias Object = [String: Any]
    private var key: SymmetricKeyPair {
        get throws { try SymmetricKeyPair(combined: Data(repeating: 7, count: 64)) }
    }

    private func decoded(_ raw: Object) throws -> VaultItem {
        let sync: Object = ["profile": ["id": "work", "email": "alex@example.org", "key": ""], "ciphers": [raw]]
        let data = try JSONSerialization.data(withJSONObject: sync)
        return try XCTUnwrap(VaultDecoder.decode(data, userKey: key, accountId: "work").items.first)
    }

    private func cipher(_ draft: CipherEdit, sealed: Bool) throws -> Object {
        var raw: Object = ["id": "a", "type": 1, "revisionDate": "2026-01-01T12:00:00Z"]
        if sealed {
            raw["data"] = try CipherBlob(kind: .login, edit: draft).seal(key: key)
            raw["favorite"] = draft.favorite
            if let folder = draft.folderId { raw["folderId"] = folder }
        } else {
            let data = try CipherEditor.newCipher(kind: .login, edit: draft, key: key)
            raw.merge(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)) { original, _ in original }
        }
        return raw
    }

    private func applying(_ edit: CipherEdit, to raw: Object, now: Date = .now) throws -> Object {
        let data = try CipherEditor.updatedCipher(raw: JSONSerialization.data(withJSONObject: raw), edit: edit, key: key, now: now)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        XCTAssertEqual(body["lastKnownRevisionDate"] as? String, raw["revisionDate"] as? String)
        return body
    }

    func testActualCipherPatchAndVaultReadBackForLegacyAndSealedLogins() throws {
        var draft = CipherEdit(name: "Example", notes: "first", username: "alex", password: "original")
        draft.uris = [site]
        draft.customFields = [.init(name: "Private", value: "preserve", kind: .hidden)]
        var other = login("b", password: nil, code: link, notes: "second")
        let extra = site + "/sign-in"
        other.uris.append(extra)
        other.uriMatches[extra] = .exact
        other.favorite = true
        other.reprompt = true

        for sealed in [false, true] {
            let raw = try cipher(draft, sealed: sealed)
            let merge = try plan(decoded(raw), other)
            XCTAssertTrue(merge.blockers.isEmpty)
            let saved = try decoded(applying(merge.edit, to: raw))
            XCTAssertTrue(merge.verifies(saved))
            XCTAssertEqual(saved.totpSecret, link)
            XCTAssertEqual(saved.notes, "first\n\nsecond")
            XCTAssertEqual(saved.websites, [site, extra])
            XCTAssertEqual(saved.uriMatches[extra], .exact)
            XCTAssertEqual(saved.password, "original")
            XCTAssertEqual(saved.customFields, draft.customFields)
            XCTAssertTrue(saved.reprompt && saved.favorite)
        }
    }

    func testLegacyAndSealedCipherMoveOnlyPasswordIntoCodeLoginWithoutInventingHistory() throws {
        var draft = CipherEdit(name: "Example", username: "alex", totp: link)
        draft.uris = [site]
        for sealed in [false, true] {
            let raw = try cipher(draft, sealed: sealed)
            let merge = try plan(decoded(raw), login("b"), [.password: .other, .totp: .other])
            XCTAssertTrue(merge.blockers.isEmpty)
            var saved = try decoded(applying(merge.edit, to: raw))
            XCTAssertTrue(merge.verifies(saved))
            XCTAssertEqual(saved.totpSecret, link)
            XCTAssertEqual(saved.password, "sample")
            XCTAssertTrue(saved.passwordHistory.isEmpty)
            XCTAssertNil(saved.passwordRevised)
            saved.passwordRevised = .now
            XCTAssertFalse(merge.verifies(saved))
        }
    }

    func testLegacyAndSealedCipherMixedChoicesVerifyChangedHostClearedFolderAndPasswordHistory() throws {
        let old = "caf\u{e9}", new = "cafe\u{301}"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var draft = CipherEdit(name: "Example", notes: "first", username: "alex", password: "earliest",
                               favorite: true, folderId: .some("old-folder"))
        draft.uris = [site]
        var other = login("b", user: "Alex", host: "www.example.org", password: new, notes: "second")
        other.name = "Example Work"
        other.uriMatches["https://www.example.org"] = .host
        for sealed in [false, true] {
            var raw = try cipher(draft, sealed: sealed)
            for (index, password) in ["one", "two", "three", "four", old].enumerated() {
                raw = try applying(CipherEdit(password: password), to: raw, now: now.addingTimeInterval(Double(index) - 10))
            }
            let before = try decoded(raw)
            XCTAssertEqual(before.passwordHistory.count, 5)
            let merge = try plan(before, other, [.password: .other, .name: .other, .username: .other, .folder: .other,
                                                 .websites: .other, .notes: .keeper, .favorite: .keeper])
            XCTAssertTrue(merge.blockers.isEmpty)
            XCTAssertTrue(merge.edit.folderId == .some(nil))
            let saved = try decoded(applying(merge.edit, to: raw, now: now))
            XCTAssertTrue(merge.verifies(saved))
            XCTAssertEqual(saved.host, other.host)
            XCTAssertEqual(saved.uriMatches, other.uriMatches)
            XCTAssertEqual(saved.name, other.name)
            XCTAssertEqual(saved.username, other.username)
            XCTAssertNil(saved.folderId)
            XCTAssertEqual(saved.notes, before.notes)
            XCTAssertTrue(saved.favorite)
            XCTAssertEqual(saved.passwordRevised, now)
            XCTAssertEqual(saved.passwordHistory.count, 5)
            XCTAssertEqual(saved.passwordHistory.first?.date, now)
            XCTAssertEqual(Array(saved.passwordHistory.dropFirst()), Array(before.passwordHistory.prefix(4)))
            XCTAssertEqual(Data(try XCTUnwrap(saved.password).utf8), Data(new.utf8))
            XCTAssertEqual(Data(try XCTUnwrap(saved.passwordHistory.first?.password).utf8), Data(old.utf8))

            var wrong = saved
            wrong.passwordHistory[0].password = new
            XCTAssertFalse(merge.verifies(wrong))
            wrong = saved
            wrong.passwordRevised = before.passwordRevised
            XCTAssertFalse(merge.verifies(wrong))
            wrong = saved
            wrong.passwordHistory = before.passwordHistory
            XCTAssertFalse(merge.verifies(wrong))
            wrong = saved
            wrong.folderId = before.folderId
            XCTAssertFalse(merge.verifies(wrong))
        }
    }
}
