// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
#if SKYDIVE_EMBEDDED_VPN
import CellUseTunnel
import Foundation
import Network
import Observation
import Security
import SwiftUI
import UIKit

enum InternetChoice: String, CaseIterable, Identifiable {
    case rules, local, chat, external, global
    var id: String { rawValue }
    var needsNode: Bool { self == .rules || self == .global || self == .chat }
    var label: String {
        switch self {
        case .rules: "规则分流 TUN + 本机控制"
        case .local: "仅本机控制"
        case .global: "本机控制 + 全局代理"
        case .chat: "本机控制 + Skydive 请求"
        case .external: "外网交给小火箭"
        }
    }
    var explanation: String {
        switch self {
        case .rules: "ChatGPT 优先走节点。随后按订阅顺序匹配，未命中或无规则时国内直连，其余走所选节点。适用于 Wi-Fi 和蜂窝数据。"
        case .local: "只回送本机控制流量，不改变外网路由和 DNS。若需要代理才能联网，请先选择其他方式。"
        case .global: "在同一条隧道中保留本机控制，其他应用的公网 TCP、UDP 和 DNS 也会经过选中节点。局域网与部分系统流量除外。语音建议使用支持 UDP 的节点。"
        case .chat: "仅代理 Skydive 发出的 ChatGPT 账号、用量、会话协商和 HTTPS 检测请求。系统浏览器登录、WebRTC 语音媒体和其他应用仍走系统网络。"
        case .external: "小火箭自行管理订阅。可以先复制链接，再在小火箭内导入。切换后，Skydive 尝试现有 VPN 的回环或本机直连。两条设备 VPN 可能互相替换。"
        }
    }
    var warning: String {
        switch self {
        case .rules, .global: "可能断开小火箭。此设备上的应用将使用所选 TUN 策略。请只使用信任的订阅。隧道断开后系统可能恢复直连。"
        case .chat: "可能断开小火箭。仅 Skydive 的 ChatGPT 接口请求经过节点，浏览器和语音媒体仍走系统网络。"
        default: "可能断开小火箭。仅启用本机回环，不代理外网。"
        }
    }
    init(scope: TunnelScope) {
        switch scope {
        case .rules: self = .rules
        case .local: self = .local
        case .global: self = .global
        case .chat: self = .chat
        }
    }
}

struct InternetNode: Codable, Sendable, Identifiable {
    let id: String
    let name: String
    let kind: String
    let udp: Bool
    let payload: Data
}

struct SubscriptionList: Codable, Sendable {
    let nodes: [InternetNode]
    let skipped: Int
    let rules: Data
    let ruleCount: Int
    let skippedRules: Int
}

private struct SavedSubscription: Codable {
    let link: String
    let node: InternetNode
    let clash: Bool
    let rules: Data
    let ruleCount: Int
    let skippedRules: Int
}

private enum LocalSecrets {
    static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Skydive") + ".node.v1",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    static func load<T: Decodable>(_ key: String) throws -> T? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw SubscriptionError.storage }
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func save(_ item: some Encodable, key: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(item),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var q = query(key)
        var status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            q.merge(attributes, uniquingKeysWith: { _, new in new })
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SubscriptionError.storage }
    }

    static func delete(_ key: String) throws {
        let result = SecItemDelete(query(key) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw SubscriptionError.storage }
    }
}

private enum SubscriptionError: Error, LocalizedError {
    case invalid, refused, tooLarge, incompatible, storage, missing
    var errorDescription: String? {
        switch self {
        case .invalid: "请粘贴完整的 HTTPS 订阅链接，不要在网址中填写用户名或密码。"
        case .refused: "订阅下载失败。请核对订阅是否过期、外网是否可用，以及订阅是否跨站跳转。"
        case .tooLarge: "订阅内容超过 2 MiB，请改用精简订阅。"
        case .incompatible: "没有找到可用节点。请使用 Clash 的 proxies 列表或小火箭常见节点订阅。不会执行脚本或关闭证书验证。"
        case .storage: "无法访问本机钥匙串。请解锁手机并检查应用签名。"
        case .missing: "请先导入订阅并选定节点。"
        }
    }
}

/// Only the app's own URLSession instances are changed. No system proxy settings,
/// custom trust roots, decryption or background VPN startup.
@MainActor enum ChatHTTP {
    private struct Ticket: Codable {
        let port: UInt16
        let password: String
    }
    private static let key = "scopedHTTP"
    private static var cached: URLSession?
    private static let enabled = "skydive.scoped.pending"

