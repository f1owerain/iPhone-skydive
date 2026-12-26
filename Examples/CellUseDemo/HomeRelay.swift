// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

/// The helper listens on a single private /24. Never guess an address or scan the LAN.
struct HomeRelay: Equatable, Sendable {
    static let port: UInt16 = 17896
    static let enabledKey = "skydive.home.enabled.v1"
    static let approvalKey = "skydive.home.approvedRelay.v1"
    static let returnKey = "skydive.home.return.v1"
    let host: String

    private static func privateAddress(_ value: String) -> [UInt8]? {
        let fields = value.split(separator: ".", omittingEmptySubsequences: false)
        let b = fields.compactMap { UInt8($0) }
        guard fields.count == 4, b.count == 4, b.map({ String($0) }).joined(separator: ".") == value,
              b[3] > 0, b[3] < 255, b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1]))
                || (b[0] == 192 && b[1] == 168) else { return nil }
        return b
    }

    init?(wifi: String, server: String, port: Int) {
        guard port == Int(Self.port), let source = Self.privateAddress(wifi),
              let target = Self.privateAddress(server), source != target,
              source.prefix(3) == target.prefix(3) else { return nil }
        host = server
    }

    func permits(current: Self?, enabled: Bool, confirmed: Bool, foreground: Bool,
                 cancelled: Bool, unchangedVPN: Bool) -> Bool {
        current == self && enabled && confirmed && foreground && !cancelled && unchangedVPN
    }
}

#if SKYDIVE_EMBEDDED_VPN && os(iOS)
import CFNetwork
import CryptoKit
import Darwin
import Network

extension HomeRelay {
    var token: String {
        Data(SHA256.hash(data: Data("home-v1|\(host)|\(Self.port)".utf8))).base64EncodedString()
    }

    private static func wifiIPv4() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let item = entry.pointee
            guard String(cString: item.ifa_name) == "en0", item.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = item.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            return withUnsafeBytes(of: ip) { $0.map { String($0) }.joined(separator: ".") }
        }
        return nil
    }

    static func current() -> Self? {
        guard let wifi = wifiIPv4(), let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue()
        else { return nil }
        // A VPN can supply its own global proxy. Prefer an explicit Wi-Fi proxy if exposed.
        let system = settings as NSDictionary
        let scoped = (system["__SCOPED__"] as? NSDictionary)?["en0"] as? NSDictionary
        for record in [scoped, system].compactMap({ $0 }) {
            if (record["HTTPEnable"] as? NSNumber)?.boolValue == true,
               let host = record["HTTPProxy"] as? String, let port = record["HTTPPort"] as? NSNumber,
               let relay = HomeRelay(wifi: wifi, server: host, port: port.intValue) { return relay }
        }
        for scheme in ["https", "http"] {
            guard let url = URL(string: scheme + "://chatgpt.com/") else { continue }
            let results = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as NSArray
            guard let item = results.firstObject as? NSDictionary,
                  let kind = item[kCFProxyTypeKey as String] as? String,
                  kind == (kCFProxyTypeHTTP as String) || kind == (kCFProxyTypeHTTPS as String),
                  let host = item[kCFProxyHostNameKey as String] as? String,
                  let number = item[kCFProxyPortNumberKey as String] as? NSNumber,
                  let relay = HomeRelay(wifi: wifi, server: host, port: number.intValue) else { continue }
            return relay
        }
        return nil
    }

    // No credentials, cookies, direct fallback or cellular fallback during the relay preflight.
    func preflight() async throws {
        try Task.checkCancellation()
        guard let port = NWEndpoint.Port(rawValue: Self.port) else { throw HomeLinkFailure.proxy }
        let configuration = URLSessionConfiguration.ephemeral
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
        var proxy = ProxyConfiguration(httpCONNECTProxy: endpoint)
        proxy.allowFailover = false
        configuration.proxyConfigurations = [proxy]
        configuration.allowsCellularAccess = false
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 7
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://chatgpt.com/")!)
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard response is HTTPURLResponse, response.url?.scheme == "https",
                  response.url?.host?.lowercased() == "chatgpt.com" else { throw HomeLinkFailure.proxy }
        } catch {
            try Task.checkCancellation()
            throw HomeLinkFailure.proxy
        }
    }
}
#endif
