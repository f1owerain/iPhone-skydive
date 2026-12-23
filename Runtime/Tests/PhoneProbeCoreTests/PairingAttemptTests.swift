import Testing
import PhoneProbeCore

@Test(arguments: [10, 20, 25, 45, 60, 119])
func approvalDoesNotCancelSaving(seconds: Int) {
    let start = ContinuousClock.now
    var attempt = PairingAttempt(now: start)
    let shown = start + .seconds(18)
    #expect(attempt.advance(to: .awaitingApproval, now: shown) == true)
    let connected = shown + .seconds(seconds)
    #expect(!attempt.expired(at: connected))
    #expect(attempt.advance(to: .peerConnected, now: connected) == true)
    let saving = connected + .seconds(seconds)
    #expect(!attempt.expired(at: saving))
    #expect(attempt.advance(to: .saving, now: saving) == true)
    #expect(!attempt.expired(at: saving + .seconds(30)))
    #expect(attempt.advance(to: .saved, now: saving + .seconds(30)) == true)
    #expect(attempt.advance(to: .ready, now: saving + .seconds(31)) == true)
    #expect(attempt.fail(.backgroundExpired) == false)
}

@Test func deadlinesAreBoundedAndRetriesStartFresh() {
    let start = ContinuousClock.now
    var attempt = PairingAttempt(now: start)
    #expect(attempt.expired(at: start + .seconds(20)))
    #expect(attempt.fail(.timedOut) == true)
    #expect(attempt.advance(to: .awaitingApproval) == false)
    attempt = PairingAttempt(now: start)
    #expect(attempt.advance(to: .awaitingApproval, now: start) == true)
    #expect(attempt.expired(at: start + .seconds(120)))
    #expect(attempt.advance(to: .peerConnected, now: start + .seconds(5)) == true)
    #expect(attempt.advance(to: .peerConnected, now: start + .seconds(100)) == false)
    #expect(attempt.expired(at: start + .seconds(125)))
    #expect(attempt.fail(.backgroundExpired) == true)
    #expect(attempt.fail(.transport) == false)
    #expect(attempt.failure == .backgroundExpired)
    #expect(attempt.advance(to: .saving) == false)
    #expect(!attempt.expired(at: start + .seconds(130)))
}

@Test func savingWithoutSecondCallbackDoesNotReuseStartupTimeout() {
    let start = ContinuousClock.now
    var attempt = PairingAttempt(now: start)
    #expect(attempt.advance(to: .awaitingApproval, now: start + .seconds(1)) == true)
    #expect(attempt.advance(to: .saving, now: start + .seconds(25)) == true)
    #expect(!attempt.expired(at: start + .milliseconds(25_250)))
    #expect(attempt.advance(to: .saved, now: start + .seconds(26)) == true)
    #expect(attempt.fail(.connectionFailed) == true)
    #expect(attempt.phase == .saved)
    #expect(attempt.advance(to: .ready) == false)
}

@Test func retryOnlyAfterApprovalWindowExpires() {
    for phase in [PairingAttempt.Phase.starting, .awaitingApproval, .peerConnected, .saving, .saved] {
        for reason in [PairingAttempt.Failure.cancelled, .developerModeRetry, .backgroundDenied, .backgroundExpired, .rejected, .timedOut] {
            var attempt = PairingAttempt()
            for step in [PairingAttempt.Phase.awaitingApproval, .peerConnected, .saving, .saved] {
                if attempt.phase == phase { break }
                #expect(attempt.advance(to: step) == true)
            }
            let waiting = phase == .awaitingApproval || phase == .peerConnected
            #expect(attempt.canRetryDeveloperMode == waiting)
            #expect(!attempt.canRetryPairing)
            #expect(attempt.fail(reason) == true)
            #expect(!attempt.canRetryDeveloperMode)
            let eligible = (reason == .backgroundDenied || reason == .backgroundExpired || reason == .timedOut) && (phase == .awaitingApproval || phase == .peerConnected)
            #expect(attempt.canRetryPairing == eligible)
        }
    }
}

@Test func continuedPairingWaitsForSettingsOnlyWhenGranted() {
    let start = ContinuousClock.now
    var attempt = PairingAttempt(now: start)
    #expect(attempt.advance(to: .awaitingApproval, now: start) == true)
    #expect(attempt.expired(at: start + .seconds(120)))
    attempt.continuedProcessingGranted = true
    for delay in [30, 60, 90, 120, 149] {
        #expect(!attempt.expired(at: start + .seconds(delay)))
    }
    #expect(attempt.expired(at: start + .seconds(150)))
    #expect(attempt.advance(to: .peerConnected, now: start + .seconds(121)) == true)
    #expect(!attempt.expired(at: start + .seconds(241)))
    #expect(attempt.advance(to: .saving, now: start + .seconds(242)) == true)
    #expect(!attempt.expired(at: start + .seconds(600)))
    #expect(!PairingAttempt().continuedProcessingGranted)
}

@Test func firstCancellationSourceSurvivesCleanup() {
    var attempt = PairingAttempt(now: .now)
    #expect(attempt.advance(to: .awaitingApproval, now: .now) == true)
    #expect(attempt.fail(.cancelled, cancellationSource: .restart) == true)
    #expect(attempt.fail(.cancelled) == false)
    #expect(attempt.cancellationSource == .restart)
    var expired = PairingAttempt(now: .now)
    #expect(expired.fail(.backgroundExpired) == true)
    #expect(expired.fail(.cancelled, cancellationSource: .setupClosed) == false)
    #expect(expired.cancellationSource == nil)
}
