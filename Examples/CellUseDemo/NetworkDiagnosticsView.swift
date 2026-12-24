// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import PhoneProbeCore
import CellUseTunnel
import DeviceHubCore
import DeviceHubClient
import SwiftUI
import UIKit

/// Anonymous reachability and service visibility are distinct from native authentication.
@MainActor
struct NetworkDiagnosticsView: View {
    let model: ProbeModel
    @State private var run = 0
    @State private var running = false
    @State private var echo: LocalRouteProbe?
    @State private var bonjour = "未检查"
    @State private var opening = false
    @State private var handoffMessage = ""
    @State private var choice = VPNChoice()
    @Environment(\.scenePhase) private var phase

    private var internet: String {
        if model.checkingVPN { return "正在检查…" }
        switch model.chatGPTReachability {
        case .reachable: return "HTTPS 可达"
        case .unreachable: return "两次连接失败"
        case .unknown: return "暂时无法判断"
        }
    }

    private var reflection: String {
        switch echo {
        case .udp: "UDP 回环通过"
        case .tcp: "TCP 回环通过"
        case .noEcho: "未收到有效回环"
        case .noPath: "未发现对应的 VPN 路径"
        case nil: "正在检查…"
        }
    }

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

    var body: some View {
        Form {
            Section {
                LabeledContent("ChatGPT", value: internet)
                LabeledContent("外部 VPN 回环", value: reflection)
                LabeledContent("Bonjour", value: bonjour)
            } header: { Text("网络探测") } footer: {
                Text("探测不发送账号或配对信息。网站可达不代表已登录或语音可用。发现服务也不能证明它属于本机。")
            }
            Section("手机控制") {
                if model.discoveryActive || model.hasSession || model.pairing {
                    LabeledContent("尝试路径", value: model.routeMode == .direct ? "本机直连" : "外部 VPN 回环")
                }
                if model.pathUnavailable { Text("当前系统网络路径不可用，恢复后会重新检查。") }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(control)
                }
                Text("在“设置 → 手机控制”完成配对，再用“测试手机控制”检查实际截图和点击。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("保留小火箭连接") {
                Text("2.2.94 可能没有路由开关。请保持连接，打开 Wi-Fi，允许 Skydive 访问本地网络并开启开发者模式。")
                Text("未收到回环时，Skydive 会尝试 Bonjour 公布的本机地址和端口。若 iOS 拒绝本机直连且没有可用回环，当前网络无法建立手机控制。手填 TUN 路由无法提供回环。")
                Text("可先换到允许本地发现的可信 Wi-Fi 重试。若仍不通，可由路由器提供上网代理，再手动改用 LocalDevVPN。后一方案需要切换 VPN。")
            }
            Section {
                Button("重新检测") { run += 1 }
                    .disabled(running || opening || model.checkingVPN || phase != .active)
                if ShadowrocketConnection.canOfferManualStart && !model.hasSession &&
                    !model.pairing && !model.connecting && !model.discoveryActive {
                    Button("手动打开小火箭") { opening = true }
                        .disabled(running || opening || phase != .active)
                }
                if !handoffMessage.isEmpty { Text(handoffMessage).font(.footnote) }
            }
        }
        .navigationTitle("网络诊断")
        .inlineVPNChoice(choice)
        .task(id: run) {
            running = true
            echo = nil
            bonjour = "正在查找…"
            model.checkVPNReachability()
            let browser = model.phoneNetworkProbe()
            defer { browser.stop(); running = false }
            let result = await ShadowrocketConnection.inspectRoute()
            guard !Task.isCancelled else { return }
            echo = result
            for _ in 0..<10 where !browser.denied && !browser.serviceVisible {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            bonjour = browser.denied ? "本地网络权限受限" : (browser.serviceVisible ? "发现配对服务" : "暂未发现服务")
        }
        .task(id: opening) {
            guard opening else { return }
            defer { opening = false }
            guard await choice.confirm(), !Task.isCancelled, phase == .active,
                  ShadowrocketConnection.canOfferManualStart, !model.hasSession, !model.pairing,
                  !model.connecting, !model.discoveryActive else { return }
            do {
                try await model.localConnection.connect(confirmSwitch: { false })
                handoffMessage = "回环已验证，请返回手机控制。"
                run += 1
            } catch is CancellationError {
                handoffMessage = "已保留当前连接。"
            } catch {
                handoffMessage = "未确认本地回环，仍可从手机控制尝试直连。"
            }
        }
    }
}
