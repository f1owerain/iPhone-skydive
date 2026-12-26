// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import CellUseTunnel
#if SKYDIVE_EMBEDDED_VPN
import CellUseEmbeddedTunnel
#endif
import DeviceHubClient
import DeviceHubCore
import DeviceHubDiagnostics
import DeviceHubLive
import DeviceHubMedia
import DeviceHubPersistence
import DeviceHubTransport
import Foundation
import NetworkExtension
import Network
import Observation
import PhoneProbeCore
import CellUse
import UIKit
import UserNotifications
import Vision

// A waiting Bonjour browser reports a policy denial explicitly. Silence
// or an empty browse is not evidence of a permission decision.
@MainActor final class PhoneNetworkProbe {
    private let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: nil), using: .tcp)
    private(set) var denied = false
    var serviceVisible: Bool { !browser.browseResults.isEmpty }
    init() {
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting(.dns(-65570)), .failed(.dns(-65570)):
                Task { @MainActor in self?.denied = true }
            default: break
            }
        }
        browser.start(queue: .main)
    }
    func stop() { browser.cancel() }
}

@MainActor @Observable
final class ProbeModel {
    #if SKYDIVE_EMBEDDED_VPN
    @ObservationIgnored let embeddedVPN = CellUseTunnelController(
        providerBundleIdentifier: Bundle.main.bundleIdentifier.map { $0 + ".tunnel" } ?? "")
    #endif
    @ObservationIgnored let localConnection = ShadowrocketConnection(
        active: { UIApplication.shared.applicationState == .active },
        open: { url in
            SupportTrace.log(.vpn,"请求打开小火箭")
            let accepted = await UIApplication.shared.open(url, options: [:])
            SupportTrace.log(.vpn,"系统返回唤起结果",accepted ? .info : .warning,[.accepted:accepted ? 1 : 0])
            return accepted
        }
    )
    private(set) var checkingVPN = false
    private(set) var chatGPTReachability: ChatGPTReachability.Result = .unknown
    var chatGPTUnreachable: Bool { chatGPTReachability == .unreachable }
    @ObservationIgnored private var connectivityCheck: Task<Void,Never>?

    // This probe is independent of local discovery and never sends a session offer.
    func checkVPNReachability() {
        connectivityCheck?.cancel()
        checkingVPN = true
        connectivityCheck = Task { [weak self] in
            let result = await ChatGPTReachability.afterSwitch()
            guard let self, !Task.isCancelled else { return }
            checkingVPN = false
            chatGPTReachability = result
        }
    }

    var vpnRecoveryHint: String {
        "两次尝试均无法连接 ChatGPT。请在“设置 → 本机 VPN”分开检查回环与外网，并核对当前模式和节点。切回小火箭可能中断控制。"
    }

    func clearVPNWarning() {
        connectivityCheck?.cancel()
        checkingVPN = false
        chatGPTReachability = .unknown
    }

    // Direct means discovery is permitted, never that the device is connected.
    var canDiscoverPhone: Bool { routeMode == .direct || localConnection.status == .connected }
    @ObservationIgnored var waitingForPhone = false
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var pathRetry: Task<Void,Never>?
    @ObservationIgnored private var previousPath: NWPath?
    private(set) var pathUnavailable = false

    func selectControlRoute() async throws {
        try Task.checkCancellation()
        pathRetry?.cancel()
        failedPhoneCheck = nil
        checkVPNReachability()
        guard !applyingRoute else { throw TunnelError.operationInProgress }
        try localConnection.useDeviceAddress(vpnPeer)
        let reflected = try await localConnection.probeExisting()
        try Task.checkCancellation()
        routeMode = .automatic(reflected: reflected)
        SupportTrace.log(.network, reflected ? "本机回环通过" : "尝试本机 Bonjour 直连")
    }

