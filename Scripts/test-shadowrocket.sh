#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
# Run the production external-route controller against a deterministic phone.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
src=Sources/CellUseTunnel
sed -e '/^#if os(iOS)$/d' -e '/^#endif$/d' -e '/^@preconcurrency import NetworkExtension$/d' \
    "$src/ShadowrocketConnection.swift" > "$tmp/Controller.swift"
cat > "$tmp/Tests.swift" <<'SWIFT'
import Foundation
public enum NEVPNStatus { case connected, disconnected }
enum ExistingLocalRoute {
    private static let state = NSLock()
    nonisolated(unsafe) private static var value: Route?

    typealias Route = Int
    @MainActor static var active: Set<UInt32> = []
    static var verified: Route? {
        get { state.withLock { value } }
        set { state.withLock { value = newValue } }
    }
    nonisolated(unsafe) private static var address = "10.7.0.1"
    static func current(peer: String) -> Route? { state.withLock { peer == address ? value : nil } }
    static func verify(peer: String) async -> Route? {
        state.withLock { address = peer; return value }
    }
    static func inspect(peer: String) async -> (route: Route?, result: LocalRouteProbe) {
        (verified, verified == nil ? .noEcho : .tcp)
    }
    @MainActor static func activeTunnels() throws -> Set<UInt32> { active }
}

@main struct Checks {
    @MainActor static func main() async throws {
        var launches = 0
        var prompts = 0
        var foreground = true
        let connection = ShadowrocketConnection(active: { foreground }, open: { url in
            precondition(url.absoluteString == "shadowrocket://connect")
            launches += 1
            ExistingLocalRoute.verified = 2
            return true
        })
        @MainActor func allow() async -> Bool { prompts += 1; return true }
        ExistingLocalRoute.active = [4]
        let noEcho = try await connection.probeExisting()
        precondition(!noEcho && connection.status == .disconnected && launches == 0 && prompts == 0)
        ExistingLocalRoute.active = []
        ExistingLocalRoute.verified = 1
        let reflected = try await connection.probeExisting()
        precondition(reflected && connection.status == .connected && launches == 0)
        try await connection.connect(confirmSwitch: allow)
        precondition(launches == 0 && prompts == 0 && connection.status == .connected)
        let valid = connection.routeValidator()
        precondition(valid())
        do { try connection.useDeviceAddress("8.8.8.8"); fatalError() } catch TunnelError.invalidAddresses {}
        precondition(connection.status == .connected)
        try connection.useDeviceAddress("172.19.4.33/32")
        precondition(connection.status == .disconnected)
        let custom = try await connection.probeExisting()
        let pinned = connection.routeValidator()
        precondition(custom && pinned() && !valid() && connection.deviceAddress == "172.19.4.33")
        precondition(launches == 0 && prompts == 0)
        try connection.useDeviceAddress("10.7.0.1")
        let standard = try await connection.probeExisting()
        precondition(standard && !pinned() && valid())
        ExistingLocalRoute.verified = 9
        precondition(!valid())
        ExistingLocalRoute.verified = nil
        precondition(connection.status == .disconnected)
        try await connection.connect(confirmSwitch: allow)
        precondition(launches == 1 && prompts == 0 && connection.status == .connected)
        connection.disconnect()
        precondition(connection.status == .disconnected && ExistingLocalRoute.verified == 2)
        let recovered = try await connection.recoverInterruptedStart()
        precondition(!recovered && launches == 1)
        ExistingLocalRoute.verified = nil
        ExistingLocalRoute.active = [4]
        do {
            try await connection.connect { false }
            fatalError("overrode a refusal")
        } catch is CancellationError {}
        precondition(launches == 1)
        do {
            try await connection.connect {
                ExistingLocalRoute.active = [4, 6]
                return true
            }
            fatalError("reused a stale decision")
        } catch TunnelError.configurationInUse {}
        precondition(launches == 1)
        try await connection.connect(confirmSwitch: allow)
        precondition(prompts == 1 && launches == 2)
        foreground = false
        do {
            try await connection.connect(confirmSwitch: allow)
            fatalError("unexpected background launch")
        } catch is CancellationError {}
        precondition(launches == 2)
        foreground = true
        var waits = 0
        var untilReady = 2
        try await ShadowrocketHandoff.connect(
            candidates: { [] }, confirm: { fatalError() }, active: { foreground },
            open: { _ in foreground = false; return true },
            verify: {
                precondition(foreground)
                untilReady -= 1
                return untilReady == 0
            }, pause: { waits += 1; foreground = waits >= 3 })
        precondition(waits == 3)
        for accepted in [true, false] {
            var count = 0
            do {
                try await ShadowrocketHandoff.connect(
                    candidates: { [] }, confirm: { fatalError() }, active: { true },
                    open: { _ in count += 1; return accepted },
                    verify: { false }, pause: {})
                fatalError("URL acceptance was confused with a working route")
            } catch ShadowrocketHandoff.Failure.unavailable { precondition(!accepted) }
              catch ShadowrocketHandoff.Failure.noLoopback { precondition(accepted) }
            precondition(count == 1)
        }
        // A separate internet handoff always asks the selected proxy to
        // connect. A working local reflector must not short-circuit this action.
        let returned = try ShadowrocketConnection.switchContext()
        let initial = launches
        ExistingLocalRoute.active = [4,6,8]
        do {
            try await connection.openInternetProxy(afterConfirmation: returned)
            fatalError("New VPN after confirmation")
        } catch TunnelError.configurationInUse {}
        ExistingLocalRoute.active = []
        foreground = false
        do {
            try await connection.openInternetProxy(afterConfirmation: returned)
            fatalError("Background handoff")
        } catch TunnelError.configurationInUse {}
        precondition(launches == initial)
        foreground = true
        ExistingLocalRoute.verified = 7
        try await connection.openInternetProxy(afterConfirmation: returned)
        precondition(launches == initial + 1 && connection.status == .disconnected)
        print("Explicit internet handoff, changed VPN, foreground gate and no assumed phone route passed")
        print("Shadowrocket route reuse, single launch, consent, foreground, timeout and disconnect checks passed")
    }
}
SWIFT
swiftc -package-name CellUse -swift-version 6 "$src/TunnelConfiguration.swift" "$src/VPNRoutePolicy.swift" \
    "$tmp/Controller.swift" "$tmp/Tests.swift" -o "$tmp/Tests"
"$tmp/Tests"
