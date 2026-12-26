// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import CellUseTunnel
import NetworkExtension
import SwiftUI
import UIKit

extension LocalRouteProbe {
    var label: String {
        switch self {
        case .udp: "UDP 回环通过"
        case .tcp: "TCP 回环通过"
        case .noEcho: "未收到有效回环"
        case .noPath: "未发现对应的 VPN 路径"
        }
    }
    var verified: Bool { self == .udp || self == .tcp }
}

extension ChatGPTReachability.Result {
    var label: String {
        switch self {
        case .reachable: "HTTPS 可达"
        case .unreachable: "两次连接失败"
        case .unknown: "暂时无法判断"
        }
    }
}

/// Both explicit entry points share these operations. A foreground refresh
/// only reads state and cannot grant access or start a tunnel.
@MainActor
enum VPNOperations {
    #if SKYDIVE_EMBEDDED_VPN
    static func start(model: ProbeModel, launch: TunnelLaunch,
                      eligible: @MainActor () -> Bool) async throws {
        guard eligible() else { throw TunnelError.configurationInUse }
        try ChatHTTP.arm(launch)
        do {
            try await model.embeddedVPN.connect(displayName: "Skydive 本机连接", launch: launch,
                reuseSavedLocal: launch.scope == .local,
                eligible: { eligible() }, confirmSwitch: { eligible() })
        } catch {
            if launch.scope == .chat { ChatHTTP.clear() }
            throw error
        }
        if launch.scope != .chat { ChatHTTP.clear() }
    }
    #endif

    static func returnToProxy(model: ProbeModel, context: VPNChangeContext) async throws {
        try await model.localConnection.openInternetProxy(afterConfirmation: context)
    }
}

@MainActor
struct LocalVPNView: View {
    let model: ProbeModel
    let allowSetup: Bool
    @Environment(\.scenePhase) private var phase
    @State private var pending: Request?
    @State private var operation: Task<Void, Never>?
    @State private var refresh = 0
    @State private var checking = false
    @State private var echo: LocalRouteProbe?
    @State private var path = CellularStartup.Path.unknown
    @State private var message = ""
    @State private var setup = false
    @State private var trustSetup = false
    @AppStorage("skydive.deviceTrust.enrolled") private var dedicated = false
    @State private var filesReady: Bool?
    @State private var downloading = false
    #if SKYDIVE_EMBEDDED_VPN
    @State private var ownStatus: NEVPNStatus?
    @State private var book = SubscriptionBook()
    @State private var importing = false
    @State private var checkNodes = false
    @AppStorage("skydive.lastManualResult") private var lastResult = ""
    @State private var recordStart = false
    @AppStorage("skydive.internet.choice") private var choice: InternetChoice = .local
    @AppStorage(HomeRelay.enabledKey) private var homeEnabled = true
    @AppStorage(HomeRelay.approvalKey) private var approvedRelay = ""
    @AppStorage("skydive.internet.lan") private var lan: InternetPolicy.LAN = .direct
    @AppStorage("skydive.internet.dns") private var dns: InternetPolicy.DNS = .cloudflare
    @AppStorage("skydive.internet.ipv6") private var ipv6: InternetPolicy.IPv6 = .proxy
    @AppStorage("skydive.internet.udp") private var udp = true
    @AppStorage("skydive.internet.paths") private var resetOnChange = true
    @AppStorage("skydive.internet.importRules") private var importRules = true
    #endif

    // This is intentionally transient. Reopening settings never grants a switch.
    @State private var manualSwitch = false

    private enum Action {
        case internet, stop
        #if SKYDIVE_EMBEDDED_VPN
        case start
        #endif

        var title: String {
            switch self {
            case .internet: "切回小火箭"
            #if SKYDIVE_EMBEDDED_VPN
            case .start: "启动内置 VPN"
            #endif
            case .stop: "停止内置 VPN"
            }
        }

        var warning: String {
            switch self {
            case .internet: "将请求小火箭连接外网代理，当前本机 VPN 可能断开。手机控制需要重新验证。"
            #if SKYDIVE_EMBEDDED_VPN
            case .start: "启动前请核对所选模式。"
            #endif
            case .stop: "只停止这个版本的 Skydive 本机 VPN。需要代理时，请再手动切回小火箭。"
            }
        }
    }

