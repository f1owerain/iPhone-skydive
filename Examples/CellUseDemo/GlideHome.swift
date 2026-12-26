// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import AVFAudio
import CellUse
import DeviceHubClient
import DeviceHubCore
import DeviceHubMedia
import PhoneProbeCore
import Combine
import NetworkExtension
import SwiftUI
import UserNotifications
import SafariServices
import UniformTypeIdentifiers

private struct ReplyVolumeWarning: View {
    @Environment(\.scenePhase) private var phase
    @State private var muted = AVAudioSession.sharedInstance().outputVolume == 0

    var body: some View {
        VStack {
            if muted {
                Label("请调高音量以听取回复。", systemImage: "speaker.slash.fill")
                    .font(.footnote)
                    .accessibilityIdentifier("spokenRepliesMuted")
                    .padding(.bottom, 8)
            }
        }
        .onReceive(AVAudioSession.sharedInstance().publisher(for: \.outputVolume)
            .map { $0 == 0 }.removeDuplicates().receive(on: DispatchQueue.main)) { muted = $0 }
        .onChange(of: phase) { _, next in
            if next == .active { muted = AVAudioSession.sharedInstance().outputVolume == 0 }
        }
    }
}

private struct ApprovalPage: Identifiable {
    let url: URL
    let id = UUID()
}

private struct ApprovalBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url:url)
    }
    func updateUIViewController(_ controller:SFSafariViewController,context:Context) {}
}

private struct PresentedReply: Identifiable {
    let id = UUID()
    let text: String
}

struct GlideHome: View {
    @State private var problemMarked = false
    @AppStorage("skydive.privateDiagnostics.v1.enabled") private var traceEnabled = true
    @State private var model = ProbeModel()
    @State private var account = GlideAccount()
    @State private var live = GlideLive()
    @State private var sharingGuide = false
    @State private var continueFromGuide = false
    @AppStorage("glide.sawSharingGuide") private var sawGuide = false
    @AppStorage("glide.connectedOnce") private var returning = false
    @State private var reconnect: Task<Void,Never>?
    @AppStorage(PhoneSetupRecovery.key) private var recovery = PhoneSetupRecovery.none
    private var hasPhone: Bool { returning || model.phoneReady }
    private var canStart: Bool { recovery == .none && hasPhone }
    private var resumingSetup: Bool {
        recovery != .none && account.signedIn && !account.busy && !account.checkingAccess &&
        !needsInitialCheck && !account.skydiveAccessDenied && !account.needsAccessDecision &&
        !live.active && reconnect == nil && !showVPNWarning
    }
    @State private var showAccessConfirmation = false
    @State private var login: Task<Void,Never>?
    @State private var settings = false
    @State private var connectionHelp = false
    @State private var pictureGuide = false
    @State private var compose = false
    @State private var draftText = ""
    @State private var initialText = ""
    @State private var showSignInDetails = false
    @State private var showNotifications = false
    @State private var returnedFromSession = false
    @AppStorage(SessionNotifications.preference) private var alwaysNotify = true
    @State private var setup = false
    @State private var localTest = false
    @State private var restoreFailed = false
    @State private var finishingSetup = false
    private var choosingLogin: Bool { !account.signedIn && !account.busy }
    private var connectedBeforeSetup: Bool {
        account.signedIn && !hasPhone && recovery == .none && account.availability == .available && !account.checkingAccess &&
        !account.skydiveAccessDenied && !account.needsAccessDecision && !live.active && reconnect == nil
    }
    @State private var confirmAccountSwitch = false
    @State private var page: ApprovalPage?
    @State private var copied = false
    @AppStorage("skydive.shareConsent.v2") private var shortcutConsent = false
    @State private var share = false
    @State private var explainNotifications = false
    @State private var resumeAfterNotifications = false
    @State private var problem = ""
    @State private var expandedReply: PresentedReply?
    @State private var inbox = ReplyInbox.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric private var orbSize = 164.0
    private let ink = Color(red:0.09,green:0.16,blue:0.26)
    private let blue = Color(red:0.14,green:0.35,blue:0.88)
    private var needsInitialCheck: Bool {
        account.needsInitialCheck(returning:returning)
    }

    @State private var homeStep = ""
    #if SKYDIVE_EMBEDDED_VPN
    @AppStorage(HomeRelay.enabledKey) private var homeEnabled = true
    @AppStorage(HomeRelay.returnKey) private var offerHomeReturn = false
    @State private var homeRequest: HomeRequest?
    @State private var homeConnected = false
    #endif

    private var offerHomeConnect: Bool {
        #if SKYDIVE_EMBEDDED_VPN
        homeEnabled && returning && account.signedIn && !account.busy && !account.checkingAccess &&
        !needsInitialCheck && !account.skydiveAccessDenied && !account.needsAccessDecision &&
        !account.requiresAccessRecheck && account.availability != .unavailable &&
        recovery != .pairAgain && !live.active && reconnect == nil && !model.hasSession &&
        !model.connecting && !model.closing && !setup && !localTest
        #else
        false
        #endif
    }

    private func requestHomeConnection() {
        #if SKYDIVE_EMBEDDED_VPN
        guard offerHomeConnect, phase == .active, homeRequest == nil else { return }
        problem = ""
        do {
            let request = try HomeRequest()
            if UserDefaults.standard.string(forKey: HomeRelay.approvalKey) == request.relay.token {
                connectAtHome(request)
            } else {
                homeRequest = request
            }
        } catch {
            problem = (error as? HomeLinkFailure ?? .switched).localizedDescription
        }
        #endif
    }

    #if SKYDIVE_EMBEDDED_VPN
    private func connectAtHome(_ request: HomeRequest) {
        guard offerHomeConnect, phase == .active else { return }
        problem = ""
        restoreFailed = false
        homeConnected = false
        live.clearSessionMessage()
        reconnect = Task { @MainActor in
            defer { homeStep = ""; reconnect = nil }
            do {
                try await request.connect(model) { homeStep = $0 }
                try Task.checkCancellation()
                guard phase == .active, !live.active, !model.backgrounded else { throw CancellationError() }
                recovery = .none
                homeConnected = true
                SupportTrace.log(.link, "家庭模式画面和触控已就绪")
            } catch {
                if Task.isCancelled || error is CancellationError {
                    if model.hasSession && !model.closing { await model.stop() }
                    return
                }
                if let issue = error as? HomeLinkFailure { problem = issue.localizedDescription }
                else if let issue = error as? DiscoveryIssue { problem = issue.guidance }
                else if error is GlideReconnectError { problem = HomeLinkFailure.phone.localizedDescription }
                else { problem = HomeLinkFailure.unavailable.localizedDescription }
                SupportTrace.log(.link, "家庭模式准备未完成", .warning)
            }
        }
    }

    private func returnFromHome() {
        guard phase == .active, !live.active, reconnect == nil, offerHomeReturn else { return }
        problem = ""
        homeStep = "正在切回小火箭"
        homeConnected = false
        reconnect = Task { @MainActor in
            defer { homeStep = ""; reconnect = nil }
            do {
                try await HomeRequest.returnToProxy(model)
                offerHomeReturn = false
                model.clearVPNWarning()
            } catch {
                if !Task.isCancelled { problem = HomeLinkFailure.handoff.localizedDescription }
            }
        }
    }
    #endif

    private func checkAccess(retry: Bool = false) async {
        guard let result = await account.checkAccess(), !Task.isCancelled else { return }
        if result == .unknown && account.accessFailure == .malformed &&
            !account.requiresAccessRecheck && !account.skydiveAccessDenied {
            // Keep the unknown state. Service authorization remains mandatory.
            account.continueWithoutCheck()
        }
        if retry { live.clearSessionMessage() }
    }

    private func recheckDeniedAccess() async {
        guard await account.recheckDeniedAccess() != nil else { return }
        live.clearSessionMessage()
    }

    private var showVPNWarning: Bool {
        model.chatGPTUnreachable && !account.needsAccessDecision && !account.skydiveAccessDenied &&
        !account.checkingAccess && !needsInitialCheck &&
        !live.active && !account.busy && reconnect == nil && hasPhone && problem.isEmpty
    }

    // A normal Stop or hangup clears the session message. Keep access and
    // VPN recovery focused on their own actions, even after an earlier failure.
    private var offerSessionTest: Bool {
        guard hasPhone, account.signedIn, !account.busy, !account.checkingAccess,
              !needsInitialCheck, !account.skydiveAccessDenied, !account.needsAccessDecision,
              !account.requiresAccessRecheck, !showVPNWarning,
              !live.active, reconnect == nil, !setup else { return false }
        if recovery != .none { return recovery == .verification }
        return problem.isEmpty ? !live.message.isEmpty : restoreFailed
    }