    private func watchControlPath() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            Task { @MainActor in
                guard let self, let monitor, self.pathMonitor === monitor else { return }
                let previous = self.previousPath
                self.previousPath = path
                self.pathUnavailable = path.status == .unsatisfied
                guard let previous, previous != path else { return }
                self.pathRetry?.cancel()
                guard path.status == .satisfied, !self.backgrounded else { return }
                self.pathRetry = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                    guard let self, !Task.isCancelled, !self.discoveryStoppedByUser,
                          !self.backgrounded, UIApplication.shared.applicationState == .active else { return }
                    self.checkVPNReachability()
                    // Never replace an active client, replay input, or restart screen sharing.
                    guard self.canStart, !self.waitingForPhone, !self.devices.isEmpty,
                          self.lastFailure != .peerAuthenticationFailed, self.lastFailure != .pairingRejected,
                          await self.routeDiagnostics?.hasTerminalFailure() == false,
                          !Task.isCancelled, self.canStart, !self.waitingForPhone,
                          let reflected = try? await self.localConnection.probeExisting(),
                          await self.routeDiagnostics?.hasTerminalFailure() == false,
                          self.lastFailure != .peerAuthenticationFailed, self.lastFailure != .pairingRejected,
                          !Task.isCancelled, self.canStart, !self.waitingForPhone,
                          !self.backgrounded, !self.discoveryStoppedByUser else { return }
                    try? await self.restartPhoneDiscovery(mode: .automatic(reflected: reflected))
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "skydive.control.path"))
    }

    // Match the exact Settings row without exposing the phone name, a device
    // identifier, or any part of the secret. This label is not authentication.
    private(set) var pairingHostName = PairingHostLabel.base
    private(set) var advertising = false
    private(set) var pairedNow = false
    private(set) var justPairedDevice: DeviceSummary?
    var phoneReady: Bool {
        guard canArmControlDemo, let frame = latestFrame else { return false }
        return frame.glideGeometry != nil
    }
    private(set) var evidence = ProbeEvidence()
    private(set) var devices: [DeviceSummary] = []
    private(set) var message = "正在准备本机运行环境…"
    private(set) var pairingAttempt: PairingAttempt?
    private(set) var needsPairingSaveRecovery = false
    private(set) var challenge = ProbeChecks.newChallenge()
    private(set) var pairing = false
    private(set) var connecting = false
    private(set) var closing = false
    private(set) var testing = false
    private(set) var inputReady = false {
        didSet {
            if inputReady != oldValue {
                SupportTrace.log(.link,"输入通道就绪状态变化",.info,[.inputReady:inputReady ? 1 : 0])
            }
        }
    }
    private(set) var inputRevision: UInt64 = 0
    private(set) var initialized = false
    private(set) var backgrounded = false
    @ObservationIgnored private(set) var previousFrameTime = Date.distantPast
    @ObservationIgnored var liveFrameSignal: AsyncStream<Void>.Continuation?
    private(set) var latestFrame: RemoteDisplayFrame?
    private(set) var receivedFrameCount = 0
    private(set) var lastSelfTapBlocker: String?
    private(set) var targetVisibleAtLastAttempt: Bool?
    private(set) var targetGeometryStatus: ProbeTargetGeometry.Status?
    private(set) var lastFailure: DeviceHubError?
    private(set) var discoveryActive = false
    private(set) var discoveryMessage = "尚未开始查找设备。"
    private(set) var discoveryStarts = 0
    private(set) var discoverySnapshots = 0
    private(set) var discoveryEndReason: AvailabilityObserver<[DeviceSummary]>.EndReason?
    private(set) var transportEvents: [TransportEvent] = []
    private(set) var mediaFailures: [MediaFailureProbe.Event] = []
    private(set) var decoderConfigurations: [MediaFailureProbe.DecoderConfiguration] = []
    private(set) var backgroundSample: RemoteDisplayFrame?
    private(set) var backgroundFrameTimings: [Double] = []
    private(set) var backgroundSampleDelay: Double?
    private(set) var lifecycleEvents: [LifecycleEvent] = []
    let continuedWork = ContinuedWork.shared
    private(set) var extendedRun = false
    private(set) var calculator = CalculatorEvidence()
    struct CalculatorEvidence: Encodable {
        var status = "notArmed"
        var matchingZeroFrames = 0
        var commandSubmitted = false
        var resultVerified = false
        var commandDelay: Double?
        var verificationDelay: Double?
        var recognition: CalculatorOCR.Diagnostics?
        var recognitionDurationSeconds: Double?
        var staleRecognitionFrames = 0
        var recognitionErrorStage: String?
        var recognitionErrorCode: Int?
    }
    private(set) var selectedTap = SelectedTapEvidence()
    private(set) var selectedReference: RemoteDisplayFrame?
    private(set) var selectedPoint: CGPoint?
    private(set) var selectedResult: RemoteDisplayFrame?
    @ObservationIgnored private var selectedSignature: ScreenMatch.Signature?
    @ObservationIgnored private var selectedGate = SelectedTapGate()
    @ObservationIgnored private var selectedAcceptedAt: Date?
    @ObservationIgnored private var selectedBackgroundEntry: Double?
    struct SelectedTapEvidence: Encodable {
        var status = "captureCalculatorFirst"
        var targetSelected = false
        var armed = false
        var matchingFrames = 0
        var comparison: ScreenMatch.Comparison?
        var commandAttempted = false
        var commandAccepted = false
        var minimumBackgroundSeconds: Double?
        var commandBackgroundSeconds: Double?
        var afterImageBackgroundSeconds: Double?
        var afterImageReceived = false
        var afterImageChanged = false
        var userConfirmedZeroToSeven = false
        let verificationMethod = "userSelectedTargetAndVisualComparison"
    }
    struct SequenceActionEvidence: Encodable {
        let step: Int
        var freshFramesBeforeCommand = 0
        var commandAttempted = false
        var commandAccepted = false
        var commandBackgroundSeconds: Double?
        var acceptedBackgroundSeconds: Double?
        var afterImageBackgroundSeconds: Double?
    }
    struct SequenceEvidence: Encodable {
        var status = "notArmed"
        var consecutiveFreshFrames = 0
        var intermediateImageReceived = false
        var finalImageReceived = false
        var userConfirmedZeroSevenSeventySeven = false
        var stopReason: String?
        var actions = [SequenceActionEvidence(step: 1), SequenceActionEvidence(step: 2)]
        let minimumBackgroundSeconds = 3
        let mode = "transportOnly"
        let verificationMethod = "orderedAcknowledgedTapsWithFreshFramesAndUserConfirmed77"
    }
    private(set) var sequence = SequenceEvidence()
    private(set) var sequenceIntermediate: RemoteDisplayFrame?
    private(set) var sequenceResult: RemoteDisplayFrame?
    @ObservationIgnored private var sequenceGate = SelectedSequenceGate(mode: .transportOnly)
    @ObservationIgnored private var sequenceAcceptedAt: Date?
    @ObservationIgnored private var sequenceBackgroundEntry: Double?

    private(set) var agentRun: OnDeviceAgentRun?
    var canArmAgentDemo: Bool { agentRun == nil && canArmSelectedTap }
    var agentHint: String {
        if let agentRun {
            if agentRun.demo != "calculator" {
                return agentRun.active ? (agentRun.demo == "swipe" ? "已就绪。请竖屏打开系统设置首页，20 秒内不要操作。" : "已就绪。请在“备忘录”中新建空白草稿，保持光标激活并使用英语（美国）键盘。20 秒内不要操作。") : "请检查下方控制结果。重新连接后可运行另一项测试。"
            }
            return agentRun.active ? (extendedRun ? "已就绪。请立即打开显示 0 的计算器，110 秒内不要操作。首次判断将在 60 秒后进行。" : "已就绪。请立即打开显示 0 的计算器，25 秒内不要操作。") : "请检查下方运行结果。重新连接后可开始新任务。"
        }
        if selectedPoint == nil { return "请先截取计算器显示 0 的画面并选中数字键 7。" }
        if extendedRun && (!continuedWork.running || ProcessInfo.processInfo.systemUptime - runStartedAt > 25) {
            return "请重新开始延长运行，并在 25 秒内启动测试。"
        }
        if !hasSession || evidence.ended { return "目标已保存。请重新连接后启动自动操作演示。" }
        if !inputReady { return "正在等待输入就绪。" }
        return "自动操作演示已就绪，将依次轻点、等待、再轻点并结束。启动后请打开显示 0 的计算器。"
    }
    func armAgentDemo() {
        guard canArmAgentDemo, let session, let point = selectedPoint else { message = agentHint; return }
        if extendedRun && !continuedWork.requireAgentRun() { message = "延长运行已结束，请开始新任务。"; return }
        let agent = ScriptedPhoneAgent(actions: [.tap(x: point.x, y: point.y), .wait(seconds: 1),
                                                .tap(x: point.x, y: point.y), .finish])
        armRuntime(session: session, agent: agent, provider: "ScriptedPhoneAgent.tapWaitTapFinish", demo: "calculator")
    }
    var canArmControlDemo: Bool {
        !closing && !extendedRun && agentRun == nil && hasSession && inputReady && !backgrounded && !evidence.ended &&
        !selectedGate.attempted && !selectedGate.armed && sequenceGate.stage == .idle
    }
    var glideStatus = ""
    func armGlide(goal: String, key: String?) {
        guard canArmControlDemo, let session else { return }
        let agent: any PhoneAgent
        if let key {
            agent = GlideAgent(key: key, goal: goal) { [weak self] message in
                await self?.setGlideStatus(message)
            }
        } else if let name = LabelAgent.label(goal) {
            agent = LabelAgent(target: name)
        } else if let action = GlideCommand.local(goal) {
            agent = ScriptedPhoneAgent(actions: [action, .finish])
        } else { return }
        armRuntime(session: session, agent: agent, provider: key == nil ? "Local" : "OpenAI", demo: "Glide")
        message = "立即切换到目标应用，返回 Skydive 即可取消。"
        glideStatus = ""
    }
    private func setGlideStatus(_ text: String) { glideStatus = text }
    func armControlDemo(_ demo: String) {
        guard canArmControlDemo, let session, ["swipe", "text"].contains(demo) else { return }
        let action: PhoneAction = demo == "swipe"
            ? .swipe(fromX: 0.5, fromY: 0.75, toX: 0.5, toY: 0.3, duration: 0.6)
            : .typeText("Phone harness test 20")
        armRuntime(session: session, agent: ScriptedPhoneAgent(actions: [action, .finish]),
                   provider: "ScriptedPhoneAgent." + demo, demo: demo)
    }
    private func armRuntime(session: DeviceSession, agent: any PhoneAgent, provider: String, demo: String) {
        let generation = evidence.generation
        agentRun = OnDeviceAgentRun(runID: generation, session: session, agent: agent, providerName: provider, extended: extendedRun, demo: demo) { [weak self] in
            Task { @MainActor in
                guard let self, self.evidence.generation == generation else { return }
                if self.extendedRun, self.continuedWork.running, let result = self.agentRun?.report.runner {
                    let completed = result.status == .completed
                    self.continuedWork.updateAgentProgress(resolvedDecisions: result.observations.filter { $0.resolvedSeconds != nil }.count, completed: completed)
                    if completed && !self.continuedWork.agentWorkComplete {
                        self.message = "自动操作已完成。正在收集剩余的画面记录。"
                        return
                    }
                    self.continuedWork.finish(success: completed)
                }
                await self.closeSession(generation: generation)
                self.message = "自动操作已结束。请检查结果并打开“查看报告”。"
            }
        }
        message = agentHint
    }

    var canArmSequence: Bool { !extendedRun && canArmSelectedTap }
    var sequenceHint: String {
        if selectedPoint == nil { return "请截取计算器显示 0 的画面，再轻点画面中数字键 7 的中心。" }
        if sequenceGate.active { return "已就绪。请立即打开显示 0 的计算器，15 秒内不要操作。" }
        if sequenceGate.stage == .complete { return "请检查两张结果图，确认是否依次显示 0、7、77。" }
        if sequenceGate.stage == .stopped { return "操作序列已停止（\(sequenceGate.stopReason ?? "未知")）。请重新连接后重试。" }
        if extendedRun { return "此快速测试需要普通连接。请停止当前任务，重新查找设备后再连接。" }
        if !hasSession || evidence.ended { return "目标已保存。请使用普通连接重新连接，再启动两次轻点。" }
        if !inputReady { return "正在等待输入就绪。" }
        return "启动两次轻点后，打开显示 0 的计算器并停留 15 秒。两次轻点之间会截图，下一次操作不取决于截图内容。"
    }

    var selectedTapHint: String {
        if sequenceGate.active || sequenceGate.attemptedActions > 0 { return "本次输入由两步测试控制。请检查下方结果。" }
        if selectedSignature == nil { return "请截取计算器显示 0 的画面，然后在下方选择“在此图中选择 7”。" }
        if selectedGate.attempted { return "本次运行已尝试轻点一次。请检查操作后的画面或重新开始。" }
        if selectedGate.armed { return extendedRun ? "已就绪。请立即打开显示 0 的计算器，90 秒内不要操作。" : "已就绪。请打开显示 0 的计算器，停留 15 秒。" }
        if !hasSession || evidence.ended { return "目标已保存。请开始延长运行以进行 60 秒测试。" }
        if extendedRun && ProcessInfo.processInfo.systemUptime - runStartedAt > 25 {
            return "剩余时间不足，无法在两分钟内启动。请停止、重新查找设备，再次开始延长运行。"
        }
        if !inputReady { return "正在等待输入通道就绪。" }
        return extendedRun ? "现在启动，然后打开显示 0 的计算器并停留 90 秒。应用会在后台连续运行至少 60 秒后再轻点。" : "目标已保存。上方的延长运行可进行延迟测试，也可在此启动短时测试。"
    }
    var canArmSelectedTap: Bool {
        agentRun == nil && hasSession && inputReady && !evidence.ended && !backgrounded && selectedSignature != nil && !selectedGate.attempted && !selectedGate.armed && sequenceGate.stage == .idle &&
        (!extendedRun || (continuedWork.running && ProcessInfo.processInfo.systemUptime - runStartedAt <= 25))
    }

    private(set) var routeMode: ConnectionRoute.Mode = .direct
    private(set) var vpnPeer = TunnelConfiguration.validatedPeer(
        UserDefaults.standard.string(forKey: "probe.vpnPeer") ?? "") ?? TunnelConfiguration.standard.deviceAddress
    private(set) var failedPhoneCheck: (stage: PhoneCheck?, route: RouteDiagnostics.Snapshot)?
    private(set) var routeSnapshot = RouteDiagnostics.Snapshot(mode: .direct)
    private(set) var routeMessage = "请允许访问本地网络，并保持当前网络连接。"
    private(set) var applyingRoute = false

    struct TransportEvent: Encodable {
        let sequence: UInt64
        let timestamp: Date
        let stage: DiagnosticStage
        let kind: DiagnosticEventKind
        let failureCode: DiagnosticFailureCode?
    }

    struct LifecycleEvent: Encodable {
        enum Kind: String, Encodable {
            case enteredBackground, enteredForeground, backgroundLeaseStarted
            case firstBackgroundFrame, sessionFailed, sessionEnded, backgroundLeaseExpired
        }
        let kind: Kind
        let elapsedSeconds: Double
        let backgrounded: Bool
        let receivedFrames: Int
        let backgroundSecondsRemaining: Double?
    }

    @ObservationIgnored private var client: DeviceHubClient?
    @ObservationIgnored private var diagnosticsRecorder: DiagnosticRecorder?
    @ObservationIgnored private var routeDiagnostics: RouteDiagnostics?
    @ObservationIgnored private let availability = AvailabilityObserver<[DeviceSummary]>()
    @ObservationIgnored private var discoveryStoppedByUser = false
    @ObservationIgnored private(set) var session: DeviceSession?
    @ObservationIgnored private var nativeGeneration: SessionGeneration?
    @ObservationIgnored private var runStartedAt = ProcessInfo.processInfo.systemUptime
    @ObservationIgnored private var backgroundStartedAt: Double?
    @ObservationIgnored private var pairingTask: Task<Void, Never>?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var framesTask: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundLease: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var pendingTap: TapVerification?
    private(set) var selfTapPassed = false
    @ObservationIgnored private var calculatorSentAt: Date?
    @ObservationIgnored private var calculatorZeroLayout: CalculatorScreen?
    @ObservationIgnored private var calculatorArmed = false

    var hasSession: Bool { session != nil }
    var canStart: Bool { initialized && !pairing && !connecting && !closing && !hasSession && !applyingRoute && !continuedWork.pending }

    var canStartExtended: Bool {
        canStart || (initialized && hasSession && !extendedRun && !pairing && !connecting && !closing && !testing && !applyingRoute && !continuedWork.pending && selectedSignature != nil)
    }

    func startExtended(to device: DeviceSummary) {
        guard canStartExtended, !backgrounded else { return }
        if hasSession {
            let generation = evidence.generation
            closing = true
            Task {
                await closeSession(generation: generation)
                guard evidence.generation == generation, !discoveryStoppedByUser, !backgrounded else { return }
                startExtended(to: device)
            }
            return
        }
        continuedWork.submit(start: { [weak self] in
            guard let self, !self.backgrounded else {
                ContinuedWork.shared.finish(success: false)
                return
            }
            self.connect(to: device, extended: true)
        }, expire: { [weak self] in
            guard let self else { return }
            self.calculatorArmed = false
            self.calculator.status = "backgroundWorkExpired"
            self.agentRun?.cancel("backgroundWorkExpired", notify: false)
            Task { await self.stop() }
        })
    }

    func prepare() async {
        guard !applyingRoute else { return }
        do { try localConnection.useDeviceAddress(vpnPeer) }
        catch { message = "正在检查本机路径，请稍后重试。"; return }
        if initialized {
            if discoveryStoppedByUser || routeSnapshot.mode != routeMode {
                // The old client captured the previous route, even if the vault is unchanged.
                await availability.stop()
                guard !Task.isCancelled, !pairing, !connecting, !hasSession else { return }
                initialized = false
                client = nil
            } else { return }
        }
        await configureClient()
    }

    @ObservationIgnored private var freshClient: (@MainActor (UUID?, String, ConnectionRoute.Mode) throws -> DeviceHubClient)?
    func restartPhoneDiscovery(hostName: String? = nil, mode: ConnectionRoute.Mode? = nil) async throws {
        guard canStart, !backgrounded, let freshClient else { return }
        let observer = routeDiagnostics
        await availability.stop()
        try Task.checkCancellation()
        guard canStart, !backgrounded, !discoveryStoppedByUser, observer === routeDiagnostics else { return }
        // DeviceHub schedules Bonjour teardown asynchronously. A fresh browser
        // isolates this attempt from late cleanup while reusing the same vault.
        guard let observer else { return }
        let next = mode ?? routeMode
        let discoveryID = await observer.replaceDiscovery(mode: next, continuing: waitingForPhone)
        // Keep the idle client in sync even if Stop arrived during the actor hop.
        guard observer === routeDiagnostics else { return }
        let name = hostName ?? pairingHostName
        client = try freshClient(discoveryID, name, next)
        routeMode = next
        routeSnapshot = RouteDiagnostics.Snapshot(mode: next)
        pairingHostName = name
        try Task.checkCancellation()
        guard canStart, !backgrounded, !discoveryStoppedByUser else { return }
        startDiscovery()
    }

    func verification(for id: String) async -> (Int, String)? {
        await routeDiagnostics?.verification(for: id)
    }

    func phoneNetworkProbe() -> PhoneNetworkProbe { PhoneNetworkProbe() }

    private func configureClient() async {
        DeviceTrust.install()
        do {
            let route = try ConnectionRoute(mode: routeMode, peer: vpnPeer)
            let directory = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true)
            let diagnostics = try DeviceHubDiagnosticsRuntime.live(applicationSupportDirectory: directory)
            diagnosticsRecorder = diagnostics.recorder
            let routeRecorder = RouteDiagnostics(mode: route.mode)
            routeDiagnostics = routeRecorder
            // Use only the screenshot service. Starting the display stream
            // coincided with loss of microphone input across apps on iOS.
            let base = try NativeSessionClient.deviceHubLive(probeScreenshots: true)
            let vault = pairingVault
            let peer = vpnPeer
            let control = localConnection
            let makeClient = { @MainActor (id: UUID?, name: String, mode: ConnectionRoute.Mode) throws -> DeviceHubClient in
                let route = try ConnectionRoute(mode: mode, peer: peer)
                let configuration = try DeviceHubTransportConfiguration(
                    controllerDisplayName: name, controllerModel: "Mac17,7",
                    remoteTargetPolicy: .authenticatedDevices)
                let valid = control.routeValidator()
                let native = RoutedNativeClient.wrap(base, route: route, diagnostics: routeRecorder, discoveryID: id,
                    check: { route in
                        if route.mode != .direct && !valid() { return .unavailable }
                        return VPNRouteCheck.status(for: route)
                    }, local: { address, scope in
                        guard VPNRouteCheck.isOnThisDevice(address, scope: scope) else { return false }
                        // A dedicated approval is only valid for this phone's current Wi-Fi IPv4.
                        return !DeviceTrust.enabled || DeviceTrust.isWiFi(address)
                    })
                return DeviceHubClient.live(nativeSessions: native, configuration: configuration,
                    diagnostics: diagnostics.recorder, pairingPersistence: vault)
            }
            freshClient = makeClient
            client = try makeClient(nil, pairingHostName, route.mode)
            routeSnapshot = RouteDiagnostics.Snapshot(mode: route.mode)
            devices = try await client!.pairedDevices()
            initialized = true
            message = "正在查找这台 iPhone 并验证已保存的配对。"
            await refreshRouteDiagnostics()
            startDiscovery()
        } catch {
            message = "无法准备连接。请检查设备 IP 和应用内置的运行环境。"
        }
    }

    var canEditPeer: Bool {
        !pairing && !connecting && !closing && !hasSession && !applyingRoute &&
            !waitingForPhone && !testing && !continuedWork.pending && !backgrounded
    }

    // Serialize a manual switch with discovery. A session, pairing, or in-flight
    // check must be ended separately by the user before this can run.
    func beginVPNChange() async throws {
        guard canEditPeer, UIApplication.shared.applicationState == .active else {
            throw TunnelError.operationInProgress
        }
        applyingRoute = true
        if discoveryActive || initialized { await stop() }
        guard !Task.isCancelled, !backgrounded, UIApplication.shared.applicationState == .active,
              !hasSession, !pairing, !connecting, !waitingForPhone, !closing else {
            applyingRoute = false
            throw CancellationError()
        }
        localConnection.disconnect()
        clearVPNWarning()
    }

    func endVPNChange() {
        applyingRoute = false
    }

    // Replace only our discovery client. Leave the VPN and the pairing vault alone.
    func savePeer(_ input: String) async -> Bool {
        guard canEditPeer, let address = TunnelConfiguration.validatedPeer(input),
              !Task.isCancelled else { return false }
        applyingRoute = true
        defer { applyingRoute = false }
        pathRetry?.cancel()
        do { try localConnection.useDeviceAddress(address) }
        catch { return false }
        if address == vpnPeer { return true }
        vpnPeer = address
        UserDefaults.standard.set(address, forKey: "probe.vpnPeer")
        initialized = false
        client = nil
        freshClient = nil
        routeDiagnostics = nil
        failedPhoneCheck = nil
        routeMode = .direct
        routeSnapshot = .init(mode: .direct)
        await availability.stop()
        return true
    }

    func captureConnectionFailure(for device: DeviceSummary, stage: PhoneCheck?) async {
        guard let routeDiagnostics else { return }
        let snapshot = await routeDiagnostics.snapshot(for: device.id.rawValue)
        guard !Task.isCancelled, self.routeDiagnostics === routeDiagnostics else { return }
        failedPhoneCheck = (stage, snapshot)
        SupportTrace.log(.link, "本机服务检查结果", .warning, [
            .advertisedAddresses: snapshot.advertisedCount,
            .localAddresses: snapshot.localCount,
            .alternateAddress: snapshot.alternate ? 1 : 0,
            .ipv4Attempts: snapshot.ipv4Attempts,
            .ipv6Attempts: snapshot.ipv6Attempts,
            .distinctAddresses: snapshot.directAddresses,
            .attempt: snapshot.verificationAttempts
        ], tags: [snapshot.checkpoint])
    }

    func refreshRouteDiagnostics() async {
        guard let routeDiagnostics else { return }
        let snapshot = await routeDiagnostics.snapshot()
        // An older client may still finish a verification while a route changes.
        guard self.routeDiagnostics === routeDiagnostics else { return }
        routeSnapshot = snapshot
        if let detail = snapshot.checkpoint.guidance {
            routeMessage = detail
        } else if snapshot.checkpoint == .verified {
            routeMessage = "已通过此路由验证配对。连接后可进行下一步测试。"
        } else if let event = snapshot.events.last, event.outcome == "failed" {
            routeMessage = "验证失败（\(event.code ?? "未知")），所处阶段为\(event.stage ?? "未知")。"
        } else {
            switch snapshot.path {
            case .direct: routeMessage = "正在验证 Bonjour 发现的本机服务。"
            case .tunnel: routeMessage = "已检测到 VPN 路由。正在等待配对验证…"
            case .localAddress: routeMessage = "这是接口地址。请输入 VPN 提供的设备 IP（Device IP），不要填隧道 IP（Tunnel IP）。"
            case .otherInterface: routeMessage = snapshot.mode == .direct
                ? "发现的服务地址不属于本机，已停止直连。"
                : "未找到经过验证的 VPN 回环，已保留当前连接。"
            case .unavailable: routeMessage = "正在等待发现设备，请保持当前网络连接。"
            }
        }
    }

    private let pairingVault = PairingPersistenceClient.live(
        descriptor: .pairingVault(service: "\(Bundle.main.bundleIdentifier ?? "PhoneProbe").pairing"))

    func pairingServiceName() async throws -> String {
        try await pairingVault.loadOrCreateControllerIdentity().identifier.rawValue.uuidString
    }

    func cancelPairing() async {
        guard pairing, let pairingTask else { return }
        // Claim the outcome synchronously before a queued expiration callback.
        if !pairedNow { pairingFailed(.cancelled) }
        pairingWork.finish(success: pairedNow)
        LocalPairing.allow(false)
        pairingTask.cancel()
        await pairingTask.value
    }

    func pairingFailed(_ failure: PairingAttempt.Failure,
                       cancellationSource: PairingAttempt.CancellationSource = .cleanup) {
        if pairingAttempt?.fail(failure, cancellationSource: cancellationSource) == true {
            SupportTrace.log(.pairing,"配对未完成",.warning,tags:[failure,cancellationSource])
            LocalPairing.allow(false)
        }
    }

    func pairingAdvanced(_ phase: PairingAttempt.Phase) {
        if pairingAttempt?.advance(to: phase) == true {
            SupportTrace.log(.pairing,"配对阶段",.info,tags:[phase])
            pairingWork.update(phase)
        }
    }

    private let pairingWork = PairingBackgroundWork()

    func startPairing(discoveryOnly: Bool = false) {
        guard canStart, let client else { return }
        startDiscovery()
        newRun()
        needsPairingSaveRecovery = false
        LocalPairing.allow(false)
        SupportTrace.log(.pairing,discoveryOnly ? "查找已配对设备" : "开始配对")
        pairingAttempt = discoveryOnly ? nil : PairingAttempt()
        pairedNow = false
        justPairedDevice = nil
        advertising = false
        pairing = true
        evidence.stage(.pairing, generation: evidence.generation)
        message = "请打开这台 iPhone 的“设置 → 隐私与安全性 → 开发者模式”，并选择 \(pairingHostName)。"
        let generation = evidence.generation
        if !discoveryOnly {
            pairingWork.start(granted: { [weak self] in
                guard let self, self.evidence.generation == generation else { return }
                self.pairingAttempt?.continuedProcessingGranted = true
                // The ordinary lease can expire independently of continued processing.
                self.endBackgroundLease()
            }, expired: { [weak self] in
                guard let self, self.evidence.generation == generation, self.pairing, !self.pairedNow else { return }
                self.interruptPairing(.backgroundExpired)
            })
        }
        pairingTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.evidence.generation == generation {
                    LocalPairing.allow(false)
                    self.pairingWork.finish(success: self.pairedNow)
                    if !self.pairedNow {
                        self.pairingFailed(Task.isCancelled ? .cancelled : .transport, cancellationSource: .taskCancelled)
                    }
                    self.pairing = false
                    self.endBackgroundLease()
                }
            }
            do {
                guard !Task.isCancelled else { return }
                for try await event in client.pair(PairingRequest()) {
                    guard !Task.isCancelled, evidence.generation == generation else { return }
                    switch event {
                    case .advertising:
                        advertising = true
                        message = "已可发现配对服务。请在这台 iPhone 的设置中打开开发者模式。"
                        if !discoveryOnly {
                            pairingAdvanced(.awaitingApproval)
                            updatePairingPermission()
                        }
                    case .waitingForCodeEntry:
                        // Reject a stale, code-based native binary.
                        throw DeviceHubError.pairingRejected
                    case .saving:
                        pairingAdvanced(.saving)
                        message = "正在将配对信息保存到应用的钥匙串…"
                    case .paired(let device):
                        pairedNow = true
                        pairingAdvanced(.saved)
                        justPairedDevice = device
                        // Keep current discovery results: pairedDevices() only
                        // returns saved records with unavailable reachability.
                        if !devices.contains(where: { $0.id == device.id }) {
                            devices.append(device)
                        }
                        message = "配对已保存。请返回此处并连接这台 iPhone。"
                    }
                }
            } catch {
                if !Task.isCancelled, evidence.generation == generation {
                    if let detail = error as? PairSetupFailure {
                        fail(DeviceHubError.pairingRejected)
                        if pairingAttempt?.fail(.rejected) == true {
                            needsPairingSaveRecovery = detail.needsSaveRecovery
                        }
                        return
                    }
                    fail(error)
                    switch lastFailure {
                    case .incorrectPairingCode: pairingFailed(.incorrectCode)
                    case .pairingTimedOut: pairingFailed(.timedOut)
                    case .pairingRejected: pairingFailed(.rejected)
                    case .peerAuthenticationFailed: pairingFailed(.authentication)
                    case .connectionLost: pairingFailed(.connectionLost)
                    case .secureConnectionFailed: pairingFailed(.secureConnectionFailed)
                    case .corruptPairingRecord: pairingFailed(.corruptRecord)
                    case .localNetworkDenied: pairingFailed(.localNetworkDenied)
                    default: pairingFailed(.transport)
                    }
                }
            }
        }
    }

    /// Discovery is owned by the model, not the view task or report sheet.
    func startDiscovery() {
        guard initialized, let client, !availability.isRunning else { return }
        discoveryStoppedByUser = false
        watchControlPath()
        discoveryActive = true
        discoveryStarts += 1
        discoveryEndReason = nil
        discoveryMessage = "正在搜索已配对的设备…"
        availability.start(source: { client.availability() }, onValue: { [weak self] snapshot in
            guard let self else { return }
            if self.devices.count != snapshot.count {
                SupportTrace.log(.pairing,"发现设备数量变化",.info,[.count:snapshot.count])
            }
            self.devices = snapshot
            self.discoverySnapshots += 1
            self.discoveryMessage = snapshot.contains(where: { $0.reachability == .reachable })
                ? "发现可连接的已配对设备。" : "正在搜索已配对的设备…"
        }, onEnd: { [weak self] reason in
            guard let self else { return }
            self.discoveryActive = false
            self.discoveryEndReason = reason
            self.devices = self.devices.map { device in
                var copy = device
                copy.reachability = .unavailable
                return copy
            }
            self.discoveryMessage = reason == .cancelled
                ? "已取消查找设备。轻点“重新查找”再次开始。"
                : "查找已结束。轻点“查看报告”了解传输详情，或轻点“重新查找”。"
            Task { [weak self] in await self?.refreshDiagnostics() }
        })
    }

    func refreshDiagnostics() async {
        await refreshRouteDiagnostics()
        if let nativeGeneration {
            mediaFailures = MediaFailureProbe.shared.snapshot(generation: nativeGeneration)
            decoderConfigurations = MediaFailureProbe.shared.decoderConfigurations(generation: nativeGeneration)
        }
        guard let diagnosticsRecorder else { return }
        let snapshot = await diagnosticsRecorder.snapshot()
        // Export only typed event metadata, never recorder context, identifiers,
        // addresses, pairing material, or screen contents.
        transportEvents = snapshot.events.suffix(24).map {
            TransportEvent(sequence: $0.sequence, timestamp: $0.timestamp,
                stage: $0.stage, kind: $0.kind, failureCode: $0.fields.failureCode)
        }
    }

    func connect(to device: DeviceSummary, extended: Bool = false) {
        guard canStart, let client else { return }
        guard discoveryActive,
              devices.contains(where: { $0.id == device.id && $0.reachability == .reachable }) else {
            message = "正在等待发现设备。配对已保存，暂未找到可用连接。"
            return
        }
        failedPhoneCheck = nil
        newRun()
        extendedRun = extended
        calculator.status = "manualSelectionMode"
        calculatorArmed = false
        connecting = true
        let generation = evidence.generation
        evidence.stage(.locating, generation: generation)
        message = "正在连接选中的已配对设备…"
        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let opened = try await client.connect(device.id)
                guard !Task.isCancelled, evidence.generation == generation else {
                    await opened.disconnect()
                    return
                }
                session = opened
                nativeGeneration = SessionGeneration(rawValue: opened.id.rawValue)
                connecting = false
                evidence.connect(generation: generation)
                eventsTask = Task { [weak self] in
                    do {
                        for try await update in opened.events {
                            guard !Task.isCancelled, let self,
                                  self.evidence.generation == generation,
                                  update.generation.rawValue == opened.id.rawValue else { return }
                            self.handle(update.event, generation: generation)
                        }
                        if !Task.isCancelled, let self, self.evidence.generation == generation {
                            await self.closeSession(generation: generation)
                        }
                    } catch {
                        if !Task.isCancelled, let self, self.evidence.generation == generation {
                            self.fail(error)
                            await self.closeSession(generation: generation)
                        }
                    }
                }
                framesTask = Task { [weak self] in
                    for await frame in opened.frames {
                        guard !Task.isCancelled, let self,
                              self.evidence.generation == generation,
                              frame.metadata.generation.rawValue == opened.id.rawValue else { return }
                        if self.parkedToken != 0 { continue }
                        self.previousFrameTime = self.latestFrame?.metadata.receivedAt ?? .distantPast
                        self.latestFrame = frame
                        self.liveFrameSignal?.yield(())
                        self.receivedFrameCount += 1
                        // Voice sessions consume the latest image directly. Skip
                        // development-only sample collection and target probes.
                        if self.liveFrameSignal != nil { continue }
                        if self.backgrounded, !self.evidence.ended,
                           let startedAt = self.backgroundStartedAt {
                            let delay = ProcessInfo.processInfo.systemUptime - startedAt
                            self.backgroundFrameTimings.append(delay)
                            self.backgroundFrameTimings = Array(self.backgroundFrameTimings.suffix(45))
                            // Keep one recent image from beyond the app-switch transition.
                            // It is memory-only and never included in the exported report.
                            if delay >= 2 {
                                self.backgroundSample = frame
                                self.backgroundSampleDelay = delay
                            }
                        }
                        if self.backgrounded && self.evidence.framesReceivedInBackground == 0 {
                            self.recordLifecycle(.firstBackgroundFrame)
                        }
                        self.evidence.image(generation: generation, whileBackgrounded: self.backgrounded)
                        if self.backgrounded { self.agentRun?.receive(frame, inputReady: self.inputReady) }
                        if self.extendedRun, let result = self.agentRun?.report.runner {
                            self.continuedWork.updateAgentProgress(resolvedDecisions: result.observations.filter { $0.resolvedSeconds != nil }.count, completed: result.status == .completed)
                        }
                        await self.checkSequence(frame, generation: generation)
                        guard !Task.isCancelled, self.evidence.generation == generation else { return }
                        await self.checkSelectedTap(frame, generation: generation)
                        guard !Task.isCancelled, self.evidence.generation == generation else { return }
                        if self.extendedRun && self.continuedWork.receivedImage(selectedInputFinished:
                            self.sequenceGate.stage == .complete ||
                            (self.selectedTap.commandAccepted && self.selectedTap.afterImageReceived &&
                            (self.selectedTap.commandBackgroundSeconds ?? 0) >= 60)) {
                            self.continuedWork.finish(success: true)
                            await self.closeSession(generation: generation)
                            self.message = "延长任务已结束。请检查操作后的画面和报告，仍需你确认计算器结果。"
                            return
                        }
                    }
                }
            } catch {
                if !Task.isCancelled, evidence.generation == generation {
                    connecting = false
                    fail(error)
                    if extendedRun { continuedWork.finish(success: false) }
                }
            }
        }
    }

    func runSelfTap(target: ProbeTargetControl) {
        SupportTrace.log(.touch,"请求应用内触控自检")
        guard !testing else { return }
        lastSelfTapBlocker = nil
        selfTapPassed = false
        let geometry = target.measure()
        targetGeometryStatus = geometry.status
        targetVisibleAtLastAttempt = geometry.status == .valid
        guard !backgrounded else {
            blockSelfTap("backgrounded", message: "测试前请先返回 Skydive。未发送轻点指令。")
            return
        }
        guard let session else {
            blockSelfTap("noSession", message: "请先连接这台 iPhone。未发送轻点指令。")
            return
        }
        guard inputReady else {
            blockSelfTap("inputNotReady", message: "输入通道尚未就绪。未发送轻点指令。")
            return
        }
        guard let frame = latestFrame else {
            blockSelfTap("noFrame", message: "尚未收到屏幕画面。未发送轻点指令。")
            return
        }
        guard frame.metadata.orientation == .portrait else {
            blockSelfTap("notPortrait", message: "采集的画面不是竖屏。请竖直握持手机后重试。")
            return
        }
        guard let normalizedPoint = geometry.normalizedCenter else {
            switch geometry.status {
            case .unavailable, .invalidBounds:
                blockSelfTap("targetGeometryUnavailable", message: "无法确定目标在屏幕上的位置。未发送轻点指令。")
            case .occluded:
                blockSelfTap("targetOccluded", message: "目标被其他视图遮挡或已隐藏。未发送轻点指令。")
            case .clipped:
                blockSelfTap("targetOffscreen", message: "请滚动到完整显示目标后重试。")
            case .valid: break
            }
            return
        }
        guard ProbeChecks.isFresh(receivedAt: frame.metadata.receivedAt, now: Date()) else {
            blockSelfTap("staleFrame", message: "最新画面已过期。未发送轻点指令，请重试。")
            return
        }
        testing = true
        let generation = evidence.generation
        let expectedChallenge = challenge
        evidence.stage(.verifyingSelfScreen, generation: generation)
        message = "正在检查屏幕画面中的随机标记。请勿触碰测试目标。"
        probeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.evidence.generation == generation {
                    self.testing = false
                    self.pendingTap = nil
                }
            }
            do {
                let matches = try await Self.recognizeChallenge(frame, expected: expectedChallenge)
                guard !Task.isCancelled, evidence.generation == generation else { return }
                guard matches else {
                    blockSelfTap("markerNotFound", message: "采集的画面不含本次测试的标记。未发送轻点指令。")
                    return
                }
                guard !backgrounded, !closing, inputReady, !evidence.ended else {
                    blockSelfTap("readinessChanged", message: "验证期间应用或输入通道不可用。未发送轻点指令。")
                    return
                }
                guard ProbeChecks.isFresh(receivedAt: frame.metadata.receivedAt, now: Date()) else {
                    blockSelfTap("frameExpiredDuringOCR", message: "画面在验证标记时已过期。未发送轻点指令。")
                    return
                }
                let currentGeometry = target.measure()
                targetGeometryStatus = currentGeometry.status
                targetVisibleAtLastAttempt = currentGeometry.status == .valid
                guard currentGeometry == geometry else {
                    blockSelfTap("targetMovedDuringOCR", message: "验证期间目标已移动或不可用。未发送轻点指令。")
                    return
                }
                evidence.verifySelfScreen(generation: generation)
                guard evidence.submitInput(generation: generation) else { return }
                let point = TargetPixelPoint(
                    x: Double(normalizedPoint.x) * Double(frame.image.width),
                    y: Double(normalizedPoint.y) * Double(frame.image.height))
                pendingTap = TapVerification(issued: ProcessInfo.processInfo.systemUptime)
                try await session.command(.tap(point))
                guard !Task.isCancelled, evidence.generation == generation else { return }
                pendingTap?.acknowledge(at: ProcessInfo.processInfo.systemUptime)
                while let tap = pendingTap, !tap.verified, tap.accepts(at: ProcessInfo.processInfo.systemUptime) {
                    try await Task.sleep(for: .milliseconds(40))
                }
                guard !Task.isCancelled, evidence.generation == generation else { return }
                guard pendingTap?.verified == true, !backgrounded, !evidence.ended,
                      !closing, target.measure() == geometry else {
                    blockSelfTap("unverified", message: "无法确认是否点中目标。请保持 Skydive 在前台并重试。")
                    return
                }
                evidence.receiveTargetActivation(generation: generation)
                selfTapPassed = true
                SupportTrace.log(.touch,"应用内触控自检通过")
                message = "已验证 Skydive 内的屏幕与触控，尚未测试其他应用。"
            } catch {
                if !Task.isCancelled, evidence.generation == generation {
                    blockSelfTap("checkFailed", message: "无法验证屏幕和触控。请检查“手机控制”后重试。")
                }
            }
        }
    }

    func cancelSelfTap() {
        probeTask?.cancel()
        pendingTap = nil
    }

    private func blockSelfTap(_ code: String, message: String) {
        SupportTrace.log(.touch,"应用内触控自检未通过",.warning,tags:[SelfTapReason(rawValue:code) ?? .unknown])
        lastSelfTapBlocker = code
        self.message = message
    }

    func testTargetActivated() {
        pendingTap?.observeActivation(at: ProcessInfo.processInfo.systemUptime)
    }

    func sceneChanged(isBackground: Bool, streamingAudio: Bool = false) {
        let returnedFromBackground = backgrounded && !isBackground
        if backgrounded != isBackground {
            backgrounded = isBackground
            backgroundStartedAt = isBackground ? ProcessInfo.processInfo.systemUptime : nil
            recordLifecycle(isBackground ? .enteredBackground : .enteredForeground)
        }
        backgrounded = isBackground
        updatePairingPermission()
        if isBackground, hasSession || pairing || connecting {
            if let started = backgroundStartedAt { agentRun?.beginBackground(at: started) }
            evidence.stage(.background, generation: evidence.generation)
            if !streamingAudio && (!extendedRun || !continuedWork.running) { beginBackgroundLease() }
        } else if !isBackground {
            if returnedFromBackground { agentRun?.cancel("returnedToForeground") }
            if returnedFromBackground { stopSequence("returnedToForegroundBeforeCompletion") }
            if returnedFromBackground, selectedGate.armed { disarmSelectedTap(status: "returnedBeforeTap") }
            if calculator.commandSubmitted && !calculator.resultVerified { calculator.status = "returnedBeforeVerification" }
            endBackgroundLease()
            if !discoveryStoppedByUser { startDiscovery() }
        }
    }

    @ObservationIgnored private var cellularGeneration: UUID?
    @ObservationIgnored private var parkedToken: UInt64 = 0
    @ObservationIgnored private var parkTimer: Task<Void,Never>?
    @ObservationIgnored private var parkPathSeen = false
    @ObservationIgnored private var parkMonitor: NWPathMonitor?
    @ObservationIgnored private var cellularRoute: ConnectionRoute.Mode?
    @ObservationIgnored private var cellularSession: UUID?
    @ObservationIgnored private var cellularValidation: (@Sendable () -> Bool)?
    @ObservationIgnored private var cellularPhone: String?
    // Close admission synchronously. A rapid Start must never see a ready
    // transport while its Swift executor is still draining on disconnect.
    func disconnectAfterLiveStop() {
        guard !closing else { return }
        closing = true
        inputReady = false
        cellularGeneration = nil
        Task { @MainActor in await self.stop() }
    }

    func stop() async {
        cellularGeneration = nil
        clearPark()
        LocalPairing.allow(false)
        agentRun?.cancel("stoppedByUser", notify: false)
        stopSequence("stoppedByUser")
        disarmSelectedTap(status: "stopped")
        calculatorArmed = false
        continuedWork.finish(success: false)
        closing = true
        discoveryStoppedByUser = true
        pathRetry?.cancel()
        pathMonitor?.cancel()
        pathMonitor = nil
        previousPath = nil
        pathUnavailable = false
        if pairing && !pairedNow { pairingFailed(.cancelled) }
        pairingWork.finish(success: pairedNow)
        pairingTask?.cancel()
        await availability.stop()
        let generation = evidence.generation
        connectTask?.cancel()
        probeTask?.cancel()
        eventsTask?.cancel()
        framesTask?.cancel()
        pairing = false
        connecting = false
        testing = false
        pendingTap = nil
        evidence.finish(generation: generation, cancelled: true)
        await closeSession(generation: generation)
        message = "已停止。记录仅包含实际观察到的阶段。"
    }

    var report: String {
        struct Report: Encodable {
            let schema = 20
            let build = "20"
            let runtime = "device-hub-ios@1fcdfb0a6799b62f05625d0cbb359bec57256b94+probe-png-input-v2"
            let observationMode = "pngWithTapInput"
            let extendedRun: Bool
            let continuedWork: ContinuedWork.Snapshot
            let calculator: CalculatorEvidence
            let selectedTap: SelectedTapEvidence
            let sequence: SequenceEvidence
            let agentRun: OnDeviceAgentRun.Report?
            let backgroundObservationBeyond60Seconds: Bool
            let osVersion: String
            let evidence: ProbeEvidence
            let failure: DeviceHubError?
            let discoveryActive: Bool
            let discoveryStarts: Int
            let discoverySnapshots: Int
            let discoveryEndReason: AvailabilityObserver<[DeviceSummary]>.EndReason?
            let backgrounded: Bool
            let initialized: Bool
            let transportEvents: [TransportEvent]
            let mediaFailures: [MediaFailureProbe.Event]
            let backgroundFrameTimings: [Double]
            let backgroundSampleDelay: Double?
            let decoderConfigurations: [MediaFailureProbe.DecoderConfiguration]
            let lifecycleEvents: [LifecycleEvent]
            let route: RouteDiagnostics.Snapshot
            let pairedDeviceCount: Int
            let reachableDeviceCount: Int
            let inputReady: Bool
            let receivedFrameCount: Int
            let latestFrameAgeSeconds: Double?
            let latestFrameOrientation: ScreenOrientation?
            let lastSelfTapBlocker: String?
            let targetVisibleAtLastAttempt: Bool?
            let targetGeometryStatus: ProbeTargetGeometry.Status?
            let latestFrameKind: ScreenMetadata.Kind?
            let crossAppControlTested: Bool
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = Report(extendedRun: extendedRun, continuedWork: continuedWork.snapshot,
            calculator: calculator, selectedTap: selectedTap, sequence: sequence, agentRun: agentRun?.report, backgroundObservationBeyond60Seconds: backgroundFrameTimings.contains { $0 >= 60 },
            osVersion: UIDevice.current.systemVersion, evidence: evidence, failure: lastFailure,
            discoveryActive: discoveryActive, discoveryStarts: discoveryStarts,
            discoverySnapshots: discoverySnapshots, discoveryEndReason: discoveryEndReason,
            backgrounded: backgrounded, initialized: initialized, transportEvents: transportEvents,
            mediaFailures: mediaFailures, backgroundFrameTimings: backgroundFrameTimings,
            backgroundSampleDelay: backgroundSampleDelay,
            decoderConfigurations: decoderConfigurations, lifecycleEvents: lifecycleEvents,
            route: routeSnapshot,
            pairedDeviceCount: devices.count,
            reachableDeviceCount: devices.filter { $0.reachability == .reachable }.count,
            inputReady: inputReady, receivedFrameCount: receivedFrameCount,
            latestFrameAgeSeconds: latestFrame.map { Date().timeIntervalSince($0.metadata.receivedAt) },
            latestFrameOrientation: latestFrame?.metadata.orientation,
            lastSelfTapBlocker: lastSelfTapBlocker,
            targetVisibleAtLastAttempt: targetVisibleAtLastAttempt,
            targetGeometryStatus: targetGeometryStatus, latestFrameKind: latestFrame?.metadata.kind,
            crossAppControlTested: (agentRun?.report.runner.inputs.isEmpty == false) || sequence.actions.contains(where: { $0.commandAttempted }) || selectedTap.commandAttempted || calculator.commandSubmitted)
        return (try? String(decoding: encoder.encode(payload), as: UTF8.self)) ?? "无法生成报告"
    }

    private func newRun() {
        agentRun?.cancel("replacedByNewRun", notify: false)
        agentRun = nil
        evidence = ProbeEvidence()
        runStartedAt = ProcessInfo.processInfo.systemUptime
        nativeGeneration = nil
        mediaFailures = []
        decoderConfigurations = []
        lifecycleEvents = []
        latestFrame = nil
        backgroundSample = nil
        backgroundSampleDelay = nil
        backgroundFrameTimings = []
        backgroundStartedAt = nil
        receivedFrameCount = 0
        calculator = CalculatorEvidence()
        sequence = SequenceEvidence()
        sequenceGate = SelectedSequenceGate(mode: .transportOnly)
        sequenceAcceptedAt = nil
        sequenceBackgroundEntry = nil
        sequenceIntermediate = nil
        sequenceResult = nil
        selectedTap = SelectedTapEvidence()
        selectedTap.targetSelected = selectedSignature != nil
        selectedGate = SelectedTapGate()
        selectedAcceptedAt = nil
        selectedBackgroundEntry = nil
        selectedResult = nil
        calculatorSentAt = nil
        calculatorZeroLayout = nil
        calculatorArmed = false
        lastSelfTapBlocker = nil
        targetVisibleAtLastAttempt = nil
        targetGeometryStatus = nil
        inputReady = false
        lastFailure = nil
        selfTapPassed = false
        challenge = ProbeChecks.newChallenge()
    }

    private func handle(_ event: DeviceSessionEvent, generation: UUID) {
        switch event {
        case .phaseChanged(let phase):
            evidence.stage(ProbeEvidence.Stage(rawValue: phase.rawValue) ?? .locating, generation: generation)
            message = phase.title
        case .hidReadinessChanged(let readiness):
            inputReady = !closing && parkedToken == 0 && readiness == .ready
            if readiness == .unavailable {
                inputRevision &+= 1
                latestFrame = nil
                previousFrameTime = .distantPast
                liveFrameSignal?.yield(())
            }
            agentRun?.updateInputReadiness(inputReady)
        case .ended(let error):
            cellularGeneration = nil
            clearPark()
            agentRun?.cancel("sessionEnded", notify: false)
            stopSequence("sessionEndedBeforeCompletion")
            if selectedGate.armed { disarmSelectedTap(status: "sessionEndedBeforeTap") }
            if extendedRun && continuedWork.running { continuedWork.finish(success: false) }
            if let error { fail(error) }
            else if !evidence.backgroundLeaseExpired {
                message = "截图测试已结束。请检查后台样本并查看报告。"
            }
            evidence.finish(generation: generation, cancelled: false)
            inputReady = false
        default: break
        }
    }

    private func fail(_ error: Error) {
        SupportTrace.failure(.link,"设备连接异常",error)
        recordLifecycle(.sessionFailed)
        lastFailure = error as? DeviceHubError
        evidence.stage(.failed, generation: evidence.generation)
        if let error = lastFailure {
            if case .decoderFailed = error {
                message = "屏幕传输中断。请在报告中查看具体错误，再重新连接。"
            } else {
                message = "\(error.userFacing.title)。\(error.userFacing.message)"
            }
        } else {
            message = "本阶段检查失败，未确认完成。"
        }
    }

    private func closeSession(generation: UUID) async {
        guard evidence.generation == generation else { return }
        cellularGeneration = nil
        clearPark()
        agentRun?.cancel("sessionEnded", notify: false)
        stopSequence("sessionEndedBeforeCompletion")
        if selectedGate.armed { disarmSelectedTap(status: "sessionEndedBeforeTap") }
        recordLifecycle(.sessionEnded)
        if extendedRun && (continuedWork.running || continuedWork.pending) { continuedWork.finish(success: false) }
        closing = true
        inputReady = false
        let oldSession = session
        session = nil
        framesTask?.cancel()
        endBackgroundLease()
        if let oldSession { await oldSession.disconnect() }
        // Avoid changing a new run while old transport teardown was awaiting.
        if evidence.generation == generation {
            evidence.finish(generation: generation, cancelled: false)
            closing = false
        }
    }

    // Request time as the app resigns active, before Settings takes over.
    func prepareForSettings() {
        // Inactive also covers temporary interruptions. If the early request
        // fails, sceneChanged will check again at the actual background transition.
        if pairing && !pairedNow && !backgrounded && pairingAttempt?.failure == nil {
            pairingWork.prepareForSettings()
            beginBackgroundLease(preflight: true)
        }
    }

    func interruptWaitingForUnlock() {
        guard pairingAttempt?.phase == .awaitingApproval else { return }
        interruptPairing(.deviceLocked)
    }

    private func interruptPairing(_ reason: PairingAttempt.Failure) {
        guard pairing, !pairedNow, pairingAttempt?.failure == nil else { return }
        // A commit may have reached the vault before its acknowledgement.
        // Reconcile saved records on retry rather than replacing the challenge.
        if pairingAttempt?.phase == .saving { needsPairingSaveRecovery = true }
        pairingFailed(reason)
        pairingTask?.cancel()
    }

    private var leaseID: UUID?
    private func beginBackgroundLease(preflight: Bool = false) {
        guard !pairingWork.running, backgroundLease == .invalid else { return }
        let generation = evidence.generation
        let id = UUID()
        leaseID = id
        backgroundLease = UIApplication.shared.beginBackgroundTask(withName: "PhoneProbe") { [weak self] in
            Task { @MainActor in
                guard let self, self.leaseID == id, self.evidence.generation == generation else { return }
                self.recordLifecycle(.backgroundLeaseExpired)
                if self.pairing {
                    // A short lease expiring while the app is active cannot
                    // invalidate the pairing. Never tear down unrelated work.
                    if self.backgrounded || UIApplication.shared.applicationState == .background {
                        self.interruptPairing(.backgroundExpired)
                        self.pairingWork.finish(success: self.pairedNow)
                    }
                    self.endBackgroundLease()
                    return
                }
                self.evidence.expireBackgroundLease(generation: generation)
                self.connectTask?.cancel()
                self.probeTask?.cancel()
                self.eventsTask?.cancel()
                self.framesTask?.cancel()
                self.endBackgroundLease()
                await self.closeSession(generation: generation)
                self.message = "iOS 已结束后台运行时限，尚未确认能否持续执行。"
            }
        }
        if backgroundLease == .invalid {
            leaseID = nil
            if !preflight && pairing && !pairedNow {
                interruptPairing(.backgroundDenied)
                pairingWork.finish(success: false)
            }
            return
        }
        recordLifecycle(.backgroundLeaseStarted)
    }

    private func recordLifecycle(_ kind: LifecycleEvent.Kind) {
        let remaining = UIApplication.shared.backgroundTimeRemaining
        lifecycleEvents.append(LifecycleEvent(kind: kind,
            elapsedSeconds: ProcessInfo.processInfo.systemUptime - runStartedAt,
            backgrounded: backgrounded, receivedFrames: receivedFrameCount,
            backgroundSecondsRemaining: remaining.isFinite && remaining >= 0 && remaining < 86400
                ? remaining : nil))
        lifecycleEvents = Array(lifecycleEvents.suffix(24))
    }

    private func endBackgroundLease() {
        guard backgroundLease != .invalid else { return }
        leaseID = nil
        UIApplication.shared.endBackgroundTask(backgroundLease)
        backgroundLease = .invalid
    }

    func updatePairingPermission() {
        LocalPairing.allow(backgrounded && pairing && pairingAttempt?.phase == .awaitingApproval &&
                           pairingAttempt?.failure == nil && pairingAttempt?.expired() == false)
    }

    nonisolated private static func recognizeChallenge(_ frame: RemoteDisplayFrame, expected: String) async throws -> Bool {
        try await Task.detached {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: frame.image).perform([request])
            let observations = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            return ProbeChecks.containsChallenge(observations, challenge: expected)
        }.value
    }

    func selectTarget(frame: RemoteDisplayFrame, x: Double, y: Double) {
        guard !backgrounded, agentRun == nil, !sequenceGate.active, frame.metadata.orientation == .portrait,
              x.isFinite, y.isFinite, (0.03...0.75).contains(x), (0.42...0.90).contains(y),
              let signature = ScreenMatch.signature(frame.image),
              ScreenMatch.compare(signature, signature).matches else {
            message = "请在清晰的竖屏计算器画面中选中数字键 7 的中心。"
            return
        }
        disarmSelectedTap(status: "targetSelected")
        selectedReference = frame
        selectedPoint = CGPoint(x: x, y: y)
        selectedSignature = signature
        selectedTap.targetSelected = true
        message = "目标已保存。请启动两次轻点，再打开显示 0 的计算器并停留 15 秒。"
    }

    func armSelectedTap() {
        guard canArmSelectedTap else { message = selectedTapHint; return }
        let timing: SelectedTapGate.Timing = extendedRun ? .after60Seconds : .immediate
        if extendedRun && !continuedWork.requireSelectedInput() { message = "延长运行已结束，请开始新任务。"; return }
        guard selectedGate.arm(generation: evidence.generation, timing: timing) else { return }
        selectedTap.minimumBackgroundSeconds = timing.earliest
        selectedTap.armed = true
        selectedTap.matchingFrames = 0
        selectedTap.status = "armedReturnToCalculator"
        message = extendedRun ? "已设置为在后台运行 60 秒后轻点一次。请立即打开显示 0 的计算器，90 秒内不要操作。" : "已准备轻点一次。请打开同一计算器页面并让它显示 0，15 秒内不要操作。"
    }

    func confirmSelectedResult() {
        guard selectedTap.commandAccepted, selectedTap.afterImageReceived else { return }
        selectedTap.userConfirmedZeroToSeven = true
        selectedTap.status = "userConfirmedZeroToSeven"
    }

    private func disarmSelectedTap(status: String) {
        selectedGate.disarm()
        selectedTap.armed = false
        if !selectedTap.commandAttempted { selectedTap.status = status }
    }

    private func checkSelectedTap(_ frame: RemoteDisplayFrame, generation: UUID) async {
        guard sequenceGate.stage == .idle, backgrounded, !evidence.ended, (!extendedRun || continuedWork.running),
              generation == evidence.generation, let reference = selectedSignature,
              let point = selectedPoint, let began = backgroundStartedAt else { return }
        let fresh = ProbeChecks.isFresh(receivedAt: frame.metadata.receivedAt, now: Date())
        let portrait = frame.metadata.orientation == .portrait
        if selectedTap.commandAttempted {
            if selectedTap.commandAccepted, !selectedTap.afterImageReceived, selectedBackgroundEntry == began,
               fresh, portrait, let accepted = selectedAcceptedAt,
               frame.metadata.receivedAt.timeIntervalSince(accepted) >= 1 {
                selectedResult = frame
                selectedTap.afterImageReceived = true
                selectedTap.afterImageBackgroundSeconds = ProcessInfo.processInfo.systemUptime - began
                if let image = ScreenMatch.signature(frame.image) {
                    selectedTap.afterImageChanged = !ScreenMatch.compare(reference, image).matches
                }
                if !selectedTap.userConfirmedZeroToSeven { selectedTap.status = "inspectAfterImage" }
            }
            return
        }
        guard selectedGate.armed else { return }
        let delay = ProcessInfo.processInfo.systemUptime - began
        if delay > selectedGate.timing.deadline {
            disarmSelectedTap(status: "matchingScreenTimedOut")
            if extendedRun { await closeSession(generation: generation) }
            return
        }
        let comparison = ScreenMatch.signature(frame.image).map { ScreenMatch.compare(reference, $0) }
        selectedTap.comparison = comparison
        let eligible = fresh && portrait && inputReady
        let submit = selectedGate.observe(generation: generation, eligible: eligible, matches: comparison?.matches == true, backgroundSeconds: delay)
        selectedTap.matchingFrames = selectedGate.matchingFrames
        selectedTap.status = delay < selectedGate.timing.earliest ? "waitingForMinimumBackgroundTime" :
            (eligible ? (comparison?.matches == true ? "matchingReference" : "screenDoesNotMatchReference") : "waitingForFreshInputReadyFrame")
        guard submit, let session else { return }
        // Mark the attempt before awaiting transport; never retry uncertain delivery.
        selectedTap.armed = false
        selectedTap.commandAttempted = true
        selectedTap.commandBackgroundSeconds = ProcessInfo.processInfo.systemUptime - began
        selectedTap.status = "sendingSelectedTap"
        selectedBackgroundEntry = began
        do {
            try await session.command(.tap(TargetPixelPoint(x: point.x * Double(frame.image.width),
                                                           y: point.y * Double(frame.image.height))))
            guard !Task.isCancelled, evidence.generation == generation else { return }
            selectedAcceptedAt = Date()
            selectedTap.commandAccepted = true
            selectedTap.status = "tapAcceptedAwaitingImage"
        } catch {
            if evidence.generation == generation { selectedTap.status = "commandFailedNoRetry" }
        }
    }

    func armSequence() {
        guard canArmSequence else { message = sequenceHint; return }
        guard sequenceGate.arm(generation: evidence.generation) else { return }
        syncSequence()
        message = "已准备轻点所选数字键 7 两次。请立即打开显示 0 的计算器，15 秒内不要操作。"
    }

    func confirmSequenceResult() {
        guard sequenceGate.stage == .complete, sequence.finalImageReceived,
              sequence.actions.allSatisfy({ $0.commandAccepted }), sequence.intermediateImageReceived else { return }
        sequence.userConfirmedZeroSevenSeventySeven = true
        sequence.status = "userConfirmedZeroSevenSeventySeven"
    }

    private func syncSequence() {
        if !sequence.userConfirmedZeroSevenSeventySeven { sequence.status = sequenceGate.stage.rawValue }
        sequence.consecutiveFreshFrames = sequenceGate.matchingFrames
        sequence.stopReason = sequenceGate.stopReason
    }

    private func stopSequence(_ reason: String) {
        guard sequenceGate.active else { return }
        sequenceGate.stop(reason)
        syncSequence()
    }

    private func checkSequence(_ frame: RemoteDisplayFrame, generation: UUID) async {
        guard sequenceGate.active, backgrounded, !evidence.ended, !extendedRun,
              generation == evidence.generation, let reference = selectedReference,
              let point = selectedPoint, let began = backgroundStartedAt else { return }
        if let entry = sequenceBackgroundEntry, entry != began { stopSequence("backgroundVisitChanged"); return }
        sequenceBackgroundEntry = began
        let now = Date()
        let delay = ProcessInfo.processInfo.systemUptime - began
        let decision = sequenceGate.observe(generation: generation, backgroundSeconds: delay,
            frameTimestamp: frame.metadata.receivedAt.timeIntervalSinceReferenceDate,
            eligible: ProbeChecks.isFresh(receivedAt: frame.metadata.receivedAt, now: now) &&
                frame.metadata.orientation == .portrait && inputReady &&
                frame.image.width == reference.image.width && frame.image.height == reference.image.height,
            afterAcceptance: sequenceAcceptedAt.map { frame.metadata.receivedAt.timeIntervalSince($0) >= 1 } ?? false,
            matchesZero: false, matchesSeven: false)
        syncSequence()
        if sequenceGate.stage == .stopped {
            await closeSession(generation: generation)
            return
        }
        switch decision {
        case .none: return
        case .captureFinalImage:
            sequenceResult = frame
            sequence.finalImageReceived = true
            sequence.actions[1].afterImageBackgroundSeconds = delay
            await closeSession(generation: generation)
            message = "已接受两次轻点并采集操作后的画面。请核对图片，确认计算器是否显示 77。"
        case .tap(let step):
            guard let session else { stopSequence("sessionUnavailable"); return }
            if step == 2 {
                sequenceIntermediate = frame
                sequence.intermediateImageReceived = true
                sequence.actions[0].afterImageBackgroundSeconds = delay
            }
            let index = step - 1
            sequence.actions[index].freshFramesBeforeCommand = sequenceGate.matchingFrames
            sequence.actions[index].commandAttempted = true
            sequence.actions[index].commandBackgroundSeconds = ProcessInfo.processInfo.systemUptime - began
            do {
                try await session.command(.tap(TargetPixelPoint(x: point.x * Double(frame.image.width),
                                                               y: point.y * Double(frame.image.height))))
                guard !Task.isCancelled, evidence.generation == generation else { return }
                let acceptedDelay = ProcessInfo.processInfo.systemUptime - began
                sequence.actions[index].commandAccepted = true
                sequence.actions[index].acceptedBackgroundSeconds = acceptedDelay
                sequenceAcceptedAt = Date()
                if !backgrounded || backgroundStartedAt != began { stopSequence("returnedDuringDelivery") }
                sequenceGate.acknowledge(generation: generation, step: step, accepted: true, backgroundSeconds: acceptedDelay)
            } catch {
                guard evidence.generation == generation else { return }
                sequenceGate.acknowledge(generation: generation, step: step, accepted: false,
                                         backgroundSeconds: ProcessInfo.processInfo.systemUptime - began)
            }
            syncSequence()
            if sequenceGate.stage == .stopped { await closeSession(generation: generation) }
        }
    }

    private func checkCalculator(_ frame: RemoteDisplayFrame, generation: UUID) async {
        guard calculatorArmed, (!extendedRun || continuedWork.running),
              backgrounded, inputReady, !evidence.ended,
              !calculator.resultVerified, let began = backgroundStartedAt,
              ProcessInfo.processInfo.systemUptime - began >= 3,
              frame.metadata.orientation == .portrait else { return }
        if let sent = calculatorSentAt, Date().timeIntervalSince(sent) > 12 {
            calculator.status = "resultNotVerified"
            return
        }
        do {
            let recognitionStarted = ProcessInfo.processInfo.systemUptime
            let reading = try await Task.detached {
                try CalculatorOCR.read(frame.image)
            }.value
            guard !Task.isCancelled, evidence.generation == generation, backgrounded,
                  calculatorArmed, (!extendedRun || continuedWork.running), !evidence.ended, inputReady else { return }
            calculator.recognition = reading.diagnostics
            calculator.recognitionDurationSeconds = ProcessInfo.processInfo.systemUptime - recognitionStarted
            guard ProbeChecks.isFresh(receivedAt: frame.metadata.receivedAt, now: Date()) else {
                calculator.staleRecognitionFrames += 1
                calculator.matchingZeroFrames = 0
                calculatorZeroLayout = nil
                if !calculator.commandSubmitted { calculator.status = "frameExpiredDuringRecognition" }
                return
            }
            guard let layout = reading.screen else {
                calculator.matchingZeroFrames = 0
                calculatorZeroLayout = nil
                if !calculator.commandSubmitted { calculator.status = "calculatorLayoutNotRecognized" }
                return
            }
            if calculator.commandSubmitted {
                if let sent = calculatorSentAt, frame.metadata.receivedAt > sent, layout.display == "7" {
                    calculator.resultVerified = true
                    calculator.status = "verifiedZeroToSeven"
                    calculator.verificationDelay = ProcessInfo.processInfo.systemUptime - began
                }
                return
            }
            guard layout.display == "0", let session else {
                calculator.status = "calculatorMustShowZero"
                calculator.matchingZeroFrames = 0
                calculatorZeroLayout = nil
                return
            }
            if let previous = calculatorZeroLayout,
               abs(previous.sevenX - layout.sevenX) < 0.015,
               abs(previous.sevenY - layout.sevenY) < 0.015 {
                calculator.matchingZeroFrames += 1
            } else { calculator.matchingZeroFrames = 1 }
            calculatorZeroLayout = layout
            guard calculator.matchingZeroFrames >= 2 else { return }
            // One semantic tap, once per connection. Never retry on ambiguous delivery.
            calculator.commandSubmitted = true
            calculator.status = "tapSubmitted"
            calculator.commandDelay = ProcessInfo.processInfo.systemUptime - began
            calculatorSentAt = Date()
            try await session.command(.tap(TargetPixelPoint(
                x: layout.sevenX * Double(frame.image.width),
                y: layout.sevenY * Double(frame.image.height))))
        } catch {
            if evidence.generation == generation {
                calculator.status = calculator.commandSubmitted ? "commandFailed" : "recognitionFailed"
                if let failure = error as? CalculatorOCR.Failure {
                    calculator.recognitionErrorStage = failure.stage
                    calculator.recognitionErrorCode = failure.code
                }
            }
        }
    }

}