    private struct Request: Identifiable {
        let id = UUID()
        let action: Action
        let context: VPNChangeContext
        let launch: TunnelLaunch
        let warning: String
    }

    private var idle: Bool { operation == nil && !checking && phase == .active && !setup && !trustSetup }
    private var standardPeer: Bool { model.vpnPeer == TunnelConfiguration.standard.deviceAddress }

    private func request(_ action: Action) {
        guard (manualSwitch || action == .stop), idle, model.canEditPeer, pending == nil else { return }
        do {
            let context = try ShadowrocketConnection.switchContext()
            var launch = TunnelLaunch.local
            var warning = action.warning
            #if SKYDIVE_EMBEDDED_VPN
            if action == .start {
                guard editable, standardPeer, choice != .external else { return }
                if choice.needsNode && !book.matches {
                    message = "请先导入当前订阅或单节点。原 VPN 保持不变。"
                    return
                }
                if choice.needsNode && book.active?.kind == "trojan" && !book.verified {
                    validateCurrent(preview: true)
                    return
                }
                do { launch = try book.launch(choice) }
                catch { message = error.localizedDescription; return }
                launch.policy.lan = lan
                launch.policy.ipv6 = ipv6
                launch.policy.udp = udp
                launch.policy.dns = dns
                launch.policy.resetOnChange = resetOnChange
                if choice == .rules && !importRules { launch.rules = Data("[]".utf8) }
                warning = choice.label + "\n" + choice.warning
                if choice.needsNode { warning += "\n节点 · " + (book.active?.name ?? "") }
                if choice == .rules {
                    warning += "\n采用 \(importRules && !book.singleMode ? book.ruleCount : 0) 条订阅规则，未匹配时国内直连，其余走节点。"
                }
                if choice == .rules || choice == .global {
                    if lan == .proxy { warning += "\n注意，私网目标也会发给节点。" }
                    if ipv6 == .system || dns == .system { warning += "\n系统 DNS 或 IPv6 可能绕过节点。" }
                }
            }
            #endif
            pending = Request(action: action, context: context, launch: launch, warning: warning)
        } catch {
            message = "无法确认当前 VPN 路径。请稍后重新检查。"
        }
    }

    private func perform(_ request: Request) {
        guard (manualSwitch || request.action == .stop), idle, model.canEditPeer else { return }
        message = ""
        operation = Task { @MainActor in
            defer {
                operation = nil
                refresh += 1
            }
            do {
                try Task.checkCancellation()
                guard request.context.stillValid else { throw TunnelError.configurationInUse }
                try await model.beginVPNChange()
                defer { model.endVPNChange() }
                @MainActor func eligible() -> Bool {
                    !Task.isCancelled && UIApplication.shared.applicationState == .active &&
                        !model.backgrounded && !model.hasSession && request.context.stillValid
                }
                guard eligible() else { throw TunnelError.configurationInUse }
                switch request.action {
                case .internet:
                    try await VPNOperations.returnToProxy(model: model, context: request.context)
                    message = "已请求打开小火箭。请确认连接状态，再查看下方的 HTTPS 检测。"
                #if !SKYDIVE_EMBEDDED_VPN
                case .stop: return
                #else
                case .start:
                    guard standardPeer else { throw TunnelError.invalidConfiguration }
                    if choice.needsNode && book.active?.kind == "trojan" && !book.verified {
                        message = "线路检查已过期。请重新检查，当前 VPN 保持不变。"
                        return
                    }
                    recordStart = false
                    saveResult("已确认启动，等待系统返回。")
                    try await VPNOperations.start(model: model, launch: request.launch, eligible: { eligible() })
                    recordStart = true
                    saveResult(model.embeddedVPN.usingExistingRoute ? "已保留原回环。" : "内置 VPN 已连接，正在复查。")
                    message = model.embeddedVPN.usingExistingRoute
                        ? "发现可复用的回环，已保留原 VPN。"
                        : "内置 VPN 已连接。仍需检验回环、原生配对和画面。"
                case .stop:
                    recordStart = false
                    _ = try await model.embeddedVPN.refreshOwnStatus()
                    guard eligible() else { throw TunnelError.configurationInUse }
                    try model.embeddedVPN.stopOwnProfile()
                    ChatHTTP.clear()
                    message = "已请求停止内置 VPN。"
                #endif
                }
                try await Task.sleep(for: .milliseconds(400))
            } catch is CancellationError {
                message = "操作已取消。请核对系统 VPN 状态。"
            } catch let error as TunnelError {
                message = error.localizedDescription
                #if SKYDIVE_EMBEDDED_VPN
                if request.action == .start { saveResult("内置 VPN 启动未完成，请检查手机控制路径。") }
                #endif
            } catch {
                #if SKYDIVE_EMBEDDED_VPN
                if request.action == .start { saveResult("系统无法启动内置 VPN。") }
                message = request.action == .internet ? "请手动打开小火箭。" :
                    "系统未完成 VPN 操作。请检查是否批准配置，以及主应用和扩展的网络扩展签名权限。"
                #else
                message = "请手动打开小火箭并确认连接。"
                #endif
            }
        }
    }

