// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
#if os(iOS)
import Foundation
import CellUseTunnel
import Darwin
@preconcurrency import NetworkExtension

/// Host-app controller. Retain one instance per embedded provider identifier.
/// Starting the VPN does not establish pairing or a developer-service session.
@MainActor
public final class CellUseTunnelController {
    public let providerBundleIdentifier: String
    private var manager: NETunnelProviderManager?
    private var busy = false
    private var cancelled = false
    /// Changes only when an explicit connect starts our own tunnel. Reading
    /// the initial status alone misses profiles already running at cold launch.
    public private(set) var manualStartGeneration: UInt64 = 0

    public init(providerBundleIdentifier: String) {
        self.providerBundleIdentifier = providerBundleIdentifier
    }

    private var sharedRoute: ExistingLocalRoute.Route?
    public var usingExistingRoute: Bool { sharedRoute != nil }
    public var configuredScope: TunnelScope? {
        guard let tunnel = manager?.protocolConfiguration as? NETunnelProviderProtocol else { return nil }
        return TunnelScope(rawValue: tunnel.providerConfiguration?["skydive.mode"] as? String ?? "local")
    }

    public var status: NEVPNStatus {
        if let sharedRoute { return ExistingLocalRoute.current() == sharedRoute ? .connected : .disconnected }
        return manager?.connection.status ?? .invalid
    }