    private var accessConfirmation: some View {
        Label("已确认 Skydive 访问权限",systemImage:"checkmark.circle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(red:0.02,green:0.43,blue:0.24))
            .fixedSize(horizontal:false,vertical:true)
    }

    private var skipArrival: Bool {
        account.checkingAccess || account.availability != nil ||
        reduceMotion || textSize.isAccessibilitySize || showsReply || live.active ||
        reconnect != nil || settings || setup || share || SkydiveLaunch.shared.pending != nil
    }

    private var title: String {
        if !homeStep.isEmpty { return homeStep }
        if offerHomeConnect { return "家庭模式" }
        #if SKYDIVE_EMBEDDED_VPN
        if homeConnected && model.readyToStream && !live.active && reconnect == nil { return "画面和触控已就绪" }
        #endif
        if reconnect != nil { return "正在准备…" }
        if live.connected {
            if let issue = live.issue { return issue.title }
            if live.paused { return "已暂停" }
            if live.audioInterrupted { return "音频暂挂" }
            if live.micMuted { return "已静音，屏幕仍在共享" }
            if live.speech.playing { return "正在朗读" }
            if live.quietInput { return "未检测到声音" }
            if let note = live.note {
                switch note.kind {
                case .reply: return "回复"
                case .done: return "完成"
                case .help: return "需要协助"
                case .progress: return "正在处理"
                }
            }
            return live.audioReady ? "正在听" : "正在连接…"
        }
        if live.active { return "正在连接…" }
        if account.busy { return account.code.isEmpty ? "正在连接…" : "请在 OpenAI 页面确认授权" }
        if showVPNWarning { return "请检查网络连接" }
        if !account.signedIn { return "连接 ChatGPT" }
        if account.checkingAccess || needsInitialCheck { return "正在检查 Skydive 访问权限…" }
        if resumingSetup { return "完成手机设置" }
        if connectedBeforeSetup { return "已连接 ChatGPT" }
        if account.skydiveAccessDenied { return "会话请求被拒绝" }
        if account.availability == .unavailable { return "Skydive 暂不可用" }
        if account.needsAccessDecision { return "无法验证访问权限" }
        return canStart ? "准备好了吗？" : "连接这台 iPhone"
    }
    private var subtitle: String {
        if offerHomeConnect { return "请在电脑上打开 Clash。连接会使用家庭 Wi-Fi 代理和仅本机控制，可能断开小火箭。" }
        if !homeStep.isEmpty { return "保持 iPhone 解锁。麦克风和屏幕共享尚未启动。" }
        if reconnect != nil { return "连接期间请让 iPhone 保持竖屏。" }
        if showVPNWarning { return model.vpnRecoveryHint }
        if resumingSetup {
            if recovery == .verification && DeviceTrust.enabled {
                if let checkpoint = model.failedPhoneCheck?.route.checkpoint,
                   checkpoint.deviceTrustCode != nil, let hint = checkpoint.guidance { return hint }
                return "专用信任已保存。请在“设置 → 本机 VPN → 独立手机控制”查看上次检查结果。"
            }
            return recovery.guidance
        }
        if let issue = live.issue { return issue.hint }
        if live.active { return live.quietInput || live.paused ? live.message : live.note?.text ?? live.message }
        if account.busy {
            if account.code.isEmpty { return "请在 OpenAI 页面完成登录。" }
            return copied ? "把验证码粘贴到 OpenAI 页面并批准请求，然后轻点“完成”返回。" : "一键复制验证码并打开 OpenAI。"
        }
        if !account.signedIn {
            return canStart ? "选择要在 Skydive 中使用的账号。" : "登录后即可检查你是否有权使用 Skydive。"
        }
        if connectedBeforeSetup { return "设置手机控制后，即可使用语音指令。" }
        if account.checkingAccess || needsInitialCheck { return "屏幕共享和麦克风均已关闭。" }
        if account.skydiveAccessDenied {
            switch account.denialCheck {
            case .unavailable: return "当前账号暂时无法使用 Skydive。请切换账号或稍后再试。"
            case .unknown: return account.accessFailure?.hint ?? "无法验证 Skydive 访问权限。请检查网络后重试。"
            case .saveFailed: return "无法保存检查结果。请解锁 iPhone 后重试。"
            default: return "ChatGPT 拒绝了本次会话（HTTP 403）。请重新检查 Skydive 权限或切换账号。"
            }
        }
        if account.availability == .unavailable {
            return "此 ChatGPT 账号暂时无法使用 Skydive。请切换账号或稍后再试。"
        }
        if account.needsAccessDecision, let failure = account.accessFailure { return failure.hint }
        if account.requiresAccessRecheck {
            return "ChatGPT 拒绝了会话（HTTP 403）。请换用能访问 ChatGPT 的网络，再检查权限。"
        }
        if account.needsAccessDecision {
            return "请检查网络后重试。如果选择继续，Skydive 会在会话开始时验证访问权限。"
        }
        if account.availability == .unknown && account.accessFailure == .malformed && !canStart {
            return "可继续设置手机。开始会话时，服务端会确认账号权限。"
        }
        return canStart ? "会话期间，ChatGPT 可以听到你的声音并看到你的屏幕。" : "设置屏幕共享和触控功能。"
    }
    private var showsReply: Bool {
        live.active && live.note != nil && live.issue == nil && !live.quietInput && !live.paused
    }

    private var actionTitle: String {
        if reconnect != nil { return "取消" }
        if account.busy { return "取消登录" }
        if !account.signedIn { return "使用 ChatGPT 继续" }
        if account.checkingAccess || needsInitialCheck { return "正在检查权限…" }
        if account.skydiveAccessDenied { return "重新检查权限" }
        if account.availability == .unavailable { return "切换 ChatGPT 账号" }
        if account.needsAccessDecision { return "重新检查" }
        if recovery != .none { return "继续设置" }
        return canStart ? "开始共享" : "设置手机控制"
    }

    private func handleShortcut() {
        guard phase == .active, SkydiveLaunch.shared.consume() else { return }
        #if SKYDIVE_EMBEDDED_VPN
        guard homeRequest == nil else { return }
        #endif
        SupportTrace.log(.app,"前台收到操作按钮或快捷指令请求",.info,
            [.active:live.active ? 1 : 0,.pending:reconnect != nil ? 1 : 0,.confirmed:shortcutConsent ? 1 : 0])
        guard !live.active, reconnect == nil, !account.busy, !setup, !localTest, !pictureGuide, !connectionHelp,
              !share, !explainNotifications, !resumeAfterNotifications, !inbox.presented, page == nil else { return }
        account.restoreIfNeeded()
        guard !account.skydiveAccessDenied, !account.needsAccessDecision, !needsInitialCheck else { return }
        if settings {
            settings = false
            problem = canStart ? "设置已关闭。准备好后请轻点“开始共享”。" : ""
            return
        }
        guard !compose, initialText.isEmpty, live.startApp == nil else {
            problem = "请核对起始应用和待发文字，手动开始共享。"
            return
        }
        beginSharing(fromShortcut:true)
    }

    private func startLogin(usingCode: Bool) {
        guard choosingLogin, login == nil else { return }
        SupportTrace.log(.account,usingCode ? "请求验证码登录" : "请求浏览器登录")
        problem = ""
        login = Task { @MainActor in
            defer { login = nil }
            copied = false
            do {
                if usingCode { try await account.login() }
                else { try await account.browserLogin(browser: SharedBrowser.current()) }
                SupportTrace.log(.account,"登录授权返回",.info,[.signedIn:account.signedIn ? 1 : 0])
                await checkAccess()
            } catch {
                SupportTrace.failure(.account,"登录未完成",error)
                let cancelled = Task.isCancelled || error is CancellationError
                if !cancelled { problem = error.localizedDescription }
            }
        }
    }

    private func beginSharing(fromShortcut: Bool) {
        SupportTrace.log(.session,"请求开始共享",.info,[.fromShortcut:fromShortcut ? 1 : 0,
            .signedIn:account.signedIn ? 1 : 0, .denied:account.skydiveAccessDenied ? 1 : 0,
            .ready:canStart ? 1 : 0, .pending:account.checkingAccess ? 1 : 0])
        // Check access on the current network before starting phone or VPN setup.
        if !account.signedIn {
            // A shortcut may surface login but must never initiate authorization.
            if !fromShortcut { startLogin(usingCode:false) }
        }
        else if account.checkingAccess || needsInitialCheck { return }
        else if account.skydiveAccessDenied {
            guard !fromShortcut else { return }
            Task { await recheckDeniedAccess() }
        }
        else if account.availability == .unavailable { confirmAccountSwitch = true }
        else if account.needsAccessDecision { Task { await checkAccess(retry:true) } }
        else if !canStart { problem = ""; setup = true }
        else if fromShortcut && !shortcutConsent { share = true }
        else { startSession() }
    }

    private func startSession(checkNotifications: Bool = true) {
        guard canStart else { return }
        SupportTrace.log(.session,"进入会话准备",.info,[.active:live.active ? 1 : 0,.pending:reconnect != nil ? 1 : 0])
        if !sawGuide {
            sharingGuide = true
            return
        }
        guard reconnect == nil, !live.active, account.signedIn, !account.skydiveAccessDenied, !account.needsAccessDecision, !needsInitialCheck else { return }
        problem = ""
        restoreFailed = false
        live.clearSessionMessage()
        reconnect = Task { @MainActor in
            defer { reconnect = nil }
            if checkNotifications && alwaysNotify {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                guard !Task.isCancelled, phase == .active else { return }
                if settings.authorizationStatus == .notDetermined {
                    explainNotifications = true
                    return
                }
            }
            let tap = ProcessInfo.processInfo.systemUptime
            do {
                guard !Task.isCancelled else { return }
                async let interfaces = CellularStartup.Path.sample()
                let meter = Task { await account.usage() }
                do {
                    if try await !model.resumeCellularLink() {
                        try await model.restorePhone()
                    }
                }
                catch {
                    if let issue = error as? GlideReconnectError {
                        SupportTrace.log(.link,"恢复手机失败",.error,tags:[issue])
                    } else if let issue = error as? DiscoveryIssue {
                        SupportTrace.log(.link,"配对设备发现失败",.error,tags:[issue])
                    } else { SupportTrace.failure(.link,"恢复手机被中断",error) }
                    meter.cancel(); throw error
                }
                await model.allowCellularRestart(on: interfaces)
                SupportTrace.log(.link,"手机就绪检查返回",.info,[.elapsedMs:SupportTrace.since(tap),
                    .ready:model.readyToStream ? 1 : 0,.background:model.backgrounded ? 1 : 0])
                guard !Task.isCancelled, phase == .active, !model.backgrounded,
                      account.signedIn, !account.skydiveAccessDenied else {
                    meter.cancel()
                    if !model.closing { await model.stop() }
                    return
                }
                live.start(model,account,meter:meter,tappedAt:tap,firstText:initialText)
                initialText = ""
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                defer { restoreFailed = !problem.isEmpty && !Task.isCancelled }
                if DeviceTrust.enabled, model.failedPhoneCheck?.route.checkpoint.deviceTrustCode != nil {
                    recovery = .verification
                    return
                }
                if let issue = error as? DiscoveryIssue {
                    if let step = PhoneSetupRecovery(issue:issue) { recovery = step }
                    else { problem = issue.guidance }
                    return
                }
                switch error as? GlideReconnectError {
                case .pairing, .choose: setup = true
                case .tunnel: recovery = .vpn
                case .network: problem = "请检查蜂窝数据或 Wi-Fi，以及 Skydive 的“本地网络”权限，然后重试。"
                case .busy: problem = "手机控制正忙，请稍后重试。"
                default:
                    switch model.lastFailure {
                    case .peerAuthenticationFailed, .pairingRejected: recovery = .pairAgain
                    case .needsPairing, .corruptPairingRecord:
                        problem = "Skydive 无法验证配对。请打开“设置”中的“手机控制”重新配对。"
                    case .developerImageUnavailable, .developerImageIncompatible:
                        problem = "打开“设置 → 手机控制 → 重新连接 → 准备 iPhone”，安装开发者镜像。"
                    case .developerModeDisabled: problem = "请在“设置 → 隐私与安全性”中打开“开发者模式”。"
                    case .secureConnectionFailed: recovery = .verification
                    case .deviceLocked: problem = "请解锁这台 iPhone 后重试。"
                    default: problem = "Skydive 无法连接这台 iPhone。请在“设置 → 网络诊断”检查本机服务后重试。"
                    }
                }
            }
        }
    }

    private func openLiveReply() {
        if let note = live.unreadUpdate ?? live.note {
            live.markUpdateRead()
            if let saved = inbox.items.first, saved.note == note { inbox.open(saved.id) }
            else { expandedReply = PresentedReply(text:note.text) }
        } else {
            inbox.open(inbox.items.first?.id)
        }
    }

    @ViewBuilder private var instructionControls: some View {
        if live.streaming || (!live.active && account.signedIn && canStart && reconnect == nil) {
            Button {
                draftText = live.active ? "" : initialText
                compose = true
            } label: {
                Label(live.active ? (live.waitingForText ? "文字待发 · 查看" : "发送文字指令") :
                        (initialText.isEmpty ? "说话或打字 · 起始画面" : "已准备首条文字指令"),
                      systemImage:"keyboard")
                    .font(.subheadline).frame(minHeight:40)
            }
        }
    }

    private var instructionPanel: some View {
        NavigationStack {
            Form {
                if !live.active {
                    Section("起始画面") {
                        NavigationLink {
                            PairedAppsView(model:model,live:live)
                        } label: {
                            LabeledContent("选择",value:live.startApp ?? "手机桌面")
                        }
                        Text("共享获准并取得新画面后，仅尝试打开一次。指定起点不改变之后的桌面点击偏好。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    TextField("例如，打开计算器，算 36 加 27",text:$draftText,axis:.vertical)
                        .lineLimit(3...7)
                        .autocorrectionDisabled()
                        .privacySensitive()
                        .onChange(of:draftText) { _, text in
                            if text.count > 1600 { draftText = String(text.prefix(1600)) }
                        }
                    if live.active && live.waitingForText {
                        Button("取消待发指令",role:.destructive) { live.cancelText(); compose = false }
                    }
                } header: { Text(live.active ? "文字指令" : "首条文字指令（可选）") } footer: {
                    Text(live.active ? "共享中的文字和键盘可能在画面中可见。点待发后请手动返回目标应用，取得新画面后仅提交一次。请勿输入敏感信息。" : "仅保留在本次应用进程中。开始共享并切到目标画面后发送至 OpenAI。留空可只用语音。")
                }
                if !live.active { NavigationLink("预览语音练习场") { VoicePracticePreview() } }
            }
            .navigationTitle("说话或打字")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { compose = false } }
                ToolbarItem(placement:.confirmationAction) {
                    Button(live.active ? "设为待发" : "完成") {
                        if live.active { live.queueText(draftText) } else { initialText = draftText }
                        compose = false
                    }.disabled(live.active && (!live.streaming || draftText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty))
                }
            }
        }
    }

    private var sessionControls: some View {
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing:10)) : AnyLayout(HStackLayout(spacing:10))
        return layout {
            if live.connected {
                if live.streaming {
                    Button { live.toggleMic() } label: {
                        Image(systemName: live.micMuted ? "mic.slash.fill" : "mic.fill")
                            .frame(width:46,height:46).background(blue.opacity(0.08),in:Circle())
                    }
                    .accessibilityLabel(live.micMuted ? "取消麦克风静音" : "仅静音麦克风")
                }
                Button {
                    if live.paused { live.resumeFromButton(model) } else { live.pause() }
                } label: {
                    Label(live.needsUnmute ? "取消静音并继续" : live.paused ? "继续" : "暂停",
                          systemImage:live.paused ? "play.fill" : "pause.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal,20).padding(.vertical,10)
                        .frame(minWidth:100,minHeight:46)
                        .background(blue.opacity(0.08),in:Capsule())
                        .contentShape(Capsule())
                }
            }
            Button {
                live.stop(allowCellularRestart:true)
            } label: {
                Label("停止",systemImage:"stop.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal,20).padding(.vertical,10)
                    .frame(minWidth:100,minHeight:46)
                    .background(blue.opacity(0.08),in:Capsule())
                    .contentShape(Capsule())
            }
            .accessibilityLabel("结束会话")
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 690 || textSize >= .xxLarge
            let replySpacing = compact ? 20.0 : min(56,geo.size.height * 0.07)
            let prioritizeVPNCheck = showVPNWarning && account.signedIn && !offerHomeConnect
            let primaryTitle = offerHomeConnect ? "连接家庭模式" :
                (prioritizeVPNCheck ? (model.checkingVPN ? "正在检查…" : "重新检查") : actionTitle)
            let content = VStack(spacing:0) {
                HStack(spacing:7) {
                    Image("SkydiveMark").resizable().frame(width:23,height:23)
                    Text("Skydive")
                }
                    .font(.title2.bold())
                    .contextMenu { if traceEnabled { FaultMarkerMenu { problemMarked = true } } }
                    .padding(.top,compact ? 16 : 26)
                    .frame(maxWidth:.infinity)
                    .overlay(alignment:.topLeading) {
                        if account.signedIn {
                            Button { SupportTrace.log(.app,"打开回复列表"); inbox.open() } label: {
                                Image(systemName:"bubble.left.and.text.bubble.right").font(.title3).padding(12)
                            }.accessibilityLabel("回复").padding(.top,14).disabled(reconnect != nil)
                        } else if choosingLogin {
                            Button { showSignInDetails = true } label: {
                                Image(systemName:"info.circle").font(.title3)
                                    .frame(width:44,height:44).contentShape(Rectangle())
                            }.accessibilityLabel("关于登录").padding(.top,14)
                        }
                    }
                    .overlay(alignment:.topTrailing) {
                        Button { SupportTrace.log(.app,"打开设置"); settings = true } label: {
                            Image(systemName:"gearshape").font(.title3)
                                .frame(width:44,height:44)
                                .contentShape(Rectangle())
                        }.accessibilityLabel("设置")
                        .padding(.top,14).disabled(account.busy || account.checkingAccess || reconnect != nil)
                    }
                if !showsReply {
                    Spacer(minLength:compact ? 12 : 30)
                }
                let d = min(orbSize,geo.size.width*0.46,geo.size.height*(compact ? 0.15 : 0.25))
                if showVPNWarning {
                    Image("LaunchBloom").resizable().frame(width:d * 0.8,height:d * 0.8)
                        .overlay(alignment:.bottomTrailing) {
                            Image(systemName:"network.slash").font(.title2.bold())
                                .foregroundStyle(ink).padding(10)
                                .background(Color(red:1,green:0.93,blue:0.78),in:Circle())
                                .overlay { Circle().strokeBorder(.white,lineWidth:2) }
                        }.accessibilityHidden(true)
                } else {
                    SkydiveBloom(size:d,listening:live.streaming,
                                 visible:!setup && !settings && page == nil && !share && !account.busy && !confirmAccountSwitch)
                        .scaleEffect(reduceMotion ? 1 : (live.streaming ? 1.055 : (live.active || reconnect != nil ? 0.96 : 1)))
                        .animation(reduceMotion ? nil : .spring(duration:0.45,bounce:0.19),value:live.streaming)
                        .animation(reduceMotion ? nil : .easeInOut(duration:0.22),value:live.active || reconnect != nil)
                        .overlay(alignment:.bottomTrailing) {
                            if connectedBeforeSetup {
                                Image(systemName:"checkmark.circle.fill")
                                    .symbolRenderingMode(.palette).foregroundStyle(.white,Color(red:0.05,green:0.54,blue:0.35))
                                    .font(.system(size:d * 0.27)).padding(3).background(.white,in:Circle())
                                    .accessibilityHidden(true)
                            } else if (account.skydiveAccessDenied || account.availability == .unavailable) && !live.active {
                                let badgeSize = d * 0.23
                                Image(systemName:"xmark")
                                    .font(.system(size:badgeSize * 0.39,weight:.bold))
                                    .foregroundStyle(Color(red:0.48,green:0.27,blue:0.05))
                                    .frame(width:badgeSize,height:badgeSize)
                                    .background(Color(red:1,green:0.93,blue:0.78),in:Circle())
                                    .overlay { Circle().strokeBorder(.white,lineWidth:2) }
                                    .padding([.trailing,.bottom],d * 0.05)
                                    .accessibilityHidden(true)
                            }
                        }
                        .modifier(SkydiveArrival(size:d, viewport:geo.size, insets:geo.safeAreaInsets, skip:skipArrival))
                        .zIndex(1)
                        .padding(.vertical,showsReply ? replySpacing : 0)
                }
                Text(title)
                    .font(showsReply ? .headline : .system(size:30,weight:.bold))
                    .tracking(showsReply ? 0 : -0.9)
                    .frame(maxWidth:showsReply ? 320 : nil,alignment:showsReply ? .leading : .center)
                    .padding(.top,showsReply ? 0 : compact ? 16 : 40)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.2),value:title)
                let subtitleText = Text(verbatim:subtitle)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.2),value:subtitle)
                    .font(.body).lineSpacing(3).foregroundStyle(ink.opacity(0.73))
                    .multilineTextAlignment(showsReply ? .leading : .center)
                    .frame(maxWidth:320,alignment:showsReply ? .leading : .center)
                    .fixedSize(horizontal:false,vertical:true)
                Group {
                    if showsReply {
                        let reply = subtitleText
                            .privacySensitive()
                            .accessibilityIdentifier("session-reply")
                        if textSize.isAccessibilitySize {
                            reply
                        } else {
                            ViewThatFits(in:.vertical) {
                                reply
                                ScrollView { reply }.frame(maxWidth:320)
                            }
                            .frame(maxHeight:geo.size.height * 0.26)
                        }
                    } else {
                        subtitleText
                    }
                }.padding(.top,12)
                if account.signedIn && account.skydiveAccessDenied && !account.busy &&
                    !live.active && reconnect == nil {
                    Link(
                        "查看谁能使用 Skydive",
                        destination: URL(string:"https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows")!
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight:44)
                }
                if let update = live.unreadUpdate {
                    Button(action:openLiveReply) {
                        Label(update.kind == .help ? "查看协助请求" : "阅读最新回复",
                              systemImage:"envelope.badge.fill")
                    }.buttonStyle(.bordered).padding(.top,10)
                }
                if live.active && returnedFromSession && (!alwaysNotify || !live.bannersAvailable) {
                    Button("没收到通知？") { showNotifications = true }
                        .font(.subheadline).padding(.top,8)
                }
                if !account.code.isEmpty {
                    Text(account.code).font(.title2.monospaced().bold()).privacySensitive().padding(.vertical,14)
                    Button {
                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:account.code]],
                            options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
                        copied = true
                        page = ApprovalPage(url:URL(string:"https://auth.openai.com/codex/device")!)
                    } label: {
                        Label("复制验证码并打开 OpenAI",systemImage:"doc.on.doc")
                    }.buttonStyle(.borderedProminent)
                } else if account.busy || account.checkingAccess {
                    ProgressView().padding(.top,16)
                }
                if !live.active && !account.busy && reconnect == nil {
                    if !problem.isEmpty { Text(problem).foregroundStyle(.red).padding(.top,16) }
                    else if showVPNWarning && !offerHomeConnect {
                        VPNRecoveryActions(model:model, showCheckAgain: !prioritizeVPNCheck) {
                            model.clearVPNWarning()
                            model.localConnection.disconnect()
                            Task { await model.stop() }
                        }
                    }
                    else if !resumingSetup && !account.requiresAccessRecheck && !live.message.isEmpty && account.signedIn && !account.skydiveAccessDenied {
                        Text(live.message).font(.subheadline).foregroundStyle(.secondary).padding(.top,14)
                    }
                }
                Spacer(minLength:compact ? 16 : 40)
                if connectedBeforeSetup || resumingSetup {
                    Label("屏幕共享和麦克风均已关闭。",systemImage:"lock.fill")
                        .font(.footnote).foregroundStyle(ink.opacity(0.75)).padding(.bottom,20)
                }
                if live.speech.playing {
                    Button("停止朗读") { live.speech.interrupt() }.frame(minHeight:44)
                } else if !live.active && account.signedIn && canStart && reconnect == nil && !showVPNWarning &&
                    !account.skydiveAccessDenied && !account.needsAccessDecision && !account.requiresAccessRecheck {
                    SpeakRepliesSwitch(speech: live.speech)
                    if live.speech.enabled { ReplyVolumeWarning() }
                }
                if live.active {
                    if live.speech.enabled { ReplyVolumeWarning() }
                    sessionControls
                } else {
                    Button {
                        if offerHomeConnect { requestHomeConnection() }
                        else if prioritizeVPNCheck { model.checkVPNReachability() }
                        else if let reconnect { reconnect.cancel() }
                        else if account.busy { login?.cancel() }
                        else { beginSharing(fromShortcut:false) }
                    } label: {
                        HStack(spacing:10) {
                            if offerHomeConnect {
                                Image(systemName:"house.fill").font(.title3.weight(.semibold))
                            } else if prioritizeVPNCheck || account.skydiveAccessDenied {
                                Image(systemName:"arrow.clockwise").font(.title3.weight(.semibold))
                            } else if account.availability == .unavailable {
                                Image(systemName:"person.crop.circle").font(.title3.weight(.semibold))
                            } else if reconnect == nil && !account.busy && !account.needsAccessDecision && account.signedIn && canStart {
                                Image(systemName:"waveform").font(.title3.weight(.semibold))
                            }
                            Text(primaryTitle).font(.headline)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal,20).padding(.vertical,15)
                        .frame(maxWidth:.infinity,minHeight:60)
                        .background {
                            Capsule().fill(LinearGradient(colors:[Color(red:0.07,green:0.42,blue:0.92),blue,Color(red:0.18,green:0.23,blue:0.78)],
                                startPoint:.topLeading,endPoint:.bottomTrailing))
                                .overlay(Capsule().strokeBorder(.white.opacity(0.24),lineWidth:1))
                                .shadow(color:blue.opacity(0.20),radius:14,y:7)
                        }
                        .contentShape(Capsule())
                    }.buttonStyle(.plain).frame(maxWidth:380)
                    .disabled(account.checkingAccess || needsInitialCheck || (prioritizeVPNCheck && model.checkingVPN))
                    #if SKYDIVE_EMBEDDED_VPN
                    if offerHomeReturn && reconnect == nil && !account.busy && !account.checkingAccess {
                        Button(action: returnFromHome) {
                            Label(model.hasSession ? "结束控制并切回小火箭" : "切回小火箭",
                                  systemImage: "arrow.uturn.backward")
                        }.frame(minHeight:44)
                    }
                    if offerHomeConnect {
                        Button(canStart ? "沿用当前 VPN 开始共享" : "使用其他方式连接") {
                            beginSharing(fromShortcut:false)
                        }.font(.subheadline).frame(minHeight:44)
                    }
                    #endif
                    if prioritizeVPNCheck {
                        Button("仍要尝试") { beginSharing(fromShortcut:false) }
                            .frame(minHeight:44)
                    } else if account.skydiveAccessDenied && !account.checkingAccess && !account.busy {
                        Button("切换 ChatGPT 账号") {
                            confirmAccountSwitch = true
                        }.frame(minHeight:44)
                    } else if account.needsAccessDecision && !account.checkingAccess {
                        if account.availability == .unavailable {
                            Button("重新检查") { Task { await checkAccess(retry:true) } }
                                .frame(minHeight:44)
                        } else if account.requiresAccessRecheck || account.accessFailure == .unauthorized {
                            Button("切换 ChatGPT 账号") { confirmAccountSwitch = true }
                                .frame(minHeight:44)
                        } else {
                            Button("跳过检查并继续") {
                                account.continueWithoutCheck()
                                if !canStart { setup = true }
                            }.frame(minHeight:44)
                        }
                    }
                }
                if !live.active && reconnect == nil && account.signedIn && !account.busy && !account.checkingAccess {
                    HStack(spacing: 22) {
                        Button { connectionHelp = true } label: {
                            Label("连接助手", systemImage: "network")
                        }
                        if !model.hasSession && !account.skydiveAccessDenied && !account.needsAccessDecision &&
                            !account.requiresAccessRecheck && !needsInitialCheck {
                            Button { pictureGuide = true } label: {
                                Label("看图指导", systemImage: "photo")
                            }
                        }
                    }.frame(minHeight: 44)
                }
                if !live.active && choosingLogin {
                    Button("改用验证码登录") { startLogin(usingCode:true) }
                        .font(.subheadline).frame(minHeight:44).padding(.top,8)
                    if canStart {
                        Button("测试手机控制") { localTest = true }.frame(minHeight:44)
                    }
                } else if offerSessionTest {
                    Button("测试手机控制") { self.localTest = true }
                        .frame(minHeight:44)
                        .accessibilityIdentifier("session.testPhoneControl")
                } else if connectedBeforeSetup {
                    Button("使用其他账号") { confirmAccountSwitch = true }.frame(minHeight:44)
                }
                if !live.active && reconnect == nil && account.signedIn && canStart {
                    Button("如何共享屏幕") { sharingGuide = true }.font(.footnote)
                }
                instructionControls
                if live.streaming {
                    CallIndicators(live:live)
                    Label(live.micMuted || live.speech.speakerMuted ? "正在共享屏幕 · 麦克风已暂停" : "正在向 OpenAI 共享屏幕和麦克风音频",systemImage:"dot.radiowaves.left.and.right")
                        .font(.footnote).foregroundStyle(ink.opacity(0.75)).padding(.top,18)
                } else if !live.active && account.signedIn && canStart && reconnect == nil && !account.skydiveAccessDenied && !account.needsAccessDecision {
                    if showAccessConfirmation && live.issue == nil && !showVPNWarning {
                        accessConfirmation.padding(.top,18).transition(.opacity)
                    } else {
                        Text(live.issue == nil && !showVPNWarning ? "随时可以暂停或结束" : "会话期间，ChatGPT 可以听到你的声音并看到你的屏幕。").font(.footnote).foregroundStyle(ink.opacity(0.67))
                            .padding(.top,18)
                    }
                }
                Color.clear.frame(height:compact ? 12 : 30).accessibilityHidden(true)
            }.padding(.horizontal,24)
            if live.active || account.signedIn || offerSessionTest || choosingLogin || resumingSetup || connectedBeforeSetup || account.skydiveAccessDenied || account.needsAccessDecision || showVPNWarning || textSize.isAccessibilitySize || (UIDevice.current.userInterfaceIdiom == .pad && compact) {
                ScrollView { content.frame(minHeight:geo.size.height) }
                    .scrollBounceBehavior(.basedOnSize)
            } else {
                content.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .coordinateSpace(name:"home")
        #if SKYDIVE_EMBEDDED_VPN
        .alert(item:$homeRequest) { request in
            Alert(title: Text("允许家庭模式连接这台电脑？"),
                  message: Text("将通过 Wi-Fi 代理 \(request.relay.host) 检查 ChatGPT，再启用仅本机控制。这可能断开小火箭。以后点击连接会复用这项许可。可在「本机 VPN」撤回，开始共享仍由你决定。"),
                  primaryButton: .default(Text("允许并记住")) {
                      guard offerHomeConnect, phase == .active, request.context.stillValid,
                            HomeRelay.current() == request.relay else {
                          problem = HomeLinkFailure.switched.localizedDescription
                          return
                      }
                      UserDefaults.standard.set(request.relay.token, forKey: HomeRelay.approvalKey)
                      connectAtHome(request)
                  }, secondaryButton: .cancel(Text("取消")))
        }
        #endif
        .sheet(isPresented:$compose,onDismiss:{ draftText = "" }) { instructionPanel }
        .task(id:account.availability) {
            guard account.availability == .available else {
                showAccessConfirmation = false
                return
            }
            withAnimation(reduceMotion ? nil : .spring(duration:0.3,bounce:0.18)) {
                showAccessConfirmation = true
            }
            AccessibilityNotification.Announcement("已确认 Skydive 访问权限").post()
            do { try await Task.sleep(for:.seconds(2)) } catch { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration:0.25)) {
                showAccessConfirmation = false
            }
        }
        .multilineTextAlignment(.center).foregroundStyle(ink).tint(blue)
        .background(LinearGradient(colors:[Color(red:0.88,green:0.94,blue:1),Color(red:0.98,green:0.99,blue:1)],startPoint:.top,endPoint:.bottom).ignoresSafeArea())
        .preferredColorScheme(.light)
        .onChange(of: phase) { _, next in
            if next != .active { model.endCellularRestart() }
        }
        .sensoryFeedback(.impact(weight:.light,intensity:0.75),trigger:live.connected) { was, now in !was && now }
        .sensoryFeedback(.impact(weight:.medium,intensity:0.85),trigger:live.connected) { was, now in was && !now }
        .onOpenURL { url in
            if url == SkydiveAttributes.replyURL { openLiveReply() }
        }
        .onChange(of:live.active) { _, active in
            if !active { returnedFromSession = false; compose = false; draftText = "" }
        }
        .onChange(of:account.signedIn) { _, signedIn in
            SupportTrace.log(.account,"登录状态变化",.info,[.signedIn:signedIn ? 1 : 0])
            if !signedIn {
                initialText = ""
                draftText = ""
                live.startApp = nil
                compose = false
                restoreFailed = false
                inbox.presented = false
                inbox.clear()
                live.clearSessionMessage()
                model.endCellularRestart()
            }
        }
        .sheet(isPresented:$sharingGuide, onDismiss:{
            guard continueFromGuide else { return }
            continueFromGuide = false
            guard phase == .active && !live.active else { return }
            sawGuide = true
            beginSharing(fromShortcut:false)
        }) {
            SharingGuide { continueFromGuide = true }
        }
        .sheet(isPresented:$inbox.presented) { ReplyHistory(live:live,inbox:inbox) }
        .sheet(isPresented:$showSignInDetails) {
            NavigationStack {
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        Text("Skydive 是非官方应用。OpenAI 可能会请你授权 Codex 访问。")
                        Text("Skydive 会检查访问权限，并将登录信息保存在钥匙串中，直到你退出登录。")
                        Text("登录不会启动屏幕共享或麦克风。")
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(24)
                }
                .navigationTitle("关于登录").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { showSignInDetails = false } }
            }.presentationBackground(Color(uiColor:.systemBackground))
            .presentationDetents([.medium,.large])
        }
        .sheet(item:$expandedReply) { reply in
            NavigationStack {
                ScrollView {
                    Text(verbatim:reply.text).privacySensitive().multilineTextAlignment(.leading)
                        .frame(maxWidth:.infinity,alignment:.leading).padding()
                }.navigationTitle("Skydive").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { expandedReply = nil } }
                    .safeAreaInset(edge:.bottom) {
                        if live.active {
                            Button("结束会话") {
                                live.stop()
                                expandedReply = nil
                            }.padding()
                        }
                    }
            }.presentationDetents([.medium,.large])
        }
        .sheet(isPresented:$showNotifications) {
            NavigationStack {
                SessionNotifications()
                    .toolbar { Button("完成") { showNotifications = false } }
            }.presentationDetents([.medium,.large])
        }
        .sheet(isPresented: $pictureGuide) {
            PictureGuideView(account: account)
        }
        .sheet(isPresented: $connectionHelp) {
            NavigationStack {
                LocalVPNView(model: model, allowSetup: !live.active && !account.skydiveAccessDenied &&
                    !account.needsAccessDecision && !account.needsInitialCheck(returning: returning))
                .toolbar { Button("完成") { connectionHelp = false } }
            }
        }
        .sheet(isPresented:$settings) {
            SkydiveSettings(model:model,account:account,live:live)
                .onDisappear { if !account.signedIn { problem = "" } }
        }
        .sheet(isPresented:$localTest) { PhoneTapCheck(model:model) }
        .sheet(isPresented:$setup,onDismiss:{ finishingSetup = false }) {
            NavigationStack {
                if finishingSetup {
                    NotificationSetup { setup = false }
                } else {
                    PhoneSetup(model:model,continueToNotifications:account.signedIn ? { finishingSetup = true } : nil)
                }
            }
        }
        .onChange(of:account.browserURL) { _, url in
            page = url.map { ApprovalPage(url:$0) }
        }
        .onChange(of:account.busy) { _, busy in
            if !busy { page = nil }
        }
        .sheet(item:$page,onDismiss:{
            if account.browserURL != nil { login?.cancel() }
        }) { browser in
            ApprovalBrowser(url:browser.url).ignoresSafeArea()
        }
        .alert("切换 ChatGPT 账号？",isPresented:$confirmAccountSwitch) {
            Button("退出登录",role:.destructive) {
                do {
                    try account.logout()
                    shortcutConsent = false
                    problem = ""
                } catch {
                    problem = error.localizedDescription
                }
            }
            Button("取消",role:.cancel) {}
        } message: {
            Text("退出后，请连接有权在 ChatGPT 中使用 Skydive 的账号。")
        }
        .sheet(isPresented:$explainNotifications) {
            NavigationStack {
                NotificationSetup {
                    explainNotifications = false
                    resumeAfterNotifications = true
                }
            }
        }
        .alert("允许通过“启动 Skydive”快捷指令开始共享吗？",isPresented:$share) {
            Button("开始聆听") { shortcutConsent = true; startSession() }
            Button("取消",role:.cancel) { }
        } message: {
            Text("每次新开会话时，你都需要批准屏幕共享。批准后，OpenAI 会收到麦克风音频和整个屏幕的画面，包括屏幕上显示的通知，直到你暂停或结束会话。")
        }
        .alert("已提交问题标记",isPresented:$problemMarked) {
            Button("好",role:.cancel) {}
        } message: { Text("结束会话后，可在“设置 → 诊断日志”导出最近标记前后的记录。") }
        .onChange(of:reconnect != nil,initial:true) { _, busy in
            SkydiveLaunch.shared.preparationChanged(busy)
        }
        .onChange(of:SkydiveLaunch.shared.pending,initial:true) { _,_ in handleShortcut() }
        .onChange(of:phase,initial:true) { _, phase in
            if phase == .active {
                live.returnedToApp()
                account.restoreIfNeeded()
                if needsInitialCheck && !account.checkingAccess {
                    Task {
                        guard needsInitialCheck else { return }
                        await checkAccess()
                    }
                }
            }
        }
        // SwiftUI may publish .inactive after the process has already
        // backgrounded. Request at UIKit's earlier edge when possible.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            if model.pairing { model.prepareForSettings() }
        }
        .onChange(of:phase) { _, phase in
            if phase == .background {
                #if SKYDIVE_EMBEDDED_VPN
                homeRequest = nil
                #endif
                resumeAfterNotifications = false
                returnedFromSession = live.streaming
                reconnect?.cancel()
                live.background(true)
            }
            if phase == .active {
                account.restoreIfNeeded()
                if model.chatGPTUnreachable { model.checkVPNReachability() }
            }
            if phase == .inactive && model.pairing {
                model.prepareForSettings()
            } else {
                model.sceneChanged(isBackground:phase == .background, streamingAudio:live.streaming)
            }
            if phase == .active { handleShortcut() }
        }
        // iOS can return the permission result before the scene becomes active.
        .onChange(of:resumeAfterNotifications && phase == .active) { _, ready in
            guard ready else { return }
            resumeAfterNotifications = false
            startSession(checkNotifications:false)
        }
    }
}