// A short restart window applies only to an authenticated, live cellular
// session. Stop still tears down capture and input. A subsequent explicit
// Start must reopen them and receive a new frame from the same phone.
extension ProbeModel {
    func allowCellularRestart(on path: CellularStartup.Path) async {
        cellularGeneration = nil
        cellularValidation = nil
        guard path == .cellular, readyToStream, !closing, !backgrounded, !Task.isCancelled,
              let phone = session?.device.id.rawValue, let id = session?.id.rawValue,
              phone == UserDefaults.standard.string(forKey:"glide.lastPhone") else { return }
        let generation = evidence.generation
        let mode = routeMode
        let validate: (@Sendable () -> Bool)?
        if mode == .direct {
            validate = await routeDiagnostics?.localValidator(for: phone)
        } else {
            guard localConnection.usingExistingRoute, localConnection.status == .connected else { return }
            validate = localConnection.routeValidator()
        }
        guard !Task.isCancelled, generation == evidence.generation, mode == routeMode,
              session?.id.rawValue == id, readyToStream, !closing, !backgrounded,
              let validate, validate() else { return }
        cellularGeneration = generation
        cellularSession = id
        cellularPhone = phone
        cellularRoute = mode
        cellularValidation = validate
    }

    private var canReuseCellularLink: Bool {
        cellularGeneration == evidence.generation && !closing && !backgrounded &&
        UIApplication.shared.applicationState == .active && UIApplication.shared.isProtectedDataAvailable &&
        cellularRoute == routeMode && cellularSession == session?.id.rawValue &&
        cellularPhone != nil && cellularPhone == session?.device.id.rawValue &&
        cellularPhone == UserDefaults.standard.string(forKey:"glide.lastPhone") &&
        !evidence.ended && session != nil &&
        (routeMode == .direct || (localConnection.status == .connected && localConnection.usingExistingRoute)) &&
        cellularValidation?() == true
    }