    private func findProfile() async throws -> NETunnelProviderManager? {
        let saved = try await NETunnelProviderManager.loadAllFromPreferences()
        try checkCancellation()
        let matches = saved.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                == providerBundleIdentifier
        }
        guard matches.count <= 1 else { throw TunnelError.invalidConfiguration }
        return matches.first
    }

    /// An independently signed variant can restart while its profile is still up.
    /// Only the matching provider is ever offered for Stop. No preference writes.
    public func refreshOwnStatus() async throws -> NEVPNStatus {
        guard !busy else { throw TunnelError.operationInProgress }
        guard !providerBundleIdentifier.isEmpty else { throw TunnelError.invalidConfiguration }
        busy = true
        cancelled = false
        defer { busy = false }
        manager = try await findProfile()
        return manager?.connection.status ?? .invalid
    }

    public func stopOwnProfile() throws {
        guard !busy, let manager,
              let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
              proto.providerBundleIdentifier == providerBundleIdentifier,
              (try? TunnelConfiguration(providerValues: proto.providerConfiguration)) == .standard,
              !manager.isOnDemandEnabled,
              [.connected, .reasserting, .connecting].contains(manager.connection.status)
        else { throw TunnelError.configurationInUse }
        manager.connection.stopVPNTunnel()
    }

    /// Saves the profile (iOS can ask for consent), starts it, and waits for connected.
    /// The timeout covers tunnel startup, not time spent in the system consent dialog.
    public func connect(configuration: TunnelConfiguration = .standard,
                        displayName: String = "cell-use local connection",
                        launch: TunnelLaunch = .local,
                        reuseSavedLocal: Bool = false,
                        eligible: @MainActor () -> Bool = { true },
                        confirmSwitch: @MainActor () async -> Bool = { false }) async throws {
        guard !busy else { throw TunnelError.operationInProgress }
        guard !providerBundleIdentifier.isEmpty else { throw TunnelError.invalidConfiguration }
        busy = true
        cancelled = false
        defer { busy = false }

        if launch.scope != .local && configuration != .standard { throw TunnelError.invalidConfiguration }
        sharedRoute = nil
        let manager = try await findProfile() ?? NETunnelProviderManager()
        self.manager = manager
        // A previous connection can still be stopping when the host retries.
        // Wait for that same profile rather than asking the user to retry again.
        if manager.connection.status == .disconnecting {
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while manager.connection.status == .disconnecting {
                try checkCancellation()
                guard ContinuousClock.now < deadline else { throw TunnelError.connectionTimedOut }
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        guard let approval = try await VPNRoutePolicy.resolve(
            candidates: ExistingLocalRoute.activeTunnels,
            reuse: {
                try self.checkCancellation()
                if try await self.reuseOwnProfile(manager, matching: configuration, scope: launch.scope) { return true }
                guard launch.scope == .local, configuration == .standard else { return false }
                let shared = await ExistingLocalRoute.verify()
                try self.checkCancellation()
                // Status can change while the round-trip probe is in flight.
                if try await self.reuseOwnProfile(manager, matching: configuration, scope: launch.scope) { return true }
                guard let shared else { return false }
                self.sharedRoute = shared
                return true
            },
            confirm: confirmSwitch
        ) else { return }
        try checkCancellation()
        guard eligible(), approval.permits(try ExistingLocalRoute.activeTunnels()) else { throw TunnelError.configurationInUse }
        let previous = manager.protocolConfiguration as? NETunnelProviderProtocol
        let matches = reuseSavedLocal && launch.scope == .local && configuration == .standard &&
            manager.isEnabled && !manager.isOnDemandEnabled && manager.connection.status == .disconnected &&
            previous?.providerBundleIdentifier == providerBundleIdentifier && configuredScope == .local &&
            previous?.disconnectOnSleep == false && previous?.serverAddress == configuration.deviceAddress &&
            (try? TunnelConfiguration(providerValues: previous?.providerConfiguration)) == configuration
        if !matches {
            let tunnel = NETunnelProviderProtocol()
            tunnel.providerBundleIdentifier = providerBundleIdentifier
            tunnel.serverAddress = configuration.deviceAddress
            var persisted = configuration.providerValues
            persisted["skydive.mode"] = launch.scope.rawValue
            tunnel.providerConfiguration = persisted
            tunnel.disconnectOnSleep = false
            manager.protocolConfiguration = tunnel
            manager.localizedDescription = displayName
            manager.isEnabled = true
            manager.isOnDemandEnabled = false
            try await manager.saveToPreferences()
            try checkCancellation()
        }
        // Reload the saved configuration before requesting its connection.
        try await manager.loadFromPreferences()
        try checkCancellation()
        // iOS can spend an arbitrary time in the profile permission dialog.
        guard eligible(), approval.permits(try ExistingLocalRoute.activeTunnels()) else { throw TunnelError.configurationInUse }
        guard manager.isEnabled, !manager.isOnDemandEnabled,
              let saved = manager.protocolConfiguration as? NETunnelProviderProtocol,
              saved.providerBundleIdentifier == providerBundleIdentifier,
              configuredScope == launch.scope,
              (try? TunnelConfiguration(providerValues: saved.providerConfiguration)) == configuration
        else { throw TunnelError.configurationInUse }
        if try await reuseOwnProfile(manager, matching: configuration, scope: launch.scope) { return }
        try checkCancellation()
        guard eligible(), approval.permits(try ExistingLocalRoute.activeTunnels()) else { throw TunnelError.configurationInUse }
        if launch.scope == .local {
            try manager.connection.startVPNTunnel()
        } else {
            try manager.connection.startVPNTunnel(options: launch.options)
        }
        manualStartGeneration &+= 1
        do {
            try await waitUntilConnected(manager)
        } catch {
            manager.connection.stopVPNTunnel()
            throw error
        }
    }

    private func reuseOwnProfile(_ manager: NETunnelProviderManager,
                                 matching configuration: TunnelConfiguration, scope: TunnelScope) async throws -> Bool {
        switch manager.connection.status {
        case .connected, .connecting, .reasserting:
            let tunnel = manager.protocolConfiguration as? NETunnelProviderProtocol
            // A different node can never be substituted into a running profile.
            guard scope == .local, configuredScope == .local,
                  tunnel?.providerBundleIdentifier == providerBundleIdentifier,
                  (try? TunnelConfiguration(providerValues: tunnel?.providerConfiguration)) == configuration
            else { throw TunnelError.configurationInUse }
            try await waitUntilConnected(manager)
            return true
        case .disconnecting: throw TunnelError.operationInProgress
        default: return false
        }
    }

    /// Renew only our own still-connected, standard, manually started route.
    /// Never rewrite preferences, displace another VPN or restart after Stop.
    public func renewStalledRoute(until deadline: ContinuousClock.Instant,
                                  eligible: @MainActor () -> Bool) async throws -> Bool {
        try checkCancellation()
        guard sharedRoute == nil, configuredScope == .local, !busy, let manager, manager.isEnabled, !manager.isOnDemandEnabled,
              let tunnel = manager.protocolConfiguration as? NETunnelProviderProtocol,
              tunnel.providerBundleIdentifier == providerBundleIdentifier,
              (try? TunnelConfiguration(providerValues:tunnel.providerConfiguration)) == .standard,
              manager.connection.status == .connected, eligible(),
              ContinuousClock.now.advanced(by:.seconds(2)) < deadline,
              let own = ExistingLocalRoute.current(),
              own.address == inet_addr(TunnelConfiguration.standard.interfaceAddress),
              try ExistingLocalRoute.activeTunnels() == [own.index] else { return false }
        busy = true
        defer { busy = false }
        manager.connection.stopVPNTunnel()
        while manager.connection.status != .disconnected {
            try checkCancellation()
            guard eligible(), ContinuousClock.now < deadline,
                  manager.connection.status != .invalid else { throw TunnelError.connectionStopped }
            try await Task.sleep(for:.milliseconds(100))
        }
        try checkCancellation()
        guard eligible(), ContinuousClock.now < deadline, try ExistingLocalRoute.activeTunnels().isEmpty
        else { throw TunnelError.connectionStopped }
        try manager.connection.startVPNTunnel()
        do {
            try await waitUntilConnected(manager, until:deadline, eligible:eligible)
            return true
        } catch {
            manager.connection.stopVPNTunnel()
            throw error
        }
    }

    /// Recover a tunnel lost during an active connection request. Never create,
    /// enable, or rewrite a profile, or reverse an explicit disconnect.
    public func recoverInterruptedStart() async throws -> Bool {
        try checkCancellation()
        guard sharedRoute == nil, configuredScope == .local, !busy, let manager else { return false }
        busy = true
        defer { busy = false }
        try await manager.loadFromPreferences()
        try checkCancellation()
        guard manager.isEnabled, !manager.isOnDemandEnabled,
              let tunnel = manager.protocolConfiguration as? NETunnelProviderProtocol,
              tunnel.providerBundleIdentifier == providerBundleIdentifier,
              (try? TunnelConfiguration(providerValues:tunnel.providerConfiguration)) == .standard
        else { return false }
        switch manager.connection.status {
        case .connected: return true
        case .disconnected:
            // Automatic recovery has no current user decision.
            guard try ExistingLocalRoute.activeTunnels().isEmpty else { return false }
            try manager.connection.startVPNTunnel()
        case .connecting, .reasserting: break
        default: return false
        }
        try await waitUntilConnected(manager)
        return true
    }

    /// Stops only the profile selected by this controller, including pending startup.
    public func disconnect() {
        cancelled = true
        if sharedRoute != nil { sharedRoute = nil; return }
        manager?.connection.stopVPNTunnel()
    }

    private func checkCancellation() throws {
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
    }

    private func waitUntilConnected(_ manager: NETunnelProviderManager,
                                    until limit: ContinuousClock.Instant? = nil,
                                    eligible: @MainActor () -> Bool = { true }) async throws {
        let clock = ContinuousClock()
        let deadline = limit ?? clock.now.advanced(by: .seconds(15))
        var sawStarting = false
        while clock.now < deadline {
            try checkCancellation()
            guard eligible() else { throw CancellationError() }
            switch manager.connection.status {
            case .connected: return
            case .connecting, .reasserting: sawStarting = true
            case .invalid, .disconnecting: throw TunnelError.connectionStopped
            case .disconnected:
                if sawStarting { throw TunnelError.connectionStopped }
            @unknown default: throw TunnelError.connectionStopped
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw TunnelError.connectionTimedOut
    }
}
#endif
