import SSHAgent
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

    @discardableResult
    private func send(_ command: CLIRequest.Command, _ id: String? = nil, field: String? = nil,
                      duringApproval: () async -> Void = {}) async -> CLIResponse {
        let request = CLIRequest(command: command, query: id, field: field, url: origin, checkout: checkout)
        return await cards.handle(request, browser: browser, items: { items }, approve: { action in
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
