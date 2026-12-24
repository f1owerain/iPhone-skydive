// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
#if canImport(Darwin)
import Darwin
import Foundation

/// Test only the selected virtual peer. Never inspect another provider's profile.
/// An ordinary default VPN route is insufficient. Require the OS-selected VPN
/// and a round trip to this process's own ephemeral port.
/// This is a routing check only. Native pairing and peer verification still apply.
package enum ExistingLocalRoute {
    // A tunnel is a hint, not proof that a particular VPN is active.
    // Ignore dormant and link-local-only interfaces commonly present on iOS.
    static func candidate(name: String, up: Bool, address: [UInt8]) -> Bool {
        guard up, ["utun", "ipsec", "ppp"].contains(where: { name.hasPrefix($0) }) else { return false }
        switch address.count {
        case 4:
            return address[0] != 0 && address[0] != 127 && !address.starts(with: [169, 254])
        case 16:
            return address[0] & 0xe0 == 0x20 || address[0] & 0xfe == 0xfc
        default:
            return false
        }
    }

    package static func activeTunnels() throws -> Set<UInt32> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { throw TunnelError.connectionStopped }
        defer { freeifaddrs(head) }
        var indices = Set<UInt32>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let item = entry.pointee
            guard let address = item.ifa_addr else { continue }
            let bytes: [UInt8]
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                bytes = withUnsafeBytes(of: ip) { Array($0) }
            case AF_INET6:
                let ip = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                bytes = withUnsafeBytes(of: ip) { Array($0) }
            default: continue
            }
            if candidate(name: String(cString: item.ifa_name), up: item.ifa_flags & UInt32(IFF_UP) != 0,
                         address: bytes) {
                let index = if_nametoindex(item.ifa_name)
                guard index != 0 else { throw TunnelError.connectionStopped }
                indices.insert(index)
            }
        }
        return indices
    }

    package struct Route: Equatable, Sendable {
        package let index: UInt32
        package let address: in_addr_t
    }

    private static func endpoint(_ address: in_addr_t) -> sockaddr_in {
        var value = sockaddr_in()
        value.sin_len = UInt8(size)
        value.sin_family = sa_family_t(AF_INET)
        value.sin_addr.s_addr = address
        return value
    }

    private static let size = socklen_t(MemoryLayout<sockaddr_in>.size)
    private static func withAddress(_ address: inout sockaddr_in,
                                    _ body: (UnsafeMutablePointer<sockaddr>) -> Int32) -> Int32 {
        withUnsafeMutablePointer(to:&address) { $0.withMemoryRebound(to:sockaddr.self, capacity:1, body) }
    }

    // UDP connect selects a source address without transmitting. A forced route
    // would not prove that the unbound phone client uses the same interface.
    static func selectedSource(for destination: in_addr_t) -> in_addr_t? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var peer = endpoint(destination)
        // Darwin rejects UDP connect to port zero (EADDRNOTAVAIL). No data is sent.
        peer.sin_port = UInt16(49152).bigEndian
        var local = sockaddr_in()
        var length = size
        guard withAddress(&peer, { Darwin.connect(fd,$0,size) }) == 0,
              withAddress(&local, { getsockname(fd,$0,&length) }) == 0 else { return nil }
        return local.sin_addr.s_addr
    }

    package static func current(peer input: String = TunnelConfiguration.standard.deviceAddress) -> Route? {
        guard let address = TunnelConfiguration.validatedPeer(input) else { return nil }
        let peer = inet_addr(address)
        guard let source = selectedSource(for:peer), source != peer else { return nil }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        var match: Route?
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let item = entry.pointee
            guard let addr = item.ifa_addr, addr.pointee.sa_family == AF_INET,
                  item.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let ip = addr.withMemoryRebound(to:sockaddr_in.self, capacity:1) { $0.pointee.sin_addr }
            guard ip.s_addr != peer else { return nil }
            guard ip.s_addr == source else { continue }
            let index = if_nametoindex(item.ifa_name)
            guard index != 0, match == nil,
                  candidate(name:String(cString:item.ifa_name), up:true, address:withUnsafeBytes(of:ip){ Array($0) })
            else { return nil }
            match = Route(index:index,address:ip.s_addr)
        }
        return match
    }

    package static func verify(peer: String = TunnelConfiguration.standard.deviceAddress) async -> Route? {
        await inspect(peer: peer).route
    }

    static func inspect(peer input: String = TunnelConfiguration.standard.deviceAddress) async -> (route: Route?, result: LocalRouteProbe) {
        guard !Task.isCancelled, let address = TunnelConfiguration.validatedPeer(input),
              let route = current(peer: address) else { return (nil, .noPath) }
        let peer = inet_addr(address)
        // Use independent ephemeral ports. Finish on the first verified nonce and
        // cancel the slower probe. A TCP-only reflector no longer waits for UDP.
        let result = await withTaskGroup(of: LocalRouteProbe.self) { group in
            group.addTask { await probeUDP(route, peer: peer) ? .udp : .noEcho }
            group.addTask {
                await probeTCP(route, peer: peer) ? .tcp : .noEcho
            }
            for await answer in group where answer == .udp || answer == .tcp {
                group.cancelAll()
                return answer
            }
            return LocalRouteProbe.noEcho
        }
        guard !Task.isCancelled, current(peer: address) == route else { return (nil, .noPath) }
        return (result == .noEcho ? nil : route, result)
    }

    // TCP-only reflectors need a local listener. Bind to the chosen interface
    // and address only. Accept no commands or data from the incoming socket.
    static func probeTCP(_ route: Route, peer: in_addr_t) async -> Bool {
        guard !Task.isCancelled else { return false }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { return false }
        defer { close(listener) }
        let client = socket(AF_INET, SOCK_STREAM, 0)
        guard client >= 0 else { return false }
        defer { close(client) }
        var index = route.index
        var yes: Int32 = 1
        for fd in [listener,client] {
            guard setsockopt(fd,IPPROTO_IP,IP_BOUND_IF,&index,socklen_t(MemoryLayout<UInt32>.size)) == 0,
                  fcntl(fd,F_SETFL,O_NONBLOCK) == 0 else { return false }
        }
        var addr = endpoint(route.address)
        var length = size
        guard setsockopt(client,SOL_SOCKET,SO_NOSIGPIPE,&yes,socklen_t(MemoryLayout<Int32>.size)) == 0,
              withAddress(&addr, { bind(listener,$0,size) }) == 0, listen(listener,1) == 0,
              withAddress(&addr, { getsockname(listener,$0,&length) }) == 0 else { return false }
        addr.sin_addr.s_addr = peer
        guard withAddress(&addr, { Darwin.connect(client,$0,size) }) == 0 || errno == EINPROGRESS else { return false }
        let nonce = Array(UUID().uuidString.utf8)
        var accepted: Int32 = -1
        defer { if accepted >= 0 { close(accepted) } }
        var sent = false
        var reply = [UInt8](repeating:0,count:nonce.count)
        var received = 0
        for _ in 0..<45 {
            do { try await Task.sleep(for:.milliseconds(15)) } catch { return false }
            if accepted < 0 {
                accepted = withAddress(&addr, { accept(listener,$0,&length) })
                if accepted < 0 && errno == EAGAIN { continue }
                guard accepted >= 0, addr.sin_addr.s_addr == peer,
                      fcntl(accepted,F_SETFL,O_NONBLOCK) == 0 else { return false }
            }
            if !sent {
                let count = nonce.withUnsafeBytes { send(client,$0.baseAddress,$0.count,0) }
                if count < 0 && errno == EAGAIN { continue }
                guard count == nonce.count else { return false }
                sent = true
            }
            let n = reply.withUnsafeMutableBytes { recv(accepted,$0.baseAddress!.advanced(by:received),$0.count-received,0) }
            if n < 0 && errno == EAGAIN { continue }
            guard n > 0 else { return false }
            received += n
            if received == nonce.count { return reply == nonce && !Task.isCancelled }
        }
        return false
    }

    private static func probeUDP(_ route: Route, peer: in_addr_t) async -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var bound = route.index
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &bound, socklen_t(MemoryLayout.size(ofValue:bound))) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        var endpoint = sockaddr_in()
        endpoint.sin_len = UInt8(size)
        endpoint.sin_family = sa_family_t(AF_INET)
        endpoint.sin_addr.s_addr = route.address
        var length = size
        let prepared = withUnsafeMutablePointer(to:&endpoint) { ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1) {
                bind(fd,$0,size) == 0 && getsockname(fd,$0,&length) == 0
            }
        }
        guard prepared, endpoint.sin_port != 0 else { return false }
        endpoint.sin_addr.s_addr = peer
        let connected = withUnsafePointer(to:&endpoint) { ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1) { Darwin.connect(fd,$0,size) }
        }
        guard connected == 0 else { return false }
        let nonce = Array(UUID().uuidString.utf8)
        guard nonce.withUnsafeBytes({ send(fd,$0.baseAddress, $0.count,0) }) == nonce.count else { return false }
        var reply = [UInt8](repeating:0,count:nonce.count+1)
        for _ in 0..<20 {
            do { try await Task.sleep(for:.milliseconds(15)) } catch { return false }
            let count = reply.withUnsafeMutableBytes { recv(fd,$0.baseAddress,$0.count,0) }
            if count < 0 && errno == EAGAIN { continue }
            guard count == nonce.count, reply.prefix(count).elementsEqual(nonce) else { return false }
            return true
        }
        return false
    }
}
#endif
