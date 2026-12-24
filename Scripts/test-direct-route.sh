#!/usr/bin/env bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
# Compile the production router with an in-memory substitute for Apple's native transport.
# The fixture supplies no real device data and opens no network connection.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^import PhoneProbeCore$/d' Runtime/Sources/PhoneProbeRouting/VPNRouteCheck.swift > "$tmp/Check.swift"
sed '/^import PhoneProbeCore$/d; /^import DeviceHubTransport$/d' Runtime/Sources/PhoneProbeRouting/RoutedNativeClient.swift > "$tmp/Router.swift"
cat > "$tmp/Fixture.swift" <<'SWIFT'
import Foundation

public struct NativeSessionFailure: Error, Equatable {
    let code: String
    let stage: String
    let retryable: Bool
}
struct NativeResolvedEndpoint: Equatable {
    enum Family { case ipv4, ipv6 }
    let family: Family
    let address: Data
    let scopeID: UInt32
    let port: UInt16
    init(family: Family, address: Data, scopeID: UInt32, port: UInt16) throws {
        self.family = family
        self.address = address
        self.scopeID = scopeID
        self.port = port
    }
}
struct NativeRemoteService: Equatable {
    let endpoint: NativeResolvedEndpoint
    let identifier: UUID
    let authTags: [Data]
    init(endpoint: NativeResolvedEndpoint, identifier: UUID, authTags: [Data]) throws {
        self.endpoint = endpoint
        self.identifier = identifier
        self.authTags = authTags
    }
}
struct NativeRemoteSessionRequest: Equatable {
    struct Target: Equatable {
        struct ID: Equatable { let rawValue: String }
        let deviceID: ID
    }
    let generation: UUID
    let controller: UUID
    let target: Target
    let service: NativeRemoteService
}
public struct NativeSessionClient: Sendable {
    let capabilities: Int
    let makePairingSession: @Sendable (Int) async throws(NativeSessionFailure) -> Int
    let makeRemoteSession: @Sendable (NativeRemoteSessionRequest) async throws(NativeSessionFailure) -> Int
    let verifyRemotePairing: @Sendable (NativeRemoteSessionRequest) async throws(NativeSessionFailure) -> Void
}
actor Recorder {
    private(set) var calls = [NativeRemoteSessionRequest]()
    func add(_ r: NativeRemoteSessionRequest) { calls.append(r) }
}
@main struct Test {
    static func main() async throws {
        let recorder = Recorder()
        let base = NativeSessionClient(capabilities: 1, makePairingSession: { $0 },
            makeRemoteSession: { r in await recorder.add(r); return 1 },
            verifyRemotePairing: { r in await recorder.add(r) })
        let endpoint = try NativeResolvedEndpoint(family: .ipv6,
            address: Data([0xfe,0x80,0,0,0,0,0,0,0,0,0,0,0,0,0,3]), scopeID: 8, port: 54821)
        let service = try NativeRemoteService(endpoint: endpoint, identifier: UUID(), authTags: [Data([2,3,4])])
        let request = NativeRemoteSessionRequest(generation: UUID(), controller: UUID(),
            target: .init(deviceID: .init(rawValue: "local-test")), service: service)
        let direct = try ConnectionRoute(mode: .direct, peer: "")
        let diagnostics = RouteDiagnostics(mode: .direct)
        let trusted = RoutedNativeClient.wrap(base, route: direct, diagnostics: diagnostics,
            local: { $0 == endpoint.address && $1 == 8 })
        try await trusted.verifyRemotePairing(request)
        _ = try await trusted.makeRemoteSession(request)
        let captured = await recorder.calls
        precondition(captured == [request,request])
        let blocked = RoutedNativeClient.wrap(base, route: direct, diagnostics: diagnostics,
            local: { _,_ in false })
        do { try await blocked.verifyRemotePairing(request); fatalError("nonlocal service") } catch {}
        do { _ = try await blocked.makeRemoteSession(request); fatalError("nonlocal session") } catch {}
        let reflected = try ConnectionRoute(mode: .skyPhone, peer: "10.7.0.1")
        let next = await diagnostics.replaceDiscovery(mode: .skyPhone)
        do { try await trusted.verifyRemotePairing(request); fatalError("retired discovery") } catch {}
        let vpn = RoutedNativeClient.wrap(base, route: reflected, diagnostics: diagnostics, discoveryID: next,
            check: { _ in .tunnel })
        try await vpn.verifyRemotePairing(request)
        let all = await recorder.calls
        precondition(all.count == 3 && all.last?.service.endpoint.port == 54821)
        precondition(all.last?.service.endpoint.address == Data([10,7,0,1]))
        precondition(all.last?.target == request.target && all.last?.service.authTags == service.authTags)
        let rejection = NativeSessionFailure(code:"pair_verify_failed",stage:"pair_verify_peer_rejection",retryable:false)
        let rejecting = NativeSessionClient(capabilities:1,makePairingSession:base.makePairingSession,
            makeRemoteSession:base.makeRemoteSession, verifyRemotePairing: { (r) async throws(NativeSessionFailure) in
                await recorder.add(r)
                throw rejection
            })
        let authLog = RouteDiagnostics(mode:.direct)
        let denied = RoutedNativeClient.wrap(rejecting, route: direct, diagnostics: authLog,
                                              local:{ _,_ in true })
        do { try await denied.verifyRemotePairing(request); fatalError("authentication bypass") }
        catch { precondition(error == rejection) }
        let terminal = await authLog.hasTerminalFailure()
        precondition(terminal)
        let final = await recorder.calls
        precondition(final.count == 4)
        precondition(!VPNRouteCheck.isOnThisDevice(Data([127,0,0,1]), scope:0))
        precondition(!VPNRouteCheck.isOnThisDevice(Data([0,0,0,0]), scope:0))
        print("Direct endpoint, scope, Bonjour port, authentication failure, stale browser and VPN destination passed")
    }
}
SWIFT
swiftc -swift-version 6 -parse-as-library Runtime/Sources/PhoneProbeCore/ConnectionRoute.swift "$tmp/"*.swift -o "$tmp/test"
"$tmp/test"
