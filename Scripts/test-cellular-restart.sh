#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
export CARGO_TARGET_DIR="$PWD/.build/cellular-restart-tests"
export RUSTC="$(rustup which rustc --toolchain 1.95.0)"
rustup run 1.95.0 cargo run --locked --manifest-path Tests/CellularRestart/Cargo.toml

# Exercise the actual eligibility predicate with controlled route/lifecycle inputs.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
enum CellularStartup { enum Path { case wifi, cellular, offline, unknown } }
@MainActor final class Fixture {
    enum State { case active, inactive, connected, disconnected }
    var UIApplication = App()
    struct App {
        var shared: App { self }
        var applicationState = State.active
        var isProtectedDataAvailable = true
    }
    struct Evidence { var generation = UUID(); var ended = false }
    var evidence = Evidence()
    var cellularGeneration: UUID?
    enum Mode { case direct, skyPhone }
    struct Session {
        struct Device { struct ID { var rawValue = "saved" }; var id = ID() }
        struct ID { var rawValue = UUID() }
        var device = Device()
        var id = ID()
    }
    var cellularRoute: Mode?
    var routeMode = Mode.direct
    var cellularSession: UUID?
    var cellularValidation: (@Sendable () -> Bool)?
    var closing = false, backgrounded = false, usingExistingRoute = false
    var session: Session? = Session()
    var readyToStream = true, valid = true, authenticated = true
    var routeDiagnostics: Fixture? { self }
    func localValidator(for id: String) async -> (@Sendable () -> Bool)? {
        guard authenticated else { return nil }
        return routeValidator()
    }
    func routeValidator() -> @Sendable () -> Bool { { [valid] in valid } }
    var cellularPhone: String?
    var status = State.connected
    var localConnection: Self { self }
    var UserDefaults: Self { self }
    var standard: Self { self }
    func string(forKey: String) -> String? { "saved" }
SWIFT
sed -n '/^    func allowCellularRestart(/,/^    func parkCellularLink()/p' Examples/CellUseDemo/ProbeModel.swift | sed '$d' >> "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'
    static func verify() async {
        let f = Fixture()
        precondition(!f.canReuseCellularLink)
        for path in [CellularStartup.Path.wifi,.offline,.unknown] {
            await f.allowCellularRestart(on:path)
            precondition(!f.canReuseCellularLink)
        }
        f.status = .disconnected
        f.authenticated = false
        await f.allowCellularRestart(on:.cellular)
        precondition(!f.canReuseCellularLink)
        f.authenticated = true
        await f.allowCellularRestart(on:.cellular)
        precondition(f.canReuseCellularLink)
        let invalidations: [(Fixture) -> Void] = [
            { $0.backgrounded = true }, { $0.closing = true },
            { $0.UIApplication.applicationState = .inactive },
            { $0.UIApplication.isProtectedDataAvailable = false },
            { $0.session = nil }, { $0.session = Session() },
            { $0.cellularValidation = { false } },
            { $0.cellularPhone = "changed" }, { $0.evidence.ended = true },
            { $0.evidence.generation = UUID() },
            { $0.routeMode = $0.routeMode == .direct ? .skyPhone : .direct }
        ]
        for mode in [Mode.direct, .skyPhone] {
            for invalidate in invalidations {
                let copy = Fixture()
                copy.routeMode = mode
                copy.usingExistingRoute = mode == .skyPhone
                await copy.allowCellularRestart(on:.cellular)
                precondition(copy.canReuseCellularLink)
                invalidate(copy)
                precondition(!copy.canReuseCellularLink)
            }
        }
        f.routeMode = .skyPhone
        f.status = .connected
        await f.allowCellularRestart(on:.cellular)
        precondition(!f.canReuseCellularLink)
        f.usingExistingRoute = true
        await f.allowCellularRestart(on:.cellular)
        precondition(f.canReuseCellularLink)
        f.status = .disconnected
        precondition(!f.canReuseCellularLink)
        print("PASS: authenticated cellular direct/VPN restart, lock, path, phone, generation and session invalidation")
    }
}
await Fixture.verify()
SWIFT
swiftc -swift-version 6 "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"

# Exercise the production lease with an outstanding operation and detached release.
live=Examples/CellUseDemo/GlideLive.swift
sed -n '/^@MainActor private final class CallInputLease {/,/^}/p' "$live" > "$tmp/Lease.swift"
cat >> "$tmp/Lease.swift" <<'SWIFT'
@main struct Check {
    @MainActor static func main() async {
        for _ in 0..<100 {
            let lease = CallInputLease()
            precondition(lease.begin())
            precondition(lease.begin())
            lease.complete()
            let delayed = Task { @MainActor in
                defer { lease.complete() }
                precondition(!lease.begin())
            }
            delayed.cancel()
            precondition(!lease.sealForStop())
            await delayed.value
            precondition(!lease.begin() && !lease.sealForStop())
            let clean = CallInputLease()
            precondition(clean.begin())
            clean.complete()
            precondition(clean.sealForStop() && !clean.begin())
        }
        print("PASS: outstanding input forces cold Stop and old leases stay sealed")
    }
}
SWIFT
swiftc -parse-as-library -swift-version 6 "$tmp/Lease.swift" -o "$tmp/lease"
"$tmp/lease"
grep -q 'idleAtStop && allowCellularRestart' "$live"
grep -q 'lease === inputLease, lease.begin()' "$live"
grep -q 'touching, let device, lease.begin()' "$live"
