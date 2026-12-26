// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import PhoneProbeCore
import DeviceHubMedia
import SwiftUI
import DeviceHubClient
import DeviceHubCore
import NetworkExtension
import Network
import UIKit
import UserNotifications

// The last failed setup step belongs to the phone. Keep connectedOnce for
// account checks and the saved pairing. A test tap is optional.
enum PhoneSetupRecovery: String {
    static let key = "glide.phoneSetupRecovery"
    case none, vpn, verification, pairAgain

    init?(issue: DiscoveryIssue) {
        switch issue {
        case .vpnDisconnected: self = .vpn
        case .verificationFailed: self = .verification
        case .verificationRejected: self = .pairAgain
        case .localNetworkDenied, .noResponse, .browserStopped: return nil
        }
    }

    var guidance: String {
        switch self {
        case .none: ""
        case .vpn: "请允许访问本地网络，在“设置 → 本机 VPN”检查本机回环与外网，再重新连接。"
        case .verification: "本机控制尚未通过验证。请保留配对，在“设置 → 本机 VPN”检查回环，然后重新连接。"
        case .pairAgain: "这台 iPhone 拒绝了已保存的配对。请在开发者模式中重新配对。"
        }
    }
}

struct PhoneSetup: View {
    @Bindable var model: ProbeModel
    @State private var vpnChoice = VPNChoice()
    var continueToNotifications: (() -> Void)? = nil
    @State private var offerNotifications = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("glide.connectedOnce") private var returning = false
    @AppStorage(PhoneSetupRecovery.key) private var recovery = PhoneSetupRecovery.none
    @State private var setupFailure: SetupJourney.Reason?
    @Environment(\.scenePhase) private var phase
    @State private var stage: Stage = .welcome
    @State private var work: Task<Void,Never>?
    @State private var missingImage: DeviceSummary?
    @State private var preparingImage = false
    @State private var connectionSource: SetupJourney.ConnectionSource?
    @State private var phoneCheck: PhoneCheck?
    @State private var preparationStep: PreparationStep?
    @State private var issue = ""
    @State private var openSettings = false
    @State private var retryPair = false
    private enum DiscoveryStatus {
        case checking, visibleLocally, unavailable, notVisible, denied, stopped

        var message: String {
            switch self {
            case .checking: "正在检查本地网络…"
            case .visibleLocally: "本地网络已能发现 Skydive。请在“设置”中查看开发者模式。"
            case .unavailable: "无法开始查找设备。请检查网络连接和本地网络权限后重试。"
            case .notVisible: "未找到 Skydive 的配对服务。请检查网络连接和本地网络权限后重试。"
            case .denied: "本地网络访问受限。请打开 Skydive 的系统设置，开启“本地网络”，然后返回重试。"
            case .stopped: "已停止查找设备。如果仍看不到开发者模式，请重试。"
            }
        }
    }
    @State private var discoveryStatus: DiscoveryStatus = .checking
    @State private var retriedDiscovery = false
    @State private var helpExpanded = false
    @State private var returningFromNetworkSettings = false
    @State private var needsPairingRetry = false
    @State private var networkRecovery = SetupJourney.NetworkRecovery()
    @State private var handoff = SetupJourney.Handoff()
    @State private var nearbyHosts: NWBrowser?
    @State private var showModeHelp = false
    // Only the user can confirm the switch. A Bonjour result is not that confirmation.
    @State private var completedModeStep = false
    @State private var modeDisabled = false
    @State private var tools = false

    enum Stage: String {
        case welcome, starting, reveal, preparingPairing, pair, pairing, expired, choose, finding, ready, failed
        var progress: Int {
            switch self {
            case .welcome, .starting: 1
            case .reveal, .preparingPairing: 2
            default: 3
            }
        }
    }

    private var waitingForPeer: Bool {
        guard stage == .pairing, model.pairing, model.advertising,
              let attempt = model.pairingAttempt else { return false }
        return attempt.phase == .awaitingApproval && attempt.failure == nil && !attempt.expired()
    }

    private func recordHandoff(_ phase: ScenePhase) {
        if phase == .background {
            _ = handoff.leave(waitingForPeer: waitingForPeer, starting: stage == .pairing && (!model.pairing || !model.advertising))
        } else if phase == .active {
            let attempt = model.pairingAttempt
            let reachedPeer = attempt?.phase == .peerConnected || attempt?.phase == .saving ||
                attempt?.phase == .saved || attempt?.phase == .ready
            let expired = attempt?.failure == .backgroundDenied || attempt?.failure == .backgroundExpired || attempt?.failure == .timedOut ||
                attempt?.expired() == true
            _ = handoff.resume(waitingForPeer: waitingForPeer, reachedPeer: reachedPeer, expired: expired)
        }
    }

    private var needsModeCheck: Bool {
        modeDisabled || (!returning && !completedModeStep && model.devices.isEmpty && !model.hasSession)
    }

