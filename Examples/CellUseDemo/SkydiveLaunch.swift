import Foundation
import Observation

/// Only the current process can have a live session. Do not persist this state:
/// a killed process must never leave an old request or a stale "busy" flag behind.
@MainActor @Observable final class SkydiveLaunch {
    static let shared = SkydiveLaunch()
    private(set) var pending: TimeInterval?
    @ObservationIgnored private var presenting = false
    @ObservationIgnored private var invalidated = false
    @ObservationIgnored private(set) var sessionActive = false
    @ObservationIgnored private(set) var preparing = false

    func sessionChanged(_ active: Bool) {
        sessionActive = active
        if active { invalidate() }
    }

    func preparationChanged(_ busy: Bool) {
        preparing = busy
        if busy { invalidate() }
    }

    private func invalidate() {
        if presenting { invalidated = true }
        pending = nil
    }

    /// Reserve before the first suspension, so double presses can't open two pickers.
    func reserve(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !sessionActive, !preparing, !presenting else { return false }
        if let pending, (0...10).contains(now - pending) { return false }
        pending = nil
        presenting = true
        invalidated = false
        return true
    }

    func finishPresentation() { presenting = false }

    /// Queue only after the system has allowed the foreground transition.
    func request(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard presenting, !invalidated, !sessionActive, !preparing, pending == nil else { return false }
        pending = now
        return true
    }

    func consume(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let pending else { return false }
        self.pending = nil
        return !sessionActive && !preparing && (0...10).contains(now - pending)
    }
}
