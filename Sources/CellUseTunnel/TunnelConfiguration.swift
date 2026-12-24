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

    // The standard peer must never overlap a route excluded for direct LAN access.
    // Partition 10/8 along its bits, keeping only the sibling of each path to the peer.
    package static let privateTenExclusions: [(String, String)] = {
        func dotted(_ address: UInt32) -> String {
            [24, 16, 8, 0].map { String((address >> $0) & 255) }.joined(separator: ".")
        }
        let peer = octets(standard.deviceAddress)!.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return (0..<24).map { bit in
            let mask = UInt32.max << bit
            return (dotted((peer ^ (1 << bit)) & mask), dotted(mask))
        }
    }()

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

/// Only the non-secret mode is persisted by NetworkExtension. Outbound
/// credentials travel once from the host to its own provider at manual start.
public enum TunnelScope: String, Sendable, CaseIterable {
    case local, rules, global, chat
}

public struct InternetPolicy: Codable, Equatable, Sendable {
    public enum LAN: String, Codable, CaseIterable, Sendable { case direct, proxy, block }
    public enum DNS: String, Codable, CaseIterable, Sendable { case cloudflare, quad9, system }
    public enum IPv6: String, Codable, CaseIterable, Sendable { case proxy, block, system }
    public var lan: LAN = .direct
    public var dns: DNS = .cloudflare
    public var ipv6: IPv6 = .proxy
    public var udp = true
    public var resetOnChange = true
    public init() {}
    public var flags: Int32 {
        (lan == .proxy ? 1 : 0) | (udp ? 2 : 0) | (ipv6 == .proxy ? 4 : 0)
    }
}

public struct TunnelLaunch: Sendable {
    public var policy = InternetPolicy()
    public var rules = Data()
    public let scope: TunnelScope
    public let node: Data
    public let port: UInt16
    public let credential: String
    public static let local = TunnelLaunch()

    private init() {
        scope = .local
        node = Data()
        port = 0
        credential = ""
    }

    public init(scope: TunnelScope, node: Data, port: UInt16 = 0, credential: String = "") throws {
        guard scope != .local, !node.isEmpty, node.count <= 12288,
              scope == .chat ? (port >= 49152 && credential.utf8.count == 36 && UUID(uuidString: credential) != nil)
                             : (port == 0 && credential.isEmpty)
        else { throw TunnelError.invalidConfiguration }
        self.scope = scope
        self.node = node
        self.port = port
        self.credential = credential
    }

    package var options: [String: NSObject] {
        ["skydive.rules": rules as NSData, "skydive.node": node as NSData, "skydive.port": NSNumber(value: port),
         "skydive.policy": ((try? JSONEncoder().encode(policy)) ?? Data()) as NSData,
         "skydive.credential": credential as NSString, "skydive.mode": scope.rawValue as NSString]
    }

    package static func read(values: [String: Any]?, options: [String: NSObject]?) throws -> Self {
        guard let scope = TunnelScope(rawValue: values?["skydive.mode"] as? String ?? "local") else {
            throw TunnelError.invalidConfiguration
        }
        if scope == .local {
            guard options?["skydive.node"] == nil else { throw TunnelError.invalidConfiguration }
            return .local
        }
        guard options?["skydive.mode"] as? String == scope.rawValue,
              let node = options?["skydive.node"] as? Data,
              let number = options?["skydive.port"] as? NSNumber,
              let port = UInt16(exactly: number.intValue),
              let secret = options?["skydive.credential"] as? String else {
            throw TunnelError.invalidConfiguration
        }
        guard let data = options?["skydive.policy"] as? Data, data.count <= 1024,
              let policy = try? JSONDecoder().decode(InternetPolicy.self, from: data)
        else { throw TunnelError.invalidConfiguration }
        var launch = try Self(scope: scope, node: node, port: port, credential: secret)
        guard let rules = options?["skydive.rules"] as? Data,
              scope == .rules ? (2...131072).contains(rules.count) : rules.isEmpty
        else { throw TunnelError.invalidConfiguration }
        launch.rules = rules
        launch.policy = policy
        return launch
    }
}
