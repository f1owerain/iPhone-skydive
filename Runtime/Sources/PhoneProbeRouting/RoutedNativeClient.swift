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
    // The only new data exposed to the UI and support log is a finite
    // checkpoint and counts. Never export an IP, port, service or device ID.
    enum Checkpoint: String, Codable, Sendable, CaseIterable {
        case awaitingMatch, noLocalEndpoint, endpointChanged, noTunnel
        case verifying, connectFailed, transport, timeout, rejected, verifyFailed, verified
        case helloReset, helloClosed, helloTimeout, helloInterrupted
        case creatingSession, sessionCreated, sessionFailed
        case trustStore = "device_trust_store"
        case trustIdentity = "device_trust_identity"
        case syncFailed = "device_sync_failed"
        case trustSession = "device_trust_session"
        case developerService = "device_developer_service"
        case developerTimeout = "device_developer_timeout"
        case syncDenied = "device_sync_denied"
        case syncRefused = "device_sync_refused"
        case syncUnreachable = "device_sync_unreachable"
        case syncTimeout = "device_sync_timeout"
        case syncChanged = "device_sync_changed"

        var deviceTrustCode: Int? {
            switch self {
            case .trustStore: 11
            case .trustIdentity: 12
            case .syncFailed: 13
            case .trustSession: 14
            case .developerService: 15
            case .developerTimeout: 16
            case .syncDenied: 17
            case .syncRefused: 18
            case .syncUnreachable: 19
            case .syncTimeout: 20
            case .syncChanged: 21
            default: nil
            }
        }

        static func dedicated(_ failure: NativeSessionFailure?) -> Self? {
            guard let failure, let value = Self(rawValue: failure.stage),
                  value.deviceTrustCode != nil else { return nil }
            return value
        }
    }
    struct Snapshot: Encodable, Sendable {
        var checkpoint: Checkpoint = .awaitingMatch
        var advertisedCount = 0
        var localCount = 0
        var alternate = false
        var ipv4Attempts = 0
        var ipv6Attempts = 0
        var directAddresses = 0
        var mode: ConnectionRoute.Mode
        var path: VPNRouteStatus = .unavailable
        var verificationAttempts = 0
        var verificationSuccesses = 0
        var events: [Event] = []
    }
    // Kept in memory only. Do not include device identifiers in exported diagnostics.
    private var checks: [String: (Int, String)] = [:]
    // Keep failure guidance specific to the phone chosen in setup, even if
    // another paired device announces itself while the screen is updating.
    private var snapshots: [String: Snapshot] = [:]
    private var discoveryID: UUID?
    private struct Selection {
        let service: UUID
        let tags: [Data]
        let endpoint: NativeResolvedEndpoint
    }
    private var verified: [String: Selection] = [:]
    // Repeated announcements must not restart a denied check in this discovery.
    private var stoppedTrust = Set<String>()
    // The per-device counters may outlive one browser within a reconnect.
    // Neither the device key nor the raw addresses are part of the snapshot.
    private struct Attempts {
        var total = 0
        var successes = 0
        var ipv4 = 0
        var ipv6 = 0
        var addresses: [NativeResolvedEndpoint] = []
    }
    private var attempts: [String: Attempts] = [:]

    fileprivate func select(_ request: NativeRemoteSessionRequest,
                            local: [NativeResolvedEndpoint], tried: [NativeResolvedEndpoint],
                            opening: Bool, discoveryID: UUID?) -> NativeResolvedEndpoint? {
        guard discoveryID == self.discoveryID, !Task.isCancelled else { return nil }
        let key = request.target.deviceID.rawValue
        guard !stoppedTrust.contains(key) else { return nil }
        let service = request.service
        value.advertisedCount = service.resolvedEndpoints.count
        value.localCount = local.count
        if opening {
            guard let pin = verified[key], pin.service == service.identifier,
                  pin.tags == service.authTags, local.contains(pin.endpoint) else {
                value.checkpoint = .endpointChanged
                return nil
            }
            return pin.endpoint
        }
        verified[key] = nil
        guard let next = local.first(where: { !tried.contains($0) }) else {
            value.checkpoint = tried.isEmpty ? .noLocalEndpoint : .endpointChanged
            return nil
        }
        return next
    }

    fileprivate func beginVerification(_ request: NativeRemoteSessionRequest, direct: Bool,
                                       discoveryID: UUID?, nonstandard: Bool) -> Bool {
        guard discoveryID == self.discoveryID, !Task.isCancelled else { return false }
        let key = request.target.deviceID.rawValue
        guard !stoppedTrust.contains(key) else { return false }
        let endpoint = request.service.endpoint
        verified[key] = nil
        var count = attempts[key] ?? Attempts()
        count.total += 1
        if direct {
            if endpoint.family == .ipv4 { count.ipv4 += 1 } else { count.ipv6 += 1 }
            if !count.addresses.contains(endpoint), count.addresses.count < 16 { count.addresses.append(endpoint) }
        }
        attempts[key] = count
        record("verify", "started", target: key, discoveryID: discoveryID,
               nonstandardAdvertisedPort: nonstandard)
        return true
    }

    fileprivate func acceptsVerifiedService(_ request: NativeRemoteSessionRequest, discoveryID: UUID?) -> Bool {
        guard discoveryID == self.discoveryID, !Task.isCancelled else { return false }
        let service = request.service
        guard let pin = verified[request.target.deviceID.rawValue],
              pin.service == service.identifier, pin.tags == service.authTags,
              pin.endpoint == service.endpoint else {
            value.checkpoint = .endpointChanged
            return false
        }
        return true
    }

    fileprivate func authenticated(_ request: NativeRemoteSessionRequest,
                                    discoveryID: UUID?, nonstandard: Bool) -> Bool {
        guard discoveryID == self.discoveryID, !Task.isCancelled else { return false }
        let key = request.target.deviceID.rawValue
        guard !stoppedTrust.contains(key) else { return false }
        let service = request.service
        verified[key] = Selection(service: service.identifier, tags: service.authTags, endpoint: service.endpoint)
        attempts[key]?.successes += 1
        record("verify", "succeeded", target: key, discoveryID: discoveryID,
               nonstandardAdvertisedPort: nonstandard)
        return true
    }

    fileprivate static func transportStatus(_ error: NativeSessionFailure) -> String? {
        guard error.retryable else { return nil }
        switch (error.stage,error.code) {
        case ("device_sync_unreachable","remote_pairing_connect_failed"): return "unreachable"
        case ("device_sync_timeout","remote_pairing_connect_failed"): return "timeout"
        case ("pair_verify","remote_pairing_connect_failed"): return "unreachable"
        case ("pair_hello_timeout","pair_verify_failed"), ("pair_verify_timeout","pair_verify_failed"):
            return "timeout"
        case ("pair_verify_transport","pair_verify_failed"), ("pair_hello_reset","pair_verify_failed"),
             ("pair_hello_closed","pair_verify_failed"), ("pair_hello_transport","pair_verify_failed"):
            return "transport"
        default: return nil
        }
    }

    // A stopped browser can finish a native check after its successor starts.
    // Keep the sequence monotonic, but isolate results used for connection decisions.
    public func replaceDiscovery(mode: ConnectionRoute.Mode? = nil, continuing: Bool = false) -> UUID {
        value = Snapshot(mode: mode ?? value.mode)
        if !continuing {
            attempts.removeAll()
            stoppedTrust.removeAll()
        }
        verified.removeAll()
        let id = UUID()
        discoveryID = id
        // A refresh within the same attempt must neither hide the reason nor
        // allow another connection after the device declined it.
        checks = checks.filter { stoppedTrust.contains($0.key) }
        snapshots = snapshots.filter { stoppedTrust.contains($0.key) }
        if let last = snapshots.values.max(by: { ($0.events.last?.sequence ?? 0) < ($1.events.last?.sequence ?? 0) }),
           last.mode == value.mode {
            value = last
        }
        return id
    }
    func verification(for id: String) -> (Int, String)? { checks[id] }
    func localValidator(for id: String) -> (@Sendable () -> Bool)? {
        guard let endpoint = verified[id]?.endpoint else { return nil }
        return { VPNRouteCheck.isOnThisDevice(endpoint.address, scope: endpoint.scopeID) }
    }
    func hasTerminalFailure() -> Bool {
        !stoppedTrust.isEmpty || checks.values.contains { $0.1 == "rejected" || $0.1 == "failed" }
    }
    private var value: Snapshot
    private var sequence = 0
    public init(mode: ConnectionRoute.Mode) { value = Snapshot(mode: mode) }
    func snapshot() -> Snapshot { value }
    func snapshot(for id: String) -> Snapshot {
        var result = snapshots[id] ?? Snapshot(mode: value.mode)
        if let count = attempts[id] {
            result.verificationAttempts = count.total
            result.verificationSuccesses = count.successes
            result.ipv4Attempts = count.ipv4
            result.ipv6Attempts = count.ipv6
            result.directAddresses = count.addresses.count
            result.alternate = count.addresses.count > 1
        }
        return result
    }
    func path(_ path: VPNRouteStatus, discoveryID: UUID?) -> Bool {
        guard discoveryID == self.discoveryID else { return false }
        value.path = path
        return true
    }
    func record(_ operation: String, _ outcome: String, failure: NativeSessionFailure? = nil,
                target: String? = nil, discoveryID: UUID? = nil, nonstandardAdvertisedPort: Bool? = nil,
                exhausted: Bool = false) {
        guard discoveryID == self.discoveryID else { return }
        if let target, stoppedTrust.contains(target) { return }
        sequence += 1
        let dedicated = Checkpoint.dedicated(failure)
        let pending = operation == "verify" && outcome == "nextAddress"
        if let target, dedicated != nil, !pending {
            // Opening the real session repeats the identity check. A failure
            // there must also invalidate the previously verified selection.
            stoppedTrust.insert(target)
            verified[target] = nil
            if operation == "session" { checks[target] = (sequence, "failed") }
        }
        if let target, operation != "session" {
            // Only transport failures are safe to replay. Keep the app-facing
            // vocabulary finite and never forward an endpoint or device ID.
            let result: String
            switch failure?.stage {
            case "pair_verify_m2_authentication", "pair_verify_peer_rejection": result = "rejected"
            default: result = failure.flatMap(Self.transportStatus) ?? outcome
            }
            // An intermediate I/O failure must not make the coordinator tear
            // down this browser between two addresses of the same service.
            let spent = exhausted || (dedicated != nil && !pending && failure.flatMap(Self.transportStatus) != nil)
            checks[target] = (sequence, pending ? "started" : (spent ? "exhausted" : result))
            if operation == "verify" {
                switch result {
                case "started": value.checkpoint = .verifying
                case "succeeded": value.checkpoint = .verified
                case "unreachable": value.checkpoint = .connectFailed
                case "rejected": value.checkpoint = .rejected
                case "transport": value.checkpoint = .transport
                case "timeout": value.checkpoint = .timeout
                default: value.checkpoint = .verifyFailed
                }
                switch failure?.stage {
                case "pair_hello_closed": value.checkpoint = .helloClosed
                case "pair_hello_reset": value.checkpoint = .helloReset
                case "pair_hello_timeout": value.checkpoint = .helloTimeout
                case "pair_hello_transport": value.checkpoint = .helloInterrupted
                default: break
                }
                if let dedicated { value.checkpoint = dedicated }
                if pending { value.checkpoint = .verifying }
            } else if operation == "route", value.mode != .direct {
                value.checkpoint = .noTunnel
            }
        }
        if operation == "session" {
            switch outcome {
            case "creating": value.checkpoint = .creatingSession
            case "created": value.checkpoint = .sessionCreated
            default: value.checkpoint = dedicated ?? .sessionFailed
            }
        }
        value.events.append(Event(sequence: sequence, operation: operation, outcome: outcome,
            code: failure?.code, stage: failure?.stage, nonstandardAdvertisedPort: nonstandardAdvertisedPort))
        value.events = Array(value.events.suffix(24))
        if let target {
            if attempts[target] == nil {
                value.verificationAttempts = 0
                value.verificationSuccesses = 0
                value.ipv4Attempts = 0
                value.ipv6Attempts = 0
                value.directAddresses = 0
                value.alternate = false
            }
            snapshots[target] = value
            value = snapshot(for: target)
        }
    }
}