    private func prepareFiles() {
        guard idle, model.canEditPeer, pending == nil, filesReady == false else { return }
        downloading = true
        message = ""
        operation = Task { @MainActor in
            defer {
                downloading = false
                operation = nil
                refresh += 1
            }
            do {
                try Task.checkCancellation()
                try await DDIPrefetch.fetch()
                try Task.checkCancellation()
                filesReady = await DDIPrefetch.isCached()
                message = filesReady == true ? "文件已校验。请按需手动切换 VPN。" : "缓存不完整，请重新下载。"
            } catch {
                message = Task.isCancelled ? "下载已取消。已校验的文件可以复用。" :
                    "下载或校验失败。请检查外网后重试，或稍后在手机设置中准备。"
            }
        }
    }

    private func inspect() async {
        guard phase == .active, operation == nil, !setup else { return }
        checking = true
        echo = nil
        defer { checking = false }
        async let interfaces = CellularStartup.Path.sample()
        async let cached = DDIPrefetch.isCached()
        #if SKYDIVE_EMBEDDED_VPN
        let status = try? await model.embeddedVPN.refreshOwnStatus()
        guard !Task.isCancelled else { return }
        ownStatus = status
        if status == .disconnected || status == .invalid { ChatHTTP.clear() }
        #endif
        model.checkVPNReachability()
        let peer = model.vpnPeer
        let result = await ShadowrocketConnection.inspectRoute(peer: peer)
        let available = await interfaces
        let prepared = await cached
        guard !Task.isCancelled, phase == .active, peer == model.vpnPeer else { return }
        filesReady = prepared
        path = available
        echo = result
        #if SKYDIVE_EMBEDDED_VPN
        completeRecord()
        #endif
    }

    #if SKYDIVE_EMBEDDED_VPN
    private var editable: Bool {
        idle && model.canEditPeer && (ownStatus == .invalid || ownStatus == .disconnected)
    }

    private func saveResult(_ result: String) {
        lastResult = Date.now.formatted(date: .omitted, time: .shortened) + " · " + result
    }

    private func completeRecord() {
        guard recordStart, let echo, !model.checkingVPN, operation == nil, phase == .active else { return }
        recordStart = false
        saveResult("内置 VPN " + ownLabel + " · " + echo.label + " · ChatGPT " + model.chatGPTReachability.label)
        SupportTrace.log(.vpn, "手动启动后复查", .info, [.ready: echo.verified ? 1 : 0, .accepted: model.chatGPTReachability == .reachable ? 1 : 0])
    }

    private func updateBook(_ automatic: Bool) {
        guard editable, pending == nil else { return }
        message = ""
        importing = true
        operation = Task { @MainActor in
            defer { operation = nil; importing = false }
            await book.update(automatic: automatic)
        }
    }

    private func validateCurrent(preview: Bool) {
        guard editable, pending == nil else { return }
        message = ""
        importing = true
        operation = Task { @MainActor in
            await book.checkCurrent(allowOthers: !preview)
            operation = nil
            importing = false
            guard !Task.isCancelled, editable else { return }
            if preview && book.verified { request(.start) }
        }
    }

    // A separate, explicit tap previews the normal foreground confirmation.
    private func previewRules() {
        guard editable, standardPeer, pending == nil else { return }
        guard book.verified else { validateCurrent(preview: false); return }
        manualSwitch = true
        choice = .rules
        request(.start)
    }

