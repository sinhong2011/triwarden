import XCTest
import VaultwardenAPI
import os

/// A private URLSession exercises the real cipher endpoints without touching a vault.
private final class SaveServer: URLProtocol, @unchecked Sendable {
    static let requests = OSAllocatedUnfairLock(initialState: [String]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let route = "\(request.httpMethod ?? "") \(url.path)"
        let sequence = Self.requests.withLock { $0.append(route); return $0.count }
        if sequence == 2 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"id":"new-id"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class ItemSaveTests: XCTestCase {
    private enum Failure: Error { case rejected, disconnected }

    private final class Session: ItemSaveSession {
        let id = "work"
        var writes = 0
        var reads = [String]()
        var disconnected = false
        var client: VaultClient?

        func reloadSavedItem(_ itemID: String) async throws {
            reads.append(itemID)
            if disconnected { throw Failure.disconnected }
            if let client { _ = try await client.cipherData(id: itemID) }
        }
    }

    func testCipherEndpointSeesOnePostEvenWhenFirstDetailsReadDisconnects() async throws {
        SaveServer.requests.withLock { $0.removeAll() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SaveServer.self]
        let http = URLSession(configuration: configuration)
        defer { http.invalidateAndCancel() }
        let client = VaultClient(environment: .selfHosted(URL(string: "https://vault.invalid")!),
                                 deviceIdentifier: "test", session: http)
        let session = Session()
        session.client = client
        let receipt = try await ItemSave.commit(in: session) {
            try await client.createCipher(Data("{}".utf8))
        }
        XCTAssertFalse(receipt.isSynced)
        let synced = await receipt.retrySync(in: session)
        XCTAssertTrue(synced.isSynced)
        XCTAssertEqual(SaveServer.requests.withLock { $0 }, [
            "POST /api/ciphers", "GET /api/ciphers/new-id/details", "GET /api/ciphers/new-id/details"
        ])
    }

    func testMissingOrUnreadableAcknowledgementIsDifferentFromARejection() {
        for status in [-1, 200, 201, 408, 502] {
            XCTAssertTrue(ItemSaveOutcome.isUnconfirmed(APIError.http(status: status, message: nil)))
        }
        for status in [400, 401, 403, 409, 422] {
            XCTAssertFalse(ItemSaveOutcome.isUnconfirmed(APIError.http(status: status, message: nil)))
        }
        XCTAssertFalse(ItemSaveOutcome.isUnconfirmed(Failure.rejected))
    }

    func testCreateThenDisconnectRetriesOnlyReadsOfTheAcceptedID() async {
        let session = Session()
        session.disconnected = true
        var saved = await ItemSave.commit(in: session) {
            session.writes += 1
            return "server-id"
        }
        XCTAssertFalse(saved.isSynced)
        XCTAssertEqual(saved.accountID, session.id)
        XCTAssertEqual(saved.itemID, "server-id")
        saved = await saved.retrySync(in: session)
        XCTAssertFalse(saved.isSynced)
        session.disconnected = false
        saved = await saved.retrySync(in: session)
        XCTAssertTrue(saved.isSynced)
        _ = await saved.retrySync(in: session)
        XCTAssertEqual(session.reads, ["server-id", "server-id", "server-id"])
        XCTAssertEqual(session.writes, 1)
    }

    func testReadRetryCannotUseAnotherSessionWithTheSameAccountIDOrHoldAnUnlockedVault() async {
        var first: Session? = Session()
        first?.disconnected = true
        weak let original = first
        let saved = await ItemSave.commit(in: first!) { "item" }
        let replacement = Session()
        let wrong = await saved.retrySync(in: replacement)
        XCTAssertFalse(wrong.isSynced)
        XCTAssertTrue(replacement.reads.isEmpty)
        first = nil
        XCTAssertNil(original)
        XCTAssertFalse(saved.belongs(to: nil))
    }

    func testConfirmedBrowserCreateAndUpdateRetireOnlyTheirOwnOfferEvenWhenOffline() async {
        for offline in [true, false] {
            let session = Session()
            session.disconnected = offline
            let other = PendingLoginSave(host: "other.example", scheme: "https", username: "alex", password: "test", accountID: "home")
            let existing = LoginUpdateTarget(VaultItem(id: "existing", accountId: session.id, name: "Example",
                                                       username: "alex", host: "a.example", password: "old", totp: nil,
                                                       notes: nil, favorite: false))
            for targets in [[], [existing]] {
                let offer = PendingLoginSave(host: "a.example", scheme: "https", username: "alex", password: "test",
                                             targets: targets, accountID: session.id, isSaving: true)
                XCTAssertEqual(offer.action(for: nil), targets.isEmpty ? .add : .update(existing))
                var queue = [other, offer]
                let saved = await ItemSave.commit(in: session) { targets.first?.itemID ?? "new" }
                XCTAssertEqual(queue.finishSave(offer.id, result: saved), offline ? "saved_pending_sync" : "done")
                XCTAssertEqual(queue, [other])
            }
            XCTAssertEqual(session.reads, ["new", "existing"])
        }
    }

    func testRejectedWriteDoesNotReadAndKeepsOnlyAnExistingOfferRetryable() async {
        let session = Session()
        let offer = PendingLoginSave(host: "a.example", scheme: "https", username: "alex", password: "test",
                                     accountID: session.id, folderID: "work-folder", isSaving: true)
        var queue = [offer]
        do {
            _ = try await ItemSave.commit(in: session) { throw Failure.rejected }
            XCTFail("Rejected write returned a receipt")
        } catch Failure.rejected {
            XCTAssertTrue(session.reads.isEmpty)
            XCTAssertNil(queue.finishSave(offer.id, result: nil))
            XCTAssertEqual(queue.first?.location, offer.location)
            XCTAssertEqual(queue.first?.isSaving, false)
            queue.removeAll() // Locked before a later retry completed.
            XCTAssertNil(queue.finishSave(offer.id, result: nil))
            XCTAssertTrue(queue.isEmpty)
        } catch { XCTFail("Unexpected error: \(error)") }
    }
}
