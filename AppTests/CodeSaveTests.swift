import TriCrypto
import VaultwardenAPI
import XCTest

@MainActor
final class CodeSaveTests: XCTestCase {
    private struct Offline: Error {}

    private final class Session: ItemSaveSession {
        let id: String
        var reloads: [String] = []
        var offline = false

        init(_ id: String = "work") { self.id = id }

        func reloadSavedItem(_ itemID: String) async throws {
            reloads.append(itemID)
            if offline { throw Offline() }
        }
    }

    private let input = CodeSetupInput("otpauth://totp/GitHub:alex?secret=JBSWY3DPEHPK3PXP&digits=8&period=60")!

    private func item(account: String = "work", id: String = "login", secret: String? = nil) -> VaultItem {
        var item = VaultItem(id: id, accountId: account, name: "GitHub", username: "alex",
                             host: "github.com", password: "old-password", totp: secret.flatMap(TOTP.init),
                             notes: "keep these notes", favorite: true)
        item.totpSecret = secret
        item.revised = Date(timeIntervalSince1970: secret == nil ? 10 : 20)
        return item
    }

    private func target() throws -> CodeLogin {
        try XCTUnwrap(CodeLogin.results(in: [item()], issuer: input.issuer, account: input.account, query: "").first)
    }

    func testEditsOnlyTheCodeAndCopiesFromTheConfirmedLoginAfterSync() async throws {
        let session = Session()
        let selected = try target()
        let home = item(account: "home", secret: input.secret)
        let saved = item(secret: input.secret)
        var items = [home, item()]
        var steps = [String]()
        let before = Date.now
        let result = await CodeSave.add(input, to: selected, in: session, currentItems: { items }, refresh: {
            steps.append("refresh")
        }, write: { edit in
            XCTAssertEqual(edit, CipherEdit(totp: input.secret))
            let receipt = await ItemSave.commit(in: session) {
                steps.append("write")
                return selected.id.itemID
            }
            items = [home, saved]
            return .saved(receipt)
        }, copy: { login, code in
            steps.append("copy")
            XCTAssertEqual(session.reloads, ["login"])
            XCTAssertEqual(login.accountId, "work")
            XCTAssertEqual(login.id, "login")
            XCTAssertEqual(login.revised, saved.revised)
            // Allow the code to turn over at the period boundary.
            XCTAssertTrue([input.totp.code(at: before), input.totp.code()].contains(code))
        })
        XCTAssertEqual(result, .copied)
        XCTAssertEqual(steps, ["refresh", "write", "copy"])
    }

    func testWrongSessionOrLockedAccountStopsBeforeRefresh() async throws {
        let selected = try target()
        for session in [Session("home"), Session()] {
            let items = session.id == "work" ? [] : [item()]
            let result = await CodeSave.add(input, to: selected, in: session, currentItems: { items },
                                            refresh: { XCTFail("Unexpected refresh") },
                                            write: { _ in XCTFail("Unexpected edit"); return .failed },
                                            copy: { _, _ in XCTFail("Unexpected copy") })
            XCTAssertEqual(result, .changed)
        }
    }

    func testRefreshCannotOverwriteANewCodeOrRedirectToAChangedLogin() async throws {
        let selected = try target()
        var edited = item()
        edited.revised = .now
        var configured = item()
        configured.totpSecret = "existing unreadable setup"
        for refreshed in [[], [edited], [configured], [item(secret: input.secret)], [item(account: "home")]] {
            var items = [item()]
            let result = await CodeSave.add(input, to: selected, in: Session(), currentItems: { items },
                                            refresh: { items = refreshed },
                                            write: { _ in XCTFail("Overwrote a changed login"); return .failed },
                                            copy: { _, _ in XCTFail("Unexpected copy") })
            XCTAssertEqual(result, .changed)
        }
    }

    func testOfflineRefreshNeverWritesAgainstCachedData() async throws {
        let selected = try target()
        let result = await CodeSave.add(input, to: selected, in: Session(), currentItems: { [item()] },
                                        refresh: { throw Offline() },
                                        write: { _ in XCTFail("Unexpected edit"); return .failed },
                                        copy: { _, _ in XCTFail("Unexpected copy") })
        XCTAssertEqual(result, .refreshFailed)
    }

    func testRejectedUnconfirmedAndPendingWritesNeverRetryOrCopy() async throws {
        let selected = try target()
        for expected in [CodeSave.Result.failed, .unconfirmed, .pendingSync] {
            let session = Session()
            session.offline = true
            var writes = 0
            let result = await CodeSave.add(input, to: selected, in: session, currentItems: { [item()] }, refresh: {}, write: { _ in
                writes += 1
                if expected == .failed { return .failed }
                if expected == .unconfirmed { return .unconfirmed(accountID: session.id) }
                return .saved(await ItemSave.commit(in: session) { selected.id.itemID })
            }, copy: { _, _ in XCTFail("No confirmed readback") })
            XCTAssertEqual(result, expected)
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(session.reloads, expected == .pendingSync ? ["login"] : [])
        }
    }

    func testMissingOrMismatchedReadbackNeverCopiesTheDraft() async throws {
        let selected = try target()
        let otherCode = item(secret: "MZXW6YTBOI")
        let sameKeyDifferentOptions = item(secret: "JBSWY3DPEHPK3PXP")
        for synced in [[], [item()], [otherCode], [sameKeyDifferentOptions],
                       [item(account: "home", secret: input.secret)], [item(id: "other", secret: input.secret)]] {
            let session = Session()
            var items = [item()]
            let result = await CodeSave.add(input, to: selected, in: session, currentItems: { items }, refresh: {}, write: { _ in
                let receipt = await ItemSave.commit(in: session) { selected.id.itemID }
                items = synced
                return .saved(receipt)
            }, copy: { _, _ in XCTFail("Readback did not match the chosen login and settings") })
            XCTAssertEqual(result, .savedWithoutCopy)
            XCTAssertEqual(session.reloads, ["login"])
        }
    }

    func testDifferentItemOrReplacementSessionReceiptIsNeverProofForThisLogin() async throws {
        let selected = try target()
        let original = Session()
        for (writer, id) in [(Session(), "login"), (original, "other"), (Session("home"), "login")] {
            var items = [item()]
            let result = await CodeSave.add(input, to: selected, in: original, currentItems: { items }, refresh: {}, write: { _ in
                let receipt = await ItemSave.commit(in: writer) { id }
                items = [item(secret: input.secret)]
                return .saved(receipt)
            }, copy: { _, _ in XCTFail("Wrong write receipt") })
            XCTAssertEqual(result, .savedWithoutCopy)
        }
    }
}
