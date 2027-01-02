import SSHAgent
import TriCrypto
import XCTest

@MainActor
final class BrowserCardsTests: XCTestCase {
    private var now = ContinuousClock.now
    private lazy var cards = BrowserCards(now: { [unowned self] in self.now })
    private var items = [
        VaultItem(id: "same", accountId: "home", kind: .card, name: "Private", host: nil, password: nil, totp: nil,
                  notes: nil, favorite: false, properties: [
                    "brand": "Private free-form brand", "number": "4111 1111-1111 6411", "cardholderName": "A",
                    "expMonth": "4", "expYear": "30", "code": "012"
                  ]),
        VaultItem(id: "same", accountId: "work", kind: .card, name: "Work", host: nil, password: nil, totp: nil,
                  notes: nil, favorite: false, properties: [
                    "number": "378282246310005", "code": "1234", "expMonth": "12", "expYear": "2010"
                  ]),
    ]
    private var prompts: [String] = []
    private var copied: [String] = []
    private var allowed = true
    private var browser = "browser:Safari"
    private var origin = "https://shop.test"
    private var checkout = "9:" + UUID().uuidString
    private var destinations: [String]?
    private var stores: [String: BrowserCardPreferences] = [:]

    private func temporaryFile() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return file
    }

    private func store(_ account: String, _ file: URL, byte: UInt8 = 1) throws -> BrowserCardPreferences {
        let key = try SymmetricKeyPair(combined: Data(repeating: byte, count: 64))
        return BrowserCardPreferences(account: account, key: key, file: file)
    }

    @discardableResult
    private func send(_ command: CLIRequest.Command, _ id: String? = nil, field: String? = nil,
                      duringApproval: () async -> Void = {}) async -> CLIResponse {
        let request = CLIRequest(command: command, query: id, field: field, url: origin, checkout: checkout, cardOrigins: destinations)
        return await cards.handle(request, browser: browser, items: { items }, preferences: { stores[$0] }, approve: { action in
            prompts.append(action)
            await duringApproval()
            return allowed
        }, copy: { value, _ in copied.append(value) })
    }

    private func list() async throws -> [CLIResponse.CardSummary] {
        let reply = await send(.cards)
        return try XCTUnwrap(reply.cards)
    }

    func testPickerOnlyShowsUsableCardsWithOpaqueAccountScopedIDs() async throws {
        for flag in ["archive", "trash", "login", "malformed"] {
            var excluded = items[0]
            switch flag {
            case "archive": excluded.archived = .now
            case "trash": excluded.isDeleted = true
            case "login": excluded.kind = .login
            default: excluded.properties["number"] = "•••• 6411"
            }
            items.append(excluded)
        }
        let rows = try await list()
        XCTAssertEqual(rows.map(\.last4), ["6411", "0005"])
        XCTAssertEqual(rows.map(\.brand), ["Visa", "Amex"])
        XCTAssertTrue(rows[1].expired)
        XCTAssertNotEqual(rows[0].id, rows[1].id)
        XCTAssertTrue(rows.allSatisfy { UUID(uuidString: $0.id) != nil })
        let again = try await list()
        XCTAssertEqual(rows, again)
        let invalid = await send(.fillCard, "same")
        XCTAssertFalse(invalid.ok)
        XCTAssertTrue(prompts.isEmpty)
    }

    func testFillAllowsOneExplicitCodeUseIncludingCopy() async throws {
        let id = try await list()[0].id
        let fill = await send(.fillCard, id)
        XCTAssertEqual(fill.card, .init(number: "4111111111116411", cardholderName: "A", expMonth: "04", expYear: "2030"))
        XCTAssertNil(fill.value)
        XCTAssertTrue(copied.isEmpty)
        let prompt = try XCTUnwrap(prompts.first)
        XCTAssertTrue(prompt.contains(origin) && prompt.contains("6411"))
        XCTAssertFalse(prompt.contains("41111111"))
        now = now.advanced(by: .seconds(59))
        await send(.cards) // A menu refresh on the same document preserves the approval.
        let copy = await send(.copyCard, id, field: "cvv")
        XCTAssertEqual(copy, CLIResponse(ok: true))
        XCTAssertEqual(copied, ["012"])
        XCTAssertEqual(prompts.count, 1)
        let code = await send(.fillCardCode, id)
        XCTAssertEqual(code, .success("012"))
        XCTAssertEqual(prompts.count, 2)
        await send(.copyCard, id, field: "number")
        await send(.copyCard, id, field: "expiry")
        XCTAssertEqual(copied, ["012", "4111111111116411", "04/30"])
        XCTAssertEqual(prompts.count, 4)
    }

    func testCodeGrantIsBoundToBrowserCheckoutOriginAndDeadline() async throws {
        let id = try await list()[0].id
        for change in ["browser", "checkout", "port", "deadline"] {
            allowed = true
            let fill = await send(.fillCard, id)
            XCTAssertTrue(fill.ok)
            switch change {
            case "browser": browser = "browser:Firefox"
            case "checkout": checkout = "10:" + UUID().uuidString
            case "port": origin = "https://shop.test:8443"
            default: now = now.advanced(by: .seconds(60))
            }
            allowed = false
            let code = await send(.fillCardCode, id)
            XCTAssertEqual(code.code, "card_denied", change)
            XCTAssertNil(code.value)
        }
    }

    func testSwitchingCardsEvenInAnotherAccountInvalidatesTheFirstGrant() async throws {
        let rows = try await list()
        await send(.fillCard, rows[0].id)
        let second = await send(.fillCard, rows[1].id)
        XCTAssertEqual(second.card?.number, "378282246310005")
        allowed = false
        let code = await send(.fillCardCode, rows[0].id)
        XCTAssertEqual(code.code, "card_denied")
    }

    func testNewChoiceSupersedesAnOpenPromptWithoutLosingItsOwnApproval() async throws {
        let rows = try await list()
        let stale = await send(.fillCard, rows[0].id) {
            await self.send(.fillCard, rows[1].id)
        }
        XCTAssertFalse(stale.ok)
        allowed = false
        let second = await send(.fillCardCode, rows[1].id)
        XCTAssertEqual(second, .success("1234"))
        XCTAssertEqual(prompts.count, 2)
    }

    func testAccountLockReissuesOnlyItsOwnIDsAndInvalidatesInflightApproval() async throws {
        let rows = try await list()
        let result = await send(.fillCard, rows[0].id) { self.cards.reset(account: "home") }
        XCTAssertFalse(result.ok)
        let unlocked = try await list()
        XCTAssertNotEqual(rows[0].id, unlocked[0].id)
        XCTAssertEqual(rows[1].id, unlocked[1].id)
        await send(.fillCard, unlocked[0].id)
        cards.reset()
        let code = await send(.fillCardCode, unlocked[0].id)
        XCTAssertFalse(code.ok)
        XCTAssertNil(code.value)
    }

    func testRechecksAfterApprovalAndAfterNavigation() async throws {
        let id = try await list()[0].id
        let moved = await send(.fillCard, id) {
            self.checkout = "9:" + UUID().uuidString
            await self.send(.cards)
        }
        XCTAssertFalse(moved.ok)
        let edited = await send(.copyCard, id, field: "number") { self.items[0].revised = .now }
        XCTAssertFalse(edited.ok)
        XCTAssertTrue(copied.isEmpty)
        let updated = try await list()[0].id
        await send(.fillCard, updated)
        items[0].properties["code"] = "321"
        let stale = await send(.fillCardCode, updated)
        XCTAssertFalse(stale.ok)
        XCTAssertNil(stale.value)
    }

    func testConfirmedCardWithoutCodeSurvivesRestartOnlyForTheExactMerchant() async throws {
        let file = try temporaryFile()
        stores["work"] = try store("work", file)
        items[1].properties["expYear"] = "2099"
        items[1].properties.removeValue(forKey: "code")
        items[1].revised = Date(timeIntervalSince1970: 1234)
        let rows = try await list()
        await send(.fillCard, rows[1].id)
        let pending = try await list()
        XCTAssertNil(pending.first { $0.lastUsed == true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let ack = await send(.cardUsed, rows[1].id)
        let duplicate = await send(.cardUsed, rows[1].id)
        XCTAssertTrue(ack.ok)
        XCTAssertFalse(duplicate.ok)
        XCTAssertEqual(prompts.count, 1)

        cards.reset()
        checkout = "10:" + UUID().uuidString
        stores["work"] = try store("work", file)
        let reopened = try await list()
        XCTAssertEqual(reopened.map(\.lastUsed), [true, nil])
        XCTAssertEqual(reopened.first?.last4, "0005")
        XCTAssertNotEqual(reopened.first?.id, rows[1].id)
        for other in ["https://other.shop.test", "https://shop.test:9443"] {
            origin = other
            let different = try await list()
            XCTAssertNil(different.first { $0.lastUsed == true })
        }
        origin = "https://shop.test"
        items[1].revised = .now
        let edited = try await list()
        XCTAssertNil(edited.first { $0.lastUsed == true })
    }

    func testOnlyTheMostRecentEligibleCardAcrossUnlockedAccountsIsPreferred() async throws {
        stores["home"] = try store("home", temporaryFile())
        stores["work"] = try store("work", temporaryFile(), byte: 2)
        for index in items.indices {
            items[index].properties["expYear"] = "2099"
            stores[items[index].accountId]?.remember(items[index], at: origin, now: Date(timeIntervalSince1970: Double(index)))
        }
        let both = try await list()
        XCTAssertEqual(both.filter { $0.lastUsed == true }.map(\.last4), ["0005"])
        items[1].properties["expYear"] = "2010"
        let expired = try await list()
        XCTAssertEqual(expired.filter { $0.lastUsed == true }.map(\.last4), ["6411"])
        items[0].reprompt = true
        let protected = try await list()
        XCTAssertNil(protected.first { $0.lastUsed == true })
    }

    func testFrameOriginsAppearInPromptsAndBindConfirmationAndCode() async throws {
        let frames = ["https://pay.test", "https://bank.test:8443"]
        destinations = frames
        let picker = await send(.cards)
        XCTAssertEqual(picker.canFillCardFrames, true)
        let id = try XCTUnwrap(picker.cards?.first?.id)
        let fill = await send(.fillCard, id) {
            self.destinations = nil // A menu refresh while the system sheet is open.
            await self.send(.cards)
        }
        XCTAssertTrue(fill.ok)
        let wrongPlan = await send(.cardUsed, id)
        XCTAssertFalse(wrongPlan.ok)
        destinations = frames.reversed()
        let ack = await send(.cardUsed, id)
        let replay = await send(.cardUsed, id)
        XCTAssertTrue(ack.ok)
        XCTAssertFalse(replay.ok)
        let code = await send(.fillCardCode, id)
        XCTAssertEqual(code.value, "012")
        XCTAssertEqual(prompts.count, 1)
        await send(.fillCardCode, id)
        await send(.copyCard, id, field: "cvv")
        XCTAssertEqual(prompts.count, 3)
        for text in prompts {
            XCTAssertTrue(text.contains(origin) && frames.allSatisfy(text.contains))
        }

        await send(.fillCard, id)
        destinations = ["https://pay.test"]
        allowed = false
        let changed = await send(.fillCardCode, id)
        XCTAssertEqual(changed.code, "card_denied")
        XCTAssertNil(changed.value)
    }

    func testConfirmationCanFollowCodeButNeverARefusalCopyOrExpiredGrant() async throws {
        let rows = try await list()
        let id = rows[0].id
        for attempt in ["denied", "copy", "expired", "switched"] {
            allowed = attempt != "denied"
            if attempt == "copy" { await send(.copyCard, id, field: "number") }
            else { await send(.fillCard, id) }
            if attempt == "expired" { now = now.advanced(by: .seconds(60)) }
            if attempt == "switched" { await send(.fillCard, rows[1].id) }
            let ack = await send(.cardUsed, id)
            XCTAssertFalse(ack.ok, attempt)
        }
        await send(.fillCard, id)
        await send(.fillCardCode, id)
        let late = await send(.cardUsed, id)
        XCTAssertTrue(late.ok)
    }

    func testDestinationValidationRejectsUntrustedOrNoncanonicalListsBeforeApproval() async throws {
        let id = try await list()[0].id
        for invalid in ["http://pay.test", "https://PAY.test", "https://pay.test:443", "https://pay.test/",
                        "https://pay.test?q", "https://user@pay.test", origin] {
            destinations = [invalid]
            let response = await send(.fillCard, id)
            XCTAssertFalse(response.ok, invalid)
        }
        destinations = (0..<5).map { "https://pay\($0).test" }
        let excessive = await send(.fillCard, id)
        XCTAssertFalse(excessive.ok)
        XCTAssertTrue(prompts.isEmpty)
    }

    func testEncryptedPreferencesAreBoundedAndScopedToTheAccount() throws {
        let file = try temporaryFile()
        let preferences = try store("home", file)
        for index in 0...BrowserCardPreferences.limit {
            preferences.remember(items[0], at: "https://shop\(index).test", now: Date(timeIntervalSince1970: Double(index)))
        }
        let raw = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(raw.contains("https://") || raw.contains("shop1.test") || raw.contains(#""id":"same""#))
        let fresh = try store("home", file)
        XCTAssertNil(fresh.lastUse(of: items[0], at: "https://shop0.test"))
        XCTAssertNotNil(fresh.lastUse(of: items[0], at: "https://shop1.test"))
        XCTAssertNil(fresh.lastUse(of: items[1], at: "https://shop1.test"))
        let wrongAccount = try store("work", file)
        XCTAssertNil(wrongAccount.lastUse(of: items[1], at: "https://shop1.test"))
        let wrongKey = try store("home", file, byte: 2)
        XCTAssertNil(wrongKey.lastUse(of: items[0], at: "https://shop1.test"))
    }

    func testRefusesRepromptInsecureOriginsAndMissingFieldsBeforeApproval() async throws {
        items[0].reprompt = true
        items[1].properties = ["number": "2221000000000009"]
        let rows = try await list()
        XCTAssertEqual(rows[1].brand, "Mastercard")
        XCTAssertFalse(rows[1].hasExpiry || rows[1].hasCode)
        let protected = await send(.fillCard, rows[0].id)
        XCTAssertEqual(protected.code, "card_reprompt")
        for field in ["expiry", "cvv", "unsupported"] {
            let missing = await send(.copyCard, rows[1].id, field: field)
            XCTAssertFalse(missing.ok)
        }
        for site in ["http://shop.test", "https://user@shop.test", "https://shop.test/path", ""] {
            origin = site
            let list = await send(.cards)
            XCTAssertNil(list.cards)
            let fill = await send(.fillCard, rows[1].id)
            XCTAssertFalse(fill.ok)
        }
        XCTAssertTrue(copied.isEmpty && prompts.isEmpty)
    }
}
