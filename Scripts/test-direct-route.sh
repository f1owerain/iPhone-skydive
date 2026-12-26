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

#if !PINNED_BOUNDARY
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
    var resolvedEndpoints: [NativeResolvedEndpoint]
    let identifier: UUID
    let authTags: [Data]
    init(endpoint: NativeResolvedEndpoint, identifier: UUID, authTags: [Data]) throws {
        self.endpoint = endpoint
        self.resolvedEndpoints = [endpoint]
        self.identifier = identifier
        self.authTags = authTags
    }
}
#endif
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
        let service = try NativeRemoteService(endpoint: endpoint, identifier: UUID(), authTags: [Data([2,3,4,5,6,7])])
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
        // A service that no longer matches the phone after a path change
        // must never receive a verification request, even if it was usable
        // during an earlier discovery. No device or network is needed here.
        let cellularLog = RouteDiagnostics(mode: .direct)
        let cellular = RoutedNativeClient.wrap(base, route: direct, diagnostics: cellularLog,
            local: { _,_ in false })
        do { try await cellular.verifyRemotePairing(request); fatalError("no local endpoint") } catch {}
        let missing = await cellularLog.snapshot(for: request.target.deviceID.rawValue)
        precondition(missing.checkpoint == .noLocalEndpoint)
        precondition(missing.localCount == 0 && missing.advertisedCount == 1)
        precondition(missing.verificationAttempts == 0 && missing.directAddresses == 0)
        let afterMissing = await recorder.calls
        precondition(afterMissing == captured)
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
        // A sorted Bonjour record can contain non-local IPv4 followed by
        // the correct scoped IPv6. Verify and open only the latter.
        let ipv4 = try NativeResolvedEndpoint(family:.ipv4, address:Data([10,1,2,3]),
                                               scopeID:0, port:endpoint.port)
        func merged(_ list:[NativeResolvedEndpoint], tags:[Data]? = nil) throws -> NativeRemoteSessionRequest {
            var candidate = try NativeRemoteService(endpoint:list[0], identifier:service.identifier,
                                                    authTags:tags ?? service.authTags)
            candidate.resolvedEndpoints = list
            return .init(generation:request.generation, controller:request.controller,
                         target:request.target, service:candidate)
        }
        let many = try merged([ipv4,endpoint])
        #if PINNED_BOUNDARY
        let name = service.identifier.uuidString
        let txt = try RemotePairingTXTCodec.encode([
            .init(key:.identifier,value:name),
            .init(key:.authTag,value:service.authTags[0].base64EncodedString()),
            .init(key:.flags,value:"0"),.init(key:.version,value:"26"),.init(key:.minimumVersion,value:"8")
        ])
        let announced = try ValidatedRemotePairingService(serviceName:name, hostName:"test.local.",
            port:Int(endpoint.port), resolvedEndpoints:[endpoint,ipv4,endpoint], txtRecord:txt)
        let retained = try nativeService(announced)
        precondition(retained == many.service)
        print("Pinned DeviceHub TXT, address sorting, deduplication, service conversion and native failure allowlists active")
        #endif
        let routeLog = RouteDiagnostics(mode:.direct)
        let scoped = RoutedNativeClient.wrap(base, route:direct, diagnostics:routeLog,
                                              local:{ $0 == endpoint.address && $1 == 8 })
        do { _ = try await scoped.makeRemoteSession(many); fatalError("unverified address") } catch {}
        try await scoped.verifyRemotePairing(many)
        _ = try await scoped.makeRemoteSession(many)
        let checked = await recorder.calls
        precondition(checked.count == 6 && Array(checked.suffix(2)) == [request,request])
        let selected = await routeLog.snapshot()
        precondition(selected.localCount == 1 && selected.advertisedCount == 2)
        precondition(selected.checkpoint == .sessionCreated)
        await routeLog.record("verify","failed",failure:rejection,target:"other")
        let chosen = await routeLog.snapshot(for:request.target.deviceID.rawValue)
        let other = await routeLog.snapshot(for:"other")
        let unknown = await routeLog.snapshot(for:"unseen")
        precondition(chosen.checkpoint == .sessionCreated && other.checkpoint == .rejected)
        precondition(chosen.verificationSuccesses == 1 && other.verificationSuccesses == 0)
        precondition(other.verificationAttempts == 0 && other.directAddresses == 0)
        precondition(unknown.checkpoint == .awaitingMatch && unknown.advertisedCount == 0)
        let updated = try merged([ipv4,endpoint], tags:[Data([7,6,5,4,3,2])])
        do { _ = try await scoped.makeRemoteSession(updated); fatalError("changed auth tag") } catch {}
        let changed = await routeLog.snapshot()
        precondition(changed.checkpoint == .endpointChanged)
        let otherPort = try NativeResolvedEndpoint(family:.ipv6,address:endpoint.address,scopeID:8,port:53211)
        let noLocal = try merged([ipv4,otherPort])
        do { try await scoped.verifyRemotePairing(noLocal); fatalError("mismatched port") } catch {}
        let ignored = await routeLog.snapshot()
        precondition(ignored.checkpoint == .noLocalEndpoint && ignored.localCount == 0)
        let safeCalls = await recorder.calls
        precondition(safeCalls == checked)
        // Only retryable I/O may advance to the next local address.
        let failures: [(NativeSessionFailure, RouteDiagnostics.Checkpoint, Bool)] = [
            (NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"pair_verify",retryable:true),
                RouteDiagnostics.Checkpoint.connectFailed, true),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"pair_verify_timeout",retryable:true),
                .timeout, true),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"pair_verify_transport",retryable:true),
                .transport, true),
            (NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"pair_verify",retryable:false),
                .verifyFailed, false),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"pair_hello_closed",retryable:true), .helloClosed, true),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"pair_hello_reset",retryable:true), .helloReset, true),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"pair_hello_timeout",retryable:true), .helloTimeout, true),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"pair_hello_transport",retryable:true), .helloInterrupted, true),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"device_trust_store",retryable:false), .trustStore, false),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"device_trust_identity",retryable:false), .trustIdentity, false),
            (NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"device_sync_failed",retryable:false), .syncFailed, false),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"device_trust_session",retryable:false), .trustSession, false),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"device_developer_service",retryable:false), .developerService, false),
            (NativeSessionFailure(code:"pair_verify_failed",stage:"device_developer_timeout",retryable:false), .developerTimeout, false),
            (NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"device_sync_denied",retryable:false), .syncDenied, false),
            (NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"device_sync_denied",retryable:true), .syncDenied, false),
            (NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"device_sync_refused",retryable:false), .syncRefused, false),
            (NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"device_sync_unreachable",retryable:true), .syncUnreachable, true),
            (NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"device_sync_timeout",retryable:true), .syncTimeout, true),
            (NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"device_sync_changed",retryable:false), .syncChanged, false),
            (rejection, .rejected, false)
        ]
        for (failure, reason, rotate) in failures {
            let calls = Recorder()
            let mock = NativeSessionClient(capabilities:1, makePairingSession:base.makePairingSession,
                makeRemoteSession:{ r in await calls.add(r); return 1 },
                verifyRemotePairing:{ (r) async throws(NativeSessionFailure) in
                    await calls.add(r)
                    if r.service.endpoint == ipv4 { throw failure }
                })
            // One matching address that fails on the first exchange must
            // preserve the precise failure and never create a session.
            if failure.stage.hasPrefix("pair_hello_") || reason.deviceTrustCode != nil {
                let helloCalls = Recorder()
                let helloLog = RouteDiagnostics(mode:.direct)
                let interrupted = NativeSessionClient(capabilities:1,makePairingSession:base.makePairingSession,
                    makeRemoteSession:{ r in await helloCalls.add(r); return 1 },
                    verifyRemotePairing:{ (r) async throws(NativeSessionFailure) in
                        await helloCalls.add(r)
                        throw failure
                    })
                let hello = RoutedNativeClient.wrap(interrupted,route:direct,diagnostics:helloLog,
                    local:{ address,_ in address == ipv4.address })
                do { try await hello.verifyRemotePairing(many); fatalError("unverified handshake") }
                catch { precondition(error == failure) }
                let state = await helloLog.snapshot(for:request.target.deviceID.rawValue)
                precondition(state.checkpoint == reason && state.localCount == 1 && state.advertisedCount == 2)
                precondition(state.verificationAttempts == 1 && state.verificationSuccesses == 0)
                do { _ = try await hello.makeRemoteSession(many); fatalError("handshake bypass") } catch {}
                let attempts = await helloCalls.calls
                precondition(attempts.count == 1)
            }
            let log = RouteDiagnostics(mode:.direct)
            let first = RoutedNativeClient.wrap(mock,route:direct,diagnostics:log,local:{ _,_ in true })
            if rotate {
                try await first.verifyRemotePairing(many)
                _ = try await first.makeRemoteSession(many)
                let history = await calls.calls
                precondition(history.map(\.service.endpoint) == [ipv4,endpoint,endpoint])
                let snapshot = await log.snapshot()
                precondition(snapshot.alternate && snapshot.verificationSuccesses == 1)
                let json = String(decoding:try JSONEncoder().encode(snapshot),as:UTF8.self)
                for secret in [service.identifier.uuidString,"local-test","54821","10.1.2.3",
                               endpoint.address.base64EncodedString()] {
                    precondition(!json.contains(secret))
                }
                precondition(snapshot.verificationAttempts == 2 && snapshot.directAddresses == 2)
                precondition(snapshot.ipv4Attempts == 1 && snapshot.ipv6Attempts == 1)
                let nextID = await log.replaceDiscovery(mode:.direct, continuing:true)
                let retained = await log.snapshot(for:"local-test")
                precondition(retained.directAddresses == 2 && retained.checkpoint == .awaitingMatch)
                let fresh = RoutedNativeClient.wrap(mock,route:direct,diagnostics:log,
                                                     discoveryID:nextID,local:{ _,_ in true })
                do { _ = try await fresh.makeRemoteSession(many); fatalError("stale verification") } catch {}
            } else {
                do { try await first.verifyRemotePairing(many); fatalError("bypassed rejection") }
                catch { precondition(error == failure) }
                let initial = await log.snapshot()
                precondition(initial.verificationAttempts == 1 && initial.checkpoint == reason)
                do { _ = try await first.makeRemoteSession(many); fatalError("unverified session") } catch {}
                if reason.deviceTrustCode != nil {
                    // A reannouncement or a browser renewal must not keep retrying a denial.
                    do { try await first.verifyRemotePairing(many); fatalError("retried denied check") } catch {}
                    let next = await log.replaceDiscovery(mode:.direct,continuing:true)
                    let renewed = RoutedNativeClient.wrap(mock,route:direct,diagnostics:log,discoveryID:next,
                        local:{ _,_ in true })
                    do { try await renewed.verifyRemotePairing(many); fatalError("renewed denied check") } catch {}
                    let terminal = await log.snapshot(for:"local-test")
                    precondition(terminal.checkpoint == reason && terminal.verificationAttempts == 1)
                    let current = await log.snapshot()
                    precondition(current.checkpoint == reason)
                    let freshID = await log.replaceDiscovery(mode:.direct)
                    let fresh = RoutedNativeClient.wrap(mock,route:direct,diagnostics:log,discoveryID:freshID,
                        local:{ _,_ in true })
                    try await fresh.verifyRemotePairing(request)
                    let again = await calls.calls
                    precondition(again.map(\.service.endpoint) == [ipv4,endpoint])
                    continue
                }
                let history = await calls.calls
                precondition(history.map(\.service.endpoint) == [ipv4])
            }
        }
        // A refusal while opening the real session retires the previously
        // authenticated endpoint and must not trigger another verify/open.
        do {
            let calls = Recorder()
            let log = RouteDiagnostics(mode:.direct)
            let refusal = NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"device_sync_refused",retryable:false)
            let native = NativeSessionClient(capabilities:1,makePairingSession:base.makePairingSession,
                makeRemoteSession:{ (r) async throws(NativeSessionFailure) -> Int in
                    await calls.add(r)
                    throw refusal
                },verifyRemotePairing:{ r in await calls.add(r) })
            let client = RoutedNativeClient.wrap(native,route:direct,diagnostics:log,local:{ _,_ in true })
            try await client.verifyRemotePairing(many)
            do { _ = try await client.makeRemoteSession(many); fatalError("refusal ignored") }
            catch { precondition(error == refusal) }
            do { _ = try await client.makeRemoteSession(many); fatalError("reopened refused session") } catch {}
            do { try await client.verifyRemotePairing(many); fatalError("reverified refused session") } catch {}
            let final = await log.snapshot(for:"local-test")
            let status = await log.verification(for:"local-test")
            let attempts = await calls.calls
            let stopped = await log.hasTerminalFailure()
            precondition(stopped && status?.1 == "failed" && final.checkpoint == .syncRefused)
            precondition(attempts.map(\.service.endpoint) == [ipv4,ipv4])
        }
        // A spent address list cannot trigger another discovery retry.
        do {
            let calls = Recorder()
            let log = RouteDiagnostics(mode:.direct)
            let timeout = NativeSessionFailure(code:"remote_pairing_connect_failed",stage:"device_sync_timeout",retryable:true)
            let offline = NativeSessionClient(capabilities:1,makePairingSession:base.makePairingSession,
                makeRemoteSession:base.makeRemoteSession,verifyRemotePairing:{ (r) async throws(NativeSessionFailure) in
                    await calls.add(r); throw timeout
                })
            let test = RoutedNativeClient.wrap(offline,route:direct,diagnostics:log,local:{ _,_ in true })
            do { try await test.verifyRemotePairing(many); fatalError("timeout accepted") } catch {}
            do { try await test.verifyRemotePairing(many); fatalError("exhausted retry accepted") } catch {}
            let state = await log.verification(for:"local-test")
            let attempts = await calls.calls
            precondition(state?.1 == "exhausted" && attempts.map(\.service.endpoint) == [ipv4,endpoint])
            let final = await log.snapshot(for:"local-test")
            precondition(final.checkpoint == .syncTimeout)
        }
        let extra = try (4...6).map { try NativeResolvedEndpoint(family:.ipv4,
            address:Data([10,1,2,UInt8($0)]),scopeID:0,port:endpoint.port) }
        let addresses = [ipv4,endpoint] + extra
        let group = try merged(addresses)
        for scenario in ["exhausted","fourth","rejection","stale"] {
            let log = RouteDiagnostics(mode:.direct)
            let calls = Recorder()
            let reset = NativeSessionFailure(code:"pair_verify_failed",stage:"pair_hello_reset",retryable:true)
            let mock = NativeSessionClient(capabilities:1,makePairingSession:base.makePairingSession,
                makeRemoteSession:{ r in await calls.add(r); return 1 },
                verifyRemotePairing:{ (r) async throws(NativeSessionFailure) in
                    await calls.add(r)
                    if scenario == "stale" { _ = await log.replaceDiscovery() }
                    if scenario == "fourth", r.service.endpoint == addresses[3] { return }
                    if scenario == "rejection", r.service.endpoint == endpoint { throw rejection }
                    throw reset
                })
            let client = RoutedNativeClient.wrap(mock,route:direct,diagnostics:log,local:{ _,_ in true })
            do { try await client.verifyRemotePairing(group); precondition(scenario == "fourth") }
            catch { precondition(scenario != "fourth") }
            let history = await calls.calls
            let limit = scenario == "stale" ? 1 : scenario == "rejection" ? 2 : 4
            precondition(history.map(\.service.endpoint) == Array(addresses.prefix(limit)))
            let snapshot = await log.snapshot(for:"local-test")
            if scenario == "fourth" {
                _ = try await client.makeRemoteSession(group)
                let opened = await calls.calls
                precondition(opened.last?.service.endpoint == addresses[3])
            } else {
                if scenario == "exhausted" {
                    let outcome = await log.verification(for:"local-test")
                    precondition(outcome?.1 == "exhausted" && snapshot.checkpoint == .helloReset)
                    precondition(snapshot.directAddresses == 4 && snapshot.ipv4Attempts == 3 && snapshot.ipv6Attempts == 1)
                }
                do { _ = try await client.makeRemoteSession(group); fatalError("stale or rejected") } catch {}
            }
        }
        // With a real reflector, the same 0/1 Bonjour match can be checked
        // using its actual port and credentials. Never accept a changed service.
        let echoCalls = Recorder()
        let echoLog = RouteDiagnostics(mode: .skyPhone)
        let transport = NativeSessionClient(capabilities:1, makePairingSession:base.makePairingSession,
            makeRemoteSession:{ r in await echoCalls.add(r); return 1 },
            verifyRemotePairing:{ r in await echoCalls.add(r) })
        let echo = RoutedNativeClient.wrap(transport, route:reflected, diagnostics:echoLog,
            check:{ _ in .tunnel }, local:{ _,_ in false })
        do { _ = try await echo.makeRemoteSession(request); fatalError("missing Pair Verify") } catch {}
        try await echo.verifyRemotePairing(request)
        for invalid in [updated, try merged([otherPort])] {
            do { _ = try await echo.makeRemoteSession(invalid); fatalError("changed service or port") } catch {}
        }
        _ = try await echo.makeRemoteSession(request)
        let reflectedHistory = await echoCalls.calls
        precondition(reflectedHistory.count == 2)
        precondition(reflectedHistory.allSatisfy { $0.service.endpoint.address == Data([10,7,0,1])
                && $0.service.endpoint.port == 54821 && $0.service.authTags == request.service.authTags
                && $0.target == request.target && $0.controller == request.controller })
        _ = await echoLog.replaceDiscovery()
        do { _ = try await echo.makeRemoteSession(request); fatalError("retired VPN browser") } catch {}
        print("VPN 0/1 with verified reflection, service tags, port pinning and no stale session passed")
        print("No local candidate (0/1) and four initial handshake failures stay distinct and cannot open a session")
        print("Multiple Bonjour addresses, local filtering, same-port and identity pinning, bounded retry and privacy passed")
        precondition(!VPNRouteCheck.isOnThisDevice(Data([127,0,0,1]), scope:0))
        precondition(!VPNRouteCheck.isOnThisDevice(Data([0,0,0,0]), scope:0))
        let link = Array(endpoint.address)
        var zoned = link
        zoned[3] = 8
        precondition(LocalServiceAddress.matches(link, scope:8, local:zoned, interface:8))
        precondition(!LocalServiceAddress.matches(link, scope:0, local:link, interface:8))
        precondition(!LocalServiceAddress.matches(link, scope:9, local:link, interface:8))
        zoned[3] = 7
        precondition(!LocalServiceAddress.matches(link, scope:8, local:zoned, interface:8))
        var global = link
        global[0] = 0x20
        global[1] = 0x01
        precondition(LocalServiceAddress.matches(global, scope:0, local:global, interface:8))
        precondition(!LocalServiceAddress.matches(global, scope:8, local:global, interface:8))
        precondition(!VPNRouteCheck.isOnWiFi(Data([127,0,0,1]), scope:0))
        precondition(!VPNRouteCheck.isOnWiFi(Data(repeating:0, count:16), scope:0))
        print("Dedicated Wi-Fi address scopes, drop-on-denial and terminal failure checks passed")
        print("Direct endpoint, scope, Bonjour port, authentication failure, stale browser and VPN destination passed")
    }
}
SWIFT
# After bootstrap, also check the real TXT decoder, error allowlists, endpoint
# validation and service conversion used by the pinned transport. The mock
# client continues to own all I/O. A fresh CI checkout can run without it.
transport=.build/devicehub/Packages/DeviceHubKit/Sources/DeviceHubTransport
flags=(-swift-version 6)
if [[ -f "$transport/NativeSessionBoundary.swift" ]]; then
    flags+=(-D PINNED_BOUNDARY)
    cp "$transport/RemotePairingTXT.swift" "$tmp/RemotePairingTXT.swift"
    {
        echo 'import Foundation'
        sed -n -e '/^public enum NativeSessionContractError:/,/^}/p' \
            -e '/^public struct NativeSessionFailure:/,/^}/p' \
            -e '/^public enum NativeIPAddressFamily:/,/^}/p' \
            -e '/^public struct NativeResolvedEndpoint:/,/^}/p' \
            -e '/^public struct NativeRemoteService:/,/^}/p' "$transport/NativeSessionBoundary.swift"
        echo 'extension NativeRemoteService: Equatable {}'
        sed -n '/^private func nativeService(/,/^}/p' "$transport/DeviceHubClientLive.swift" |
            sed 's/^private func nativeService/func nativeService/'
    } > "$tmp/Boundary.swift"
fi
swiftc "${flags[@]}" -parse-as-library Runtime/Sources/PhoneProbeCore/ConnectionRoute.swift "$tmp/"*.swift -o "$tmp/test"
"$tmp/test"