    private var nodeImport: some View {
        SubscriptionSection(book: book, external: false, editing: editable,
            downloading: importing, update: updateBook, review: { validateCurrent(preview: false) },
            useVerified: previewRules, cancel: { operation?.cancel() })
    }

    @ViewBuilder
    private var modes: some View {
        Section("内置 VPN 和外网") {
            Picker("使用方式", selection: $choice) {
                ForEach(InternetChoice.allCases) { option in Text(option.label).tag(option) }
            }.pickerStyle(.navigationLink).disabled(!editable)
            if choice == .rules && (!importRules || book.singleMode) {
                Text("ChatGPT 优先走节点。使用内置国内域名和 IP 表，国内直连，其他走所选节点。")
            } else { Text(choice.explanation) }
            if ownStatus == .connected, let scope = model.embeddedVPN.configuredScope {
                Text("当前模式 · " + InternetChoice(scope: scope).label + "。请先停止内置 VPN 再更改。")
            }
        }
        if choice != .local && choice != .external {
            nodeImport
        }
        if choice == .rules || choice == .global {
            Section("虚拟网卡（TUN）") {
                if choice == .rules && !book.singleMode {
                    Toggle("优先使用订阅规则", isOn: $importRules)
                    Text("IP 归属和域名表均为离线估计。加密 DNS、隐藏域名或共用 IP 可能影响匹配。")
                }
                DisclosureGroup("高级分流选项") {
                    Picker("局域网", selection: $lan) {
                        Text("直连").tag(InternetPolicy.LAN.direct)
                        Text("阻止").tag(InternetPolicy.LAN.block)
                        Text("走节点").tag(InternetPolicy.LAN.proxy)
                    }
                    Text("直连便于访问打印机和家中设备。阻止可减少私网访问。走节点可访问远端私网，但节点会看到目标地址。配对和控制回环始终留在本机。")
                    Picker("DNS", selection: $dns) {
                        Text("经节点到 Cloudflare").tag(InternetPolicy.DNS.cloudflare)
                        Text("经节点到 Quad9").tag(InternetPolicy.DNS.quad9)
                        Text("沿用系统设置").tag(InternetPolicy.DNS.system)
                    }
                    Text("经节点解析有助于域名分流。系统解析更适合内部域名，查询可能通过本地网络。")
                    Picker("IPv6", selection: $ipv6) {
                        Text("跟随 TUN").tag(InternetPolicy.IPv6.proxy)
                        Text("阻止").tag(InternetPolicy.IPv6.block)
                        Text("交给系统").tag(InternetPolicy.IPv6.system)
                    }
                    Text("交给系统可能绕过规则。阻止可能影响仅有 IPv6 的服务。")
                    Toggle("转发 UDP", isOn: $udp)
                    Text("实时语音建议开启。关闭会阻止隧道内除 DNS 外的 UDP，部分服务可能无法使用。")
                    Toggle("换网后重建外网连接", isOn: $resetOnChange)
                    Text("切换 Wi-Fi 和蜂窝数据时清理旧连接。关闭可保留原连接，但失效连接可能要等超时。")
                }
            }.disabled(!editable)
        }
    }

    private var ownLabel: String {
        switch ownStatus {
        case .connected: "已连接"
        case .connecting, .reasserting: "正在连接"
        case .disconnecting: "正在断开"
        case .disconnected: "已断开"
        case .invalid: "尚未配置"
        default: checking ? "正在检查…" : "读取失败，请检查签名"
        }
    }
    #endif

