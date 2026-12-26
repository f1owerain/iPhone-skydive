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
        case .external: "沿用当前 VPN"
        }
    }
    var explanation: String {
        switch self {
        case .rules: "ChatGPT 优先走节点。随后按订阅顺序匹配，未命中或无规则时国内直连，其余走所选节点。适用于 Wi-Fi 和蜂窝数据。"
        case .local: "只回送本机控制流量，不改变外网路由和 DNS。若需要代理才能联网，请先选择其他方式。"
        case .global: "在同一条隧道中保留本机控制，其他应用的公网 TCP、UDP 和 DNS 也会经过选中节点。局域网与部分系统流量除外。语音建议使用支持 UDP 的节点。"
        case .chat: "仅代理 Skydive 发出的 ChatGPT 账号、用量、会话协商和 HTTPS 检测请求。系统浏览器登录、WebRTC 语音媒体和其他应用仍走系统网络。"
        case .external: "保持小火箭现有连接和规则。仅尝试现有回环或本机直连，无法配对时保留原连接。"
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
    case invalid, refused, tooLarge, incompatible, storage, missing, invalidSingle
    case rejected(String, Int)

    private static func explanation(_ code: String) -> String {
        switch code {
        case "empty": "导入 E01 · 服务商返回了空内容。请确认订阅有效。"
        case "page": "导入 E02 · 收到网页或标记文档。请使用服务商给出的直接订阅链接。"
        case "providers": "导入 E03 · 只有外部节点来源，没有内嵌节点。请选择含 proxies 列表的订阅。"
        case "noProxies": "导入 E04 · 配置中没有节点列表。请检查订阅类型，或导入单节点。"
        case "tls": "导入 E05 · 配置禁用服务器名称或要求不支持的验证选项。Trojan 的跳过验证要求会自动移除。"
        case "transport": "导入 E06 · 发现不支持的 Trojan 传输方式。可使用 TCP、WebSocket 或 gRPC。"
        case "filtered": "导入 E07 · 节点未通过检查。请核对协议、地址、端口和附加选项。"
        case "encoding": "导入 E08 · 内容编码无法识别。请使用 UTF-8 或标准 Base64 订阅。"
        case "limit": "导入 E09 · 内容或展开后的列表过大。请精简订阅。"
        default: "导入 E10 · 无法解析内容。请使用标准订阅或试用单节点。"
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalid: "请粘贴完整的 HTTPS 订阅链接，不要在网址中填写用户名或密码。"
        case .refused: "订阅下载失败。请核对订阅是否过期、外网是否可用，以及订阅是否跨站跳转。"
        case .tooLarge: "订阅内容超过 2 MiB，请改用精简订阅。"
        case .incompatible: "导入 E11 · 无法读取节点检查结果。"
        case .invalidSingle: "请只粘贴一条完整的节点分享链接，例如以 trojan:// 开头的链接。"
        case .rejected(let code, let count): Self.explanation(code) + (count > 0 ? " 已跳过 \(count) 项。" : "")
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
        request.setValue(clash ? "Clash.Meta/1.19.35 Skydive/127" : "Shadowrocket/2.2.94 Skydive/127", forHTTPHeaderField: "User-Agent")
        let (stream, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SubscriptionError.refused }
        guard response.expectedContentLength <= Int64(limit) else { throw SubscriptionError.tooLarge }
        var bytes = Data()
        for try await byte in stream {
            guard bytes.count < limit else { throw SubscriptionError.tooLarge }
            bytes.append(byte)
        }
        try Task.checkCancellation()
        return try parse(bytes)
    }

    // No HTTP or pasteboard access here. Both entry points use the same allow-list.
    static func single(_ text: String) throws -> InternetNode {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let schemes = ["trojan", "ss", "vmess", "vless", "tuic", "hysteria2", "hy2"]
        guard value.utf8.count <= 12 * 1024, value.rangeOfCharacter(from: .newlines) == nil,
              let separator = value.range(of: "://"),
              schemes.contains(String(value[..<separator.lowerBound]).lowercased()),
              !value[separator.upperBound...].contains("://") else { throw SubscriptionError.invalidSingle }
        let list = try parse(Data(value.utf8))
        guard list.nodes.count == 1, list.ruleCount == 0, let node = list.nodes.first else {
            throw SubscriptionError.invalidSingle
        }
        return InternetNode(id: node.id, name: "临时单节点 · " + node.kind.uppercased(),
                            kind: node.kind, udp: node.udp, payload: node.payload)
    }

    private static func parse(_ bytes: Data) throws -> SubscriptionList {
        guard !bytes.isEmpty else { throw SubscriptionError.rejected("empty", 0) }
        guard bytes.count <= limit else { throw SubscriptionError.tooLarge }
        return try bytes.withUnsafeBytes { raw in
            guard let value = SkyProfiles(raw.baseAddress, Int32(raw.count)) else { throw SubscriptionError.incompatible }
            defer { free(value) }
            guard let result = try? JSONDecoder().decode(SubscriptionList.self, from: Data(bytes: value, count: strlen(value)))
            else { throw SubscriptionError.incompatible }
            if let failure = result.failure { throw SubscriptionError.rejected(failure, result.skipped) }
            guard !result.nodes.isEmpty, result.nodes.count <= 1500 else { throw SubscriptionError.incompatible }
            return result
        }
    }
}

@Observable @MainActor final class SubscriptionBook {
    var link = "" {
        didSet { if oldValue != link { resetCheck() } }
    }
    var clash = true
    var selected = ""
    private(set) var remember = !UserDefaults.standard.bool(forKey: "skydive.subscription.memoryOnly")
    private(set) var rules = Data("[]".utf8)
    private(set) var ruleCount = 0
    private(set) var skippedRules = 0
    var notice = ""
    private(set) var checkedID: String?
    private(set) var stage = ""
    private(set) var review = ReviewMessages()
    private(set) var unsavedBatch = false
    private var checkedAt: ContinuousClock.Instant?
    var verified: Bool {
        guard matches, let node = active, node.id == checkedID, let checkedAt else { return false }
        return checkedAt.duration(to: .now) < .seconds(90)
    }

    func resetCheck(keepBatch: Bool = false) {
        review.clear(keepBatch: keepBatch)
        checkedID = nil
        checkedAt = nil
    }
    private(set) var nodes: [InternetNode] = []
    private var savedLink = ""
    // A temporary node never replaces the saved subscription or inherits its rules.
    private(set) var singleMode = false
    private(set) var temporary: InternetNode?
    var active: InternetNode? {
        if singleMode { return temporary }
        return nodes.first { $0.id == selected }
    }
    var matches: Bool {
        if singleMode { return temporary != nil }
        return !savedLink.isEmpty && link.trimmingCharacters(in: .whitespacesAndNewlines) == savedLink
    }

    func setSingleMode(_ enabled: Bool) {
        resetCheck()
        singleMode = enabled
        temporary = nil
        notice = ""
    }

    func importSingle(_ text: String) {
        guard singleMode else { return }
        resetCheck()
        temporary = nil
        do {
            temporary = try SubscriptionImport.single(text)
            notice = "单节点格式检查通过。未连接节点，未切换 VPN。"
        } catch { notice = ((error as? SubscriptionError) ?? .incompatible).localizedDescription }
    }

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

    private func inspect(_ candidates: [InternetNode]) async throws -> LineReview {
        stage = "正在核验证书，共 \(candidates.count) 条候选线路…"
        let data = try JSONEncoder().encode(candidates.map(\.payload))
        return try await LineCheck.run(data)
    }

    private func markVerified(_ node: InternetNode) {
        checkedID = node.id
        checkedAt = .now
    }

    func update(automatic: Bool = false) async {
        guard !singleMode, let url = SubscriptionImport.url(link) else { notice = SubscriptionError.invalid.localizedDescription; return }
        stage = "正在下载订阅…"
        defer { stage = "" }
        resetCheck()
        notice = ""
        do {
            var format = clash
            let result: SubscriptionList
            var retried = false
            do {
                result = try await SubscriptionImport.load(url, clash: format)
            } catch SubscriptionError.rejected(_, _) where automatic {
                try Task.checkCancellation()
                stage = "正在识别另一种订阅格式…"
                format.toggle()
                retried = true
                result = try await SubscriptionImport.load(url, clash: format)
            }
            try Task.checkCancellation()
            guard !singleMode, url == SubscriptionImport.url(link) else { return }
            let plan = try await LineSearch.find(first: result, clash: format, selected: selected,
                automatic: automatic, allowSecond: !retried, other: {
                    guard !self.singleMode, url == SubscriptionImport.url(self.link) else { throw CancellationError() }
                    self.stage = "首轮没有通过的线路，正在用同一链接复查另一种格式…"
                    return try await SubscriptionImport.load(url, clash: !format)
                }, test: { try await self.inspect($0) })
            try Task.checkCancellation()
            guard !singleMode, url == SubscriptionImport.url(link) else { return }
            let list = plan.list
            if remember && plan.maySave {
                try LocalSecrets.save(SavedSubscription(link: url.absoluteString, node: plan.node, clash: plan.clash,
                    rules: list.rules, ruleCount: list.ruleCount, skippedRules: list.skippedRules), key: "subscription")
            }
            clash = plan.clash
            rules = list.rules
            ruleCount = list.ruleCount
            skippedRules = list.skippedRules
            link = url.absoluteString
            savedLink = link
            nodes = list.nodes
            selected = plan.node.id
            unsavedBatch = !plan.maySave
            if plan.verified { markVerified(plan.node) }
            review.batch = plan.summary
            let message = unsavedBatch ? "没有通过验证的线路。列表仅在本页保留，未覆盖已保存的订阅。" : ""
            notice = list.summary + message
        } catch {
            resetCheck()
            notice = Task.isCancelled ? "已取消，原 VPN 保持不变。" :
                ((error as? SubscriptionError) ?? .refused).localizedDescription
        }
    }

    func checkCurrent(allowOthers: Bool) async {
        guard matches, let current = active, current.kind == "trojan" else { return }
        let batch = allowOthers && !singleMode && nodes.count > 1
        resetCheck(keepBatch: true)
        if batch { review.page = "" }
        defer { stage = "" }
        do {
            let others = batch ? nodes.filter { $0.kind == "trojan" && $0.id != current.id } : []
            let candidates = Array(([current] + others).prefix(48))
            let result = try await LineSearch.inspect(candidates, test: { try await self.inspect($0) })
            guard matches, current.id == active?.id else { return }
            if batch { review.page = result.explanation }
            else { review.current = result.explanation }
            guard let i = result.verifiedIndex else { return }
            let best = candidates[i]
            if !singleMode {
                if remember { try store(best) }
                unsavedBatch = false
                selected = best.id
                notice = "已选择证书验证通过的线路。"
            }
            markVerified(best)
        } catch {
            resetCheck(keepBatch: true)
            let text = Task.isCancelled ? "检查已取消，原 VPN 保持不变。" :
                ((error as? SubscriptionError)?.localizedDescription ?? "线路检查未完成，原 VPN 保持不变。")
            if batch { review.page = text } else { review.current = text }
        }
    }

    private func store(_ node: InternetNode) throws {
        try LocalSecrets.save(SavedSubscription(link: savedLink, node: node, clash: clash,
            rules: rules, ruleCount: ruleCount, skippedRules: skippedRules), key: "subscription")
    }

    func setRemember(_ value: Bool) {
        guard !singleMode else { return }
        do {
            if !value { try LocalSecrets.delete("subscription") }
            else if !unsavedBatch, matches, let node = active { try store(node) }
            remember = value
            UserDefaults.standard.set(!value, forKey: "skydive.subscription.memoryOnly")
            notice = value ? "导入后保存在本机钥匙串。" : "已清除钥匙串中的订阅。关闭本页后需要重新导入。"
        } catch { notice = SubscriptionError.storage.localizedDescription }
    }

    func select(_ id: String) {
        guard !singleMode, matches, let choice = nodes.first(where: { $0.id == id }) else { return }
        resetCheck(keepBatch: true)
        do {
            if remember && !unsavedBatch { try store(choice) }
            selected = id
            notice = unsavedBatch ? "已临时选择，尚未验证，未更新保存的节点。" : "节点已选择。需要手动开启才能生效。"
        } catch { notice = SubscriptionError.storage.localizedDescription }
    }

    func remove() {
        resetCheck()
        do {
            try LocalSecrets.delete("subscription")
            nodes = []
            unsavedBatch = false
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
            launch.rules = singleMode ? Data("[]".utf8) : rules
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
    let update: (Bool) -> Void
    let review: () -> Void
    let useVerified: () -> Void
    let cancel: () -> Void
    @State private var confirmRemove = false
    @State private var copyLink = false
    @State private var draft = ""

    @ViewBuilder private var singleEntry: some View {
        if let node = book.temporary {
            LabeledContent("临时节点", value: node.kind.uppercased())
            Text(node.udp ? "配置允许 UDP，实际语音还需节点支持。" : "配置未启用 UDP，语音可能无法连接。")
            Button("清除临时节点", role: .destructive) { book.setSingleMode(true) }
                .disabled(!editing)
        } else {
            SecureField("粘贴一条节点分享链接", text: $draft)
                .keyboardType(.URL).textInputAutocapitalization(.never)
                .autocorrectionDisabled().privacySensitive().disabled(!editing)
            Button("在本机检查并导入") {
                guard editing else { return }
                book.importSingle(draft)
                draft = ""
            }.disabled(!editing || draft.isEmpty)
        }
        Text("请使用可信来源的分享链接。仅在本机解析，不会访问订阅网址。临时节点不覆盖已保存的订阅，规则模式使用内置规则。切回订阅或退出本页后需重新导入。")
            .font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private var subscriptionEntry: some View {
        SecureField("粘贴 HTTPS 订阅链接", text: $book.link)
            .keyboardType(.URL).textInputAutocapitalization(.never)
            .autocorrectionDisabled().privacySensitive().disabled(!editing)
        if external {
            Button("复制订阅链接，供小火箭导入") { copyLink = true }
                .disabled(!editing || SubscriptionImport.url(book.link) == nil)
            Text("在小火箭中添加订阅。此操作只复制链接，不会开启 VPN。")
        } else {
            Toggle("在此设备记住订阅和选中节点", isOn: Binding(get: { book.remember }, set: { book.setRemember($0) })).disabled(!editing)
            if !downloading {
                Button(book.matches ? "更新并优选线路" : "导入并优选线路") { update(true) }
                    .disabled(!editing || book.link.isEmpty)
                Text("Trojan 线路未通过时，会用同一订阅链接复查另一种格式。每种最多核验 48 条，找到通过的就停止。只做证书握手，不发送节点密码，不切换 VPN。")
                    .font(.footnote).foregroundStyle(.secondary)
                DisclosureGroup("手动选择格式，只导入") {
                    Picker("订阅格式", selection: $book.clash) {
                        Text("Clash").tag(true)
                        Text("小火箭").tag(false)
                    }.pickerStyle(.segmented).disabled(!editing)
                    Button("仅导入配置") { update(false) }.disabled(!editing || book.link.isEmpty)
                }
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
        Text("只导入信任的订阅。记住订阅时，链接、选中节点和规则仅保存在本机钥匙串。完整节点列表只在本页保留。不会安装证书或执行脚本。")
            .font(.footnote).foregroundStyle(.secondary)
    }

    var body: some View {
        Section(external ? "小火箭订阅" : "节点导入") {
            if !external {
                Picker("导入来源", selection: Binding(get: { book.singleMode }, set: { value in
                    draft = ""
                    book.setSingleMode(value)
                })) {
                    Text("订阅链接").tag(false)
                    Text("单节点").tag(true)
                }.pickerStyle(.segmented).disabled(!editing)
            }
            if book.singleMode && !external { singleEntry } else { subscriptionEntry }
            if downloading {
                ProgressView(book.stage.isEmpty ? "准备检查…" : book.stage)
                Button("取消检查", role: .cancel, action: cancel)
            }
            if !book.notice.isEmpty { Text(book.notice).foregroundStyle(.secondary) }
            if !external, book.matches, book.active?.kind == "trojan", !downloading {
                if !book.review.batch.isEmpty {
                    Text("整批优选").font(.headline)
                    Text(book.review.batch)
                    if book.unsavedBatch && book.review.batch.contains("域名不匹配") {
                        Text("请保留当前 VPN。连接时收到的证书无法证明对应的服务器名称，反复切换同一批节点通常无效。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !book.review.page.isEmpty {
                    Text("本页列表复查").font(.headline)
                    Text(book.review.page)
                }
                if !book.review.current.isEmpty {
                    Text("当前节点复查").font(.headline)
                    Text(book.review.current)
                }
                if book.verified {
                    Button("预览切换到规则分流") { useVerified() }.disabled(!editing)
                } else {
                    Button(book.singleMode || book.nodes.count == 1 ? "只检查当前节点" : "仅复查本页列表", action: review)
                        .disabled(!editing)
                    if !book.singleMode && book.nodes.count == 1 {
                        Text("当前只有 1 条。点上方「更新并优选线路」可检查整份订阅。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onDisappear { draft = "" }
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
