// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import PhoneProbeCore

public enum VPNRouteStatus: String, Codable, Sendable {
    case direct, tunnel, localAddress, otherInterface, unavailable
}

/// UDP connect chooses a source through the routing table without sending data.
/// A utun existing somewhere is insufficient: this destination must use it.
public enum VPNRouteCheck {
    // Only examine assigned addresses. Never scan a subnet or guess a service port.
    public static func isOnThisDevice(_ address: Data, scope: UInt32) -> Bool {
        matchesInterface(address, scope: scope, wifiOnly: false)
    }

    // Use identical address and scope validation for discovery and native open.
    // A link-local address has to name this Wi-Fi interface explicitly.
    static func isOnWiFi(_ address: Data, scope: UInt32) -> Bool {
        matchesInterface(address, scope: scope, wifiOnly: true)
    }

    private static func matchesInterface(_ address: Data, scope: UInt32, wifiOnly: Bool) -> Bool {
        guard address.count == 4 || address.count == 16 else { return false }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return false }
        defer { freeifaddrs(first) }
        let bytes = Array(address)
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = entry.pointee
            guard item.ifa_flags & UInt32(IFF_UP) != 0, item.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let addr = item.ifa_addr else { continue }
            if wifiOnly && String(cString: item.ifa_name) != "en0" { continue }
            let local: [UInt8]
            switch Int32(addr.pointee.sa_family) {
            case AF_INET:
                let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                local = withUnsafeBytes(of: ip) { Array($0) }
            case AF_INET6:
                let ip = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                local = withUnsafeBytes(of: ip) { Array($0) }
            default: continue
            }
            if LocalServiceAddress.matches(bytes, scope: scope, local: local,
                                           interface: if_nametoindex(item.ifa_name)) { return true }
        }
        return false
    }

    public static func status(for route: ConnectionRoute) -> VPNRouteStatus {
        guard route.mode != .direct else { return .direct }
        #if canImport(Darwin)
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        #else
        let descriptor = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { return .unavailable }
        defer { close(descriptor) }
        var destination = sockaddr_in()
        #if canImport(Darwin)
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = ConnectionRoute.standardPort.bigEndian
        guard route.peerHost.withCString({ inet_pton(AF_INET, $0, &destination.sin_addr) }) == 1 else {
            return .unavailable
        }
        let connected = withUnsafePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return .unavailable }
        var source = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let found = withUnsafeMutablePointer(to: &source) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard found == 0 else { return .unavailable }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return .unavailable }
        defer { freeifaddrs(interfaces) }
        var cursor = interfaces
        var sourceOnTunnel = false
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            guard let address = item.pointee.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            let ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            // Catch accidentally pasting the VPN's Tunnel IP instead of Device IP.
            if ip == destination.sin_addr.s_addr { return .localAddress }
            if ip == source.sin_addr.s_addr,
               item.pointee.ifa_flags & UInt32(IFF_UP) != 0,
               ["utun", "ppp", "ipsec"].contains(where: { String(cString: item.pointee.ifa_name).hasPrefix($0) }) {
                sourceOnTunnel = true
            }
        }
        return sourceOnTunnel ? .tunnel : .otherInterface
    }
}
