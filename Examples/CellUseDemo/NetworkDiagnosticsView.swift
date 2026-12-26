// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import PhoneProbeCore
import CellUseTunnel
import DeviceHubCore
import DeviceHubClient
import SwiftUI
import UIKit

extension RouteDiagnostics.Checkpoint {
    var label: String {
        switch self {
        case .awaitingMatch: "未收到配对验证请求"
        case .noLocalEndpoint: "无可用的本机地址"
        case .endpointChanged: "已验证的服务或地址已变化"
        case .noTunnel: "原有回环路径已变化"
        case .verifying: "已发起配对验证，尚无结果"
        case .connectFailed: "配对服务 TCP 连接失败"
        case .helloReset: "首次握手时连接被重置"
        case .helloClosed: "首次握手时连接被关闭"
        case .helloTimeout: "首次握手未及时回应"
        case .helloInterrupted: "首次握手时传输中断"
        case .transport: "配对验证时传输中断"
        case .timeout: "配对验证超时"
        case .rejected: "设备拒绝配对验证"
        case .verifyFailed: "原生验证未通过"
        case .trustStore: "专用信任读取失败"
        case .trustIdentity: "设备身份不符"
        case .syncFailed: "未接通本机 Wi-Fi 同步服务"
        case .trustSession: "安全会话未通过验证"
        case .developerService: "开发服务未就绪"
        case .developerTimeout: "开发连接超时"
        case .syncDenied: "系统未允许本机连接"
        case .syncRefused: "本机同步服务拒绝连接"
        case .syncUnreachable: "本机同步地址不可达"
        case .syncTimeout: "连接本机同步服务超时"
        case .syncChanged: "本机 Wi-Fi 地址已变化"
        case .verified: "原生配对验证通过"
        case .creatingSession: "已请求创建会话"
        case .sessionCreated: "已创建会话对象，仍需检查画面与触控"
        case .sessionFailed: "创建会话失败"
        }
    }

    var guidance: String? {
        switch self {
        case .noLocalEndpoint:
            "系统没有公布可直连的本机地址。请保留配对，在“设置 → 本机 VPN”检查回环。切换前确认外网能否继续访问 ChatGPT。"
        case .endpointChanged, .noTunnel:
            "网络路径或服务已变化。请在网络稳定后重新连接，重新验证设备。"
        case .connectFailed:
            "未能建立到配对服务的 TCP 连接。请保持手机解锁并检查开发者模式。若 iOS 不允许本机访问且没有可用回环，当前路径无法控制手机。"
        case .helloReset, .helloClosed, .helloTimeout, .helloInterrupted:
            "TCP 已连接，初始握手未完成。请先保留配对，确认开发者模式已开启，再到“设置 → 本机 VPN”检查回环。"
        case .timeout, .transport:
            "配对验证超时或传输中断。请等网络稳定后重试，无需先删除配对。"
        case .rejected:
            "设备拒绝了配对验证。请先核对配对项，确认后再重新配对。"
        case .verifyFailed:
            "原生配对验证失败，已停止本次连接。请核对开发者模式和已保存的配对。"
        case .trustStore:
            "未能读取专用信任。请确认手机已解锁，保留原配对。"
        case .trustIdentity:
            "设备身份与授权对象不符，已停止。"
        case .syncFailed:
            "手机没能接通自身的 Wi-Fi 同步服务，尚未验证配对。请保留小火箭和原配对。"
        case .trustSession:
            "本机安全会话未通过验证。已停止本次连接，未发送控制指令。"
        case .developerService:
            "已接通本机同步服务，开发服务尚未就绪。请保留配对。"
        case .developerTimeout:
            "建立安全会话或开发连接时超时。本次连接已停止。"
        case .syncDenied:
            "系统未允许这次连接，已停止。可检查 Skydive 的本地网络权限。无需重新配对或切换 VPN。"
        case .syncRefused:
            "本机 Wi-Fi 同步服务拒绝了连接，尚未验证配对。已停止，请保留原配对。"
        case .syncUnreachable:
            "未找到可达的本机 Wi-Fi 同步地址。请保持 Wi-Fi 连接，无需更换节点或重新配对。"
        case .syncTimeout:
            "本机 Wi-Fi 同步服务未及时响应，尚未验证配对。小火箭和配对已保留。"
        case .syncChanged:
            "当前 Wi-Fi 地址与发现时不一致，已停止。请等待网络稳定，保留原有配对。"
        case .sessionFailed:
            "创建控制会话失败。请检查设备是否已解锁，以及是否需要准备开发者镜像。"
        default: nil
        }
    }
}

/// Anonymous reachability and service visibility are distinct from native authentication.
@MainActor
struct NetworkDiagnosticsView: View {
    let model: ProbeModel
    @State private var run = 0
    @State private var running = false
    @State private var network = CellularStartup.Path.unknown
    @State private var peer = ""
    @State private var peerMessage = ""
    @State private var echo: LocalRouteProbe?
    @State private var bonjour = "未检查"
    @Environment(\.scenePhase) private var phase

    private var control: String {
        if model.readyToStream { return "画面和触控已就绪" }
        if model.hasSession { return "已连接，正在等待画面或触控" }
        if model.connecting { return "正在建立原生连接" }
        if model.pairing { return "正在配对" }
        if model.discoveryActive && model.devices.contains(where: { $0.reachability == .reachable }) {
            return "发现已验证配对，尚未建立控制会话"
        }
        return "尚未验证控制通道"
    }

