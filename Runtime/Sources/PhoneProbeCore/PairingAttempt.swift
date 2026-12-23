// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
/// Local pairing milestones and failure categories.
/// No pairing codes, device names, transport messages or pairing records.
public struct PairingAttempt: Sendable {
    public enum Phase: String, Sendable {
        case starting, awaitingApproval, peerConnected, saving, saved, ready
    }
    public enum CancellationSource: String, Sendable {
        case restart, setupClosed, cleanup, taskCancelled
    }
    public private(set) var cancellationSource: CancellationSource?
    public enum Failure: String, Sendable {
        case timedOut, deviceLocked, backgroundDenied, backgroundExpired, incorrectCode, rejected, authentication
        case connectionLost, secureConnectionFailed, corruptRecord
        case localNetworkDenied, transport, cancelled, developerModeRetry, connectionFailed, developerImage
    }

    public private(set) var phase: Phase = .starting
    public private(set) var failure: Failure?
    public var continuedProcessingGranted = false
    private let started: ContinuousClock.Instant
    private var phaseStart: ContinuousClock.Instant

    public init(now: ContinuousClock.Instant = .now) {
        started = now
        phaseStart = now
    }

    public var canRetryDeveloperMode: Bool {
        failure == nil && (phase == .awaitingApproval || phase == .peerConnected)
    }

    public var canRetryPairing: Bool {
        (failure == .backgroundDenied || failure == .backgroundExpired || failure == .timedOut) && (phase == .awaitingApproval || phase == .peerConnected)
    }

    public func elapsed(at now: ContinuousClock.Instant = .now) -> Int {
        Int(started.duration(to: now).components.seconds)
    }

    public func expired(at now: ContinuousClock.Instant = .now) -> Bool {
        guard failure == nil else { return false }
        let duration = phaseStart.duration(to: now)
        switch phase {
        case .starting: return duration >= .seconds(20)
        case .awaitingApproval, .peerConnected: return duration >= .seconds(continuedProcessingGranted ? 150 : 120)
        // DeviceHub owns the persistence deadline. Never tear down a write
        // because the UI changed or the user spent time in Settings.
        case .saving, .saved, .ready: return false
        }
    }

    public mutating func advance(to next: Phase, now: ContinuousClock.Instant = .now) -> Bool {
        guard failure == nil else { return false }
        switch (phase, next) {
        case (.starting, .awaitingApproval), (.awaitingApproval, .peerConnected),
             (.awaitingApproval, .saving), (.peerConnected, .saving),
             (.saving, .saved), (.saved, .ready):
            phase = next
            phaseStart = now
            return true
        default: return false
        }
    }

    public mutating func fail(_ reason: Failure, cancellationSource: CancellationSource = .cleanup) -> Bool {
        guard failure == nil, phase != .ready else { return false }
        failure = reason
        if reason == .cancelled { self.cancellationSource = cancellationSource }
        return true
    }
}
