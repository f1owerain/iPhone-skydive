// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

public enum LocalRouteProbe: Sendable, Equatable {
    case udp, tcp, noPath, noEcho
}

/// Opens only a fixed URL. A successful open never implies a usable phone route.
@MainActor
enum ShadowrocketHandoff {
    enum Failure: Error, LocalizedError {
        case unavailable, noLoopback

        var errorDescription: String? {
            switch self {
            case .unavailable:
                "无法打开小火箭。请安装小火箭或手动连接，然后返回重试。"
            case .noLoopback:
                "未验证到本机回环。请保留当前代理，在“手机控制”中尝试本机直连。"
            }
        }
    }

    static let startURL = URL(string: "shadowrocket://connect")!

    static func connect(
        candidates: @MainActor () throws -> Set<UInt32>,
        confirm: @MainActor () async -> Bool,
        active: @MainActor () -> Bool,
        open: @MainActor (URL) async -> Bool,
        verify: @MainActor () async throws -> Bool,
        pause: @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(300)) }
    ) async throws {
        guard active() else { throw CancellationError() }
        // Reuse an already verified route. If a different tunnel is active,
        // ask before opening Shadowrocket because iOS may disconnect it.
        guard let approval = try await VPNRoutePolicy.resolve(
            candidates: candidates, reuse: verify, confirm: confirm
        ) else { return }
        try Task.checkCancellation()
        guard active() else { throw CancellationError() }
        guard approval.permits(try candidates()) else { throw TunnelError.configurationInUse }
        let accepted = await open(startURL)
        try Task.checkCancellation()
        guard accepted else { throw Failure.unavailable }

        // iOS may suspend the app during the handoff. Never probe or begin
        // pairing in the background. Bound both the return wait and retries.
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        var attempts = 0
        while attempts < 5 && ContinuousClock.now < deadline {
            try await pause()
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { break }
            guard active() else { continue }
            attempts += 1
            let ready = try await verify()
            try Task.checkCancellation()
            if ready && active() { return }
        }
        throw Failure.noLoopback
    }
}

#if os(iOS)
@preconcurrency import NetworkExtension

/// Client of an external VPN. This class cannot start, stop or edit a system profile.
@MainActor
public final class ShadowrocketConnection {
    private let active: @MainActor () -> Bool
    private let open: @MainActor (URL) async -> Bool
    private var route: ExistingLocalRoute.Route?
    public private(set) var deviceAddress = TunnelConfiguration.standard.deviceAddress

    public func useDeviceAddress(_ input: String) throws {
        guard let next = TunnelConfiguration.validatedPeer(input) else { throw TunnelError.invalidAddresses }
        guard next != deviceAddress else { return }
        guard !busy else { throw TunnelError.operationInProgress }
        route = nil
        deviceAddress = next
    }

    private var busy = false
    private var cancelled = false
    // Only starts of the embedded provider count towards cellular recovery.
    public let manualStartGeneration: UInt64 = 0
    public var usingExistingRoute: Bool { route != nil }
    public var status: NEVPNStatus {
        guard let route, ExistingLocalRoute.current(peer: deviceAddress) == route else { return .disconnected }
        return .connected
    }

    public init(active: @escaping @MainActor () -> Bool, open: @escaping @MainActor (URL) async -> Bool) {
        self.active = active
        self.open = open
    }

    private func check() throws {
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
    }

    private func verify() async throws -> Bool {
        try check()
        guard active() else { return false }
        let candidate = await ExistingLocalRoute.verify(peer: deviceAddress)
        try check()
        guard active(), let candidate, ExistingLocalRoute.current(peer: deviceAddress) == candidate else { return false }
        route = candidate
        return true
    }

    /// Passive check for the automatic path. Never sends a URL or edits a VPN.
    public func probeExisting() async throws -> Bool {
        guard !busy else { throw TunnelError.operationInProgress }
        try Task.checkCancellation()
        guard active() else { throw CancellationError() }
        busy = true
        cancelled = false
        route = nil
        defer { busy = false }
        let result = try await verify()
        try check()
        guard active() else { throw CancellationError() }
        return result
    }

    // Pin a browser to the exact interface and address that returned our nonce.
    public func routeValidator() -> @Sendable () -> Bool {
        let verified = route
        let address = deviceAddress
        return { verified != nil && ExistingLocalRoute.current(peer: address) == verified }
    }

    /// Capture before displaying the warning. A new VPN requires a new decision.
    public static func switchContext() throws -> VPNChangeContext {
        VPNChangeContext(indices: try ExistingLocalRoute.activeTunnels())
    }

    /// Returning to the internet proxy is a different operation from connecting
    /// phone control. Neither an open URL nor an HTTPS reply proves an echo.
    public func openInternetProxy(afterConfirmation context: VPNChangeContext) async throws {
        guard !busy else { throw TunnelError.operationInProgress }
        try Task.checkCancellation()
        guard active(), context.permits(try ExistingLocalRoute.activeTunnels()) else {
            throw TunnelError.configurationInUse
        }
        busy = true
        defer { busy = false }
        route = nil
        guard await open(ShadowrocketHandoff.startURL) else { throw ShadowrocketHandoff.Failure.unavailable }
    }

    public static func inspectRoute(peer: String = TunnelConfiguration.standard.deviceAddress) async -> LocalRouteProbe {
        await ExistingLocalRoute.inspect(peer: peer).result
    }

    /// Only a separate user-initiated action can open Shadowrocket.
    public func connect(confirmSwitch: @MainActor () async -> Bool) async throws {
        guard !busy else { throw TunnelError.operationInProgress }
        try Task.checkCancellation()
        busy = true
        cancelled = false
        route = nil
        defer { busy = false }
        do {
            try await ShadowrocketHandoff.connect(
                candidates: { try self.check(); return try ExistingLocalRoute.activeTunnels() },
                confirm: confirmSwitch, active: active, open: open,
                verify: { try await self.verify() },
                pause: {
                    try self.check()
                    try await Task.sleep(for: .milliseconds(300))
                    try self.check()
                }
            )
            try check()
            guard active(), status == .connected else { throw ShadowrocketHandoff.Failure.noLoopback }
        } catch {
            route = nil
            throw error
        }
    }

    public func disconnect() {
        cancelled = true
        route = nil
    }

    // Re-verify on transport recovery. A retry must never relaunch another app.
    public func recoverInterruptedStart() async throws -> Bool {
        guard !busy, !cancelled, active() else { return false }
        busy = true
        defer { busy = false }
        route = nil
        return try await verify()
    }

    public func renewStalledRoute(until deadline: ContinuousClock.Instant,
                                  eligible: @MainActor () -> Bool) async throws -> Bool {
        guard eligible(), ContinuousClock.now < deadline, status != .connected else { return false }
        let verified = try await recoverInterruptedStart()
        return verified && eligible() && ContinuousClock.now < deadline
    }
}
#endif