    private var busy: Bool { [.starting,.reveal,.preparingPairing,.pairing,.finding].contains(stage) }
    private var pairingStep: Bool { stage == .pair || stage == .pairing }
    private var showingMode: Bool { stage == .reveal || (stage == .welcome && modeDisabled) }
    private var compactHeader: Bool { pairingStep || showingMode }
    private var deviceName: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
    private var appName: String { Bundle.main.object(forInfoDictionaryKey:"CFBundleDisplayName") as? String ?? "Skydive" }
    private var title: String {
        switch stage {
        case .welcome:
            if modeDisabled { "开启开发者模式" }
            else if recovery == .pairAgain { "重新配对这台 iPhone" }
            else { returning ? "重新连接 iPhone" : "允许 Skydive 控制手机" }
        case .reveal: discoveryStatus == .denied ? "允许访问本地网络" : "开启开发者模式"
        case .preparingPairing: "正在准备配对"
        case .starting: "正在设置 Skydive"
        case .pair: "配对这台 \(deviceName)"
        case .pairing:
            model.pairingAttempt?.phase == .saving ? "正在保存配对" :
                (model.advertising ? "在设置中批准配对" : "正在启动配对")
        case .expired: model.pairingAttempt?.failure == .deviceLocked ? "设备已锁定" : "配对超时"
        case .choose: "当前使用的是哪台 iPhone？"
        case .finding: preparingImage ? "正在准备 iPhone" : "正在检查 iPhone"
        case .ready: "设置完成"
        case .failed: missingImage == nil ? "请再试一次" : (preparationStep == nil ? "准备手机控制" : "准备已停止")
        }
    }
    private var modeDetail: String { "\(appName) 需要此权限才能控制你的 \(deviceName)。" }
    private var detail: String? {
        switch stage {
        case .welcome:
            if modeDisabled { return modeDetail }
            if recovery == .pairAgain { return recovery.guidance }
            return returning ? "Skydive 将使用已保存的配对。请保持 iPhone 解锁和网络畅通。" : "Skydive 需要通过本地连接查看屏幕并代你轻点。何时向 OpenAI 共享画面由你决定。"
        case .reveal:
            return discoveryStatus == .denied ? "Skydive 需要此权限才能找到这台 iPhone。" : modeDetail
        case .preparingPairing: return nil
        case .starting: return "请允许 iOS 提出的请求。你可能需要输入 iPhone 的解锁密码。"
        case .pair: return nil
        case .pairing:
            if model.pairingAttempt?.phase == .saving { return "正在完成连接。请保持这台 iPhone 解锁。" }
            return !model.advertising ? "请等待 Skydive 出现在系统设置中。" : nil
        case .expired: return "请保持这台 \(deviceName) 解锁。轻点“重试配对”，再返回“设置 → 隐私与安全性 → 开发者模式”。"
        case .choose: return "只选择你手中这台 iPhone。"
        case .finding:
            if let phoneCheck { return phoneCheck.rawValue + "…请保持 Skydive 打开和 iPhone 解锁。" }
            return preparingImage ? (preparationStep?.activity ?? "正在连接你的 iPhone") + "…请停留在此页面并保持 iPhone 解锁。" : "请保持手机解锁。Skydive 正在检查屏幕与触控。"
        case .ready: return "iPhone 已连接。只有启动实时会话后，才会向 OpenAI 共享屏幕。"
        case .failed: return issue
        }
    }
    private var symbol: String {
        switch stage {
        case .reveal where discoveryStatus == .denied: "network"
        case .welcome, .starting, .reveal: "lock.shield.fill"
        case .pair, .pairing: "gearshape.fill"
        case .ready: "checkmark"
        case .expired: "clock.arrow.circlepath"
        case .failed: "arrow.clockwise"
        default: "iphone"
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing:20) {
                if stage != .ready && stage != .failed && !returning {
                    HStack(spacing:6) {
                        ForEach(1...3,id:\.self) { i in
                            Capsule().fill(i <= stage.progress ? Color.blue : Color.blue.opacity(0.14)).frame(height:5)
                        }
                    }.frame(width:116).accessibilityLabel("第 \(stage.progress) 步，共 3 步")
                }
                if stage != .pairing || !model.advertising {
                    Image(systemName:symbol).font(.system(size:compactHeader ? 25 : 36,weight:.medium))
                        .foregroundStyle(.white).frame(width:compactHeader ? 58 : 86,height:compactHeader ? 58 : 86)
                        .background(LinearGradient(colors:[.cyan,.blue,.indigo],startPoint:.topLeading,endPoint:.bottomTrailing),in:Circle())
                        .shadow(color:.blue.opacity(0.2),radius:14,y:7).accessibilityHidden(true)
                }
                VStack(spacing:10) {
                    Text(title).font(.title.bold()).tracking(-0.6).accessibilityAddTraits(.isHeader)
                    if let detail {
                        Text(detail).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                }.multilineTextAlignment(.center)
                if busy && stage != .reveal && !(stage == .pairing && model.advertising) { ProgressView().accessibilityLabel(title) }
                if stage == .failed, let reason = setupFailure {
                    Text("支持编号 " + SetupJourney.reference(reason)).font(.footnote).foregroundStyle(.secondary)
                }
                if model.chatGPTUnreachable && !busy && stage != .welcome {
                    VStack(spacing: 6) {
                        Text(model.vpnRecoveryHint).font(.subheadline).fixedSize(horizontal:false,vertical:true)
                        VPNRecoveryActions(model:model, disconnect:disconnect)
                    }.padding().background(.thinMaterial, in: RoundedRectangle(cornerRadius:16))
                }
                instructions
                if showingMode { buttons }
            }.padding(.horizontal,24).padding(.vertical,20).frame(maxWidth:.infinity)
        }
        // Start pairing instructions at the top even if the instructions were scrolled.
        .id(stage == .pairing)
        .background(LinearGradient(
            colors:[colorScheme == .dark ? Color.blue.opacity(0.15) : Color(red:0.9,green:0.95,blue:1),
                    Color(uiColor:.systemBackground)],
            startPoint:.top,endPoint:.bottom
        ).ignoresSafeArea())
        .safeAreaInset(edge:.bottom) {
            if !busy && !showingMode && stage != .choose && stage != .pair {
                VStack(spacing:12) { buttons }.frame(maxWidth:.infinity)
                    .padding(.horizontal,24).padding(.vertical,12)
            }
        }
        .navigationTitle("手机设置").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement:.cancellationAction) {
                Button((busy && stage != .reveal) || stage == .choose ? "取消" : "关闭") {
                    if stage == .pairing, model.pairing, !model.pairedNow {
                        model.pairingFailed(.cancelled, cancellationSource: .setupClosed)
                    }
                    if stage == .starting && recovery == .none && !model.canDiscoverPhone { recovery = .vpn }
                    if stage == .reveal { endDiscovery() }
                    else if busy || stage == .choose { disconnect() }
                    dismiss()
                }
            }
            if !busy && (model.hasSession || !model.devices.isEmpty || model.discoveryActive || model.localConnection.status == .connected) {
                ToolbarItem(placement:.primaryAction) {
                    Menu {
                        if model.hasSession || model.agentRun != nil {
                            Button("其他控制选项",systemImage:"slider.horizontal.3") { tools = true }
                        }
                        if model.hasSession || model.discoveryActive || model.localConnection.status == .connected {
                            Button("断开连接",systemImage:"power",role:.destructive) { disconnect() }
                        }
                        if !model.devices.isEmpty {
                            Button("重新配对",systemImage:"arrow.clockwise") { begin(forcePair:true) }
                        }
                    } label: { Image(systemName:"ellipsis.circle") }.accessibilityLabel("更多选项")
                }
            }
        }
        .modifier(SetupTraceObserver(stage:stage, reason:setupFailure, source:connectionSource,
                                     step:preparationStep, check:phoneCheck))
        .inlineVPNChoice(vpnChoice, offerDownload: !returning && !simulatedVPN)
        .interactiveDismissDisabled(busy)
        .onReceive(NotificationCenter.default.publisher(for: LocalPairing.connected)) { _ in
            guard waitingForPeer else { return }
            LocalPairing.allow(false)
            model.pairingAdvanced(.peerConnected)
            setupFailure = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            LocalPairing.allow(false)
            if waitingForPeer { model.interruptWaitingForUnlock() }
        }
        .onChange(of: phase) { _, phase in
            recordHandoff(phase)
            if phase == .active && returningFromNetworkSettings && stage == .reveal && discoveryStatus == .denied {
                returningFromNetworkSettings = false
                retryDiscovery()
            }
        }
        // Browse during the instructions, without adding a delay to pairing.
        .onChange(of: phase == .active && (pairingStep || stage == .expired), initial: true) { _, needed in
            nearbyHosts?.cancel()
            nearbyHosts = needed ? PairingHostLabel.browse() : nil
        }
        .onDisappear {
            nearbyHosts?.cancel()
            nearbyHosts = nil
            if stage == .reveal { endDiscovery() }
        }
        .task {
            guard continueToNotifications != nil, !returning, SessionNotifications.preferred else { return }
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            offerNotifications = settings.authorizationStatus == .notDetermined
        }
        .onAppear {
            guard stage == .welcome else { return }
            guard !modeDisabled else { return }
            // A cached frame must not bypass an outstanding reconnect.
            if recovery == .pairAgain { return }
            if recovery == .none && model.phoneReady { setupFailure = nil; stage = .ready }
            else if model.canDiscoverPhone && model.discoveryActive && model.initialized && !model.hasSession {
                if model.devices.isEmpty { showUnpairedSetup() }
                else if model.devices.count > 1 || (UserDefaults.standard.string(forKey:"glide.lastPhone").map { saved in
                    !model.devices.contains { $0.id.rawValue == saved }
                } ?? false) { setupFailure = nil; stage = .choose }
            }
            else if model.agentRun != nil { tools = true }
        }
        .onChange(of:model.phoneReady) { _, ready in
            if stage == .ready && !ready && !tools { stage = .welcome }
        }
        .task { await observeNetwork() }
        .onChange(of: networkRecovery.path) { _, _ in resumeDiscoveryIfNeeded() }
        .onChange(of: discoveryFailed) { _, _ in resumeDiscoveryIfNeeded() }
        .onChange(of: canResumeDiscovery) { _, _ in resumeDiscoveryIfNeeded() }
        .sheet(isPresented:$showModeHelp) {
            NavigationStack {
                ScrollView {
                    VStack(alignment:.leading,spacing:16) {
                        Text("先检查这台 \(deviceName)").font(.title.bold()).accessibilityAddTraits(.isHeader)
                        item("antenna.radiowaves.left.and.right","检查网络","可使用蜂窝数据或 Wi-Fi。请在系统设置中允许 Skydive 使用当前网络。")
                        item("network","允许访问本地网络","前往“设置 → 隐私与安全性 → 本地网络”，打开 \(appName) 的开关。")
                        primary("在这台 \(deviceName) 上重试") {
                            showModeHelp = false
                            retryDiscovery()
                        }
                        Divider()
                        Text("使用 Mac 设置（可选）").font(.title.bold()).accessibilityAddTraits(.isHeader)
                        item("1.circle.fill","连接你的 \(deviceName)","用数据线连接已安装 Xcode 且你信任的 Mac。若出现提示，请轻点“信任”。")
                        item("2.circle.fill","在 Xcode 中开始配对","选择 Xcode → Open Developer Tool → Device Hub，选中你的 \(deviceName)。若出现 Pair 按钮，请点按。")
                        item("3.circle.fill","重新检查设置","在 \(deviceName) 上重新打开“设置 → 隐私与安全性”，查找“开发者模式”。")
                        Link("Apple 开发者模式指南",destination:URL(string:"https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device")!)
                            .font(.subheadline.weight(.semibold)).frame(minHeight:44)
                    }.padding(24)
                }
                .navigationTitle("找不到开发者模式？").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { showModeHelp = false } }
            }.presentationDetents([.large])
        }
        .sheet(isPresented:$tools,onDismiss:{ stage = model.phoneReady ? .ready : .welcome }) {
            NavigationStack {
                ScrollView { GlidePanel(model:model).padding() }
                    .navigationTitle("其他控制选项").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { tools = false } }
            }
        }
    }

    @ViewBuilder private var instructions: some View {
        switch stage {
        case .welcome where modeDisabled:
            developerModeInstructions
        case .welcome, .starting:
            VStack(spacing:18) {
                item("shield","蜂窝数据或 Wi-Fi","可以保留当前 VPN。Skydive 先验证回环，再尝试本机直连。是否可用取决于设备提供的服务和配对验证结果。")
                item("network","本地网络","轻点“允许”，以便 Skydive 找到这台 iPhone。")
            }.card()
        case .reveal where discoveryStatus == .denied:
            VStack(alignment:.leading,spacing:16) {
                item("1.circle.fill","打开本地网络","轻点下方按钮，打开 Skydive 的系统设置。")
                Divider()
                item("2.circle.fill","返回 Skydive","返回后将自动重新检查。")
            }.card()
        case .reveal:
            developerModeInstructions
        case .expired:
            EmptyView()
        case .pair:
            Text("你需要在这台 \(deviceName) 的开发者模式中批准 Skydive 配对。")
                .multilineTextAlignment(.center)
            primary("开始配对") { retryWaitingPairing() }
        case .pairing:
            if model.advertising && (waitingForPeer || model.pairingAttempt?.phase == .peerConnected) {
                VStack(alignment:.leading,spacing:14) {
                    item("1.circle.fill","打开设置","隐私与安全性 → 开发者模式")
                    Divider()
                    item("2.circle.fill","轻点“与 \(model.pairingHostName) 配对”","请批准配对请求。如果 iOS 要求输入密码，请使用这台 \(deviceName) 的解锁密码。")
                    Divider()
                    item("3.circle.fill","返回 \(appName)","我们会自动检查连接。")
                }.card()
                if model.pairingAttempt?.phase == .peerConnected {
                    Text("正在完成配对…").font(.subheadline)
                } else if waitingForPeer {
                    if handoff.offerHelp {
                        Text("仍在等待批准。如果找不到配对选项，请在这里重新开始配对。")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button("重新开始配对", action: restartWaitingPairing)
                            .buttonStyle(.bordered).controlSize(.large)
                    }
                    Menu {
                        Button("找不到开发者模式？") { retryDiscovery() }
                        if !handoff.offerHelp {
                            Button("重新开始配对", action: restartWaitingPairing)
                        }
                    } label: {
                        Label("配对帮助",systemImage:"questionmark.circle")
                            .font(.subheadline.weight(.medium)).frame(minHeight:44)
                    }.tint(.secondary)
                }
            }
        case .choose:
            ForEach(model.devices) { device in
                Button(device.name) { work = Task { await find(device) } }.buttonStyle(.bordered)
            }
        case .ready:
            VStack(spacing:16) {
                if model.routeMode == .direct {
                    item("iphone.radiowaves.left.and.right","本机直连已验证","通过本机配对服务连接，没有切换当前 VPN。")
                } else if model.localConnection.usingExistingRoute {
                    item("shield.lefthalf.filled","本地路由验证通过","结束手机控制不会自动切换 VPN。切回小火箭前请先结束控制。")
                }
                item("checkmark.circle.fill","屏幕已连接","Skydive 已能在本机查看这台 iPhone 的画面。")
                item("hand.tap.fill","触控已就绪","实时会话期间可返回 Skydive 结束会话。")
            }.card()
        default: EmptyView()
        }
    }

    private var developerModeInstructions: some View {
        VStack(alignment:.leading,spacing:12) {
            if retriedDiscovery {
                item("1.circle.fill","重新检查设置","返回系统设置首页，重新打开“设置 → 隐私与安全性 → 开发者模式”。开启后按提示操作。")
            } else {
                item("1.circle.fill","检查开发者模式","如果已开启，请轻点“继续”。否则，请前往“设置 → 隐私与安全性 → 开发者模式”将其开启。")
            }
            if !modeDisabled {
                Button {
                    withAnimation { helpExpanded.toggle() }
                    if helpExpanded { retryDiscovery() }
                } label: {
                    HStack {
                        Text("看不到开发者模式？")
                        Spacer(minLength:4)
                        Image(systemName:"chevron.right")
                            .rotationEffect(.degrees(helpExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight:44)
                    .contentShape(Rectangle())
                }
                .font(.subheadline.weight(.semibold))
                .padding(.leading,38)
                .accessibilityValue(helpExpanded ? "已展开" : "已收起")
                .accessibilityHint(helpExpanded ? "收起帮助。" : "显示帮助，并尝试让开发者模式出现在设置中。")
                if helpExpanded {
                    VStack(spacing:8) {
                        HStack {
                            if discoveryStatus == .checking { ProgressView().controlSize(.small) }
                            Text(discoveryFailed && networkRecovery.path == .unavailable
                                 ? "请打开蜂窝数据或连接 Wi-Fi，然后返回 Skydive。"
                                 : discoveryStatus.message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal:false,vertical:true)
                        }
                        Button("仍然找不到？") {
                            showModeHelp = true
                        }
                        .frame(minHeight:44)
                        .accessibilityHint("查看蜂窝数据、Wi-Fi、本地网络和使用 Mac 设置的步骤。")
                        Button(action:{ retryDiscovery() }) {
                            Label("重新尝试显示开发者模式",systemImage:"arrow.clockwise")
                                .multilineTextAlignment(.center)
                                .frame(maxWidth:.infinity,minHeight:36)
                        }
                        .buttonStyle(.bordered)
                        .disabled(discoveryStatus == .checking)
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
            Divider()
            item("2.circle.fill","返回 \(appName)", needsPairingRetry
                 ? "开启开发者模式后，返回此处并轻点“重试配对”。"
                 : "开启后返回此处，轻点“继续”开始配对。")
        }.card()
    }

    private var appSettingsButton: some View {
        Button("打开 Skydive 设置") {
            UIApplication.shared.open(URL(string:UIApplication.openSettingsURLString)!)
        }
    }

    private func retryDiscovery() {
        SupportTrace.log(.setup,"重试设备发现")
        if stage == .pairing {
            guard waitingForPeer, !model.pairedNow else { return }
            // A fresh pairing host owns a different challenge. Do not count
            // deliberate Developer Mode recovery as abandoning setup.
            model.pairingFailed(.developerModeRetry)
            needsPairingRetry = true
        }
        retriedDiscovery = true
        helpExpanded = true
        reveal()
    }

    private func item(_ icon:String,_ name:String,_ body:String) -> some View {
        HStack(alignment:.top,spacing:12) {
            Image(systemName:icon).font(.title3).foregroundStyle(.blue).frame(width:26)
            VStack(alignment:.leading,spacing:4) {
                Text(name).font(.headline)
                Text(body).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    @ViewBuilder private var buttons: some View {
        switch stage {
        case .welcome where modeDisabled:
            primary("继续") { setupFailure = nil; continueAfterModeCheck() }
        case .reveal where discoveryStatus == .denied:
            primary("打开 Skydive 设置") {
                returningFromNetworkSettings = true
                UIApplication.shared.open(URL(string:UIApplication.openSettingsURLString)!) { opened in
                    if !opened { returningFromNetworkSettings = false }
                }
            }
            Menu {
                Button("重试") { retryDiscovery() }
                Button("开发者模式帮助") { showModeHelp = true }
            } label: {
                Label("需要帮助？",systemImage:"questionmark.circle").font(.subheadline.weight(.medium)).foregroundStyle(.secondary).frame(minHeight:44)
            }.tint(.secondary)
        case .reveal:
            primary(needsPairingRetry ? "重试配对" : "继续") {
                setupFailure = nil
                endDiscovery(continueSetup:true)
            }
        case .welcome:
            if recovery == .pairAgain {
                primary("重新配对") { begin(forcePair:true) }
            } else {
                primary(returning ? "重新连接" : "继续") { begin() }
            }
        case .expired:
            primary("重试配对") {
                guard stage == .expired, !model.pairedNow else { return }
                retryWaitingPairing()
            }
        case .ready:
            if offerNotifications, let continueToNotifications {
                primary("继续", action:continueToNotifications)
            } else {
                primary("完成") { dismiss() }
            }
        case .failed:
            if let phone = missingImage {
                primary(preparationStep == nil ? "准备 iPhone" : "重新准备") {
                    work = Task { await find(phone, prepareImage:true) }
                }
                Button("仅重新检查，不下载") { begin() }
            } else {
                if openSettings { appSettingsButton }
                if phoneCheck == .discovery && connectionSource == .saved && !retryPair {
                    Button("返回检查本机 VPN") { dismiss() }.frame(minHeight:44)
                }
                primary(retryPair ? (connectionSource == .saved ? "重新配对" : "重试配对") : "重试") {
                    begin(forcePair:retryPair)
                }
            }
        default: EmptyView()
        }
    }

    private func primary(_ text:String, action:@escaping ()->Void) -> some View {
        Button(action:action) {
            Text(text).font(.headline).frame(maxWidth:.infinity,minHeight:56)
                .foregroundStyle(.white).background(Color(red:0.14,green:0.35,blue:0.88),in:RoundedRectangle(cornerRadius:20))
        }.disabled(model.closing)
    }

    private func showUnpairedSetup() {
        if needsModeCheck {
            helpExpanded = false
            retriedDiscovery = false
            reveal()
        } else {
            setupFailure = nil
            stage = .pair
        }
    }

    // Publication alone doesn't
    // confirm local visibility, and neither signal tells us the iOS switch state.
    private func reveal() {
        let previous = work
        previous?.cancel()
        discoveryStatus = .checking
        setupFailure = nil
        stage = .reveal
        work = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await model.cancelPairing()
            guard !Task.isCancelled else { return }
            await model.prepare()
            guard !Task.isCancelled else { return }
            // Saved devices can load asynchronously during first preparation.
            if !retriedDiscovery && !needsModeCheck {
                stage = .welcome
                return
            }
            guard model.canStart, let name = try? await model.pairingServiceName(),
                  !Task.isCancelled, model.canStart else {
                if !Task.isCancelled {
                    setupFailure = .discoveryUnavailable
                    discoveryStatus = .unavailable
                    helpExpanded = true
                }
                return
            }
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-simulateDiscoveryDenied") {
                showDiscoveryDenial()
                return
            }
            #endif
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type:"_remotepairing-pairable-host._tcp", domain:"local."), using:parameters)
            browser.start(queue:.main)
            defer { browser.cancel() }
            model.startPairing(discoveryOnly:true)
            var visibleLocally = false
            let start = ContinuousClock.now
            while model.pairing && !Task.isCancelled {
                // An empty browse alone says nothing about permission.
                switch browser.state {
                case .waiting(.dns(-65570)), .failed(.dns(-65570)):
                    showDiscoveryDenial()
                    await model.cancelPairing()
                    return
                default: break
                }
                if !visibleLocally && model.advertising && browser.browseResults.contains(where: {
                    guard case let .service(found, _, _, _) = $0.endpoint else { return false }
                    return found == name
                }) {
                    discoveryStatus = .visibleLocally
                    visibleLocally = true
                    setupFailure = nil
                }
                if start.duration(to:.now) > .seconds(visibleLocally ? 120 : 20) { break }
                do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let denied = model.lastFailure == .localNetworkDenied
            await model.cancelPairing()
            guard !Task.isCancelled else { return }
            if denied {
                showDiscoveryDenial()
            } else if visibleLocally {
                discoveryStatus = .stopped
            } else {
                setupFailure = .discoveryNotVisible
                discoveryStatus = .notVisible
                helpExpanded = true
            }
        }
    }

    private func showDiscoveryDenial() {
        SupportTrace.log(.setup,"本地网络访问受限",.warning)
        setupFailure = .localNetworkDenied
        discoveryStatus = .denied
        helpExpanded = true
    }

    private func continueAfterModeCheck() {
        retriedDiscovery = false
        if needsPairingRetry {
            needsPairingRetry = false
            begin(forcePair:true, refreshed:true)
        } else if modeDisabled {
            modeDisabled = false
            begin()
        } else {
            completedModeStep = true
            if (simulatedVPN || model.canDiscoverPhone) && model.initialized && model.devices.isEmpty {
                pair()
            } else {
                // Recheck the local route if Settings interrupted discovery.
                begin()
            }
        }
    }

    private func endDiscovery(continueSetup:Bool = false) {
        let previous = work
        previous?.cancel()
        stage = .preparingPairing
        work = Task {
            await previous?.value
            await model.cancelPairing()
            guard !Task.isCancelled else { return }
            if continueSetup { continueAfterModeCheck() } else { stage = .welcome }
        }
    }

    private func disconnect() {
        SupportTrace.log(.link,"用户断开手机控制")
        work?.cancel()
        model.clearVPNWarning()
        model.localConnection.disconnect()
        stage = .welcome
        work = Task { await model.stop() }
    }

    private var simulatedVPN: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-simulateSetupVPN") { return true }
        #endif
        return false
    }

    private var discoveryFailed: Bool {
        stage == .reveal && (discoveryStatus == .unavailable || discoveryStatus == .notVisible)
    }

    private var canResumeDiscovery: Bool {
        phase == .active && !showModeHelp && !tools
    }

    private func resumeDiscoveryIfNeeded() {
        if networkRecovery.shouldRetry(failedDiscovery:discoveryFailed, canResume:canResumeDiscovery) {
            retryDiscovery()
        }
    }

    // Observe while the sheet is visible. Never wait for this callback to start
    // the route check. A Wi-Fi-specific path can be down on a usable local VPN.
    private func observeNetwork() async {
        let monitor = NWPathMonitor()
        let (stream, sink) = AsyncStream<SetupJourney.NetworkRecovery.Path>.makeStream(
            bufferingPolicy:.bufferingNewest(1))
        monitor.pathUpdateHandler = { path in
            switch path.status {
            case .satisfied: sink.yield(.available)
            case .unsatisfied: sink.yield(.unavailable)
            default: sink.yield(.unknown)
            }
        }
        monitor.start(queue:DispatchQueue(label:"skyphone.setup.network"))
        defer { monitor.cancel(); sink.finish() }
        for await path in stream {
            guard !Task.isCancelled else { return }
            networkRecovery.path = path
        }
    }

    private func begin(forcePair:Bool = false, refreshed:Bool = false) {
        SupportTrace.log(.setup,"开始设置",.info,[.manual:forcePair ? 1 : 0,.paired:returning ? 1 : 0])
        phoneCheck = nil
        connectionSource = nil
        preparationStep = nil
        missingImage = nil
        stage = .starting
        openSettings = false
        retryPair = false
        // A timeout is shown immediately. Serialize a subsequent retry with
        // the previous transport shutdown, even when disconnect takes time.
        let previous = work
        work = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            if model.hasSession || model.agentRun != nil || model.initialized { await model.stop() }
            guard !Task.isCancelled else { return }
            setupFailure = nil
            do {
                #if DEBUG && targetEnvironment(simulator)
                if simulatedVPN && ProcessInfo.processInfo.arguments.contains("-simulateVPNConflict") {
                    guard await vpnChoice.confirm() else { throw CancellationError() }
                }
                #endif
                if !simulatedVPN { try await model.selectControlRoute() }
            } catch is CancellationError {
                if !Task.isCancelled {
                    if recovery == .none { recovery = .vpn }
                    stage = .welcome
                }
                return
            } catch {
                if !Task.isCancelled {
                    if recovery == .none { recovery = .vpn }
                    setupFailure = .vpnFailed
                    let message = (error as? LocalizedError)?.errorDescription
                        ?? "连接检测未完成。请保留当前代理，稍后在前台重试。"
                    fail(message)
                }
                return
            }
            guard !Task.isCancelled else { return }
            await model.prepare()
            guard !Task.isCancelled else { return }
            guard model.initialized else { setupFailure = .networkUnavailable; fail("请检查网络连接，并在 Skydive 的系统设置中允许访问本地网络。",settings:true); return }
            model.startDiscovery()
            if forcePair {
                // Only an explicit request for a new attempt may skip the walkthrough.
                if refreshed { pair() }
                else { setupFailure = nil; stage = .pair }
            }
            else if model.devices.isEmpty { showUnpairedSetup() }
            else if model.devices.count == 1 { await find(model.devices[0]) }
            else { setupFailure = nil; stage = .choose }
        }
    }

    private func restartWaitingPairing() {
        // Claim this attempt before yielding. A stale tap must never cancel a
        // peer approval or Keychain write that arrived after the button appeared.
        guard phase == .active, waitingForPeer, !model.pairedNow else { return }
        model.pairingFailed(.cancelled, cancellationSource: .restart)
        work?.cancel()
        stage = .preparingPairing
        work = Task {
            await model.cancelPairing()
            guard !Task.isCancelled, stage == .preparingPairing, !model.pairedNow else { return }
            guard phase == .active else { stage = .pair; return }
            retryWaitingPairing()
        }
    }

    private func retryWaitingPairing() {
        // Repeat discovery if the previously verified path disappeared.
        if simulatedVPN || model.canDiscoverPhone {
            pair()
        } else {
            begin(forcePair: true, refreshed: true)
        }
    }

    private func pair() {
        guard stage != .pairing else { return }
        handoff = SetupJourney.Handoff()
        setupFailure = nil
        stage = .pairing
        guard model.canStart else { setupFailure = .busy; fail("请稍等片刻后重试。",pair:true); return }
        let hosts = PairingHostLabel.hosts(in: nearbyHosts)
        work = Task {
            // Freeze the advertised name and the Settings instructions together.
            var name = PairingHostLabel.base
            if !hosts.isEmpty, let own = try? await model.pairingServiceName() {
                name = PairingHostLabel.choose(ownService: own, hosts: hosts)
            }
            guard !Task.isCancelled, stage == .pairing else { return }
            if name != model.pairingHostName {
                try? await model.restartPhoneDiscovery(hostName: name)
            }
            guard !Task.isCancelled, stage == .pairing else { return }
            guard model.canStart, model.pairingHostName == name else {
                setupFailure = .busy
                fail("请稍等片刻后重试。", pair:true)
                return
            }
            model.startPairing()
            while model.pairing {
                guard !Task.isCancelled else { return }
                if model.pairingAttempt?.expired() == true {
                    model.pairingFailed(.timedOut)
                    await model.cancelPairing()
                    break
                }
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            guard model.pairedNow, let selected = model.justPairedDevice else {
                // A lost acknowledgement can leave a usable record. Re-enter normal
                // discovery first instead of forcing a second pairing over it.
                if model.needsPairingSaveRecovery {
                    let reason: SetupJourney.Reason = switch model.pairingAttempt?.failure {
                    case .backgroundDenied: .backgroundDenied
                    case .backgroundExpired: .backgroundExpired
                    default: .pairingRejected
                    }
                    setupFailure = reason
                    fail("无法确认配对是否已保存。请保持 iPhone 解锁并轻点“重试”检查。")
                    return
                }
                switch model.pairingAttempt?.failure {
                case .deviceLocked:
                    setupFailure = .deviceLocked
                    stage = .expired
                case .backgroundDenied, .backgroundExpired:
                    let denied = model.pairingAttempt?.failure == .backgroundDenied
                    setupFailure = denied ? .backgroundDenied : .backgroundExpired
                    // Only replace a waiting attempt, never a pending keychain write.
                    guard model.pairingAttempt?.canRetryPairing == true else {
                        fail("配对中断，请重新配对。",pair:true)
                        return
                    }
                    stage = .expired
                case .timedOut:
                    setupFailure = model.pairingAttempt?.phase == .starting ? .advertisingTimeout : .pairingTimeout
                    if model.pairingAttempt?.canRetryPairing == true { stage = .expired; return }
                    fail(model.pairingAttempt?.phase == .starting
                         ? "无法开始配对。请检查网络连接和本地网络权限后重试。"
                         : "配对超时。请重试配对，然后在开发者模式中再次选择 \(model.pairingHostName)。",pair:true)
                case .connectionLost, .secureConnectionFailed:
                    setupFailure = model.pairingAttempt?.failure == .connectionLost ? .connectionLost : .secureConnectionFailed
                    fail("配对完成前连接已关闭。请保持网络连接，再次选择 \(model.pairingHostName)。",pair:true)
                case .incorrectCode:
                    setupFailure = .incorrectCode
                    fail("配对未获批准。请再次选择 \(model.pairingHostName) 并批准请求。",pair:true)
                default:
                    explain("配对未完成。请重试配对，并在开发者模式中再次选择 \(model.pairingHostName)。",pair:true)
                }
                return
            }
            // The old rejection no longer applies once a replacement is saved.
            if recovery == .pairAgain { recovery = .verification }
            await find(selected, justPaired:true)
        }
    }

    private func find(_ selected: DeviceSummary, prepareImage: Bool = false, justPaired: Bool = false) async {
        preparationStep = nil
        missingImage = nil
        phoneCheck = nil
        let source: SetupJourney.ConnectionSource = prepareImage ? .preparation : (justPaired ? .newPairing : .saved)
        connectionSource = source
        preparingImage = prepareImage
        defer {
            preparingImage = false
        }
        setupFailure = nil
        while model.backgrounded {
            do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
        }
        stage = .finding
        do {
            try Task.checkCancellation()
            try await model.waitForPhone(selected, preparingImage:prepareImage, check: { check in
                phoneCheck = check
            }) { step in
                phoneCheck = nil
                preparationStep = step
            }
            guard !Task.isCancelled else { return }
            if justPaired { model.pairingAdvanced(.ready) }
            returning = true
            recovery = .none
            stage = .ready
            return
        } catch let issue as DiscoveryIssue {
            guard !Task.isCancelled else { return }
            await model.captureConnectionFailure(for: selected, stage: phoneCheck)
            guard !Task.isCancelled else { return }
            if await showDedicatedFailure(justPaired: justPaired) { return }
            if justPaired { model.pairingFailed(.connectionFailed) }
            if let step = PhoneSetupRecovery(issue:issue) { recovery = step }
            let reason: SetupJourney.Reason = switch issue {
            case .localNetworkDenied: .localNetworkDenied
            case .vpnDisconnected: .vpnFailed
            case .verificationRejected: .authenticationFailed
            case .verificationFailed: .secureConnectionFailed
            case .browserStopped: .discoveryUnavailable
            case .noResponse: source.discoveryFailure
            }
            setupFailure = reason
            let hint = issue == .verificationFailed ? model.failedPhoneCheck?.route.checkpoint.guidance : nil
            fail(hint ?? issue.guidance, settings:issue == .localNetworkDenied || issue == .noResponse,
                 pair:issue == .verificationRejected)
            return
        } catch GlideReconnectError.busy {
            if justPaired { model.pairingFailed(.connectionFailed) }
            setupFailure = .busy
            // The active preparation owns its connection and consent.
            fail("手机控制正忙。请等待准备完成后重试。")
            return
        } catch {
            guard !Task.isCancelled else { return }
        }
        await model.captureConnectionFailure(for: selected, stage: phoneCheck)
        guard !Task.isCancelled else { return }
        if await showDedicatedFailure(justPaired: justPaired) { return }
        let failure = model.lastFailure
        if failure == nil, let check = phoneCheck, check != .discovery {
            if justPaired { model.pairingFailed(.connectionFailed) }
            setupFailure = check.failure
            fail(check.rawValue + "超时。" + check.recovery, settings:true)
            if model.hasSession || model.connecting { await model.stop() }
            return
        }
        if model.hasSession || model.connecting { await model.stop() }
        guard !Task.isCancelled else { return }
        let disclosure = "Skydive 会从 GitHub 或 jsDelivr 下载 Apple 开发者镜像（21 MB），验证文件后向 Apple 发送设备标识符以申请签名。若旧镜像已注册但未挂载，Skydive 会替换它。"
        // Discovery precedes connect(), which resets lastFailure. An earlier
        // attempt's transport error cannot explain this discovery timeout.
        if phoneCheck == .discovery {
            if justPaired { model.pairingFailed(.connectionFailed) }
            setupFailure = source.discoveryFailure
            let hint = source == .saved ? "如果已在开发者模式中移除 Skydive，请轻点“重新配对”。否则，请检查网络连接和本地网络权限后重试。" : PhoneCheck.discovery.recovery
            fail("Skydive 未找到已配对的 iPhone。" + hint, settings:true)
            return
        }
        if let step = preparationStep,
           offersPhonePreparation(failure) ||
           failure == .connectionLost || failure == .deviceOffline || failure == nil {
            missingImage = selected
            setupFailure = step.diagnosticFailure
            fail(step.activity + "\n" + step.recovery + "\n\n" + disclosure)
            return
        }
        if offersPhonePreparation(failure) {
            if justPaired { model.pairingFailed(.developerImage) }
            setupFailure = failure == .developerImageIncompatible ? .imageIncompatible : .imageRequired
            missingImage = selected
            let reason = failure == .developerImageIncompatible
                ? "无法启动屏幕与触控功能。轻点“准备 iPhone”，先检查现有镜像。"
                : "为“" + selected.name + "”准备屏幕和触控功能。"
            fail(reason + " " + disclosure)
            return
        }
        if justPaired { model.pairingFailed(.connectionFailed) }
        explain("Skydive 无法连接这台 iPhone。请检查网络连接、解锁手机，并检查 Skydive 的“本地网络”权限。",settings:true)
    }

    private func showDedicatedFailure(justPaired: Bool) async -> Bool {
        guard let checkpoint = model.failedPhoneCheck?.route.checkpoint,
              checkpoint.deviceTrustCode != nil, let hint = checkpoint.guidance else { return false }
        if model.hasSession || model.connecting { await model.stop() }
        guard !Task.isCancelled else { return true }
        if justPaired { model.pairingFailed(.connectionFailed) }
        recovery = .verification
        setupFailure = .secureConnectionFailed
        fail(hint, settings: checkpoint == .syncDenied)
        return true
    }

    private func fail(_ text:String,settings:Bool = false,pair:Bool = false) {
        SupportTrace.log(.setup,"设置失败",.error,[.settingsOffered:settings ? 1 : 0,.rePairOffered:pair ? 1 : 0],tags:[stage])
        issue = text; openSettings = settings; retryPair = pair; stage = .failed
    }

    private func explain(_ fallback:String,settings:Bool = false,pair:Bool = false) {
        let reason: SetupJourney.Reason = switch model.lastFailure {
        case .localNetworkDenied: .localNetworkDenied
        case .developerModeDisabled: .developerModeDisabled
        case .connectionLost: .connectionLost
        case .secureConnectionFailed: .secureConnectionFailed
        case .deviceOffline: .deviceOffline
        case .deviceLocked: .deviceLocked
        case .deviceBusy: .busy
        case .developerImageUnavailable: .imageRequired
        case .developerImageIncompatible: .imageIncompatible
        case .needsPairing: .needsPairing
        case .pairingTimedOut: .pairingTimeout
        case .pairingRejected: .pairingRejected
        case .incorrectPairingCode: .incorrectCode
        case .corruptPairingRecord: .corruptRecord
        case .peerAuthenticationFailed: .authenticationFailed
        case .decoderFailed, .mediaStalled: .mediaFailed
        default: pair ? .pairingFailed : .phoneUnreachable
        }
        setupFailure = reason
        switch model.lastFailure {
        case .localNetworkDenied: fail("请为 Skydive 开启“本地网络”，然后返回重试。",settings:true)
        case .developerModeDisabled:
            modeDisabled = true
            stage = .welcome
        case .deviceLocked: fail("请解锁这台 iPhone 后重试。")
        case .deviceBusy: fail("请先结束其他手机控制会话，再重试。")
        case .secureConnectionFailed where phoneCheck == .firstFrame:
            fail("配对已保存。Skydive 已连接，但未收到第一帧屏幕画面。请保持 iPhone 解锁和网络畅通，然后轻点“重试”。")
        case .secureConnectionFailed where phoneCheck == .connection:
            fail("配对已保存。Skydive 找到了这台 iPhone，但无法建立安全连接。请保持网络连接并解锁 iPhone，然后轻点“重试”。")
        case .developerImageUnavailable,.developerImageIncompatible:
            fail("配对已保存。请重新打开“手机控制”并轻点“重新连接”，检查这台 iPhone 的开发者镜像。")
        case .needsPairing,.pairingTimedOut,.pairingRejected,.incorrectPairingCode,.corruptPairingRecord,.peerAuthenticationFailed:
            fail("请重新开始配对。在开发者模式中选择 \(model.pairingHostName) 并批准请求。",pair:true)
        case .decoderFailed,.mediaStalled: fail("请将这台 iPhone 保持竖屏，解锁后重试。")
        default: fail(fallback,settings:settings,pair:pair)
        }
    }
}

private extension View {
    func card() -> some View {
        padding(20).frame(maxWidth:.infinity).background(Color(uiColor:.secondarySystemGroupedBackground),in:RoundedRectangle(cornerRadius:24))
            .shadow(color:.blue.opacity(0.07),radius:16,y:6)
    }
}

private extension PreparationStep {
    // The last observed phase localizes the failure, not necessarily its root cause.
    var diagnosticFailure: SetupJourney.Reason {
        switch self {
        case .connecting: .phoneUnreachable
        case .checking: .imageCheckFailed
        case .download: .downloadFailed
        case .verify: .verificationFailed
        case .identifiers: .deviceCheckFailed
        case .signing: .signingFailed
        case .transfer: .transferFailed
        case .confirm: .confirmationFailed
        case .controls: .controlsFailed
        }
    }
}

private extension PhoneCheck {
    var failure: SetupJourney.Reason {
        switch self {
        case .discovery: .discoveryStalled
        case .connection: .connectionStalled
        case .firstFrame: .firstFrameStalled
        case .freshFrame: .staleFrame
        case .touch: .touchStalled
        case .controls: .controlsStalled
        }
    }
}

private struct SetupTraceObserver: ViewModifier {
    let stage: PhoneSetup.Stage
    let reason: SetupJourney.Reason?
    let source: SetupJourney.ConnectionSource?
    let step: PreparationStep?
    let check: PhoneCheck?
    func body(content: Content) -> some View {
        content
            .onChange(of:stage,initial:true) { _, next in
                SupportTrace.log(.setup,"设置阶段",.info,tags:[next])
            }
            .onChange(of:reason) { _, value in
                if let value { SupportTrace.log(.setup,"设备检查原因",.warning,tags:[value]) }
            }
            .onChange(of:source) { _, value in
                if let value { SupportTrace.log(.link,"连接方式",.info,tags:[value]) }
            }
            .onChange(of:step) { _, value in
                if let value { SupportTrace.log(.setup,"开发者镜像准备阶段",.info,[.ordinal:Int(value.rawValue)]) }
            }
            .onChange(of:check) { _, value in
                if let value { SupportTrace.log(.link,"手机检查阶段",.info,tags:[value]) }
            }
            .onDisappear { SupportTrace.log(.setup,"离开手机设置",.info,tags:[stage]) }
    }
}
