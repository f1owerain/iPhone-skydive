// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
#if SKYDIVE_EMBEDDED_VPN
import CellUseTunnel
import CellUseEmbeddedTunnel
import Foundation
import NetworkExtension
import UIKit

enum HomeLinkFailure: Error, LocalizedError {
    case network, proxy, switched, echo, reachability, phone, unavailable, customPeer, busy, handoff
    var errorDescription: String? {
        switch self {
        case .network: "未识别到家庭代理。请在家庭 Wi-Fi 的「配置代理」检查电脑地址和端口 17896，配置 IP 保持自动。"
        case .proxy: "电脑代理未能连接 ChatGPT。请在电脑上打开 Clash 并检查家庭代理。没有切换 VPN。"
        case .switched: "网络、VPN 或授权已变化。已停止连接，请确认当前网络。"
        case .echo: "未确认本机回环。请保留配对，到「本机 VPN」查看当前连接。"
        case .reachability: "本机回环已通过，ChatGPT 暂时不可达。请检查电脑代理，或切回小火箭。"
        case .phone: "网络已通过，手机控制还未就绪。请保持解锁，在「手机控制」查看配对状态。"
        case .unavailable: "本机控制未启动。请在「本机 VPN」检查授权和当前模式。"
        case .customPeer: "家庭模式需要默认本机地址。请在「网络诊断」确认后恢复默认值。"
        case .busy: "请先结束当前共享或控制，等待手机连接关闭。"
        case .handoff: "未能切回小火箭，请手动打开它并确认已连接。"
        }
    }
}

struct HomeRequest: Identifiable {
    let id = UUID()
    let relay: HomeRelay
    let context: VPNChangeContext
    let created = ContinuousClock.now

    @MainActor init() throws {
        guard let detected = HomeRelay.current() else { throw HomeLinkFailure.network }
        relay = detected
        context = try ShadowrocketConnection.switchContext()
    }

    @MainActor var stillValid: Bool {
        let settings = UserDefaults.standard
        return created.duration(to: .now) < .seconds(120) &&
            relay.permits(current: HomeRelay.current(),
                          enabled: settings.object(forKey: HomeRelay.enabledKey) as? Bool ?? true,
                          confirmed: settings.string(forKey: HomeRelay.approvalKey) == relay.token,
                          foreground: UIApplication.shared.applicationState == .active,
                          cancelled: Task.isCancelled, unchangedVPN: context.stillValid)
    }

    @MainActor
    private func activate(_ model: ProbeModel) async throws {
        guard model.canEditPeer else { throw HomeLinkFailure.busy }
        guard model.vpnPeer == TunnelConfiguration.standard.deviceAddress else { throw HomeLinkFailure.customPeer }
        guard stillValid else { throw HomeLinkFailure.switched }
        try await model.beginVPNChange()
        defer { model.endVPNChange() }
        try await VPNOperations.start(model: model, launch: .local, eligible: {
            stillValid && !model.backgrounded && !model.hasSession &&
            model.vpnPeer == TunnelConfiguration.standard.deviceAddress
        })
    }

    @MainActor
    func connect(_ model: ProbeModel, progress: @MainActor (String) -> Void) async throws {
        guard stillValid, !model.backgrounded else { throw HomeLinkFailure.switched }
        progress("检查电脑代理和 ChatGPT")
        try await relay.preflight()
        try Task.checkCancellation()
        guard stillValid else { throw HomeLinkFailure.switched }
        progress("启动仅本机控制")
        let generation = model.embeddedVPN.manualStartGeneration
        do {
            try await activate(model)
        } catch {
            if model.embeddedVPN.manualStartGeneration != generation {
                UserDefaults.standard.set(true, forKey: HomeRelay.returnKey)
            }
            throw error
        }
        if !model.embeddedVPN.usingExistingRoute {
            UserDefaults.standard.set(true, forKey: HomeRelay.returnKey)
        }
        try Task.checkCancellation()
        progress("复查本机回环和外网")
        var echo = false
        for attempt in 0..<4 {
            try Task.checkCancellation()
            guard UIApplication.shared.applicationState == .active, !model.backgrounded else { throw CancellationError() }
            let result = await ShadowrocketConnection.inspectRoute(peer: model.vpnPeer)
            if result == .udp || result == .tcp { echo = true; break }
            if attempt < 3 { try await Task.sleep(for: .milliseconds(350)) }
        }
        try Task.checkCancellation()
        guard echo else { throw HomeLinkFailure.echo }
        let external = await ChatGPTReachability.afterSwitch()
        try Task.checkCancellation()
        guard external == .reachable else { throw HomeLinkFailure.reachability }
        guard !model.backgrounded, UIApplication.shared.applicationState == .active,
              HomeRelay.current() == relay else { throw HomeLinkFailure.switched }
        progress("使用已保存的配对连接 iPhone")
        try await model.restorePhone(requireLoopback: true)
        try Task.checkCancellation()
        guard model.readyToStream, model.localConnection.status == .connected else { throw HomeLinkFailure.phone }
    }

    /// Called only from the explicit return button. Never close a third-party profile.
    @MainActor static func returnToProxy(_ model: ProbeModel) async throws {
        guard UIApplication.shared.applicationState == .active, !model.backgrounded,
              !model.testing, !model.pairing, !model.connecting, !model.waitingForPhone else {
            throw HomeLinkFailure.busy
        }
        let context = try ShadowrocketConnection.switchContext()
        if model.hasSession && !model.closing { await model.stop() }
        for _ in 0..<30 where model.closing { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        guard context.stillValid, model.canEditPeer else { throw HomeLinkFailure.busy }
        try await model.beginVPNChange()
        defer { model.endVPNChange() }
        guard context.stillValid, !model.backgrounded else { throw HomeLinkFailure.switched }
        try await VPNOperations.returnToProxy(model: model, context: context)
        UserDefaults.standard.removeObject(forKey: HomeRelay.returnKey)
    }
}
#endif