private struct SkydiveSettings: View {
    let model: ProbeModel
    let account: GlideAccount
    let live: GlideLive
    @Environment(\.dismiss) private var dismiss
    @AppStorage("skydive.shareConsent.v2") private var shortcutConsent = false
    @AppStorage(AppOpening.key) private var opening = AppOpening.desktop
    @AppStorage(SessionPrompt.modeKey) private var promptMode = SessionPromptMode.controls
    @State private var confirmSignOut = false
    @State private var enteringReviewCode = false
    @State private var incorrectReviewCode = false
    @State private var reviewCode = ""
    private let configuredReviewCode = Bundle.main.object(forInfoDictionaryKey: "SkyPhoneReviewCode") as? String ?? ""

    @State private var logoutError = false
    @State private var destination: Destination?
    @AppStorage("glide.connectedOnce") private var returning = false
    private enum Destination: String, Identifiable {
        case phone, usage, reviewerDemo, tapCheck
        var id: String { rawValue }
    }

    private func settingLabel(_ title: String, icon: String, color: Color, disclosure: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            Text(title).foregroundStyle(.primary)
            Spacer(minLength: 0)
            if disclosure {
                Image(systemName: "chevron.right")
                    .font(.footnote.bold())
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    var body: some View {
        NavigationStack {
            Form {
                if live.streaming {
                    Section {
                        Label(live.micMuted ? "正在共享屏幕 · 麦克风已静音" : "正在向 OpenAI 共享屏幕和麦克风音频",systemImage:"dot.radiowaves.left.and.right")
                    }
                }
                Section {
                    NavigationLink { PhoneReadiness(model:model,live:live,account:account) } label: {
                        settingLabel("一键授权与本机自检",icon:"checklist",color:.teal)
                    }.disabled(live.active)
                    NavigationLink { PairedAppsView(model:model,live:live) } label: {
                        settingLabel("全部应用与试开",icon:"square.grid.2x2.fill",color:.indigo)
                    }.disabled(live.active)
                    Button { destination = .phone } label: {
                        settingLabel("手机控制", icon: "iphone", color: .blue, disclosure: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(live.active || account.skydiveAccessDenied || account.needsAccessDecision ||
                              account.needsInitialCheck(returning:returning))
                    NavigationLink {
                        Form {
                            Section("设置操作按钮") {
                                Text("1. 打开 iPhone 的“设置”，选择“操作按钮”。")
                                Text("2. 滑动到“快捷指令”，轻点“选取快捷指令”。")
                                Text("3. 搜索并选择“启动 Skydive”。请勿选择系统的“打开 App”，它会直接切换应用。")
                            }
                            Section {
                                Text("按住操作按钮，已有会话或正在连接时会留在当前应用。已暂停的会话不会自动恢复。")
                                Text("新会话会打开 Skydive，请按提示解锁并批准共享。确认后，OpenAI 会接收屏幕和麦克风音频。")
                            }
                        }.navigationTitle("操作按钮")
                    } label: {
                        settingLabel("操作按钮", icon: "button.vertical.left.press", color: .indigo)
                    }
                    Button { destination = .usage } label: {
                        settingLabel("用量与历史记录", icon: "chart.bar.fill", color: .teal, disclosure: true)
                    }
                    .buttonStyle(.plain)
                    Picker("打开应用的方式",selection:$opening) {
                        ForEach(AppOpening.allCases,id:\.self) { Text($0.title).tag($0) }
                    }.disabled(live.active)
                    NavigationLink { SessionPromptView(live:live) } label: {
                        HStack {
                            settingLabel("内置提示词",icon:"text.bubble.fill",color:.purple)
                            Text(promptMode.title).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(live.active)
                    NavigationLink {
                        LocalVPNView(model: model, allowSetup: !live.active && !account.skydiveAccessDenied &&
                            !account.needsAccessDecision && !account.needsInitialCheck(returning: returning))
                    } label: {
                        settingLabel("本机 VPN", icon: "lock.shield", color: .indigo)
                    }
                    .disabled(live.active)
                    NavigationLink { NetworkDiagnosticsView(model: model) } label: {
                        settingLabel("网络诊断", icon:"network", color:.blue)
                    }
                    NavigationLink { SupportLogView(live:live) } label: {
                        settingLabel("诊断日志", icon:"waveform.path.ecg.rectangle.fill", color:.indigo)
                    }
                } header: {
                    Text("通用")
                } footer: {
                    if live.active {
                        Text("请先结束会话，再修改提示词、使用手机控制、运行设备测试或退出登录。")
                    }
                }
                Section {
                    NavigationLink { SessionNotifications() } label: {
                        settingLabel("通知", icon: "bell.fill", color: .red)
                    }
                    NavigationLink { MicrophoneCheck() } label: {
                        settingLabel("测试麦克风", icon: "mic.fill", color: .pink)
                    }
                    .disabled(live.active)
                    Button { destination = .tapCheck } label: {
                        settingLabel("测试手机控制", icon: "iphone.gen3.radiowaves.left.and.right", color: .blue, disclosure: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(live.active)
                } header: {
                    Text("设备检查")
                } footer: {
                    Text("通过当前本机通道测试屏幕采集、轻点、滑动和输入，不会启动 ChatGPT 会话。")
                }
                Section("剪贴板") {
                    Text("为粘贴长文本或表情符号，Skydive 会在这台 iPhone 上暂存剪贴板内容。除非你复制了新内容，否则会尝试恢复原内容。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if account.signedIn {
                    if shortcutConsent {
                        Section {
                            Button("下次运行快捷指令时询问") { shortcutConsent = false }
                        } footer: {
                            Text("仅适用于“启动 Skydive”快捷指令。每次共享屏幕前仍需你批准。")
                        }
                    }
                    Section {
                        Button("退出登录",role:.destructive) { confirmSignOut = true }
                            .disabled(live.active)
                    }
                }
                if !configuredReviewCode.isEmpty && !account.signedIn {
                    Section("帮助") {
                        Button("输入审核码") {
                            reviewCode = ""
                            enteringReviewCode = true
                        }
                    }
                }
                Section {
                    let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "—"
                    let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "—"
                    VStack(spacing: 5) {
                        HStack(spacing: 6) {
                            Image("SkydiveMark").resizable().frame(width: 18, height: 18)
                            Text("Skydive").fontWeight(.semibold)
                        }
                        Text("版本 \(version) · 构建号 \(build)")
                        Text("仅供个人使用的非官方客户端。")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
            }
            .scrollContentBackground(.hidden)
            .background {
                LinearGradient(colors: [.blue.opacity(0.11), .clear], startPoint: .top, endPoint: .center)
                    .background(Color(uiColor: .systemGroupedBackground))
                    .ignoresSafeArea()
            }
            .navigationTitle("设置")
            .toolbar { Button("完成") { dismiss() } }
            .sheet(item:$destination) { item in
                switch item {
                case .phone: NavigationStack { PhoneSetup(model:model) }
                case .usage: RunDetails(diagnostics:live.diagnostics,account:account)
                case .reviewerDemo: ReviewerDemo(model:model)
                case .tapCheck: PhoneTapCheck(model: model)
                }
            }
            .alert("输入审核码",isPresented:$enteringReviewCode) {
                SecureField("审核码",text:$reviewCode)
                    .keyboardType(.asciiCapable)
                Button("打开演示") {
                    if reviewCode.trimmingCharacters(in:.whitespacesAndNewlines) == configuredReviewCode {
                        destination = .reviewerDemo
                    } else {
                        incorrectReviewCode = true
                    }
                    reviewCode = ""
                }
                Button("取消",role:.cancel) { reviewCode = "" }
            }
            .alert("审核码不正确",isPresented:$incorrectReviewCode) {
                Button("好",role:.cancel) {}
            }
            .confirmationDialog("退出 Skydive？",isPresented:$confirmSignOut,titleVisibility:.visible) {
                Button("退出登录",role:.destructive) {
                    do { try account.logout(); shortcutConsent = false; dismiss() }
                    catch { logoutError = true }
                }
            }
            .alert("无法退出登录",isPresented:$logoutError) {
                Button("好",role:.cancel) {}
            } message: { Text("请解锁 iPhone 后重试。") }
        }
        .multilineTextAlignment(.leading)
    }
}

private struct RunDetails: View {
    let diagnostics: GlideDiagnostics
    let account: GlideAccount
    @State private var usage: AccountUsage?
    @State private var loading = true
    @State private var measuring = true
    @State private var history: [GlideReport] = []
    @State private var selected = 0
    @State private var confirmDelete = false

    private func label(_ index: Int) -> String {
        let stamp = history[index].startedAt?.formatted(date:.abbreviated,time:.standard) ?? "较早的会话"
        return index == 0 ? "最新 · " + stamp : stamp
    }
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                if account.signedIn {
                    Section("账号用量") {
                        if let usage {
                            ForEach(usage.windows.indices,id:\.self) { i in
                                let window = usage.windows[i]
                                VStack(alignment:.leading,spacing:5) {
                                    LabeledContent(window.label,value:"剩余 " + window.remaining)
                                    ProgressView(value:100-window.used_percent,total:100)
                                    Text("重置时间为 " + Date(timeIntervalSince1970:Double(window.reset_at)).formatted(date:.abbreviated,time:.shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } else if loading { ProgressView() }
                        else { Text("暂时无法获取账号限额。请下拉重试。") }
                    }
                }
                if history.indices.contains(selected) {
                    let run = history[selected]
                    Section("会话历史") {
                        Picker("会话记录",selection:$selected) {
                            ForEach(history.indices,id:\.self) { i in Text(label(i)).tag(i) }
                        }.pickerStyle(.navigationLink)
                        if let build = run.build { LabeledContent("构建号",value:build) }
                        LabeledContent("已发送的操作",value:String(run.accepted))
                        LabeledContent("已拒绝的指令",value:String(run.declined))
                        let helps = run.actions.filter { $0.notice == .help }
                        if let last = helps.last {
                            let resumed = run.actions.contains { $0.atMs > last.atMs && $0.result == .accepted }
                            LabeledContent("协助提示次数",value:String(helps.count))
                            LabeledContent("上次求助后是否有输入",value:resumed ? "是" : "无")
                        }
                        if let last = run.performance?.lastInputMs {
                            LabeledContent("距最后一次输入的时间",value:String(format:"%.1f 秒",Double(max(0,run.durationMs-last))/1000))
                        }
                        if let timeouts = run.performance?.navigationTimeouts {
                            LabeledContent("屏幕更新超时次数",value:String(timeouts))
                        }
                    }

                    Section {
                        LabeledContent("共享时长",value:"\(run.sharingMs/1000) 秒")
                        if let changes = run.usageChange, !changes.isEmpty {
                            ForEach(changes.indices,id:\.self) { i in
                                let change = changes[i]
                                let label = change.seconds == 604800 ? "每周" : "\(change.seconds/3600) 小时"
                                LabeledContent(label,value:change.points == 0 ? "未见明显变化" : String(format:"已用 %.2f%%",change.points))
                            }
                        } else if measuring && selected == 0 { Text("正在检查账号用量变化…").foregroundStyle(.secondary) }
                        else { Text("暂无可对比的用量数据。").foregroundStyle(.secondary) }
                    } header: { Text("预计用量") }
                    footer: { Text("根据运行期间的账号用量变化估算。其他会话、数值取整和更新延迟都可能影响结果。") }

                    if let perf = run.performance {
                        Section {
                            if let span = perf.inputSpanMs {
                                LabeledContent("首次至末次输入用时",value:String(format:"%.2f 秒",Double(span)/1000))
                            }
                            if let frames = perf.navigationFrames, frames > 0 {
                                LabeledContent("导航后屏幕更新时间",value:"平均 \((perf.navigationDelayMs ?? 0)/frames) 毫秒")
                            }
                            if let packets = perf.audioPackets {
                                LabeledContent("已发送的音频包",value:String(packets))
                                LabeledContent("已发送的视频包",value:String(perf.videoPackets ?? 0))
                                if let signal = perf.signalDetected {
                                    LabeledContent("WebRTC 信号",value:signal ? "已检测到" : "无声")
                                }
                                if let signal = perf.microphoneSignal {
                                    LabeledContent("麦克风信号",value:signal ? "已检测到" : "无声")
                                }
                                if let count = perf.audioRestarts {
                                    LabeledContent("麦克风重试次数",value:String(count))
                                }
                            }
                            if let taps = perf.tapFrames, taps > 0 {
                                LabeledContent("轻点后屏幕更新时间",value:"平均 \((perf.tapDelayMs ?? 0)/taps) 毫秒")
                            }
                            if let moving = perf.movingFrames {
                                LabeledContent("暂缓发送的动态帧",value:String(moving))
                            }
                            if let hits = perf.settleLimitHits {
                                LabeledContent("滚动等待达到 2 秒的次数",value:String(hits))
                            }
                            LabeledContent("已拦截的过期指令",value:String(run.actions.filter { $0.result == .oldView }.count))
                            LabeledContent("指令批次",value:String(perf.batches))
                            LabeledContent("等待画面用时",value:"\(perf.frameWaitMs) 毫秒")
                            LabeledContent("等待指令",value:String(format:"%.2f 秒",Double(perf.sleepMs)/1000))
                            LabeledContent("平均每帧处理时间",value:"\(perf.renderMs/max(1,perf.rendered)) 毫秒")
                            LabeledContent("已跳过的重复帧",value:String(perf.skipped))
                        } header: { Text("性能") }
                        footer: { Text("画面处理包括调整尺寸和检测重复帧。输入计时不含启动时间和最后的语音回复。") }
                    }
                    Section("会话") {
                        LabeledContent("结束原因",value:run.end?.displayName ?? "报告不完整")
                        if let code = run.serviceCode {
                            LabeledContent("服务错误",value:code)
                            if let matched = run.errorReferencesLastReply {
                                LabeledContent("错误是否关联上一条回复",value:matched ? "是" : "否")
                            }
                            if let ms = run.errorAfterReplyMs {
                                LabeledContent(ms < 0 ? "回复前出现错误" : "回复后出现错误",value:"\(abs(ms)) 毫秒")
                            }
                            if let ms = run.errorQueueMs { LabeledContent("错误排队时间",value:"\(ms) 毫秒") }
                        }
                        LabeledContent("持续时间",value:"\(run.durationMs/1000) 秒")
                        if let ms = run.phoneSetupMs { LabeledContent("手机设置",value:"\(ms) 毫秒") }
                        if let ms = run.firstSoundMs { LabeledContent("开始至首次发声",value:"\(ms) 毫秒") }
                        if let ms = run.connectionMs { LabeledContent("实时连接",value:"\(ms) 毫秒") }
                        LabeledContent("音频中断次数",value:String(run.interruptions))
                        LabeledContent("每秒屏幕帧数",value:String(format:"%.1f",run.fps))
                        LabeledContent("画面平均延迟",value:"\(run.meanFrameAgeMs) 毫秒")
                        LabeledContent("控制卡顿次数",value:String(run.stalls))
                    }
                    Section("时间线 · 最新优先") {
                        if run.omitted > 0 { Text("已省略 \(run.omitted) 条更早的事件") }
                        ForEach(run.actions.indices.reversed(),id:\.self) { i in
                            let action = run.actions[i]
                            RunEventRow(action:action)
                        }
                    }
                    Section {
                        Button("删除历史记录",role:.destructive) { confirmDelete = true }
                            .confirmationDialog("删除本机所有会话报告？",isPresented:$confirmDelete,titleVisibility:.visible) {
                                Button("删除所有报告",role:.destructive) {
                                    do { try diagnostics.delete(); dismiss() } catch { failed = true }
                                }
                            }
                        if failed { Text("无法删除报告。") }
                    } footer: {
                        Text("这台 iPhone 会保留最近 20 次的报告，只记录耗时和操作类别，不包含截图、音频、输入文字或回复。")
                    }
                } else {
                    Text("暂无报告。下次实时会话结束后，报告会保存在这里。")
                }
            }
            .navigationTitle("用量与历史记录")
            .task {
                history = diagnostics.history()
                usage = await account.usage()
                loading = false
                await diagnostics.waitForUsage()
                history = diagnostics.history()
                measuring = false
            }
            .refreshable { usage = await account.usage() }
            .toolbar { Button("完成") { dismiss() } }
        }
    }
}

private struct RunEventRow: View {
    let action: GlideReport.Action
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            HStack {
                Text(action.notice?.displayName ?? action.kind.displayName)
                    .font(.subheadline.weight(.medium))
                if let scroll = action.scroll { Text(scroll.displayName).font(.caption) }
                Spacer()
                Text(String(format:"%.2f 秒",Double(action.atMs)/1000)).monospacedDigit()
            }
            if action.notice == nil {
                Text("\(action.result.displayName) · \(action.durationMs) 毫秒")
                if let link = action.link { Text(link.label) }
                if let pickup = action.pickupMs, let service = action.serviceMs {
                    Text("接收用时 \(pickup) 毫秒 · 应用服务用时 \(service) 毫秒")
                }
                if let ms = action.screenMs { Text("屏幕在 \(ms) 毫秒后更新") }
                if action.timedOut == true { Text("屏幕更新超时").foregroundStyle(.orange) }
                if let delay = action.queueMs, delay > 0 { Text("已排队 \(delay) 毫秒") }
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

struct PhoneTapCheck: View {
    @AppStorage(DeviceTrust.statusKey) private var trustState = 0
    @AppStorage(PhoneSetupRecovery.key) private var recovery = PhoneSetupRecovery.none
    @AppStorage("glide.lastPhone") private var lastPhone: String?
    let model: ProbeModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var target = ProbeTargetControl()
    @AppStorage("practice.lastResult.124") private var lastCheck = "未测试"
    @State private var sample = ""
    @State private var checkingText = false
    @FocusState private var fieldFocused: Bool
    @State private var running = false
    @State private var passed = false
    @State private var status = ""
    @State private var interrupted = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    ProbeTargetButton(control: target, activated: passed, usesBloom: true) {
                        if running { model.testTargetActivated() }
                    }
                    .frame(width: 148, height: 148)
                    .overlay(alignment: .bottomTrailing) {
                        if passed {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 42))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .green)
                                .transition(.scale.combined(with: .opacity))
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .animation(reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.3), value: passed)
                    VStack(spacing: 8) {
                        Text(passed ? "测试通过" : "检查屏幕与触控")
                            .font(.title.bold())
                        if !passed {
                            Text(running ? "Skydive 会自动读取此验证码，无需手动输入。"
                                         : "保持竖屏，请勿触摸。Skydive 将轻点图标、向右滑动并输入三位随机数字。")
                                .foregroundStyle(.secondary)
                        }
                    }
                    // Keep the challenge legible for screen verification.
                    if running && !passed {
                        Text(model.challenge)
                            .font(.system(size: 30, weight: .bold, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.5)
                            .padding(.vertical, 12).padding(.horizontal, 14)
                            .background(.background, in: RoundedRectangle(cornerRadius: 16))
                    }
                    if checkingText {
                        TextField("随机数字测试",text:$sample)
                            .keyboardType(.asciiCapableNumberPad)
                            .textFieldStyle(.roundedBorder)
                            .focused($fieldFocused)
                            .autocorrectionDisabled()
                            .privacySensitive()
                    }
                    if !status.isEmpty {
                        Text(status).accessibilityIdentifier("settings.tapResult")
                    }
                }
                .padding(24)
                .padding(.top, 36)
                .multilineTextAlignment(.center)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 12) {
                    Text("屏幕画面仅保留在这台 iPhone 上。测试使用当前本机通道，不会启动 ChatGPT。")
                        .foregroundStyle(.secondary).font(.footnote)
                    if DeviceTrust.enabled && trustState >= 11 && !running && !passed && status.isEmpty {
                        Text("上次检查 · " + DeviceTrust.summary(trustState)).font(.footnote)
                    }
                    Button {
                        passed = false
                        interrupted = false
                        running = true
                    } label: {
                        Text(running ? "正在测试…" : (passed ? "再次测试" : "开始测试"))
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 56)
                            .foregroundStyle(.white)
                            .background(Color(red: 0.14, green: 0.35, blue: 0.88), in: RoundedRectangle(cornerRadius: 20))
                    }
                    .opacity(running || phase != .active ? 0.6 : 1)
                    .disabled(running || phase != .active)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .multilineTextAlignment(.center)
            }
            .background(LinearGradient(colors: [.cyan.opacity(0.12), .blue.opacity(0.06), .clear],
                                        startPoint: .top, endPoint: .bottom).ignoresSafeArea())
            .navigationTitle("测试手机控制")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() }.disabled(running) }
        }
        .interactiveDismissDisabled(running)
        .onChange(of: phase) { _, next in
            if running && next != .active {
                interrupted = true
                model.cancelSelfTap()
            }
        }
        .onDisappear { if running { model.cancelSelfTap() } }
        .task(id: running) {
            if running { await check() }
        }
    }

    @MainActor private func checkSwipeAndKeys() async throws {
        let targetBox = target.measure()
        guard let device = model.session, let point = targetBox.normalizedCenter,
              let geometry = model.latestFrame?.glideGeometry, geometry.orientation == .portrait else {
            throw CancellationError()
        }
        @MainActor func valid() -> Bool {
            !Task.isCancelled && !interrupted && running && phase == .active && !model.backgrounded &&
            !model.closing && model.readyToStream && model.session?.id == device.id &&
            model.latestFrame?.glideGeometry == geometry
        }
        let initial = target.swipes
        let x = Double(point.x), y = Double(point.y)
        guard x + 0.09 < 1 else { throw CancellationError() }
        try await PhoneInputDelivery.deliver(.swipe(fromX:x,fromY:y,toX:x+0.09,toY:y,duration:0.28),
            contextIsValid:{ valid() && target.measure() == targetBox },
            send:{ event in try await device.command(geometry.command(for:event)) })
        for _ in 0..<20 where target.swipes == initial { try await Task.sleep(for:.milliseconds(50)) }
        guard target.swipes > initial, valid() else { throw CancellationError() }
        lastCheck = "轻点、滑动通过"
        status = "正在核对随机输入…"
        sample = ""
        checkingText = true
        defer { fieldFocused = false; checkingText = false; sample = "" }
        try await Task.sleep(for:.milliseconds(150))
        guard valid() else { throw CancellationError() }
        fieldFocused = true
        try await Task.sleep(for:.milliseconds(550))
        let digits = String(Int.random(in:100...999))
        try await PhoneInputDelivery.deliver(.typeText(digits),acknowledgesKeyRelease:true,
            contextIsValid:{ valid() && fieldFocused },
            send:{ event in
                let command = try geometry.command(for:event)
                if case .character = event {
                    try await KeyRelease.send { try await device.command(command) }
                } else { try await device.command(command) }
            })
        for _ in 0..<20 where sample != digits { try await Task.sleep(for:.milliseconds(50)) }
        guard valid(), sample == digits else { throw CancellationError() }
        SupportTrace.log(.touch,"本机三项练习通过",.info,[.count:3])
    }

    private func check() async {
        enum TapCheckError: Error { case noFrame }
        defer { running = false }
        SupportTrace.log(.touch,"进入本机三项练习")
        guard !model.testing, !model.pairing, !model.closing, model.agentRun?.active != true else {
            status = "请先结束当前会话再测试。"
            SupportTrace.log(.touch,"本机练习等待会话结束",.warning)
            return
        }
        lastCheck = "本次未通过"
        let verificationPhone = recovery == .verification ? lastPhone : nil
        let previousStart = model.localConnection.manualStartGeneration
        status = "正在连接这台 iPhone…"
        do {
            try await model.restorePhone()
            try Task.checkCancellation()
            // Only retry a missing marker, which fails before input submission.
            // A newly delivered frame can still contain the previous sheet.
            let testedSession = model.session?.id
            let challenge = model.challenge
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            for attempt in 0..<3 {
                let start = Date()
                for _ in 0..<40 {
                    if interrupted || ContinuousClock.now >= deadline ||
                        (model.latestFrame?.metadata.receivedAt ?? .distantPast) > start { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard !interrupted, phase == .active, !Task.isCancelled,
                      model.challenge == challenge else { throw CancellationError() }
                guard ContinuousClock.now < deadline,
                      let received = model.latestFrame?.metadata.receivedAt, received > start else {
                    throw TapCheckError.noFrame
                }
                status = "正在检查屏幕与触控…"
                model.runSelfTap(target: target)
                while model.testing && !interrupted && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard !interrupted, !Task.isCancelled else { throw CancellationError() }
                guard !model.testing, !model.selfTapPassed, attempt < 2,
                      model.lastSelfTapBlocker == "markerNotFound" else { break }
            }
            if model.testing {
                status = "检查超时，未能确认轻点操作。"
            } else if model.selfTapPassed {
                // A voluntary test can resolve the same phone's failed verification.
                // Never dismiss a newer pairing or VPN request.
                guard let testedSession, model.session?.id == testedSession,
                      model.challenge == challenge, phase == .active, !model.closing else {
                    throw CancellationError()
                }
                if recovery == .verification, let verificationPhone {
                    guard lastPhone == verificationPhone,
                          model.session?.device.id.rawValue == verificationPhone else {
                        throw CancellationError()
                    }
                    recovery = .none
                }
                lastCheck = "轻点通过"
                status = "已验证轻点，正在检查滑动…"
                do {
                    try await checkSwipeAndKeys()
                    passed = true
                    lastCheck = "三项通过"
                    status = "轻点、滑动和输入均通过。跨应用与语音请在共享后另测。"
                } catch {
                    status = interrupted ? "已中断，未重放操作。" : lastCheck + "，其余操作未确认，请保持前台重试。"
                }
            } else if model.lastSelfTapBlocker == "markerNotFound" {
                status = "无法读取测试码。未发送轻点指令，请重试。"
            } else {
                status = model.lastSelfTapBlocker == nil ? "无法确认轻点操作。请重试。" : model.message
            }
        } catch is CancellationError {
            status = "检查已中断。请在前台重新测试，无需切换 VPN。"
        } catch TapCheckError.noFrame {
            status = "未收到新的屏幕画面。请保持 Skydive 打开并重试。"
        } catch {
            let checkpoint = model.failedPhoneCheck?.route.checkpoint
            if let code = checkpoint?.deviceTrustCode, let message = checkpoint?.guidance {
                status = message
                SupportTrace.log(.touch,"本机练习连接未通过",.warning,[.state:code])
            } else {
                status = (error as? DiscoveryIssue)?.guidance ?? "无法连接。请检查“手机控制”设置。"
                SupportTrace.log(.touch,"本机练习未接通",.warning)
            }
        }
        model.cancelSelfTap()
        if !model.closing { await model.stop() }
        // A successful tap hands a working route to Start sharing. Never
        // tear down a reused route or a profile restored on cold launch.
        if !passed && model.localConnection.manualStartGeneration != previousStart {
            model.clearVPNWarning()
            model.localConnection.disconnect()
        }
    }
}
