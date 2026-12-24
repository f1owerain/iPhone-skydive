// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

/// The two /32 addresses used by the on-device developer-service route.
public struct TunnelConfiguration: Equatable, Sendable {
    public let interfaceAddress: String
    public let deviceAddress: String

    public static let standard = try! TunnelConfiguration(
        interfaceAddress: "10.7.1.1", deviceAddress: "10.7.0.1")

    public init(interfaceAddress: String, deviceAddress: String) throws {
        guard let local = Self.octets(interfaceAddress),
              let peer = Self.octets(deviceAddress),
              Self.isPrivate(local), Self.isPrivate(peer), local != peer else {
            throw TunnelError.invalidAddresses
        }
        self.interfaceAddress = interfaceAddress
        self.deviceAddress = deviceAddress
    }

    /// Accept one private device peer, never a subnet or a host name.
    public static func validatedPeer(_ raw: String) -> String? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = input.hasSuffix("/32") ? String(input.dropLast(3)) : input
        guard let bytes = octets(address), isPrivate(bytes) else { return nil }
        return address
    }

    package var providerValues: [String: String] {
        ["cellUseTunnelVersion": "1", "interfaceAddress": interfaceAddress,
         "deviceAddress": deviceAddress]
    }

    package init(providerValues: [String: Any]?) throws {
        guard let values = providerValues,
              values["cellUseTunnelVersion"] as? String == "1",
              let local = values["interfaceAddress"] as? String,
              let peer = values["deviceAddress"] as? String else {
            throw TunnelError.invalidConfiguration
        }
        try self.init(interfaceAddress: local, deviceAddress: peer)
    }

    static func octets(_ address: String) -> [UInt8]? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let bytes = parts.compactMap { UInt8($0) }
        guard bytes.count == 4,
              zip(parts, bytes).allSatisfy({ String($0.0) == String($0.1) }) else { return nil }
        return bytes
    }

    private static func isPrivate(_ bytes: [UInt8]) -> Bool {
        bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168)
    }
}

public enum TunnelError: Error, Equatable, Sendable, LocalizedError {
    case invalidAddresses
    case invalidConfiguration
    case operationInProgress
    case configurationInUse
    case connectionTimedOut
    case connectionStopped
    case packetWriteFailed

    public var errorDescription: String? {
        switch self {
        case .invalidAddresses: "请使用两个不同的私有 IPv4 地址，不要附加子网后缀。"
        case .invalidConfiguration: "缺少隧道配置或配置不兼容。"
        case .operationInProgress: "正在处理另一项隧道操作。"
        case .configurationInUse: "VPN 状态已变化，请检查当前连接后重试。"
        case .connectionTimedOut: "连接隧道超时。"
        case .connectionStopped: "隧道在连接完成前已停止。"
        case .packetWriteFailed: "系统无法接收隧道数据包。"
        }
    }
}
