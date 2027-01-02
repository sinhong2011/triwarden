import XCTest

final class VaultSyncStateTests: XCTestCase {
    func testReceivingOnlyOneNotificationDoesNotConfirmAnotherItemsChanges() {
        var state = VaultSyncState()
        let first = Date(timeIntervalSince1970: 100), second = first.addingTimeInterval(1)
        state.fullRead(revision: "r1", at: first)
        var local = ["A": "old", "B": "old"]
        let server = ["A": "new", "B": "new"]
        // Only A arrived. No further server change follows this read.
        local["A"] = server["A"]
        state.partialRead(at: second)
        XCTAssertEqual(state.lastSynced, first)
        XCTAssertEqual(state.lastItemUpdate, second)
        XCTAssertEqual(local["B"], "old")
        var fullReads = 0
        for _ in 0..<2 {
            if !state.confirm("r2", since: state.generation) {
                local = server
                fullReads += 1
                state.fullRead(revision: "r2")
            }
        }
        XCTAssertEqual(fullReads, 1)
        XCTAssertEqual(local["B"], "new")
    }

    func testNoRevisionOrIncompletePayloadAlwaysRequiresFullRead() {
        var state = VaultSyncState()
        state.fullRead(revision: nil)
        XCTAssertFalse(state.confirm("r1", since: state.generation))
        state.fullRead(revision: "r1")
        state.partialRead()
        XCTAssertFalse(state.confirm("r1", since: state.generation))
        state.fullRead(revision: "r1")
        XCTAssertTrue(state.confirm("r1", since: state.generation))
    }

    func testPartialStatusRequiresAnItemReadAndClearsOnlyOnCompleteRead() {
        var state = VaultSyncState()
        XCTAssertFalse(state.hasPartialSync)
        state.fullRead(revision: nil)
        XCTAssertFalse(state.hasPartialSync)
        state.partialRead()
        XCTAssertTrue(state.hasPartialSync)
        state.partialRead()
        XCTAssertFalse(state.confirm("r1", since: state.generation))
        XCTAssertTrue(state.hasPartialSync)
        state.fullRead(revision: nil)
        XCTAssertFalse(state.hasPartialSync)
        state.partialRead()
        state.fullRead(revision: "r1")
        XCTAssertFalse(state.hasPartialSync)
    }

    func testLateRevisionCheckCannotCertifyAReplacedPayload() {
        var state = VaultSyncState()
        state.fullRead(revision: "r1")
        let request = state.generation
        state.partialRead()
        state.fullRead(revision: "r1")
        XCTAssertFalse(state.confirm("r1", since: request))
        XCTAssertFalse(state.confirm("r2", since: state.generation))
        let payloadTime = state.lastItemUpdate
        let checked = Date(timeIntervalSince1970: 12345)
        XCTAssertTrue(state.confirm("r1", since: state.generation, at: checked))
        XCTAssertEqual(state.lastSynced, checked)
        XCTAssertEqual(state.lastItemUpdate, payloadTime)
    }
}