    private func save(_ input: String) {
        guard TunnelConfiguration.validatedPeer(input) != nil else {
            peerMessage = "请填入一个私有 IPv4 地址，可带 /32 后缀。"
            return
        }
        Task { @MainActor in
            guard phase == .active, !running, await model.savePeer(input) else {
                peerMessage = "请等当前操作结束后再保存。"
                return
            }
            peer = model.vpnPeer
            peerMessage = "已保存。请在“手机控制”重新连接。"
            run += 1
        }
    }

    private var routeSettings: some View {
        Section("使用当前网络") {
            Text("可使用蜂窝数据或 Wi-Fi。请允许访问本地网络，开启开发者模式。需要切换时返回“设置 → 本机 VPN”。")
            Text("若没有回环，Skydive 会尝试本机公布的配对服务。系统未公布服务或拒绝直连时，仅靠蜂窝数据或普通代理无法建立控制通道。")
            DisclosureGroup("其他 VPN 的回环地址") {
                Text("仅当 VPN 明确提供本机回环时，才填写设备 IP。不要填隧道接口、代理节点或路由器地址。修改只保存在 Skydive 内。")
                    .font(.footnote).foregroundStyle(.secondary)
                TextField("设备 IP", text: $peer)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disabled(!model.canEditPeer)
                Button("保存并检测") { save(peer) }
                    .disabled(!model.canEditPeer || running || phase != .active)
                Button("恢复默认 10.7.0.1") { save(TunnelConfiguration.standard.deviceAddress) }
                    .disabled(!model.canEditPeer || running || phase != .active)
                if !model.canEditPeer { Text("结束手机控制后可修改。").font(.footnote) }
                if !peerMessage.isEmpty { Text(peerMessage).font(.footnote) }
            }
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("可用网络", value: network.label)
                LabeledContent("ChatGPT", value: model.checkingVPN ? "正在检查…" : model.chatGPTReachability.label)
                LabeledContent("本机 VPN 回环", value: echo?.label ?? "正在检查…")
                LabeledContent("Bonjour 浏览", value: bonjour)
            } header: { Text("网络探测") } footer: {
                Text("可用网络只反映接口状态。HTTPS 探测不发送账号或配对信息，网站可达不代表语音可用。重新连接还会查询本机注册的服务，最终以原生验证为准。")
            }
            Section("手机控制") {
                if model.discoveryActive || model.hasSession || model.pairing {
                    LabeledContent("尝试路径", value: model.routeMode == .direct ? "本机直连" : "本机 VPN 回环")
                }
                if model.pathUnavailable { Text("当前系统网络路径不可用，恢复后会重新检查。") }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(control)
                }
                if model.initialized || model.failedPhoneCheck != nil {
                    let failure = model.readyToStream ? nil : model.failedPhoneCheck
                    let snapshot = failure?.route ?? model.routeSnapshot
                    if let stage = failure?.stage {
                        LabeledContent("上次失败阶段", value: stage.rawValue)
                    }
                    LabeledContent(failure == nil ? "最近的原生检查" : "失败时的原生检查", value: snapshot.checkpoint.label)
                    if snapshot.mode == .direct && snapshot.advertisedCount > 0 {
                        LabeledContent("本机地址 / 服务公布地址",
                            value: "\(snapshot.localCount) / \(snapshot.advertisedCount)")
                    }
                    if snapshot.directAddresses > 0 {
                        LabeledContent("已尝试的本机地址", value: "\(snapshot.directAddresses)")
                        LabeledContent("IPv4 / IPv6 尝试次数",
                            value: "\(snapshot.ipv4Attempts) / \(snapshot.ipv6Attempts)")
                    }
                    if let hint = snapshot.checkpoint.guidance, !model.readyToStream {
                        Text(hint).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Text("“重新检测”只检查网络，不会发起配对。请从“设置 → 手机控制”重新连接，再用“测试手机控制”检查实际截图和点击。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            routeSettings
            Section {
                Button("重新检测") { run += 1 }
                    .disabled(running || model.checkingVPN || phase != .active)
            }
        }
        .navigationTitle("网络诊断")
        .onAppear { peer = model.vpnPeer }
        .task(id: run) {
            running = true
            defer { running = false }
            async let interfaces = CellularStartup.Path.sample()
            network = .unknown
            echo = nil
            bonjour = "正在查找…"
            model.checkVPNReachability()
            await model.refreshRouteDiagnostics()
            guard !Task.isCancelled else { return }
            let browser = model.phoneNetworkProbe()
            defer { browser.stop() }
            let result = await ShadowrocketConnection.inspectRoute(peer: model.vpnPeer)
            let available = await interfaces
            guard !Task.isCancelled else { return }
            network = available
            echo = result
            for _ in 0..<10 where !browser.denied && !browser.serviceVisible {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            await model.refreshRouteDiagnostics()
            guard !Task.isCancelled else { return }
            bonjour = browser.denied ? "本地网络权限受限" : (browser.serviceVisible ? "发现配对服务" : "暂未发现服务")
        }
    }
}