    private var localSection: some View {
        Section("手机控制路径") {
            #if SKYDIVE_EMBEDDED_VPN
            LabeledContent("内置 VPN", value: ownLabel)
            if ownStatus == .connected || ownStatus == .reasserting {
                Button(Action.stop.title, role: .destructive) { request(.stop) }
                    .disabled(!idle || !model.canEditPeer)
            } else if manualSwitch && choice != .external {
                Button(Action.start.title) { request(.start) }
                    .disabled(!editable || !standardPeer || (choice.needsNode && (!book.matches || book.active == nil)))
            }
            Text("主应用和扩展都需签署 Packet Tunnel 权限。只有点启动并确认后才会切换。10.7.0.1 只用于本机控制。")
            #else
            Text("免费签名版").font(.headline)
            Text("免费 Apple ID 无法签署 VPN 扩展。可先在上游 TestFlight 版的手机设置中授权本机 VPN，再返回本应用检测。开启它可能断开小火箭。")
            Link("查看 SkyPhone AI 测试邀请", destination: URL(string: "https://testflight.apple.com/join/wYbNqWHp")!)
            Text("上游版也显示为 Skydive。测试名额由上游决定。两个应用各自保存配对，不能互换。上游版只需提供回环，请勿同时控制手机。")
                .font(.footnote).foregroundStyle(.secondary)
            #endif
            if !standardPeer {
                Text("当前使用自定设备地址。若要使用标准本机 VPN，请在“网络诊断”恢复默认 10.7.0.1。")
            }
            if !model.canEditPeer {
                Text("切换前请先结束共享和手机控制。").font(.footnote)
            }
            if model.hasSession && !model.testing && !model.connecting && !model.closing && !model.waitingForPhone {
                Button("结束手机控制", role: .destructive) {
                    operation = Task { @MainActor in
                        await model.stop()
                        operation = nil
                        refresh += 1
                    }
                }.disabled(!idle)
            }
        }
    }

