import Foundation
import Testing
@testable import PhoneProbeCore

@Test func transportSuccessDoesNotProveInput() {
    var evidence = ProbeEvidence()
    let generation = evidence.generation
    evidence.connect(generation: generation)
    evidence.image(generation: generation, whileBackgrounded: false)
    let unverifiedSubmission = evidence.submitInput(generation: generation)
    #expect(!unverifiedSubmission)
    evidence.verifySelfScreen(generation: generation)
    let verifiedSubmission = evidence.submitInput(generation: generation)
    #expect(verifiedSubmission)
    #expect(!evidence.targetActivated)
    evidence.receiveTargetActivation(generation: generation)
    #expect(evidence.targetActivated)
}

@Test func staleCallbacksAndPostCancellationEventsAreIgnored() {
    var evidence = ProbeEvidence()
    let generation = evidence.generation
    evidence.connect(generation: UUID())
    #expect(!evidence.connected)
    evidence.finish(generation: generation, cancelled: true)
    let stopped = evidence
    evidence.connect(generation: generation)
    evidence.image(generation: generation, whileBackgrounded: true)
    evidence.receiveTargetActivation(generation: generation)
    #expect(evidence == stopped)
}

@Test func aManualTapBeforeSubmissionDoesNotPass() {
    var evidence = ProbeEvidence()
    evidence.receiveTargetActivation(generation: evidence.generation)
    #expect(!evidence.targetActivated)
}

@Test func backgroundEvidenceRequiresActualBackgroundFrames() {
    var evidence = ProbeEvidence()
    let generation = evidence.generation
    evidence.image(generation: generation, whileBackgrounded: false)
    #expect(evidence.framesReceivedInBackground == 0)
    evidence.image(generation: generation, whileBackgrounded: true)
    evidence.expireBackgroundLease(generation: generation)
    #expect(evidence.framesReceivedInBackground == 1)
    #expect(evidence.backgroundLeaseExpired)
    #expect(!evidence.targetActivated)
}

@Test func challengeMustMatchWholeRandomMarker() {
    let marker = "01234567"
    #expect(ProbeChecks.containsChallenge(["0123 4567"], challenge: marker))
    #expect(!ProbeChecks.containsChallenge(["01234568"], challenge: marker))
    #expect(!ProbeChecks.containsChallenge(["101234567"], challenge: marker))
    #expect(!ProbeChecks.containsChallenge(["ID 01234567"], challenge: marker))
    #expect(!ProbeChecks.containsChallenge(["0123456"], challenge: "0123456"))
    #expect(!ProbeChecks.containsChallenge(["0123456A"], challenge: "0123456A"))
    let generated = ProbeChecks.newChallenge()
    #expect(generated.count == 8)
    #expect(ProbeChecks.containsChallenge([generated], challenge: generated))
}

@Test func staleAndFutureFramesCannotAuthorizeInput() {
    let now = Date(timeIntervalSince1970: 100)
    #expect(ProbeChecks.isFresh(receivedAt: now.addingTimeInterval(-1), now: now))
    #expect(!ProbeChecks.isFresh(receivedAt: now.addingTimeInterval(-3), now: now))
    #expect(!ProbeChecks.isFresh(receivedAt: now.addingTimeInterval(1), now: now))
}

@Test func reportContainsOnlyEvidence() throws {
    let text = String(decoding: try JSONEncoder().encode(ProbeEvidence()), as: UTF8.self)
    #expect(!text.contains("pairingCode"))
    #expect(!text.contains("screenshot"))
    #expect(!text.contains("privateKey"))
}

@Test func tapRequiresBothEventsInEitherOrder() {
    var early = TapVerification(issued: 10)
    early.observeActivation(at: 10.1)
    #expect(!early.verified)
    early.acknowledge(at: 10.2)
    #expect(early.verified)

    var late = TapVerification(issued: 10)
    late.acknowledge(at: 10.1)
    #expect(!late.verified)
    late.observeActivation(at: 10.2)
    #expect(late.verified)
}

@Test func tapRejectsEventsOutsideAttempt() {
    var tap = TapVerification(issued: 10)
    tap.observeActivation(at: 9)
    tap.observeActivation(at: 13.01)
    tap.acknowledge(at: 11)
    #expect(!tap.verified)
    tap = TapVerification(issued: 20)
    tap.observeActivation(at: 21)
    tap.acknowledge(at: 23.01)
    #expect(!tap.verified)
}
