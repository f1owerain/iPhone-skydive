// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
/// Local setup recovery and on-screen failure references.
enum SetupJourney {
    enum ConnectionSource: String {
        case saved, newPairing, preparation

        var discoveryFailure: Reason {
            switch self {
            case .saved: .savedPairingNotFound
            case .newPairing: .newPairingNotFound
            case .preparation: .discoveryStalled
            }
        }
    }

    enum Reason: String {
        case discoveryUnavailable, discoveryNotVisible, developerModeDisabled, vpnFailed
        case networkUnavailable, localNetworkDenied, busy, advertisingTimeout, pairingTimeout
        case pairingRejected, incorrectCode, needsPairing, corruptRecord, authenticationFailed
        case pairingFailed, deviceLocked, imageRequired, imageIncompatible, preparationFailed
        case mediaFailed, phoneUnreachable, backgroundDenied, backgroundExpired, connectionLost, secureConnectionFailed
        case deviceOffline
        case downloadFailed, verificationFailed, signingFailed, transferFailed, confirmationFailed
        case savedPairingNotFound, newPairingNotFound
        case discoveryStalled, connectionStalled, firstFrameStalled, staleFrame, touchStalled, controlsStalled
        case deviceCheckFailed, controlsFailed, imageCheckFailed
    }

    // Stable support references. Never derive a reference from a device or account.
    static func reference(_ reason: Reason) -> String {
        switch reason {
        case .vpnFailed: "VPN-01"
        case .networkUnavailable: "NET-01"
        case .localNetworkDenied: "NET-02"
        case .developerModeDisabled, .discoveryUnavailable, .discoveryNotVisible: "DEV-01"
        case .backgroundDenied, .backgroundExpired, .advertisingTimeout, .pairingTimeout: "PAIR-01"
        case .pairingFailed, .pairingRejected, .incorrectCode, .needsPairing, .corruptRecord, .authenticationFailed: "PAIR-02"
        case .savedPairingNotFound, .newPairingNotFound, .discoveryStalled, .phoneUnreachable, .deviceOffline: "FIND-01"
        case .connectionStalled, .connectionLost, .secureConnectionFailed: "LINK-01"
        case .deviceLocked, .busy: "PHONE-01"
        case .downloadFailed, .verificationFailed, .signingFailed, .transferFailed, .confirmationFailed, .imageRequired, .imageIncompatible, .imageCheckFailed, .deviceCheckFailed, .preparationFailed: "PREP-01"
        case .mediaFailed, .firstFrameStalled, .staleFrame, .touchStalled, .controlsStalled, .controlsFailed: "CTRL-01"
        }
    }

    // One foreground round trip for the challenge that was visible on departure.
    // Backgrounding is observable. Which app opened is not.
    struct Handoff {
        enum Event: String { case leftBeforeAdvertising, leftForApproval, returnedBeforePeer, returnedAfterPeer, returnedExpired, returnedEnded }
        private var away = false
        private(set) var offerHelp = false

        mutating func leave(waitingForPeer: Bool, starting: Bool = false) -> Event? {
            guard (waitingForPeer || starting), !away else { return nil }
            away = true
            return waitingForPeer ? .leftForApproval : .leftBeforeAdvertising
        }

        mutating func resume(waitingForPeer: Bool, reachedPeer: Bool, expired: Bool) -> Event? {
            guard away else { return nil }
            away = false
            offerHelp = waitingForPeer && !reachedPeer && !expired
            if reachedPeer { return .returnedAfterPeer }
            if expired { return .returnedExpired }
            return offerHelp ? .returnedBeforePeer : .returnedEnded
        }
    }

    // A system path hint is neither a probe of the local tunnel nor proof of
    // Bonjour visibility. It can trigger one discovery retry, never a VPN switch.
    struct NetworkRecovery {
        enum Path: String, Sendable { case unknown, unavailable, available }
        var path: Path = .unknown
        private var waiting = false
        private var retried = false

        mutating func shouldRetry(failedDiscovery: Bool, canResume: Bool) -> Bool {
            guard failedDiscovery, !retried else { waiting = false; return false }
            if path == .unavailable { waiting = true }
            guard waiting, path == .available, canResume else { return false }
            retried = true
            waiting = false
            return true
        }
    }
}
