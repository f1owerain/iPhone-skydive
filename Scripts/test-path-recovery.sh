#!/usr/bin/env bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
# Exercise the production monitor callback using controlled path and app-state changes.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/Check.swift" <<'SWIFT'
import Foundation

struct NWPath: Equatable, Sendable {
    enum Status { case satisfied, unsatisfied }
    let status: Status
    let index: Int
}
@MainActor final class NWPathMonitor {
    var pathUpdateHandler: (@Sendable (NWPath) -> Void)?
    func start(queue: DispatchQueue) {}
}
@MainActor enum UIApplication {
    enum State { case active, inactive }
    static let shared = App()
    struct App { let applicationState = State.active }
}
@main @MainActor final class Fixture {
    enum Failure { case pairingRejected, peerAuthenticationFailed }
    var lastFailure: Failure?
    var pathMonitor: NWPathMonitor?
    var pathRetry: Task<Void, Never>?
    var previousPath: NWPath?
    var backgrounded = false, pathUnavailable = false, discoveryStoppedByUser = false
    var waitingForPhone = false, canStart = true, rejected = false, reflect = false
    var devices = [1]
    var routeDiagnostics: Fixture? { self }
    var localConnection: Fixture { self }
    var probes = 0, https = 0
    var rejectDuringProbe = false
    var modes = [ConnectionRoute.Mode]()
    func checkVPNReachability() { https += 1 }
    func hasTerminalFailure() async -> Bool { rejected }
    func probeExisting() async throws -> Bool {
        probes += 1
        if rejectDuringProbe { rejected = true }
        return reflect
    }
    func restartPhoneDiscovery(mode: ConnectionRoute.Mode) async throws { modes.append(mode) }
SWIFT
sed -n '/^    private func watchControlPath()/,/^    }$/p' Examples/CellUseDemo/ProbeModel.swift >> "$tmp/Check.swift"
cat >> "$tmp/Check.swift" <<'SWIFT'
    func path(_ index: Int, offline: Bool = false, settle: Bool = true) async throws {
        let next = NWPath(status:offline ? .unsatisfied : .satisfied, index:index)
        pathMonitor!.pathUpdateHandler!(next)
        for _ in 0..<100 where previousPath != next { try await Task.sleep(for:.milliseconds(2)) }
        precondition(previousPath == next)
        if settle { await pathRetry?.value }
    }
    static func main() async throws {
        let f = Fixture()
        f.watchControlPath()
        let first = f.pathMonitor
        f.watchControlPath()
        precondition(first === f.pathMonitor)
        try await f.path(0)
        try await f.path(1, settle:false)
        try await f.path(2, offline:true)
        precondition(f.pathUnavailable && f.probes == 0 && f.https == 0)
        try await f.path(3)
        precondition(!f.pathUnavailable && f.modes == [.direct])
        f.reflect = true
        try await f.path(4)
        precondition(f.modes == [.direct,.skyPhone] && f.https == 2)
        f.canStart = false
        try await f.path(5)
        precondition(f.https == 3 && f.probes == 2)
        f.canStart = true
        f.waitingForPhone = true
        try await f.path(6)
        f.waitingForPhone = false
        f.lastFailure = .peerAuthenticationFailed
        try await f.path(7)
        f.lastFailure = nil
        f.rejectDuringProbe = true
        try await f.path(8)
        try await f.path(9)
        f.backgrounded = true
        try await f.path(10)
        f.backgrounded = false
        f.rejected = false
        f.discoveryStoppedByUser = true
        try await f.path(11)
        precondition(f.probes == 3 && f.modes == [.direct,.skyPhone] && f.https == 7)
        print("Path loss, debounce, direct and reflected recovery, busy, authentication, background and stop guards passed")
    }
}
SWIFT
swiftc -swift-version 6 -parse-as-library Runtime/Sources/PhoneProbeCore/ConnectionRoute.swift "$tmp/Check.swift" -o "$tmp/test"
"$tmp/test"