public enum RoutedNativeClient {
    /// Change only the destination. Keep Bonjour identity, authentication tags,
    /// keys, target, and generation intact. Never fall back to unauthenticated I/O.
    static func request(_ request: NativeRemoteSessionRequest, route: ConnectionRoute,
                        selected: NativeResolvedEndpoint? = nil)
        throws(NativeSessionFailure) -> NativeRemoteSessionRequest {
        if route.mode == .direct && selected == nil { return request }
        do {
            let endpoint: NativeResolvedEndpoint
            if let selected {
                guard route.mode == .direct, request.service.resolvedEndpoints.contains(selected),
                      selected.port == request.service.endpoint.port else {
                    throw NativeSessionFailure(code: "invalid_argument", stage: "native_boundary", retryable: false)
                }
                endpoint = selected
            } else {
                endpoint = try NativeResolvedEndpoint(family: .ipv4, address: Data(route.peerBytes),
                    scopeID: 0, port: route.port(advertised: request.service.endpoint.port))
            }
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
                let routed = try await prepare(route, original: original, opening: true,
                    diagnostics: diagnostics, discoveryID: discoveryID, check: check, local: local)
                let nonstandard = original.service.endpoint.port != ConnectionRoute.standardPort
                await diagnostics.record("session", "creating", target: original.target.deviceID.rawValue, discoveryID: discoveryID,
                    nonstandardAdvertisedPort: nonstandard)
                do throws(NativeSessionFailure) {
                    let session = try await native.makeRemoteSession(routed)
                    await diagnostics.record("session", "created", target: original.target.deviceID.rawValue, discoveryID: discoveryID,
                        nonstandardAdvertisedPort: nonstandard)
                    return session
                } catch {
                    await diagnostics.record("session", "failed", failure: error, target: original.target.deviceID.rawValue, discoveryID: discoveryID,
                        nonstandardAdvertisedPort: nonstandard)
                    throw error
                }
            },
            verifyRemotePairing: { (original) async throws(NativeSessionFailure) in
                let direct = route.mode == .direct
                let nonstandard = original.service.endpoint.port != ConnectionRoute.standardPort
                let key = original.target.deviceID.rawValue
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                var tried: [NativeResolvedEndpoint] = []
                let stale = NativeSessionFailure(code: "invalid_argument", stage: "native_boundary", retryable: false)
                while true {
                    let routed = try await prepare(route, original: original, opening: false,
                        diagnostics: diagnostics, discoveryID: discoveryID, check: check, local: local, tried: tried)
                    guard await diagnostics.beginVerification(routed, direct: direct,
                        discoveryID: discoveryID, nonstandard: nonstandard), !Task.isCancelled else { throw stale }
                    tried.append(routed.service.endpoint)
                    do throws(NativeSessionFailure) {
                        try await native.verifyRemotePairing(routed)
                    } catch {
                        guard !Task.isCancelled else { throw error }
                        let transient = RouteDiagnostics.transportStatus(error) != nil
                        let retry = direct && transient && tried.count < 4 && ContinuousClock.now < deadline
                            && original.service.resolvedEndpoints.contains {
                                !tried.contains($0) && $0.port == original.service.endpoint.port && local($0.address, $0.scopeID)
                            }
                        await diagnostics.record("verify", retry ? "nextAddress" : "failed",
                            failure: error, target: key, discoveryID: discoveryID,
                            nonstandardAdvertisedPort: nonstandard,
                            exhausted: !retry && transient && tried.count > 1)
                        guard retry else { throw error }
                        // Native teardown has completed. Recheck the route and
                        // authenticate sequentially, never race two identities.
                        continue
                    }
                    guard await diagnostics.authenticated(routed,
                        discoveryID: discoveryID, nonstandard: nonstandard) else { throw stale }
                    return
                }
            })
    }

    private static func prepare(_ route: ConnectionRoute, original: NativeRemoteSessionRequest, opening: Bool,
        diagnostics: RouteDiagnostics, discoveryID: UUID?, check: @Sendable (ConnectionRoute) -> VPNRouteStatus,
        local: @Sendable (Data, UInt32) -> Bool, tried: [NativeResolvedEndpoint] = []) async throws(NativeSessionFailure) -> NativeRemoteSessionRequest {
        let direct = route.mode == .direct
        var selected: NativeResolvedEndpoint?
        if direct {
            let eligible = original.service.resolvedEndpoints.filter {
                $0.port == original.service.endpoint.port && local($0.address, $0.scopeID)
            }
            selected = await diagnostics.select(original, local: eligible, tried: tried, opening: opening, discoveryID: discoveryID)
        }
        let status: VPNRouteStatus = direct && selected == nil ? .otherInterface : check(route)
        let current = await diagnostics.path(status, discoveryID: discoveryID)
        guard current, !Task.isCancelled, status == (direct ? .direct : .tunnel) else {
            let failure = NativeSessionFailure(code: direct ? "invalid_argument" : "invalid_tunnel_address",
                stage: "native_boundary", retryable: !direct)
            await diagnostics.record("route", "unavailable", failure: failure,
                target: original.target.deviceID.rawValue, discoveryID: discoveryID)
            throw failure
        }
        let routed = try request(original, route: route, selected: selected)
        // The peer address can be identical for unrelated services. Bind the
        // opening request to the identity, tags and port verified by this browser.
        if opening && !direct {
            guard await diagnostics.acceptsVerifiedService(routed, discoveryID: discoveryID),
                  check(route) == .tunnel, !Task.isCancelled else {
                throw NativeSessionFailure(code: "invalid_argument", stage: "native_boundary", retryable: false)
            }
        }
        return routed
    }
}
