// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import DeviceHubTransport
import Foundation
import PhoneProbeCore

public actor RouteDiagnostics {
    struct Event: Encodable, Sendable {
        let sequence: Int
        let operation: String
        let outcome: String
        let code: String?
        let stage: String?
        // Keep raw Bonjour ports out of diagnostics, even on failed verification.
        let nonstandardAdvertisedPort: Bool?
    }
    struct Snapshot: Encodable, Sendable {
        var mode: ConnectionRoute.Mode
        var path: VPNRouteStatus = .unavailable
        var verificationAttempts = 0
        var verificationSuccesses = 0
        var events: [Event] = []
    }
    // Kept in memory only. Do not include device identifiers in exported diagnostics.
    private var checks: [String: (Int, String)] = [:]
    private var discoveryID: UUID?
    // A stopped browser can finish a native check after its successor starts.
    // Keep the sequence monotonic, but isolate results used for connection decisions.
    public func replaceDiscovery(mode: ConnectionRoute.Mode? = nil) -> UUID {
        if let mode { value = Snapshot(mode: mode) }
        let id = UUID()
        discoveryID = id
        checks.removeAll()
        return id
    }
    func verification(for id: String) -> (Int, String)? { checks[id] }
    func hasTerminalFailure() -> Bool {
        checks.values.contains { $0.1 == "rejected" || $0.1 == "failed" }
    }
    private var value: Snapshot
    private var sequence = 0
    public init(mode: ConnectionRoute.Mode) { value = Snapshot(mode: mode) }
    func snapshot() -> Snapshot { value }
    func path(_ path: VPNRouteStatus, discoveryID: UUID?) -> Bool {
        guard discoveryID == self.discoveryID else { return false }
        value.path = path
        return true
    }
    func record(_ operation: String, _ outcome: String, failure: NativeSessionFailure? = nil,
                target: String? = nil, discoveryID: UUID? = nil, nonstandardAdvertisedPort: Bool? = nil) {
        guard target == nil || discoveryID == self.discoveryID else { return }
        sequence += 1
        if let target {
            // Only transport failures are safe to replay. Keep the app-facing
            // vocabulary finite and never forward an endpoint or device ID.
            let result: String
            switch failure?.stage {
            case "pair_verify_m2_authentication", "pair_verify_peer_rejection": result = "rejected"
            case "pair_verify_transport" where failure?.retryable == true: result = "transport"
            case "pair_verify_timeout" where failure?.retryable == true: result = "timeout"
            case "pair_verify" where failure?.code == "remote_pairing_connect_failed" && failure?.retryable == true:
                result = "unreachable"
            default: result = outcome
            }
            checks[target] = (sequence, result)
        }
        if operation == "verify", outcome == "started" { value.verificationAttempts += 1 }
        if operation == "verify", outcome == "succeeded" { value.verificationSuccesses += 1 }
        value.events.append(Event(sequence: sequence, operation: operation, outcome: outcome,
            code: failure?.code, stage: failure?.stage, nonstandardAdvertisedPort: nonstandardAdvertisedPort))
        value.events = Array(value.events.suffix(24))
    }
}

public enum RoutedNativeClient {
    /// Change only the destination. Keep Bonjour identity, authentication tags,
    /// keys, target, and generation intact. Never fall back to unauthenticated I/O.
    static func request(_ request: NativeRemoteSessionRequest, route: ConnectionRoute)
        throws(NativeSessionFailure) -> NativeRemoteSessionRequest {
        guard route.mode != .direct else { return request }
        do {
            let endpoint = try NativeResolvedEndpoint(family: .ipv4, address: Data(route.peerBytes),
                scopeID: 0, port: route.port(advertised: request.service.endpoint.port))
            let service = try NativeRemoteService(endpoint: endpoint,
                identifier: request.service.identifier, authTags: request.service.authTags)
            return NativeRemoteSessionRequest(generation: request.generation,
                controller: request.controller, target: request.target, service: service)
        } catch {
            throw NativeSessionFailure(code: "invalid_argument", stage: "native_boundary", retryable: false)
        }
    }

    public static func wrap(_ native: NativeSessionClient, route: ConnectionRoute,
        diagnostics: RouteDiagnostics, discoveryID: UUID? = nil,
        check: @escaping @Sendable (ConnectionRoute) -> VPNRouteStatus = VPNRouteCheck.status,
        local: @escaping @Sendable (Data, UInt32) -> Bool = VPNRouteCheck.isOnThisDevice
    ) -> NativeSessionClient {
        NativeSessionClient(capabilities: native.capabilities,
            makePairingSession: { (request) async throws(NativeSessionFailure) in
                try await native.makePairingSession(request)
            },
            makeRemoteSession: { (original) async throws(NativeSessionFailure) in
                try await validateRoute(route, request: original, diagnostics: diagnostics,
                                        discoveryID: discoveryID, check: check, local: local)
                let routed = try request(original, route: route)
                let nonstandard = original.service.endpoint.port != ConnectionRoute.standardPort
                await diagnostics.record("session", "creating",
                    nonstandardAdvertisedPort: nonstandard)
                do throws(NativeSessionFailure) {
                    let session = try await native.makeRemoteSession(routed)
                    await diagnostics.record("session", "created",
                        nonstandardAdvertisedPort: nonstandard)
                    return session
                } catch {
                    await diagnostics.record("session", "failed", failure: error,
                        nonstandardAdvertisedPort: nonstandard)
                    throw error
                }
            },
            verifyRemotePairing: { (original) async throws(NativeSessionFailure) in
                try await validateRoute(route, request: original, diagnostics: diagnostics,
                                        discoveryID: discoveryID, check: check, local: local)
                let routed = try request(original, route: route)
                let nonstandard = original.service.endpoint.port != ConnectionRoute.standardPort
                await diagnostics.record("verify", "started", target: original.target.deviceID.rawValue, discoveryID: discoveryID,
                    nonstandardAdvertisedPort: nonstandard)
                do throws(NativeSessionFailure) {
                    try await native.verifyRemotePairing(routed)
                    await diagnostics.record("verify", "succeeded", target: original.target.deviceID.rawValue, discoveryID: discoveryID,
                        nonstandardAdvertisedPort: nonstandard)
                } catch {
                    await diagnostics.record("verify", "failed", failure: error, target: original.target.deviceID.rawValue, discoveryID: discoveryID,
                        nonstandardAdvertisedPort: nonstandard)
                    throw error
                }
            })
    }

    private static func validateRoute(_ route: ConnectionRoute, request: NativeRemoteSessionRequest,
        diagnostics: RouteDiagnostics, discoveryID: UUID?, check: @Sendable (ConnectionRoute) -> VPNRouteStatus,
        local: @Sendable (Data, UInt32) -> Bool) async throws(NativeSessionFailure) {
        let endpoint = request.service.endpoint
        let direct = route.mode == .direct
        let status: VPNRouteStatus = direct && !local(endpoint.address, endpoint.scopeID)
            ? .otherInterface : check(route)
        let current = await diagnostics.path(status, discoveryID: discoveryID)
        guard current, !Task.isCancelled, status == (direct ? .direct : .tunnel) else {
            let failure = NativeSessionFailure(code: direct ? "invalid_argument" : "invalid_tunnel_address",
                stage: "native_boundary", retryable: !direct)
            await diagnostics.record("route", "unavailable", failure: failure,
                target: request.target.deviceID.rawValue, discoveryID: discoveryID)
            throw failure
        }
    }
}
