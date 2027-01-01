import XCTest

final class AccessUnlockBehaviorTests: XCTestCase {
    func testEmptyReturnTriggersQuickUnlockWhenAvailable() {
        XCTAssertEqual(AccessUnlockSubmitAction.resolve(text: "", hasQuickUnlock: true, isBusy: false), .quickUnlock)
        XCTAssertEqual(AccessUnlockSubmitAction.resolve(text: "", hasQuickUnlock: false, isBusy: false), .ignore)
        XCTAssertEqual(AccessUnlockSubmitAction.resolve(text: "", hasQuickUnlock: true, isBusy: true), .ignore)
    }

    func testNonEmptyReturnSubmitsCredentials() {
        XCTAssertEqual(AccessUnlockSubmitAction.resolve(text: "1234", hasQuickUnlock: true, isBusy: false), .submitCredentials)
        XCTAssertEqual(AccessUnlockSubmitAction.resolve(text: "1234", hasQuickUnlock: false, isBusy: false), .submitCredentials)
        XCTAssertEqual(AccessUnlockSubmitAction.resolve(text: "1234", hasQuickUnlock: true, isBusy: true), .ignore)
    }

    func testInlineTouchIDAutoAttemptsOnceWhenReady() {
        var coordinator = InlineTouchIDCoordinator()
        XCTAssertFalse(coordinator.readinessChanged(isReady: false, inline: true))
        XCTAssertEqual(coordinator.attempt, 0)

        XCTAssertFalse(coordinator.readinessChanged(isReady: true, inline: true))
        XCTAssertEqual(coordinator.attempt, 1)
        XCTAssertTrue(coordinator.autoAttempted)

        // Becoming ready again without a retry flag does not auto-loop.
        XCTAssertFalse(coordinator.readinessChanged(isReady: false, inline: true))
        XCTAssertFalse(coordinator.readinessChanged(isReady: true, inline: true))
        XCTAssertEqual(coordinator.attempt, 1)
    }

    func testMacPasswordDoesNotAutoAttemptButManualTriggerWorks() {
        var coordinator = InlineTouchIDCoordinator()
        XCTAssertFalse(coordinator.readinessChanged(isReady: true, inline: false))
        XCTAssertEqual(coordinator.attempt, 0)

        coordinator.requestManualAttempt(isReady: true)
        XCTAssertEqual(coordinator.attempt, 1)
    }

    func testRetryWhenInteractiveSchedulesSingleDelayedRetryWhileStillReady() {
        var coordinator = InlineTouchIDCoordinator()
        _ = coordinator.readinessChanged(isReady: true, inline: true)
        let cycle = coordinator.beginPrompt()

        // Background non-activating panel raced becoming interactive while ready stayed true.
        let followUp = coordinator.finishPrompt(retryWhenInteractive: true, isReady: true, startedReadyCycle: cycle)
        XCTAssertEqual(followUp, .retryAfterDelay)
        XCTAssertEqual(coordinator.attempt, 1)

        coordinator.performDelayedSoftRetry(isReady: true)
        XCTAssertEqual(coordinator.attempt, 2)
        XCTAssertTrue(coordinator.usedSoftRetry)

        // A second non-interactive failure must not loop forever.
        let secondCycle = coordinator.beginPrompt()
        let secondFollowUp = coordinator.finishPrompt(retryWhenInteractive: true, isReady: true, startedReadyCycle: secondCycle)
        XCTAssertEqual(secondFollowUp, .none)
        coordinator.performDelayedSoftRetry(isReady: true)
        XCTAssertEqual(coordinator.attempt, 2)
    }

    func testAppActivationTriggersPendingSoftRetry() {
        var coordinator = InlineTouchIDCoordinator()
        _ = coordinator.readinessChanged(isReady: true, inline: true)
        let cycle = coordinator.beginPrompt()
        XCTAssertEqual(coordinator.finishPrompt(retryWhenInteractive: true, isReady: true, startedReadyCycle: cycle), .retryAfterDelay)

        coordinator.appActivated(isReady: true)
        XCTAssertEqual(coordinator.attempt, 2)
        XCTAssertTrue(coordinator.usedSoftRetry)
    }

    func testManualAttemptWhileNotReadyQueuesUntilReady() {
        var coordinator = InlineTouchIDCoordinator()
        coordinator.requestManualAttempt(isReady: false)
        XCTAssertEqual(coordinator.attempt, 0)
        XCTAssertTrue(coordinator.pendingManualAttempt)

        _ = coordinator.readinessChanged(isReady: true, inline: false)
        XCTAssertEqual(coordinator.attempt, 1)
        XCTAssertFalse(coordinator.pendingManualAttempt)
    }

    func testLosingReadinessInvalidatesInlinePromptAndRetriesOnReturn() {
        var coordinator = InlineTouchIDCoordinator()
        _ = coordinator.readinessChanged(isReady: true, inline: true)
        let cycle = coordinator.beginPrompt()

        XCTAssertTrue(coordinator.readinessChanged(isReady: false, inline: true))
        XCTAssertEqual(coordinator.finishPrompt(retryWhenInteractive: true, isReady: false, startedReadyCycle: cycle), .none)

        XCTAssertFalse(coordinator.readinessChanged(isReady: true, inline: true))
        XCTAssertEqual(coordinator.attempt, 2)
    }
}
