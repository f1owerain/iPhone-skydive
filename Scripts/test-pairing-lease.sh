#!/bin/bash
# Compile the real ProbeModel lease handlers with deterministic UIKit callbacks.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/Lease.swift" <<'SWIFT'
import Foundation

enum LocalPairing { static func allow(_ enabled:Bool) { precondition(!enabled) } }
enum UIBackgroundTaskIdentifier { case invalid, granted }
@MainActor final class UIApplication {
    static let shared = UIApplication()
    enum State { case inactive, background }
    var applicationState = State.inactive
    var allow = true
    var handlers: [() -> Void] = []
    var ends = 0
    func beginBackgroundTask(withName: String, expirationHandler: @escaping () -> Void) -> UIBackgroundTaskIdentifier {
        guard allow else { return .invalid }
        handlers.append(expirationHandler)
        return .granted
    }
    func endBackgroundTask(_ id: UIBackgroundTaskIdentifier) { ends += 1 }
}
struct Evidence {
    var generation = UUID()
    func expireBackgroundLease(generation: UUID) { preconditionFailure("unrelated session expired") }
}
struct Work {
    var running = false
    func finish(success: Bool) {}
}
@MainActor final class Model {
    var pairing = true, pairedNow = false, backgrounded = false, needsPairingSaveRecovery = false
    var evidence = Evidence(), pairingWork = Work(), message = ""
    var pairingAttempt: PairingAttempt? = PairingAttempt()
    var pairingTask: Task<Void,Never>? = Task { }
    var connectTask, probeTask, eventsTask, framesTask: Task<Void,Never>?
    var backgroundLease = UIBackgroundTaskIdentifier.invalid
    enum Kind { case backgroundLeaseStarted, backgroundLeaseExpired }
    func recordLifecycle(_ kind: Kind) {}
    func closeSession(generation: UUID) async { preconditionFailure("unrelated session closed") }
    func pairingFailed(_ reason: PairingAttempt.Failure) { _ = pairingAttempt?.fail(reason) }
    func begin(_ preflight: Bool = false) { beginBackgroundLease(preflight:preflight) }
    func end() { endBackgroundLease() }
SWIFT
source=Examples/CellUseDemo/ProbeModel.swift
sed -n -e '/^    func cancelPairing()/,/^    }$/p' \
       -e '/^    func interruptWaitingForUnlock()/,/^    }$/p' \
       -e '/^    private func interruptPairing(/,/^    private func recordLifecycle(/ { /private func recordLifecycle/!p; }' \
       -e '/^    private func endBackgroundLease()/,/^    }$/p' "$source" >> "$tmp/Lease.swift"
cat >> "$tmp/Lease.swift" <<'SWIFT'
}
@main struct Tests {
    @MainActor static func main() async {
        let app = UIApplication.shared
        let locked = Model()
        _ = locked.pairingAttempt?.advance(to:.awaitingApproval)
        locked.interruptWaitingForUnlock()
        precondition(locked.pairingAttempt?.failure == .deviceLocked && locked.pairingTask?.isCancelled == true)
        await locked.cancelPairing()
        precondition(locked.pairingAttempt?.failure == .deviceLocked)
        let approving = Model()
        _ = approving.pairingAttempt?.advance(to:.awaitingApproval)
        _ = approving.pairingAttempt?.advance(to:.peerConnected)
        approving.interruptWaitingForUnlock()
        precondition(approving.pairingAttempt?.failure == nil && approving.pairingTask?.isCancelled == false)
        _ = approving.pairingAttempt?.advance(to:.saving)
        approving.interruptWaitingForUnlock()
        precondition(approving.pairingAttempt?.failure == nil && approving.pairingTask?.isCancelled == false)
        let denied = Model()
        app.allow = false
        denied.begin(true)
        precondition(denied.pairingAttempt?.failure == nil)
        denied.begin()
        precondition(denied.pairingAttempt?.failure == .backgroundDenied)
        app.allow = true
        let expired = Model()
        expired.begin(true)
        expired.begin()
        precondition(app.handlers.count == 1)
        app.handlers.last!()
        for _ in 0..<100 where app.ends == 0 { await Task.yield() }
        precondition(app.ends == 1 && expired.pairingAttempt?.failure == nil)
        expired.begin()
        expired.backgrounded = true
        app.handlers.last!()
        for _ in 0..<100 where app.ends == 1 { await Task.yield() }
        precondition(app.ends == 2 && expired.pairingAttempt?.failure == .backgroundExpired)
        let pending = Model()
        _ = pending.pairingAttempt?.advance(to:.awaitingApproval)
        _ = pending.pairingAttempt?.advance(to:.saving)
        pending.backgrounded = true
        pending.begin()
        app.handlers.last!()
        for _ in 0..<100 where app.ends == 2 { await Task.yield() }
        precondition(pending.needsPairingSaveRecovery && pending.pairingAttempt?.failure == .backgroundExpired)
        let cancelled = Model()
        cancelled.backgrounded = true
        cancelled.begin()
        await cancelled.cancelPairing()
        app.handlers.last!()
        for _ in 0..<100 where app.ends == 3 { await Task.yield() }
        precondition(app.ends == 4 && cancelled.pairingAttempt?.failure == .cancelled)
        let continued = Model()
        continued.begin()
        let stale = app.handlers.last!
        continued.pairingWork.running = true
        continued.end()
        continued.backgrounded = true
        continued.begin()
        stale()
        await Task.yield()
        precondition(app.ends == 5 && app.handlers.count == 5 && continued.pairingAttempt?.failure == nil)
        print("Pairing lease denial, foreground expiry, save recovery, cancellation and stale callbacks passed")
    }
}
SWIFT
swiftc -swift-version 6 "$tmp/Lease.swift" Runtime/Sources/PhoneProbeCore/PairingAttempt.swift -o "$tmp/run"
"$tmp/run"
