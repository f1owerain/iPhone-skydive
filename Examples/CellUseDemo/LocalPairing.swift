import Darwin
import DeviceHubFFI
import Foundation
import UIKit

// Bonjour is visible on the LAN. Only a connection between this phone's own
// addresses may reach the Settings responder. Never read peer data here.
private func validateLocalPeer(_ fd: Int32) -> Int32 {
    guard LocalPairing.isSameDevice(fd) else { return 0 }
    DispatchQueue.main.async {
        NotificationCenter.default.post(name:LocalPairing.connected, object:nil)
    }
    return 1
}

enum LocalPairing {
    static let connected = Notification.Name("SkyPhoneLocalPairingConnected")

    @MainActor static func allow(_ enabled: Bool) {
        if enabled && UIApplication.shared.isProtectedDataAvailable {
            skyphone_pairing_validator(validateLocalPeer)
        } else {
            skyphone_pairing_validator(nil)
        }
    }

    static func isSameDevice(_ fd: Int32) -> Bool {
        guard let remote = endpoint(fd, getpeername), let local = endpoint(fd, getsockname) else { return false }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return false }
        defer { freeifaddrs(first) }
        var active = Set<Data>()
        for item in sequence(first:first, next: { $0.pointee.ifa_next }) {
            let interface = item.pointee
            guard interface.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = interface.ifa_addr, let bytes = ip(address) else { continue }
            active.insert(bytes)
        }
        return active.contains(local) && active.contains(remote)
    }

    private static func endpoint(_ fd: Int32, _ read: (Int32, UnsafeMutablePointer<sockaddr>?, UnsafeMutablePointer<socklen_t>?) -> Int32) -> Data? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutablePointer(to:&storage) {
            $0.withMemoryRebound(to:sockaddr.self, capacity:1) {
                read(fd, $0, &length) == 0 ? ip($0) : nil
            }
        }
    }

    private static func ip(_ address: UnsafePointer<sockaddr>) -> Data? {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            var value = address.withMemoryRebound(to:sockaddr_in.self, capacity:1) { $0.pointee.sin_addr }
            return Data(bytes:&value, count:4)
        case AF_INET6:
            var value = address.withMemoryRebound(to:sockaddr_in6.self, capacity:1) { $0.pointee.sin6_addr }
            let bytes = Data(bytes:&value, count:16)
            if bytes.prefix(12) == Data(Array(repeating:0, count:10) + [255,255]) { return Data(bytes.suffix(4)) }
            return bytes
        default: return nil
        }
    }
}