    private var checks: some View {
        Section("分开检测") {
            LabeledContent("网络", value: path.label)
            LabeledContent("本机回环", value: echo?.label ?? "正在检查…")
            LabeledContent("ChatGPT", value: model.checkingVPN ? "正在检查…" : model.chatGPTReachability.label)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                LabeledContent("手机控制", value: model.readyToStream ? "画面和触控已就绪" : "尚未就绪")
            }
            Button("重新检测") { refresh += 1 }.disabled(!idle)
            Button(dedicated ? "仅连接手机，不执行自检" : "连接手机，暂不共享") { setup = true }
                .disabled(!idle || !allowSetup || !model.canEditPeer)
            if model.readyToStream && model.chatGPTReachability == .reachable && !model.checkingVPN {
                Label("画面、触控和网站检查通过。回首页即可尝试共享。", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if echo?.verified == true && model.chatGPTUnreachable {
                Text("本机回环正常，ChatGPT 连接失败。保留配对，先处理外网。")
            } else if echo?.verified == true {
                Text("回环通过后仍要验证配对。完成手机设置后，再用“测试手机控制”检查截图与轻点。")
            } else if dedicated && !model.readyToStream {
                Text("专用信任已保存。Skydive 只尝试这台手机在当前 Wi-Fi 上公布的地址。能否控制手机以自检结果为准，无需重置配对或更换节点。")
            } else if echo != nil && !model.readyToStream {
                Text("当前 VPN 没有提供可用回环。可尝试连接手机。若仍报 LINK-01，保留配对。更换外网节点无法增加回环，小火箭 2.2.94 已有此反馈。")
            }
            #if SKYDIVE_EMBEDDED_VPN
            if !lastResult.isEmpty { Text("上次手动操作 · " + lastResult).font(.footnote).foregroundStyle(.secondary) }
            #endif
        }
    }

    var body: some View {
        Form {
            if operation != nil && !downloading { ProgressView("正在处理…") }
            if !message.isEmpty { Section { Text(message) } }
            #if SKYDIVE_EMBEDDED_VPN
            Section {
                Toggle("首页优先连接家庭模式", isOn: $homeEnabled)
                    .disabled(!idle || pending != nil)
                    .onChange(of: homeEnabled) { _, enabled in
                        if !enabled { approvedRelay = "" }
                    }
                if !approvedRelay.isEmpty {
                    Button("忘记家庭模式授权") { approvedRelay = "" }
                        .disabled(!idle || pending != nil)
                }
            } footer: {
                Text("在家庭 Wi-Fi 下手动打开电脑 Clash。首页会先检查 Wi-Fi 代理，再使用仅本机控制。首次确认后记住这台代理，换地址需再次确认。关闭或忘记授权不会断开正在使用的连接。")
            }
            if !importing && book.matches && !book.review.current.isEmpty && !book.verified {
                Section("当前节点复查") {
                    Text(book.review.current)
                    if !book.review.batch.isEmpty {
                        Text("这里只复查当前节点。整批结果保留在下方「节点导入」。")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            #endif
            Section {
                Label(manualSwitch ? "允许本页手动切换" : "保留当前 VPN",
                      systemImage: manualSwitch ? "arrow.triangle.2.circlepath" : "lock.shield.fill")
                Text("只有点首页家庭连接、切回小火箭或确认手动切换时才会更换 VPN。打开应用、共享、断线重试和停止都不会自动切换。")
            }
            if !manualSwitch {
                DeviceTrustSection(model: model, available: idle && pending == nil && allowSetup,
                                   permitted: allowSetup, preparing: $trustSetup)
            }
            checks
            #if SKYDIVE_EMBEDDED_VPN
            if !manualSwitch && (ownStatus == .invalid || ownStatus == .disconnected) {
                Section {
                    Button(checkNodes ? "收起备用线路" : "检查备用线路（不切换 VPN）") {
                        checkNodes.toggle()
                    }.disabled(!idle || pending != nil)
                    if checkNodes { Text("可直接粘贴原订阅。无需修改小火箭或复制节点。只有手动确认后才会切换。") }
                }
                if checkNodes { nodeImport }
            }
            #endif
            localSection
            Section("配对准备（可选）") {
                if downloading {
                    ProgressView("正在下载并校验文件…")
                    Button("取消下载", role: .cancel) { operation?.cancel() }
                } else if filesReady == true {
                    Label("开发者镜像文件已校验", systemImage: "checkmark.circle")
                } else {
                    Button("预下载准备文件（约 21 MB）") { prepareFiles() }
                        .disabled(!idle || !model.canEditPeer || filesReady == nil)
                }
                Text("首次设置时，可在小火箭仍连接时下载。已准备好手机可跳过。仅缓存本应用的公开文件，不发起配对。设备授权时仍可能需要联网。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Toggle("本页允许手动切换 VPN", isOn: $manualSwitch)
                    .disabled(!idle || pending != nil || !model.canEditPeer)
            } footer: {
                Text("仅在需要切换时打开。切换可能断开小火箭，执行前会再次确认。关闭开关不会停止已启动的隧道。")
            }
            #if SKYDIVE_EMBEDDED_VPN
            if manualSwitch { modes }
            #endif
            #if SKYDIVE_EMBEDDED_VPN
            Section("Wi-Fi 和蜂窝数据") {
                Text("在系统设置中允许 Skydive 使用蜂窝数据。先确认本机回环和 ChatGPT，再连接手机。切换网络后可重新检测。若仅蜂窝数据下原生验证失败，请保留配对并查看网络诊断。")
            }
            #else
            Section("只有蜂窝数据时") {
                Text("先保持 5G 或 4G 开启。若回环已通过但已配对手机仍连接失败，可在控制中心暂时关闭蜂窝数据，保持本机 VPN，返回点“重新检测”后连接手机。")
                Text("画面和触控就绪后，保持会话并恢复蜂窝数据。重新确认回环和 ChatGPT 均可用，再回主页手动开始共享。此方法仍需真机验证。")
            }
            #endif
            if manualSwitch { Section("外网代理") {
                Button(Action.internet.title) { request(.internet) }
                    .disabled(!idle || !model.canEditPeer)
                Text("小火箭和本机 VPN 通常不能在同一部 iPhone 上同时保持连接。切回小火箭可能失去手机控制。Skydive 无法读取小火箭里的订阅和节点。")
            } }
        }
        .navigationTitle("本机 VPN")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(operation != nil)
        .alert(item: $pending) { request in
            Alert(title: Text(request.action.title + "？"), message: Text(request.warning),
                  primaryButton: .destructive(Text("确认" + request.action.title)) { perform(request) },
                  secondaryButton: .cancel(Text("取消")))
        }
        .sheet(isPresented: $setup, onDismiss: { refresh += 1 }) {
            NavigationStack { PhoneSetup(model: model) }
        }
        .task(id: refresh) { await inspect() }
        #if SKYDIVE_EMBEDDED_VPN
        .onChange(of: model.checkingVPN) { _, busy in
            if !busy { completeRecord() }
        }
        #endif
        .onChange(of: phase) { _, next in
            if next == .background { pending = nil }
            #if SKYDIVE_EMBEDDED_VPN
            if next == .background && importing { operation?.cancel() }
            #endif
            if next == .active { refresh += 1 }
        }
        .onDisappear { pending = nil; operation?.cancel() }
    }
}
