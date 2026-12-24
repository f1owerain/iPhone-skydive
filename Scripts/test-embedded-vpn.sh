#!/usr/bin/env bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
# Compile the real manager logic against inert NetworkExtension stand-ins.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^#if os(iOS)$/d; /^#endif$/d; /^import Darwin$/d; /^import CellUseTunnel$/d; /^@preconcurrency import NetworkExtension$/d' \
    Sources/CellUseEmbeddedTunnel/CellUseTunnelController.swift > "$tmp/Controller.swift"
cat > "$tmp/Checks.swift" <<'SWIFT'
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
public enum NEVPNStatus { case connected, reasserting, connecting, disconnecting, disconnected, invalid }
@MainActor final class NETunnelProviderProtocol {
    var providerBundleIdentifier: String?
    var providerConfiguration: [String: Any]?
    var serverAddress: String?
    var disconnectOnSleep = true
}
@MainActor final class Connection {
    var status = NEVPNStatus.disconnected
    var starts = 0, stops = 0
    var lastOptions: [String: NSObject]?
    func startVPNTunnel(options: [String: NSObject]? = nil) throws {
        lastOptions = options
        starts += 1
        status = .connected
    }
    func stopVPNTunnel() { stops += 1; status = .disconnected }
}
@MainActor final class NETunnelProviderManager {
    static var saved: [NETunnelProviderManager] = []
    static var onSave: (() -> Void)?
    static var writes = 0
    var connection = Connection()
    var protocolConfiguration: Any?
    var localizedDescription: String?
    var isEnabled = false, isOnDemandEnabled = false
    static func loadAllFromPreferences() async throws -> [NETunnelProviderManager] { saved }
    func loadFromPreferences() async throws {}
    func saveToPreferences() async throws {
        Self.writes += 1
        if !Self.saved.contains(where: { $0 === self }) { Self.saved.append(self) }
        Self.onSave?()
    }
}
@MainActor enum ExistingLocalRoute {
    struct Route: Equatable { let index: UInt32; let address: UInt32 }
    static var active: Set<UInt32> = []
    static var echo: Route?
    static func current() -> Route? { echo }
    static func verify() async -> Route? { echo }
    static func activeTunnels() throws -> Set<UInt32> { active }
}
@main @MainActor struct Tests {
    static func main() async throws {
        typealias Manager = NETunnelProviderManager
        typealias Local = ExistingLocalRoute
        let id = "test.device.tunnel"
        let app = CellUseTunnelController(providerBundleIdentifier: id)
        let other = Manager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = "another.provider"
        other.protocolConfiguration = proto
        other.connection.status = .connected
        Manager.saved = [other]
        Local.active = [11]
        let initial = try await app.refreshOwnStatus()
        precondition(initial == .invalid && Manager.writes == 0)
        do { try app.stopOwnProfile(); fatalError() } catch TunnelError.configurationInUse {}
        do { try await app.connect(); fatalError() } catch is CancellationError {}
        precondition(Manager.writes == 0 && other.connection.stops == 0)
        Local.echo = .init(index:11, address:1)
        try await app.connect(confirmSwitch: { fatalError("unnecessary switch") })
        precondition(app.usingExistingRoute && Manager.writes == 0)
        Local.echo = nil
        Local.active = []
        do { try await app.connect(eligible:{ false }); fatalError() } catch TunnelError.configurationInUse {}
        precondition(Manager.writes == 0)
        Manager.onSave = { Local.active = [19] }
        do { try await app.connect(); fatalError() } catch TunnelError.configurationInUse {}
        let own = Manager.saved[1]
        precondition(own.connection.starts == 0)
        var foreground = true
        Manager.onSave = { foreground = false }
        Local.active = []
        do { try await app.connect(eligible: { foreground }); fatalError() } catch TunnelError.configurationInUse {}
        precondition(own.connection.starts == 0)
        Manager.onSave = nil
        Local.active = [19]
        try await app.connect(confirmSwitch: { true })
        precondition(own.connection.starts == 1 && app.manualStartGeneration == 1)
        let count = Manager.writes
        try await app.connect(confirmSwitch: { fatalError("duplicate consent") })
        precondition(own.connection.starts == 1 && Manager.writes == count)
        let reopened = CellUseTunnelController(providerBundleIdentifier:id)
        let status = try await reopened.refreshOwnStatus()
        precondition(status == .connected)
        try reopened.stopOwnProfile()
        precondition(own.connection.stops == 1 && other.connection.stops == 0)
        Local.echo = .init(index: 19, address: 1)
        let payload = Data("only-in-start-options".utf8)
        var covered: UInt64 = 0
        let peer = inet_addr("10.7.0.1")
        for (address, mask) in TunnelConfiguration.privateTenExclusions {
            let bits = inet_addr(mask)
            precondition(address.hasPrefix("10.") && (peer & bits) != inet_addr(address))
            covered += 1 << (32 - bits.nonzeroBitCount)
        }
        precondition(covered == (1 << 24) - 1)
        let next = try TunnelLaunch(scope: .global, node: payload)
        try await reopened.connect(launch: next, confirmSwitch: { true })
        precondition(own.connection.starts == 2 && !reopened.usingExistingRoute)
        let settings = (own.protocolConfiguration as! NETunnelProviderProtocol).providerConfiguration!
        precondition(!settings.description.contains("only-in-start-options") && settings["skydive.node"] == nil)
        let passed = try TunnelLaunch.read(values: settings, options: own.connection.lastOptions)
        precondition(passed.scope == .global && passed.node == payload)
        do { _ = try TunnelLaunch.read(values: settings, options: nil); fatalError() }
        catch TunnelError.invalidConfiguration {}
        do { try await reopened.connect(launch: next); fatalError() }
        catch TunnelError.configurationInUse {}
        try reopened.stopOwnProfile()
        let chat = try TunnelLaunch(scope: .chat, node: payload, port: 55555, credential: UUID().uuidString)
        try await reopened.connect(launch: chat, confirmSwitch: { true })
        let chatSettings = (own.protocolConfiguration as! NETunnelProviderProtocol).providerConfiguration!
        let received = try TunnelLaunch.read(values: chatSettings, options: own.connection.lastOptions)
        precondition(received.credential == chat.credential && received.port == chat.port && !chatSettings.description.contains(chat.credential))
        do { _ = try TunnelLaunch.read(values: settings, options: own.connection.lastOptions); fatalError() }
        catch TunnelError.invalidConfiguration {}
        try reopened.stopOwnProfile()
        var rules = try TunnelLaunch(scope: .rules, node: payload)
        rules.rules = Data("[]".utf8)
        rules.policy.lan = .block
        try await reopened.connect(launch: rules, confirmSwitch: { true })
        let ruleSettings = (own.protocolConfiguration as! NETunnelProviderProtocol).providerConfiguration!
        let forwarded = try TunnelLaunch.read(values: ruleSettings, options: own.connection.lastOptions)
        precondition(forwarded.rules == rules.rules && forwarded.policy.lan == .block && ruleSettings["skydive.rules"] == nil)
        rules.rules = Data(count: 131073)
        do { _ = try TunnelLaunch.read(values: ruleSettings, options: rules.options); fatalError() }
        catch TunnelError.invalidConfiguration {}
        print("TUN rule transfer, rule size cap and LAN policy passed")
        print("Scoped and global options, stale mode rejection, no credential persistence and explicit restart passed")
        Manager.saved.append(own)
        do { _ = try await reopened.refreshOwnStatus(); fatalError() } catch TunnelError.invalidConfiguration {}
        print("Embedded VPN: reuse, refusal, foreground, consent race, duplicate starts, cold stop and profile isolation passed")
    }
}
SWIFT
swiftc -swift-version 6 -package-name CellUse -parse-as-library \
    Sources/CellUseTunnel/{TunnelConfiguration,VPNRoutePolicy}.swift \
    "$tmp/Controller.swift" "$tmp/Checks.swift" -o "$tmp/test"
"$tmp/test"