    static func arm(_ launch: TunnelLaunch) throws {
        guard launch.scope == .chat else { return }
        try LocalSecrets.save(Ticket(port: launch.port, password: launch.credential), key: key)
        UserDefaults.standard.set(true, forKey: enabled)
        reset()
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: enabled)
        try? LocalSecrets.delete(key)
        reset()
    }

    static func reset() {
        cached?.invalidateAndCancel()
        cached = nil
    }

    static func configure(_ configuration: URLSessionConfiguration) {
        guard UserDefaults.standard.bool(forKey: enabled) else { return }
        let ticket: Ticket? = try? LocalSecrets.load(key)
        // Fail closed while an active scoped session has no readable credentials.
        let port = NWEndpoint.Port(rawValue: ticket?.port ?? 1)!
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        proxy.allowFailover = false
        proxy.applyCredential(username: "skydive", password: ticket?.password ?? UUID().uuidString)
        configuration.proxyConfigurations = [proxy]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
    }

    static func session(_ direct: URLSession) -> URLSession {
        guard UserDefaults.standard.bool(forKey: enabled) else { return direct }
        if let cached { return cached }
        let config = URLSessionConfiguration.ephemeral
        configure(config)
        let value = URLSession(configuration: config)
        cached = value
        return value
    }
}

enum SubscriptionImport {
    static let limit = 2 * 1024 * 1024
    static func url(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 4096, let u = URL(string: trimmed, encodingInvalidCharacters: false),
              u.scheme?.lowercased() == "https", u.user == nil, u.password == nil,
              let host = u.host(), !host.isEmpty, u.fragment == nil else { return nil }
        return u
    }