    func parkCellularLink() -> Bool {
        guard parkedToken == 0, canReuseCellularLink else { return false }
        let token = skyphone_cellular_link(0, 0)
        guard token != 0, skyphone_cellular_link(token, 1) == 1 else { return false }
        parkedToken = token
        latestFrame = nil
        previousFrameTime = .distantPast
        inputReady = false
        let monitor = NWPathMonitor()
        parkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            Task { @MainActor in
                guard let self, let monitor, self.parkMonitor === monitor else { return }
                if self.parkPathSeen || path.status != .satisfied || path.usesInterfaceType(.wifi) {
                    self.endCellularRestart()
                } else {
                    self.parkPathSeen = true
                }
            }
        }
        monitor.start(queue:DispatchQueue(label:"skyphone.cellular.restart"))
        parkTimer = Task { @MainActor [weak self] in
            let start = ContinuousClock.now
            while !Task.isCancelled {
                guard let self, self.parkedToken == token else { return }
                let elapsed = start.duration(to:.now)
                let idle = skyphone_cellular_link(token, 2) == 1
                guard self.canReuseCellularLink, elapsed < .seconds(45),
                      idle || elapsed < .seconds(3) else {
                    self.endCellularRestart()
                    return
                }
                try? await Task.sleep(for:.milliseconds(idle ? 500 : 100))
            }
        }
        return true
    }

    private func clearPark() {
        parkTimer?.cancel()
        parkTimer = nil
        parkMonitor?.cancel()
        parkMonitor = nil
        parkPathSeen = false
        parkedToken = 0
    }

    func endCellularRestart() {
        guard parkedToken != 0 else { return }
        cellularGeneration = nil
        clearPark()
        disconnectAfterLiveStop()
    }

    func resumeCellularLink() async throws -> Bool {
        let token = parkedToken
        guard token != 0 else { return false }
        let generation = evidence.generation
        for _ in 0..<30 where parkedToken == token && skyphone_cellular_link(token, 2) != 1 {
            try await Task.sleep(for:.milliseconds(100))
        }
        let path = await CellularStartup.Path.sample()
        try Task.checkCancellation()
        guard generation == evidence.generation, !backgrounded,
              UIApplication.shared.applicationState == .active else { throw CancellationError() }
        guard parkedToken == token else { return false }
        clearPark()
        let start = Date()
        if path == .cellular, canReuseCellularLink, skyphone_cellular_link(token, 3) == 1 {
            for _ in 0..<100 {
                guard !Task.isCancelled, canReuseCellularLink else { break }
                if readyToStream, let seen = latestFrame?.metadata.receivedAt, seen >= start {
                    return true
                }
                try? await Task.sleep(for:.milliseconds(60))
            }
        }
        if !closing, generation == evidence.generation { await stop() }
        try Task.checkCancellation()
        guard !backgrounded, UIApplication.shared.applicationState == .active else { throw CancellationError() }
        return false
    }
}
