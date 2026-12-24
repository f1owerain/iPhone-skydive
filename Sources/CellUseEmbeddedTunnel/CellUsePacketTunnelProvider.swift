// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
#if os(iOS)
import Foundation
import CellUseTunnel
@preconcurrency import NetworkExtension
import Darwin

/// By default this SDK can only reflect the private developer-service peer.
/// The optional provider implements its own internet transport in the extension.
open class CellUsePacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.celluse.packet-route")
    private let replies = DispatchQueue(label: "dev.celluse.internet-replies", qos: .userInitiated)
    private var generation: UUID?
    private var route: LocalPacketRoute?
    private var engine: UInt64 = 0
    private var global = false

    open func prepareInternet(_ launch: TunnelLaunch) throws -> UInt64 { throw TunnelError.invalidConfiguration }
    open func closeInternet(_ engine: UInt64) {}
    open func sendInternet(_ packet: Data, engine: UInt64) {}
    open func receiveInternet(_ engine: UInt64, into buffer: inout [UInt8]) -> Int { -1 }

    private func clear() {
        generation = nil
        global = false
        route = nil
        if engine != 0 { closeInternet(engine); engine = 0 }
    }

    open override func startTunnel(options: [String: NSObject]?,
                                   completionHandler: @escaping (Error?) -> Void) {
        let completion = StartCompletion(completionHandler)
        // Decode Foundation option objects before crossing a concurrency boundary.
        let request: Result<(TunnelConfiguration, TunnelLaunch), TunnelError>
        do {
            guard let proto = protocolConfiguration as? NETunnelProviderProtocol else { throw TunnelError.invalidConfiguration }
            let config = try TunnelConfiguration(providerValues: proto.providerConfiguration)
            let launch = try TunnelLaunch.read(values: proto.providerConfiguration, options: options)
            guard launch.scope == .local || config == .standard else { throw TunnelError.invalidConfiguration }
            request = .success((config, launch))
        } catch {
            request = .failure(.invalidConfiguration)
        }
        queue.async {
            guard self.generation == nil else { completion.call(TunnelError.operationInProgress); return }
            do {
                let (configuration, launch) = try request.get()
                let id = UUID()
                self.generation = id
                self.route = LocalPacketRoute(configuration: configuration)
                self.global = launch.scope == .global || launch.scope == .rules
                if launch.scope != .local {
                    self.engine = try self.prepareInternet(launch)
                    guard self.engine != 0 else { throw TunnelError.connectionStopped }
                }
                let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: configuration.deviceAddress)
                let ipv4 = NEIPv4Settings(addresses: [configuration.interfaceAddress], subnetMasks: ["255.255.255.255"])
                let peer = NEIPv4Route(destinationAddress: configuration.deviceAddress, subnetMask: "255.255.255.255")
                if self.global {
                    ipv4.includedRoutes = [peer, .default()]
                    // Keep the /32 control route disjoint from our private network exclusions.
                    let policy = launch.policy
                    ipv4.excludedRoutes = [
                        NEIPv4Route(destinationAddress: "100.64.0.0", subnetMask: "255.192.0.0"),
                        NEIPv4Route(destinationAddress: "169.254.0.0", subnetMask: "255.255.0.0"),
                        NEIPv4Route(destinationAddress: "224.0.0.0", subnetMask: "240.0.0.0")
                    ]
                    if policy.lan == .direct {
                        let ten = TunnelConfiguration.privateTenExclusions.map {
                            NEIPv4Route(destinationAddress: $0.0, subnetMask: $0.1)
                        }
                        ipv4.excludedRoutes = (ipv4.excludedRoutes ?? []) + ten + [
                            NEIPv4Route(destinationAddress: "172.16.0.0", subnetMask: "255.240.0.0"),
                            NEIPv4Route(destinationAddress: "192.168.0.0", subnetMask: "255.255.0.0")
                        ]
                    }
                    let ipv6 = NEIPv6Settings(addresses: ["fd77:7::1"], networkPrefixLengths: [128])
                    ipv6.includedRoutes = [.default()]
                    ipv6.excludedRoutes = [
                        NEIPv6Route(destinationAddress: "fe80::", networkPrefixLength: 10),
                        NEIPv6Route(destinationAddress: "ff00::", networkPrefixLength: 8)
                    ]
                    if policy.lan == .direct {
                        ipv6.excludedRoutes = (ipv6.excludedRoutes ?? []) + [
                            NEIPv6Route(destinationAddress: "fc00::", networkPrefixLength: 7)
                        ]
                    }
                    if policy.ipv6 != .system { settings.ipv6Settings = ipv6 }
                    if policy.dns != .system {
                        let servers = policy.dns == .cloudflare ? ["1.1.1.1", "1.0.0.1"] : ["9.9.9.9", "149.112.112.112"]
                        let dns = NEDNSSettings(servers: servers)
                        dns.matchDomains = [""]
                        settings.dnsSettings = dns
                    }
                    settings.mtu = 1400
                } else {
                    ipv4.includedRoutes = [peer]
                    ipv4.excludedRoutes = [.default()]
                    settings.mtu = 1500
                }
                settings.ipv4Settings = ipv4
                self.setTunnelNetworkSettings(settings) { error in
                    self.queue.async {
                        guard self.generation == id else { completion.call(TunnelError.connectionStopped); return }
                        if let error { self.clear(); completion.call(error); return }
                        if self.global { self.readReplies(id, engine: self.engine) }
                        self.readPackets(generation: id)
                        completion.call(nil)
                    }
                }
            } catch {
                self.clear()
                completion.call(error)
            }
        }
    }

    private func readReplies(_ id: UUID, engine: UInt64) {
        replies.async {
            var bytes = [UInt8](repeating: 0, count: 65535)
            while true {
                let n = self.receiveInternet(engine, into: &bytes)
                if n == 0 { continue }
                // Back-pressure prevents an unlimited reply queue in the extension.
                let reply = n >= 20 && n <= bytes.count ? Data(bytes.prefix(n)) : Data()
                let proceed = self.queue.sync {
                    guard self.generation == id else { return false }
                    guard !reply.isEmpty, reply[0] >> 4 == 4 || reply[0] >> 4 == 6,
                          self.packetFlow.writePackets([reply],
                            withProtocols: [NSNumber(value: reply[0] >> 4 == 4 ? AF_INET : AF_INET6)])
                    else { self.fail(); return false }
                    return true
                }
                if !proceed { return }
            }
        }
    }

    private func fail() {
        clear()
        cancelTunnelWithError(TunnelError.packetWriteFailed)
    }

    private func readPackets(generation id: UUID) {
        guard generation == id else { return }
        packetFlow.readPackets { packets, families in
            self.queue.async {
                guard self.generation == id, let route = self.route else { return }
                var reflected: [Data] = []
                for (packet, family) in zip(packets, families) {
                    if family.int32Value == AF_INET, let reply = route.reflect(packet) {
                        reflected.append(reply)
                    } else if self.global && (family.int32Value == AF_INET || family.int32Value == AF_INET6) {
                        self.sendInternet(packet, engine: self.engine)
                    }
                }
                if !reflected.isEmpty && !self.packetFlow.writePackets(
                    reflected, withProtocols: reflected.map { _ in NSNumber(value: AF_INET) }) {
                    self.fail()
                    return
                }
                self.readPackets(generation: id)
            }
        }
    }

    open override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        let completion = StopCompletion(completionHandler)
        queue.async { self.clear(); completion.call() }
    }
}

private final class StartCompletion: @unchecked Sendable {
    let call: (Error?) -> Void
    init(_ call: @escaping (Error?) -> Void) { self.call = call }
}
private final class StopCompletion: @unchecked Sendable {
    let call: () -> Void
    init(_ call: @escaping () -> Void) { self.call = call }
}
#endif