    private final class SameOrigin: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let root = task.originalRequest?.url, let next = request.url,
                  next.scheme?.lowercased() == "https", next.user == nil, next.password == nil,
                  root.host()?.lowercased() == next.host()?.lowercased(), (root.port ?? 443) == (next.port ?? 443)
            else { completionHandler(nil); return }
            completionHandler(request)
        }
    }

    static func load(_ url: URL, clash: Bool) async throws -> SubscriptionList {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = true
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 14
        config.timeoutIntervalForResource = 22
        let session = URLSession(configuration: config, delegate: SameOrigin(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue(clash ? "Clash.Meta/1.19.35 Skydive/123" : "Shadowrocket/2.2.94 Skydive/123", forHTTPHeaderField: "User-Agent")
        let (stream, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SubscriptionError.refused }
        guard response.expectedContentLength <= Int64(limit) else { throw SubscriptionError.tooLarge }
        var bytes = Data()
        for try await byte in stream {
            guard bytes.count < limit else { throw SubscriptionError.tooLarge }
            bytes.append(byte)
        }
        try Task.checkCancellation()
        return try bytes.withUnsafeBytes { raw in
            guard let value = SkyProfiles(raw.baseAddress, Int32(raw.count)) else { throw SubscriptionError.incompatible }
            defer { free(value) }
            let result = try JSONDecoder().decode(SubscriptionList.self, from: Data(bytes: value, count: strlen(value)))
            guard !result.nodes.isEmpty, result.nodes.count <= 1500 else { throw SubscriptionError.incompatible }
            return result
        }
    }
}

@Observable @MainActor final class SubscriptionBook {
    var link = ""
    var clash = true
    var selected = ""
    private(set) var remember = !UserDefaults.standard.bool(forKey: "skydive.subscription.memoryOnly")
    private(set) var rules = Data("[]".utf8)
    private(set) var ruleCount = 0
    private(set) var skippedRules = 0
    var notice = ""
    private(set) var nodes: [InternetNode] = []
    private var savedLink = ""
    var active: InternetNode? { nodes.first { $0.id == selected } }
    var matches: Bool { !savedLink.isEmpty && link.trimmingCharacters(in: .whitespacesAndNewlines) == savedLink }

    init() {
        do {
            if let saved: SavedSubscription = try LocalSecrets.load("subscription") {
                clash = saved.clash
                rules = saved.rules
                ruleCount = saved.ruleCount
                skippedRules = saved.skippedRules
                link = saved.link
                savedLink = saved.link
                nodes = [saved.node]
                selected = saved.node.id
                notice = "已载入上次选中的节点。更新订阅后可选择其他节点。"
            }
        } catch { notice = SubscriptionError.storage.localizedDescription }
    }

    func update() async {
        guard let url = SubscriptionImport.url(link) else { notice = SubscriptionError.invalid.localizedDescription; return }
        do {
            let result = try await SubscriptionImport.load(url, clash: clash)
            try Task.checkCancellation()
            guard url == SubscriptionImport.url(link) else { return }
            let choice = result.nodes.first { $0.id == selected } ?? result.nodes[0]
            if remember {
                try LocalSecrets.save(SavedSubscription(link: url.absoluteString, node: choice, clash: clash,
                    rules: result.rules, ruleCount: result.ruleCount, skippedRules: result.skippedRules), key: "subscription")
            }
            rules = result.rules
            ruleCount = result.ruleCount
            skippedRules = result.skippedRules
            link = url.absoluteString
            savedLink = link
            nodes = result.nodes
            selected = choice.id
            notice = "已导入 \(nodes.count) 个节点，跳过 \(result.skipped) 个不支持、无效或重复项。请选择节点后再启动。"
        } catch {
            notice = Task.isCancelled ? "已取消下载。" :
                ((error as? SubscriptionError) ?? .refused).localizedDescription
        }
    }

    private func store(_ node: InternetNode) throws {
        try LocalSecrets.save(SavedSubscription(link: savedLink, node: node, clash: clash,
            rules: rules, ruleCount: ruleCount, skippedRules: skippedRules), key: "subscription")
    }

    func setRemember(_ value: Bool) {
        do {
            if !value { try LocalSecrets.delete("subscription") }
            else if let node = active { try store(node) }
            remember = value
            UserDefaults.standard.set(!value, forKey: "skydive.subscription.memoryOnly")
            notice = value ? "导入后保存在本机钥匙串。" : "已清除钥匙串中的订阅。关闭本页后需要重新导入。"
        } catch { notice = SubscriptionError.storage.localizedDescription }
    }

    func select(_ id: String) {
        guard matches, let choice = nodes.first(where: { $0.id == id }) else { return }
        do {
            if remember { try store(choice) }
            selected = id
            notice = "节点已选择。需要手动开启才能生效。"
        } catch { notice = SubscriptionError.storage.localizedDescription }
    }

    func remove() {
        do {
            try LocalSecrets.delete("subscription")
            nodes = []
            rules = Data("[]".utf8)
            ruleCount = 0
            skippedRules = 0
            selected = ""
            savedLink = ""
            link = ""
            notice = "已移除本机保存的订阅和节点。"
        } catch { notice = SubscriptionError.storage.localizedDescription }
    }

    func launch(_ choice: InternetChoice) throws -> TunnelLaunch {
        if choice == .local { return .local }
        guard matches, let node = active else { throw SubscriptionError.missing }
        switch choice {
        case .rules:
            var launch = try TunnelLaunch(scope: .rules, node: node.payload)
            launch.rules = rules
            return launch
        case .global: return try TunnelLaunch(scope: .global, node: node.payload)
        case .chat: return try TunnelLaunch(scope: .chat, node: node.payload,
                     port: UInt16.random(in: 49152...65535), credential: UUID().uuidString)
        default: throw SubscriptionError.missing
        }
    }
}

struct SubscriptionSection: View {
    @Bindable var book: SubscriptionBook
    let external: Bool
    let editing: Bool
    let downloading: Bool
    let update: () -> Void
    let cancel: () -> Void
    @State private var confirmRemove = false
    @State private var copyLink = false

    var body: some View {
        Section(external ? "小火箭订阅" : "我的订阅") {
            SecureField("粘贴 HTTPS 订阅链接", text: $book.link)
                .keyboardType(.URL).textInputAutocapitalization(.never)
                .autocorrectionDisabled().privacySensitive().disabled(!editing)
            if external {
                Button("复制订阅链接，供小火箭导入") { copyLink = true }
                    .disabled(!editing || SubscriptionImport.url(book.link) == nil)
                Text("在小火箭中添加订阅。此操作只复制链接，不会开启 VPN。")
            } else {
                Picker("订阅格式", selection: $book.clash) {
                    Text("Clash").tag(true)
                    Text("小火箭").tag(false)
                }.pickerStyle(.segmented).disabled(!editing)
                Toggle("在此设备记住订阅和选中节点", isOn: Binding(get: { book.remember }, set: { book.setRemember($0) })).disabled(!editing)
                if downloading {
                    ProgressView("正在下载并检查节点…")
                    Button("取消导入", role: .cancel, action: cancel)
                } else {
                    Button(book.matches ? "更新订阅" : "导入订阅", action: update)
                        .disabled(!editing || book.link.isEmpty)
                }
                if !book.nodes.isEmpty && book.matches {
                    Picker("当前节点", selection: Binding(get: { book.selected }, set: { book.select($0) })) {
                        ForEach(book.nodes) { node in
                            Text("\(node.name) · \(node.kind.uppercased())").tag(node.id)
                        }
                    }.pickerStyle(.navigationLink).disabled(!editing).privacySensitive()
                    LabeledContent("订阅规则", value: "采用 \(book.ruleCount) 条，跳过 \(book.skippedRules) 条")
                    Text("规则模式按顺序处理域名、IP 段、端口等常用规则。支持直连和拒绝，代理组统一使用当前节点。远程规则集与脚本会跳过。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let node = book.active {
                        Text(node.udp ? "配置允许 UDP，实时语音还需节点线路支持。" : "该配置未开启 UDP，语音和部分实时服务可能无法连接。")
                    }
                }
                if !book.nodes.isEmpty {
                    Button("移除订阅及已保存节点", role: .destructive) { confirmRemove = true }.disabled(!editing)
                }
            }
            if !book.notice.isEmpty { Text(book.notice).foregroundStyle(.secondary) }
            Text("只导入信任的订阅。记住订阅时，链接、选中节点和规则仅保存在本机钥匙串。完整节点列表只在本页保留。不会安装证书或执行脚本。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .confirmationDialog("移除本机保存的订阅和节点？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("确认移除", role: .destructive) { if editing { book.remove() } }
        }
        .confirmationDialog("复制后，其他应用可能读取此订阅链接。剪贴板将在 60 秒后过期。", isPresented: $copyLink, titleVisibility: .visible) {
            Button("仅复制到此设备") {
                guard editing, let url = SubscriptionImport.url(book.link) else { return }
                UIPasteboard.general.setItems([["public.utf8-plain-text": url.absoluteString]],
                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
                book.notice = "已复制。请在小火箭中添加订阅。"
            }
        }
    }
}
#endif
