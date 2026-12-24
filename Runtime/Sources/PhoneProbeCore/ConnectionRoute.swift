// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

/// The VPN peer is deliberately distinct from the phone's own interface address.
/// Addresses are configuration only and must not be included in evidence reports.
public struct ConnectionRoute: Sendable, Equatable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        case localVPN
        case vpnAdvertisedPort
        case direct

        /// Reflect the local address while retaining the resolved pairing service port.
        public static let skyPhone = Mode.vpnAdvertisedPort
    }

    public enum ValidationError: Error { case invalidPeer }
    public let mode: Mode
    public let peerBytes: [UInt8]
    public var peerHost: String { peerBytes.map(String.init).joined(separator: ".") }

    public init(mode: Mode, peer: String) throws {
        self.mode = mode
        if mode == .direct { peerBytes = []; return }
        let parts = peer.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || (parts.count == 2 && parts[1] == "32") else {
            throw ValidationError.invalidPeer
        }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { throw ValidationError.invalidPeer }
        var bytes: [UInt8] = []
        for octet in octets {
            guard !octet.isEmpty, octet.utf8.allSatisfy({ (48...57).contains($0) }),
                  let byte = UInt8(octet), String(byte) == String(octet) else {
                throw ValidationError.invalidPeer
            }
            bytes.append(byte)
        }
        // This experiment accepts only a private IPv4 virtual peer.
        guard bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168) else {
            throw ValidationError.invalidPeer
        }
        peerBytes = bytes
    }

    public static let standardPort: UInt16 = 49152

    public func port(advertised: UInt16) -> UInt16 {
        mode == .localVPN ? Self.standardPort : advertised
    }
}

/// A candidate only. Pair Verify and the live screen/input gates still decide readiness.
public extension ConnectionRoute.Mode {
    static func automatic(reflected: Bool) -> Self {
        reflected ? .vpnAdvertisedPort : .direct
    }
}

/// Bonjour may also advertise a different phone on the same LAN. Direct mode
/// accepts only an address currently assigned to this device. An IPv6 link-local
/// address is meaningful only on the interface on which it was resolved.
public enum LocalServiceAddress {
    public static func matches(_ address: [UInt8], scope: UInt32,
                               local: [UInt8], interface: UInt32) -> Bool {
        guard interface != 0, address.count == local.count, address.contains(where: { $0 != 0 }) else {
            return false
        }
        switch address.count {
        case 4:
            return scope == 0 && address[0] != 0 && address[0] != 127 &&
                address[0] < 224 && address == local
        case 16:
            guard address[0] != 0xff, address.dropLast().contains(where: { $0 != 0 }),
                  !address.starts(with: Array(repeating: 0, count: 10) + [255, 255]) else { return false }
            if address[0] == 0xfe && address[1] & 0xc0 == 0x80 {
                guard scope == interface else { return false }
                // Darwin may embed the zone in bytes 2–3 of a link-local address.
                func validZone(_ bytes: [UInt8]) -> Bool {
                    let zone = UInt32(bytes[2]) << 8 | UInt32(bytes[3])
                    return zone == 0 || zone == interface
                }
                return validZone(address) && validZone(local) &&
                    address.prefix(2) == local.prefix(2) && address.dropFirst(4) == local.dropFirst(4)
            }
            return scope == 0 && address == local
        default: return false
        }
    }
}
