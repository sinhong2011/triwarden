import Foundation

/// What pressing Return in the compact unlock field should do.
enum AccessUnlockSubmitAction: Equatable {
    case ignore
    case quickUnlock
    case submitCredentials

    static func resolve(text: String, hasQuickUnlock: Bool, isBusy: Bool) -> Self {
        guard !isBusy else { return .ignore }
        if text.isEmpty { return hasQuickUnlock ? .quickUnlock : .ignore }
        return .submitCredentials
    }
}

/// Pure attempt and retry coordination for `InlineTouchID`.
/// Keeps Touch ID listening automatically, recovers once from a non-interactive race
/// (for example while a notch panel finishes opening), and never drops a manual tap/key trigger.
struct InlineTouchIDCoordinator: Equatable {
    private(set) var attempt = 0
    private(set) var prompting = false
    private(set) var autoAttempted = false
    private(set) var retryWhenReady = false
    private(set) var usedSoftRetry = false
    private(set) var pendingManualAttempt = false
    private(set) var readyCycle = 0

    /// Returns true if an active inline prompt should be invalidated.
    mutating func readinessChanged(isReady: Bool, inline: Bool) -> Bool {
        guard isReady else {
            if prompting, inline {
                retryWhenReady = true
                return true
            }
            return false
        }
        readyCycle += 1
        if pendingManualAttempt {
            pendingManualAttempt = false
            retryWhenReady = false
            startAttemptIfIdle()
        } else if !autoAttempted {
            autoAttempted = true
            // Touch ID waits quietly for a finger; a password sheet would cover the master-password field.
            if inline { startAttemptIfIdle() }
        } else {
            consumeSoftRetryIfNeeded(isReady: true)
        }
        return false
    }

    mutating func requestManualAttempt(isReady: Bool) {
        guard !prompting else { return }
        guard isReady else {
            pendingManualAttempt = true
            return
        }
        pendingManualAttempt = false
        retryWhenReady = false
        attempt += 1
    }

    mutating func beginPrompt() -> Int {
        prompting = true
        return readyCycle
    }

    /// Outcome after a prompt finishes: retry immediately, retry after a short settle delay, or stay idle.
    enum FinishFollowUp: Equatable { case none, retryNow, retryAfterDelay }

    mutating func finishPrompt(retryWhenInteractive: Bool, isReady: Bool, startedReadyCycle: Int) -> FinishFollowUp {
        prompting = false
        guard retryWhenInteractive else { return .none }
        retryWhenReady = true
        if isReady, readyCycle > startedReadyCycle {
            return consumeSoftRetryIfNeeded(isReady: isReady) ? .retryNow : .none
        }
        if isReady, !usedSoftRetry {
            return .retryAfterDelay
        }
        return .none
    }

    mutating func appActivated(isReady: Bool) {
        consumeSoftRetryIfNeeded(isReady: isReady)
    }

    mutating func performDelayedSoftRetry(isReady: Bool) {
        consumeSoftRetryIfNeeded(isReady: isReady)
    }

    private mutating func startAttemptIfIdle() {
        guard !prompting else { return }
        attempt += 1
    }

    @discardableResult
    private mutating func consumeSoftRetryIfNeeded(isReady: Bool) -> Bool {
        guard isReady, retryWhenReady, !usedSoftRetry, !prompting else { return false }
        retryWhenReady = false
        usedSoftRetry = true
        attempt += 1
        return true
    }
}
