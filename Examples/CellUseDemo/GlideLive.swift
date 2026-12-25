// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import AVFoundation
import UIKit
import UserNotifications
import CellUse
import DeviceHubClient
import DeviceHubCore
import DeviceHubMedia
import Foundation
@preconcurrency import WebRTC

extension RemoteDisplayFrame {
    var glideGeometry: GlideScreenGeometry? {
        let geometry = GlideScreenGeometry(nativePixels: metadata.pixelSize, orientation: metadata.orientation)
        return geometry.matchesScreenshot(width: image.width, height: image.height) ? geometry : nil
    }
}

// A lease covers Swift queueing, native delivery and any awaited input cleanup.
// Never reuse the lease across calls, even when the phone transport survives.
@MainActor private final class CallInputLease {
    private var sealed = false
    private var pending = 0

    func begin() -> Bool {
        guard !sealed else { return false }
        pending += 1
        return true
    }

    func complete() { pending -= 1 }

    func sealForStop() -> Bool {
        guard !sealed else { return false }
        sealed = true
        return pending == 0
    }
}

private struct IncomingEvent: Sendable {
    let data: Data
    let arrival: Double
}

private struct IncomingFeedback: Sendable {
    let feedback: FastFeedback
    let arrival: Double
}

private final class Events: NSObject, RTCDataChannelDelegate {
    let stream: AsyncStream<IncomingEvent>
    let feedbackStream: AsyncStream<IncomingFeedback>
    private let sink: AsyncStream<IncomingEvent>.Continuation
    private let feedbackSink: AsyncStream<IncomingFeedback>.Continuation
    override init() {
        (stream,sink) = AsyncStream.makeStream(of:IncomingEvent.self,bufferingPolicy:.bufferingOldest(128))
        (feedbackStream,feedbackSink) = AsyncStream.makeStream(of:IncomingFeedback.self,bufferingPolicy:.bufferingOldest(256))
        super.init()
    }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .closed {
            sink.finish()
            feedbackSink.finish()
        }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let arrival = ProcessInfo.processInfo.systemUptime
        if let fast = ReplyPipeline.extractFastFeedback(from:buffer.data) {
            if case .ignore = fast { return }
            if case .dropped = feedbackSink.yield(IncomingFeedback(feedback:fast,arrival:arrival)) {
                if case .inkBatch = fast {
                    if case .dropped = sink.yield(IncomingEvent(data:buffer.data,arrival:arrival)) { sink.finish() }
                }
            }
            return
        }
        if case .dropped = sink.yield(IncomingEvent(data:buffer.data,arrival:arrival)) { sink.finish() }
    }
    func finish() {
        sink.finish()
        feedbackSink.finish()
    }
}

@MainActor @Observable final class GlideLive {
    let speech = SpokenReplies()
    private static let ssl: Void = { RTCInitializeSSL() }()
    static func prepareRTC() { _ = ssl }
    @ObservationIgnored private var capture: SkydiveAudio?
    @ObservationIgnored private var callFactory: RTCPeerConnectionFactory?
    private(set) var active = false {
        didSet { SkydiveLaunch.shared.sessionChanged(active) }
    }
    private(set) var connected = false
    @ObservationIgnored private var recordedFirstPhoneAction = false
    private(set) var message = ""
    private(set) var note: SessionNote?
    private(set) var unreadUpdate: SessionNote?

    private var alertID = UUID()

    func markUpdateRead() {
        alertID = UUID()
        unreadUpdate = nil
        activity.setMissedUpdate(false)
    }

    private var recovery = ScreenRecovery()
    @ObservationIgnored private var replyTrace = ReplyTrace()
    @ObservationIgnored private var traceOrdinal = 0
    @ObservationIgnored private var traceReceipts = [String:Int]()
    @ObservationIgnored private var traceCommandAt = 0.0
    @ObservationIgnored private var traceProbeAt = 0.0
    @ObservationIgnored private var traceCaptureWait = 0
    func forgetTraceContext() {
        traceReceipts.removeAll()
        replyTrace = ReplyTrace()
        traceCommandAt = 0
    }

    private var lastHelp: (text:String, time:Double)?
    private var lastServerReplyAt = -Double.infinity
    private var noteExpiry: Task<Void,Never>?
    private var acceptingNotesSince = Double.infinity

    private func display(_ next: SessionNote?, arrival: Double? = nil) {
        guard streaming else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let next, SupportTrace.enabled {
            var fields = replyTrace.observe(next.text, server:arrival != nil, now:now)
            fields[.queueMs] = arrival.map { SupportTrace.ms(now-$0) } ?? 0
            fields[.sinceCommandMs] = traceCommandAt > 0 ? SupportTrace.ms(now-traceCommandAt) : -1
            fields[.safetyCheck] = checking ? 1 : 0
            fields[.playing] = speech.playing ? 1 : 0
            fields[.pending] = feedback.pending != nil ? 1 : 0
            fields[.command] = traceOrdinal
            SupportTrace.log(.reply,"提示到达",(fields[.repeats] ?? 0) > 1 ? .warning : .info,fields,tags:[next.kind])
        }
        if ReplyPipeline.shouldIgnoreDisplay(
            incoming:next,
            current:note,
            isLocal:arrival == nil,
            sinceLastServerReply:now - lastServerReplyAt
        ) {
            SupportTrace.log(.reply,"显示策略忽略本次更新")
            return
        }
        if let next, next.kind == .help, arrival == nil {
            if let lastHelp, lastHelp.text == next.text, now - lastHelp.time < 15 {
                SupportTrace.log(.reply,"15 秒内相同的本地求助已合并")
                return
            }
            lastHelp = (next.text,now)
        }
        guard note != next || arrival != nil else { return }
        let start = ProcessInfo.processInfo.systemUptime
        noteExpiry?.cancel()
        note = next
        if let next {
            SupportTrace.log(.reply,"提示已交给界面",.info,[.server:arrival != nil ? 1 : 0,.background:leftApp ? 1 : 0],tags:[next.kind])
        }
        if let next, next.needsAlert, arrival != nil {
            lastServerReplyAt = start
            let session = generation
            var mutedByReply = false
            speech.say(next.text) { [weak self, weak track = microphone] muted in
                guard let self, self.generation == session, self.streaming,
                      let track, self.microphone === track else { return }
                if muted {
                    mutedByReply = track.isEnabled
                    track.isEnabled = false
                    SupportTrace.log(.audio,"朗读期间暂停麦克风发送",.info,[.wasActive:mutedByReply ? 1 : 0])
                } else if !self.needsUnmute && !self.micMuted && (mutedByReply || !track.isEnabled) {
                    if AVAudioApplication.shared.isInputMuted {
                        self.pauseForMutedInput()
                    } else {
                        track.isEnabled = true
                        SupportTrace.log(.audio,"朗读结束，麦克风发送已恢复")
                    }
                }
            }
        }
        var islandRequested: Bool?
        if let next, next.showsInLiveActivity {
            let preview = next.preview
            if next.needsAlert {
                // Only flag known delivery failures. ActivityKit doesn't report expansion.
                markUpdateRead()
                let sendingBanner = ReplyPipeline.shouldNotify(next, backgrounded:leftApp,
                    bannersAvailable:bannersAvailable, enabled:SessionNotifications.preferred)
                let expand = ReplyPipeline.shouldExpandActivity(next, backgrounded:leftApp, sendingBanner:sendingBanner)
                let requested = expand && requestIslandAlert(next, bannerUnavailable:!sendingBanner)
                islandRequested = requested
                SupportTrace.log(.alert,"提醒分发策略",.info,[.notified:sendingBanner ? 1 : 0,
                    .island:requested ? 1 : 0,.background:leftApp ? 1 : 0],tags:[next.kind])
                if !expand { activity.update(.feedback(preview)) }
                if sendingBanner { deliverNotification(next, islandRequested:requested) }
            } else {
                activity.update(.feedback(preview))
            }
        } else if next == nil {
            activity.update(audioReady ? .sharing : .ready)
        }
        diagnostics.record(.feedback,.processed,since:start,arrival:arrival,
            notice:next.flatMap { GlideReport.Notice(rawValue:$0.kind.rawValue) } ?? .cleared,
            islandRequested:islandRequested)
        guard let next else { return }
        let lifetime: Int = switch next.kind {
        case .reply: 24
        case .done, .help: 18
        case .progress: 5
        }
        noteExpiry = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(lifetime)) } catch { return }
            self?.display(nil)
        }
    }

    private static let notificationID = "skyphone-session-latest"
    private(set) var bannersAvailable = false
    @ObservationIgnored private var notificationTask: Task<Void,Never>?
    @ObservationIgnored private var permissionTask: Task<Void,Never>?

    private func prepareNotifications() {
        permissionTask?.cancel()
        permissionTask = Task { [weak self] in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard !Task.isCancelled else { return }
            self?.bannersAvailable = SessionNotifications.canShowBanner(settings)
        }
    }

    func returnedToApp() {
        background(false)
        clearSessionNotification()
        prepareNotifications()
    }

    private func clearSessionNotification() {
        alertID = UUID()
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers:[Self.notificationID])
        center.removeDeliveredNotifications(withIdentifiers:[Self.notificationID])
    }

    @discardableResult
    private func requestIslandAlert(_ update: SessionNote, bannerUnavailable: Bool) -> Bool {
        let requested = activity.requestReply(update.preview)
        if ReplyPipeline.shouldBadge(update, backgrounded:leftApp, activityRequested:requested, bannerUnavailable:bannerUnavailable) {
            unreadUpdate = update
            activity.setMissedUpdate(true)
        }
        return requested
    }

    private func deliverNotification(_ update: SessionNote, islandRequested: Bool) {
        let id = alertID
        let previous = notificationTask
        // Serialize additions so a slow older request can't replace the newest reply.
        notificationTask = Task { [weak self] in
            await previous?.value
            guard let self, self.leftApp, self.alertID == id else { return }
            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent()
            content.title = SessionActivity.alertTitle(for:update.kind)
            content.body = update.preview.text
            content.sound = .default
            content.interruptionLevel = .active
            let request = UNNotificationRequest(identifier:Self.notificationID, content:content, trigger:nil)
            do {
                try await center.add(request)
                SupportTrace.log(.alert,"系统已接受通知请求")
                // The user may have returned or stopped while add was in flight.
                if self.alertID != id {
                    center.removePendingNotificationRequests(withIdentifiers:[Self.notificationID])
                    center.removeDeliveredNotifications(withIdentifiers:[Self.notificationID])
                }
            } catch {
                SupportTrace.failure(.alert,"系统通知提交失败",error)
                guard self.leftApp, self.alertID == id, !islandRequested else { return }
                self.requestIslandAlert(update, bannerUnavailable:true)
            }
        }
    }

    private func clearNotes() {
        recovery = ScreenRecovery()
        lastHelp = nil
        lastServerReplyAt = -Double.infinity
        acceptingNotesSince = .infinity
        noteExpiry?.cancel()
        noteExpiry = nil
        note = nil
    }
    private(set) var issue: ControlIssue? {
        didSet {
            activity.setIssue(issue)
            if issue != oldValue {
                if let issue { SupportTrace.log(.session,"控制状态阻塞",.warning,[.command:traceOrdinal],tags:[issue]) }
                else { SupportTrace.log(.session,"控制状态恢复") }
            }
        }
    }
    private(set) var inputs = 0
    @ObservationIgnored private let activity = SessionActivity()
    private var run: Task<Void,Never>?
    private var pump: Task<Void,Never>?
    private var feedbackPump: Task<Void,Never>?
    private var heartbeat: Task<Void,Never>?
    private var audioMonitor: Task<Void,Never>?
    private(set) var audioReady = false
    private(set) var quietInput = false
    private weak var frameModel: ProbeModel?
    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var events: Events?
    private var cursor = GlideCursor(width:720,height:1560)
    @ObservationIgnored private var replies: CommandReplies?
    private var callRecovery = CallRecovery()
    private var receipts: [String:[String:Any]] = [:]
    @ObservationIgnored let diagnostics = GlideDiagnostics()
    @ObservationIgnored private let frameGate = SignalGate()
    @ObservationIgnored private var audioObserver: NSObjectProtocol?
    private var connection = SessionConnection()
    private var failure: GlideReport.End = .connectionFailed
    private var origin = 0.0
    private var frameTime = Date.distantPast
    private var lastAction = Date.distantPast
    private var checking = false
    private var inputLease = CallInputLease()
    private var generation = UUID()
    private var device: DeviceSession?
    private var screenGeometry: GlideScreenGeometry?
    private var inputSince = 0.0
    private var inputRevision: UInt64 = 0
    @ObservationIgnored private let launcher = PairedLauncher()
    var startApp: String?
    private var instruction = TypedInstruction()
    private var initialNavigation = false
    private var requestedApp: String?
    private var waitingSince: Date?
    private(set) var sentFrames = 0
    private(set) var startedAt = Date()
    var waitingForText: Bool { instruction.prepared }
    var channelReady: Bool { connected && channel?.readyState == .open }
    var hasNewFrame: Bool { streaming && Date().timeIntervalSince(frameTime) < 1.5 }

    func queueText(_ text: String) {
        guard streaming, !checking, !leftApp else { return }
        instruction.set(text)
        waitingSince = nil
        if instruction.prepared { message = "请切回目标应用，看到新画面后将发送一次。" }
    }

    func cancelText() {
        instruction.discard()
        waitingSince = nil
    }

    /// The initial handoff is a local choice made by the owner before screen consent.
    /// Never repeat it on recovery, pause or a later foreground transition.
    private func afterPublishedFrame(_ model: ProbeModel) async {
        guard streaming, !checking, !actionInFlight, let device, model.session?.id == device.id,
              model.inputReady, displayCapture?.usable == true else { return }
        if initialNavigation {
            initialNavigation = false
            let target = requestedApp
            requestedApp = nil
            let sessionID = generation
            guard !leftApp, !model.backgrounded, UIApplication.shared.applicationState == .active else {
                cancelText()
                return
            }
            actionInFlight = true
            defer { if generation == sessionID { actionInFlight = false } }
            do {
                if let target {
                    let (ok, _) = try await launcher.openApp(.installedApp(target)) {
                        self.streaming && self.generation == sessionID && !self.checking && model.session?.id == device.id
                    }
                    guard ok else { throw GlideError("无法确认起始应用。") }
                } else {
                    try await device.command(.buttonTap(.home))
                }
                guard generation == sessionID, streaming else { return }
                requireNewFrame()
                SupportTrace.log(.command,"已请求切换起始画面",.info,[.manual:target == nil ? 0 : 1])
            } catch {
                guard generation == sessionID else { return }
                cancelText()
                message = "未确认起始画面，请手动切换后再发指令。"
                SupportTrace.log(.command,"未确认起始画面，取消待发文字",.warning)
            }
            return
        }
        guard instruction.prepared, leftApp, model.backgrounded, channelReady else { return }
        if waitingSince == nil { waitingSince = Date(); return }
        guard let waitingSince, Date().timeIntervalSince(waitingSince) >= 0.55,
              let event = instruction.take() else { return }
        let data = try? JSONSerialization.data(withJSONObject:event)
        let accepted = data.map { channel?.sendData(RTCDataBuffer(data:$0,isBinary:false)) == true } ?? false
        SupportTrace.log(.command,"单次文字指令提交",accepted ? .info : .warning,[.accepted:accepted ? 1 : 0])
        if !accepted { message = "文字未送达，请重新输入。" }
    }

    private var opening = AppOpening.desktop
    private var failedLaunches = Set<QuickLaunch>()
    @ObservationIgnored private var displayCapture: LiveDisplayCapture?
    @ObservationIgnored private var displayCaptureFrame: RemoteDisplayFrame?
    private var awaitingPicker = false
    private var displayCaptureRevision: UInt64 = 0
    private var leftApp = false
    private var shareAfter = Date.distantFuture

    private(set) var paused = false
    private(set) var failedInputs = 0
    private var transition = UUID()
    private var microphone: RTCAudioTrack?
    private var contactTimeout: Task<Void,Never>?
    private var actionInFlight = false
    private var publishedSample = ScreenSample()
    private var dragReference: ScreenSample?
    private var confirmation: ScreenConfirmation?
    private var confirmedAction: Date?
    private var feedback = NavigationFeedback()
    private var contactStart = 0.0
    private var lastMovement = 0.0
    private var touching = false

    private func cancelContact() {
        contactTimeout?.cancel()
        contactTimeout = nil
        dragReference = nil
        guard touching || cursor.dragStart != nil else { return }
        cursor = GlideCursor(width:cursor.width,height:cursor.height)
        transition = UUID()
        frameGate.signal()
        let lease = inputLease
        if touching, let device, lease.begin() {
            Task {
                defer { lease.complete() }
                try? await device.command(.releaseAllInput)
            }
        }
        touching = false
    }

    private func resetTouchTimeout() {
        contactTimeout?.cancel()
        contactTimeout = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(6)) } catch { return }
            self?.cancelContact()
        }
    }


    private weak var usageAccount: GlideAccount?
    private var armed = false
    private(set) var micMuted = false
    private(set) var audioInterrupted = false
    private var otherAudio = false
    var streaming: Bool { connected && armed && !audioInterrupted }

    func toggleMic() {
        guard streaming else { return }
        micMuted.toggle()
        microphone?.isEnabled = !micMuted && !speech.speakerMuted && !AVAudioApplication.shared.isInputMuted
        SupportTrace.log(.audio,"用户切换麦克风发送",.info,[.muted:micMuted ? 1 : 0])
    }

    private func interruption(began: Bool, mayResume: Bool) {
        guard connected, armed else { return }
        if began {
            guard !audioInterrupted else { return }
            cancelText()
            initialNavigation = false
            audioInterrupted = true
            diagnostics.interruption()
            requireNewFrame()
            audioMonitor?.cancel()
            speech.finish()
            audioReady = false
            microphone?.isEnabled = false
            capture?.stopCapture()
            shareAfter = .distantFuture
            activity.update(.paused)
            SupportTrace.log(.audio,"系统中断音频，等待系统恢复",.warning)
            message = "系统中断音频，已暂挂共享。"
        } else if audioInterrupted {
            audioInterrupted = false
            guard mayResume, !AVAudioApplication.shared.isInputMuted,
                  displayCapture?.usable == true, let device, frameModel?.session?.id == device.id else {
                pause()
                message = "系统音频中断已结束。请回到 Skydive 手动继续。"
                return
            }
            do {
                try Self.activateAudio()
                guard capture?.startCapture() == true else { audioFailed(); return }
            } catch { audioFailed(); return }
            requireNewFrame()
            microphone?.isEnabled = !micMuted
            speech.begin()
            activity.update(.sharing)
            monitorAudio()
            SupportTrace.log(.audio,"系统允许继续，已恢复音频并等待新画面",.info,[.muted:micMuted ? 1 : 0])
        }
    }

    private(set) var needsUnmute = false

    func resumeFromButton(_ model: ProbeModel) {
        SupportTrace.log(.session,"用户请求继续会话")
        guard paused else { return }
        if needsUnmute {
            do { try AVAudioApplication.shared.setInputMuted(false) }
            catch { message = "无法取消 Skydive 的静音。"; return }
        }
        resume(model)
    }

    func resume(_ model: ProbeModel) {
        guard connected, !leftApp, !armed, !model.backgrounded,
              let device, model.session?.id == device.id else { return }
        transition = UUID()
        needsUnmute = false
        paused = false
        armed = true
        shareAfter = Date()
        frameTime = .distantPast
        do {
            try Self.activateAudio()
        } catch { audioFailed(); return }
        microphone?.isEnabled = !micMuted
        guard capture?.startCapture() == true else {
            recordInput()
            audioFailed()
            return
        }
        speech.begin()
        SupportTrace.log(.session,"开始共享",.info,[.background:leftApp ? 1 : 0,.enabled:speech.enabled ? 1 : 0])
        diagnostics.sharing(true)
        acceptingNotesSince = ProcessInfo.processInfo.systemUptime
        issue = nil
        activity.ensureActive()
        activity.update(.ready)
        monitorAudio()
    }

    private func recordInput() {
        guard let capture else { return }
        let session = AVAudioSession.sharedInstance()
        diagnostics.route(muted:AVAudioApplication.shared.isInputMuted,
                          builtIn:session.currentRoute.inputs.contains { $0.portType == .builtInMic },
                          recordingOnly:session.category == .record, signal:capture.hasSignal)
        diagnostics.input(frames:Int(capture.inputFrames), forwarded:Int(capture.deliveredFrames),
                          signal:capture.hasSignal, status:capture.lastStatus)
    }

    private func pauseForMutedInput() {
        SupportTrace.log(.audio,"系统麦克风静音，暂停会话",.warning)
        pause()
        issue = .muted
        needsUnmute = true
        message = "Skydive 的麦克风已静音。"
    }

    private func monitorAudio() {
        audioMonitor?.cancel()
        audioReady = false
        quietInput = false
        message = "正在启动麦克风…"
        guard let pc = peer else { return }
        audioMonitor = Task {
            var health = AudioHealth(now:ProcessInfo.processInfo.systemUptime)
            while !Task.isCancelled && streaming {
                do { try await Task.sleep(for:.milliseconds(audioReady ? 500 : (quietInput ? 400 : 125))) } catch { return }
                guard !Task.isCancelled, streaming, peer === pc else { return }
                let counters: MediaCounters = await withCheckedContinuation { reply in
                    pc.statistics { report in
                        var sample = MediaCounters()
                        for stat in report.statistics.values {
                            sample.include(type:stat.type,values:stat.values)
                        }
                        reply.resume(returning:sample)
                    }
                }
                guard !Task.isCancelled, streaming, peer === pc else { return }
                recordInput()
                if AVAudioApplication.shared.isInputMuted {
                    pauseForMutedInput()
                    return
                }
                diagnostics.media(audio:counters.audioPackets,video:counters.videoPackets,
                                  seconds:counters.sampledSeconds,energy:counters.energy)
                if SupportTrace.enabled && SupportTrace.now - traceProbeAt >= 5 {
                    traceProbeAt = SupportTrace.now
                    var snapshot: [TraceMetric:Int] = [.command:traceOrdinal, .audioPackets:counters.audioPackets,
                        .videoPackets:counters.videoPackets, .audioReady:audioReady ? 1 : 0, .playing:speech.playing ? 1 : 0,
                        .muted:microphone?.isEnabled == true ? 0 : 1, .safetyCheck:checking ? 1 : 0,
                        .pending:feedback.pending == nil ? 0 : 1, .usable:displayCapture?.usable == true ? 1 : 0]
                    snapshot[.sinceCommandMs] = traceCommandAt > 0 ? SupportTrace.since(traceCommandAt) : -1
                    snapshot[.ageMs] = frameTime == .distantPast ? -1 : SupportTrace.ms(Date().timeIntervalSince(frameTime))
                    snapshot[.background] = leftApp ? 1 : 0
                    snapshot[.inputReady] = frameModel?.inputReady == true ? 1 : 0
                    snapshot[.inputFrames] = capture.map { Int($0.inputFrames) } ?? -1
                    snapshot[.forwarded] = capture.map { Int($0.deliveredFrames) } ?? -1
                    snapshot[.signal] = capture?.hasSignal == true ? 1 : 0
                    snapshot[.audioError] = capture.map { Int($0.lastStatus) } ?? 0
                    SupportTrace.log(.session,"音视频与控制采样",.info,snapshot)
                }
                let playing = AVAudioSession.sharedInstance().isOtherAudioPlaying
                if otherAudio != playing {
                    otherAudio = playing
                    if playing { speech.interrupt() }
                    SupportTrace.log(.audio,"其他媒体播放状态",.info,[.playing:playing ? 1 : 0])
                }
                if micMuted || speech.speakerMuted {
                    health = AudioHealth(now:ProcessInfo.processInfo.systemUptime)
                    continue
                }
                var measured = counters
                measured.rawSignal = capture?.hasSignal
                measured.deliveredFrames = capture?.deliveredFrames
                switch health.update(measured,now:ProcessInfo.processInfo.systemUptime) {
                case .pending: break
                case .flowing:
                    if !audioReady {
                        SupportTrace.log(.audio,"检测到音频流",.info,[.elapsedMs:SupportTrace.since(origin)])
                        diagnostics.firstSound()
                        audioReady = true
                        if note == nil { activity.update(.sharing) }
                        quietInput = false
                        message = "你想做什么？"
                    }
                case .quiet:
                    if !quietInput {
                        audioReady = false
                        quietInput = true
                        message = "请关闭 Skydive，用“语音备忘录”试录。如果也没有声音，请重启 iPhone。"
                    }
                case .noVideo:
                    connection.stage = .videoStream
                    stop("屏幕画面未能发送。请重新开始会话。", .connectionFailed)
                    return
                case .restart:
                    audioReady = false
                    quietInput = false
                    speech.finish()
                    SupportTrace.log(.audio,"尝试重启音频输入",.warning)
                    diagnostics.restartedAudio()
                    message = "正在重新连接麦克风…"
                    microphone?.isEnabled = false
                    capture?.stopCapture()
                    do {
                        try await Task.sleep(for:.milliseconds(250))
                        guard !Task.isCancelled, streaming, peer === pc else { return }
                        try AVAudioSession.sharedInstance().setActive(false)
                        // Keep the alternate microphone recovery path, but permit playback
                        // when possible. If the duplex route fails, prefer working capture.
                        do { try PhoneMic.activate(alternate:true, playback:true) }
                        catch { try Self.activateAudio() }
                        microphone?.isEnabled = !micMuted
                        var restarted = capture?.startCapture() == true
                        if !restarted {
                            try Self.activateAudio()
                            restarted = capture?.startCapture() == true
                        }
                        guard restarted else {
                            recordInput()
                            audioFailed()
                            return
                        }
                        speech.begin()
                    } catch {
                        guard !Task.isCancelled, streaming, peer === pc else { return }
                        audioFailed()
                        return
                    }
                case .stalled:
                    audioFailed()
                    return
                }
            }
        }
    }

    private func audioFailed() {
        guard streaming else { return }
        connection.stage = .audioStream
        SupportTrace.log(.audio,"收音暂时不可用，保留连接等待本人继续",.warning)
        pause()
        message = "麦克风暂不可用。请回到 Skydive 轻点“继续”重试。"
    }

    private func requireNewFrame() {
        launcher.cancelLaunch()
        cancelContact()
        transition = UUID()
        displayCaptureFrame = nil
        clearObservation()
        frameTime = .distantPast
        if streaming { shareAfter = Date() }
        frameGate.signal()
    }

    private func clearObservation() {
        publishedSample = ScreenSample()
        confirmation = nil
        confirmedAction = nil
        feedback = NavigationFeedback()
        inputSince = .infinity
    }

    func pause() {
        guard connected, armed else { return }
        cancelText()
        initialNavigation = false
        requestedApp = nil
        audioInterrupted = false
        armed = false
        speech.finish()
        launcher.cancelLaunch()
        transition = UUID()
        cancelContact()
        paused = true
        clearObservation()
        frameGate.signal()
        shareAfter = .distantFuture
        frameTime = .distantPast
        audioMonitor?.cancel(); audioMonitor = nil; audioReady = false
        microphone?.isEnabled = false
        capture?.stopCapture()
        recordInput()
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
        SupportTrace.log(.session,"暂停共享",.info,[.background:leftApp ? 1 : 0])
        diagnostics.sharing(false)
        clearNotes()
        issue = nil
        activity.update(.paused)
        message = "屏幕共享和麦克风均已关闭。"
    }

    func background(_ value: Bool) {
        if active { SupportTrace.log(.session,"会话切换前后台",.info,[.background:value ? 1 : 0,.streaming:streaming ? 1 : 0,.pending:feedback.pending != nil ? 1 : 0]) }
        guard active, leftApp != value else { return }
        cancelContact()
        if !value { cancelText() }
        waitingSince = nil
        leftApp = value
        activity.setBackgrounded(value)
        guard connected else {
            if awaitingPicker { return }
            if value { stop("连接中断。请再次轻点“开始共享”并保持 Skydive 打开。", .setupInterrupted) }
            return
        }
        transition = UUID()
        frameGate.signal()
        frameTime = .distantPast
        cursor = GlideCursor(width:cursor.width,height:cursor.height)
        if streaming {
            shareAfter = Date()
            inputSince = .infinity
        }
    }

    func stop(_ reason: String = "会话已结束。", _ end: GlideReport.End = .stopped, allowCellularRestart: Bool = false) {
        guard active else { return }
        cancelText()
        initialNavigation = false
        requestedApp = nil
        awaitingPicker = false
        displayCapture?.close()
        displayCapture = nil
        displayCaptureFrame = nil
        armed = false
        speech.finish()
        launcher.cancelLaunch()
        if let audioObserver { NotificationCenter.default.removeObserver(audioObserver) }
        audioObserver = nil
        cancelContact()
        let idleAtStop = inputLease.sealForStop()
        recordInput()
        capture?.stopCapture()
        clearNotes()
        let failureIssue: ControlIssue? = switch end {
        case .phoneDisconnected: .disconnected
        case .channelClosed, .serviceEnded, .serviceError: .service
        case .confirmation: .confirmation
        default: nil
        }
        clearSessionNotification()
        unreadUpdate = nil
        activity.end(issue:failureIssue)
        issue = nil
        diagnostics.finish(end)
        SupportTrace.log(.session,"会话结束",.end,[.elapsedMs:SupportTrace.since(origin),
            .accepted:inputs,.declined:failedInputs,.command:traceOrdinal,
            .connected:connected ? 1 : 0,.pending:feedback.pending != nil ? 1 : 0],tags:[end,connection.stage])
        traceReceipts.removeAll()
        replyTrace = ReplyTrace()
        if let usageAccount { diagnostics.measureEnd(usageAccount) }
        needsUnmute = false
        clearObservation()
        let connectedAtStop = connected
        active = false; connected = false; generation = UUID()
        armed = false; paused = false; audioInterrupted = false; micMuted = false; otherAudio = false
        audioMonitor?.cancel(); audioMonitor = nil; audioReady = false
        microphone?.isEnabled = false; microphone = nil
        transition = UUID()
        frameGate.signal()
        frameModel?.liveFrameSignal?.finish()
        frameModel?.liveFrameSignal = nil
        if let model = frameModel, let id = device?.id {
            let parked = idleAtStop && allowCellularRestart && connectedAtStop && end == .stopped && model.session?.id == id && model.parkCellularLink()
            if !parked, model.session?.id == id { model.disconnectAfterLiveStop() }
        }
        frameModel = nil
        heartbeat?.cancel(); heartbeat = nil
        feedbackPump?.cancel(); feedbackPump = nil
        run?.cancel(); pump?.cancel(); run = nil; pump = nil
        replies?.cancel()
        replies = nil
        events?.finish(); events = nil
        channel?.delegate = nil; channel?.close(); channel = nil
        peer?.close(); peer = nil; device = nil
        callFactory = nil
        capture = nil
        try? AVAudioSession.sharedInstance().setPreferredInput(nil)
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
        message = end == .stopped || end == .hangup ? "" : reason
    }

    func clearSessionMessage() {
        if !active { message = "" }
    }

    func start(_ model: ProbeModel, _ account: GlideAccount, meter: Task<AccountUsage?,Never>, tappedAt: Double, firstText: String = "") {
        guard !active, model.readyToStream, let session = model.session,
              let geometry = model.latestFrame?.glideGeometry else {
            SupportTrace.log(.session,"开始会话时画面或输入未就绪",.warning,
                [.active:active ? 1 : 0,.ready:model.readyToStream ? 1 : 0,.inputReady:model.inputReady ? 1 : 0])
            message = "Skydive 无法读取屏幕。"; return
        }
        prepareNotifications()
        inputLease = CallInputLease()
        active = true; message = "请保持 Skydive 打开，直到连接完成。"; device = session
        frameModel = model
        origin = ProcessInfo.processInfo.systemUptime
        recordedFirstPhoneAction = false
        failedInputs = 0; frameTime = .distantPast; lastAction = .distantPast
        instruction.set(firstText)
        initialNavigation = true
        requestedApp = startApp
        startApp = nil
        startedAt = Date()
        actionInFlight = false
        sentFrames = 0
        opening = AppOpening.load()
        SupportTrace.log(.command,"本次会话快速启动",.info,[.enabled:opening == .quick ? 1 : 0])
        failedLaunches.removeAll()
        leftApp = false; checking = false; inputs = 0; receipts.removeAll()
        setScreenGeometry(geometry)
        inputSince = 0
        inputRevision = model.inputRevision
        let id = generation
        feedback = NavigationFeedback()
        traceOrdinal = 0
        traceCommandAt = 0
        traceProbeAt = 0
        traceReceipts.removeAll()
        replyTrace = ReplyTrace()
        SupportTrace.log(.session,"开始建立实时会话",.begin,[.elapsedMs:SupportTrace.since(tappedAt),
            .inputReady:model.inputReady ? 1 : 0,.enabled:speech.enabled ? 1 : 0])
        diagnostics.start(at:origin,tappedAt:tappedAt)
        usageAccount = account
        diagnostics.measureStart(meter)
        let trace = SessionConnection()
        connection = trace
        failure = .connectionFailed
        audioObserver = NotificationCenter.default.addObserver(forName:AVAudioSession.interruptionNotification,
            object:AVAudioSession.sharedInstance(),queue:.main) { [weak self] note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let change = AVAudioSession.InterruptionType(rawValue:type) else { return }
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let mayResume = AVAudioSession.InterruptionOptions(rawValue:options).contains(.shouldResume)
            let began = change == .began
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                self.interruption(began:began,mayResume:mayResume)
            }
        }
        run = Task {
            do {
                guard await AVAudioApplication.requestRecordPermission() else {
                    SupportTrace.log(.audio,"麦克风权限被拒绝",.warning)
                    throw GlideError("请在设置中允许使用麦克风。")
                }
                SupportTrace.log(.audio,"麦克风权限已通过")
                try Task.checkCancellation()
                do {
                    let displayCapture = LiveDisplayCapture()
                    self.displayCapture = displayCapture
                    awaitingPicker = true
                    SupportTrace.log(.capture,"请求系统屏幕共享面板")
                    try await displayCapture.open(deliver: { [weak self, weak model] image, stamp in
                        guard let self, let model, self.generation == id, self.streaming,
                              self.leftApp == model.backgrounded, stamp > self.shareAfter,
                              model.session?.id == session.id, model.inputReady,
                              let png = model.latestFrame, self.valid(png),
                              png.metadata.orientation == .portrait,
                              image.width == png.image.width, image.height == png.image.height else { return }
                        self.displayCaptureRevision = model.inputRevision
                        self.displayCaptureFrame = RemoteDisplayFrame(metadata:.videoFrame(FrameMetadata(
                            generation:png.metadata.generation, sequenceNumber:0, receivedAt:stamp,
                            pixelSize:png.metadata.pixelSize, orientation:.portrait)),image:image)
                        model.liveFrameSignal?.yield(())
                    }, onGap: { [weak self] in
                        guard let self, self.generation == id, self.streaming else { return }
                        // Invalidate in-flight renders and queued commands. Only publishing
                        // a fresh verified frame can reopen input. Never replay a gesture.
                        self.launcher.cancelLaunch()
                        self.cancelContact()
                        self.transition = UUID()
                        SupportTrace.log(.capture,"屏幕采集中断，正在等待新画面",.warning,[.command:self.traceOrdinal])
                        self.cancelText()
                        self.initialNavigation = false
                        self.displayCaptureFrame = nil
                        self.clearObservation()
                        self.shareAfter = max(self.shareAfter, Date())
                        self.frameTime = .distantPast
                        self.frameGate.signal()
                    }, fail: { [weak self] in
                        guard let self, self.generation == id else { return }
                        self.stop("共享已结束。关闭面板后轻点“开始共享”重试。", .setupInterrupted)
                    })
                    awaitingPicker = false
                    SupportTrace.log(.capture,"屏幕采集已开始",.info,[.elapsedMs:SupportTrace.since(origin)])
                    guard !model.backgrounded, UIApplication.shared.applicationState == .active else { throw CancellationError() }
                    leftApp = false
                    try Task.checkCancellation()
                }
                try await connect(model,account,trace)
            } catch {
                guard generation == id else { return }
                trace.record(error)
                SupportTrace.failure(.session,"实时连接或会话出现异常",error)
                SupportTrace.log(.session,"连接异常阶段",.error,[.http:trace.httpStatus ?? 0,
                    .networkError:trace.networkCode ?? 0,.audioError:trace.audioCode ?? 0,
                    .elapsedMs:SupportTrace.since(origin),.pending:awaitingPicker ? 1 : 0,
                    .attempt:trace.requestCount],tags:[trace.stage,trace.forbiddenCode,trace.denialWrite])
                if let format = trace.forbiddenBody { SupportTrace.log(.account,"拒绝响应类别",.info,tags:[format]) }
                if awaitingPicker {
                    stop("无法共享屏幕。请关闭面板并轻点“开始共享”重试。", .setupInterrupted)
                } else if trace.answerTimedOut {
                    stop("ChatGPT 响应超时。配对已保存，轻点“开始共享”重试。", failure)
                } else if ChatGPTReachability.isNetworkFailure(error) {
                    stop("无法连接 ChatGPT。请检查网络和当前代理连接后重试。", failure)
                } else { stop(error.localizedDescription, failure) }
            }
        }
    }

    static func activateAudio() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord,mode:.default,options:[.defaultToSpeaker,.allowBluetoothHFP,.mixWithOthers])
        try? audio.setPreferredSampleRate(48000)
        try? audio.setPreferredIOBufferDuration(0.01)
        try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try audio.setActive(true)
    }

    private func connect(_ model: ProbeModel, _ account: GlideAccount, _ trace: SessionConnection) async throws {
        let lease = inputLease
        trace.stage = .audioSession
        try Self.activateAudio()
        trace.stage = .peerCreation
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        _ = Self.ssl
        let io = SkydiveAudio()
        capture = io
        let factory = RTCPeerConnectionFactory(encoderFactory:RTCDefaultVideoEncoderFactory(),
            decoderFactory:RTCDefaultVideoDecoderFactory(),audioDevice:io)
        callFactory = factory
        let constraints = RTCMediaConstraints(mandatoryConstraints:nil,optionalConstraints:nil)
        guard let pc = factory.peerConnection(with:config,constraints:constraints,delegate:nil) else {
            throw GlideError("无法启动 WebRTC。")
        }
        peer = pc
        trace.stage = .mediaTracks
        let mic = factory.audioTrack(withTrackId:"mic")
        let source = factory.videoSource(forScreenCast:true)
        let capturer = RTCVideoCapturer(delegate:source)
        let video = factory.videoTrack(with:source,trackId:"screen")
        let send = RTCRtpTransceiverInit()
        send.direction = .sendOnly
        mic.isEnabled = false
        microphone = mic
        guard pc.add(mic,streamIds:["glide"]) != nil else { throw GlideError("麦克风音轨不可用。") }
        guard let screen = pc.addTransceiver(with:video,init:send) else { throw GlideError("屏幕视频轨道不可用。") }
        let dc = RTCDataChannelConfiguration()
        dc.isNegotiated = true; dc.channelId = 0; dc.isOrdered = true
        trace.stage = .dataChannel
        guard let data = pc.dataChannel(forLabel:"",configuration:dc) else { throw GlideError("指令通道不可用。") }
        let listener = Events()
        events = listener; channel = data; data.delegate = listener
        trace.stage = .offer
        let offer = try await pc.offer(for:constraints)
        try Task.checkCancellation()
        trace.stage = .localDescription
        try await pc.setLocalDescription(offer)
        trace.stage = .iceGathering
        for _ in 0..<150 where pc.iceGatheringState != .complete { try await Task.sleep(for:.milliseconds(20)) }
        try Task.checkCancellation()
        let answer = try await account.answer(pc.localDescription?.sdp ?? offer.sdp,width:cursor.width,height:cursor.height,pairedLaunchAvailable:skydive_launch_available(),trace:trace)
        try Task.checkCancellation()
        trace.stage = .remoteDescription
        try await pc.setRemoteDescription(RTCSessionDescription(type:.answer,sdp:answer))
        trace.stage = .channelOpen
        for _ in 0..<750 where data.readyState != .open { try await Task.sleep(for:.milliseconds(20)) }
        try Task.checkCancellation()
        guard data.readyState == .open else { throw GlideError("无法打开 Skydive 的指令通道。") }
        let parameters = screen.sender.parameters
        parameters.degradationPreference = NSNumber(value:RTCDegradationPreference.maintainResolution.rawValue)
        screen.sender.parameters = parameters
        activity.setBackgrounded(leftApp)
        activity.start()
        model.clearVPNWarning()
        callRecovery = CallRecovery()
        replies = CommandReplies(send: { [weak self] results in
            guard let self, self.active else { return false }
            let id = UUID().uuidString
            let reply: [String:Any] = ["type":"computer.command.results", "event_id":id,
                                       "results":results, "held_modifiers":[String]()]
            guard let bytes = try? JSONSerialization.data(withJSONObject:reply),
                  self.channel?.sendData(RTCDataBuffer(data:bytes,isBinary:false)) == true else { return false }
            if SupportTrace.enabled {
                for result in results {
                    guard let key = result["command_id"] as? String, let ordinal = self.traceReceipts[key] else { continue }
                    SupportTrace.log(.receipt,"回执已交给数据通道",.info,[.command:ordinal,
                        .accepted:(result["status"] as? String) == "succeeded" ? 1 : 0])
                }
            }
            self.diagnostics.sentReply(id:id,at:ProcessInfo.processInfo.systemUptime)
            return true
        }, failed: { [weak self] in
            SupportTrace.log(.receipt,"回执队列或数据通道发送失败",.error)
            self?.stop("无法确认收到指令。", .replyFailed)
        })
        SupportTrace.log(.session,"实时通道就绪",.info,[.elapsedMs:SupportTrace.since(origin)])
        diagnostics.connected()
        connected = true
        resume(model)
        try Task.checkCancellation()
        var renderer = SkydiveRenderer(width:cursor.width,height:cursor.height)
        let (signals,signal) = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
        model.liveFrameSignal = signal
        // Also check for disconnection or a stalled stream without new frames.
        // Wake faster while waiting for a post-action screenshot so responses arrive sooner.
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                signal.yield(())
                let fast = self.map { $0.feedback.pending != nil || Date() <= $0.shareAfter } ?? false
                do { try await Task.sleep(for:fast ? .milliseconds(50) : .milliseconds(150),clock:.continuous) } catch { return }
            }
        }
        pump = Task {
            var processed = Date.distantPast
            var sampled = Date.distantPast
            var pacing = ScreenPacing()
            var wait = ControlWait()
            for await _ in signals {
                guard !Task.isCancelled else { return }
                var frame = model.latestFrame
                guard let displayCapture, displayCapture.usable else { continue }
                // A screenshot already in flight when a stream update arrives
                // must not supersede it. Allow the next independent screenshot
                // as evidence on a settled screen, never re-date an idle frame.
                if let current = displayCaptureFrame, displayCaptureRevision == model.inputRevision,
                   let png = frame, valid(png), valid(current),
                   current.metadata.receivedAt > shareAfter,
                   model.previousFrameTime <= current.metadata.receivedAt {
                    frame = current
                }
                let newGeometry = frame.flatMap { isFresh($0) ? $0.glideGeometry : nil }
                let geometryChanged = newGeometry.map { $0 != screenGeometry } ?? false
                if inputRevision != model.inputRevision || geometryChanged {
                    SupportTrace.log(.capture,"屏幕布局或输入版本变化",.info,[.command:traceOrdinal,
                        .changed:geometryChanged ? 1 : 0,.revisionMatches:inputRevision == model.inputRevision ? 1 : 0,
                        .pending:feedback.pending != nil ? 1 : 0])
                    cancelContact()
                    inputRevision = model.inputRevision
                    transition = UUID()
                    inputSince = .infinity
                    frameTime = .distantPast
                    if !geometryChanged, feedback.pending != nil, confirmation != nil {
                        // A missed capture suspends input. Keep only the baseline
                        // for the completed gesture, never its touch or queued input.
                        publishedSample = ScreenSample()
                        confirmation?.captureInterrupted()
                    } else {
                        clearObservation()
                    }
                    pacing = ScreenPacing()
                    if let newGeometry { setScreenGeometry(newGeometry) }
                    else { cursor = GlideCursor(width:cursor.width,height:cursor.height) }
                    renderer = SkydiveRenderer(width:cursor.width,height:cursor.height)
                    frameGate.signal()
                }
                let state = GlideControlState.evaluate(
                    sameDevice: device != nil && model.session?.id == device?.id,
                    channelOpen: data.readyState == .open,
                    background: streaming && leftApp == model.backgrounded && Date() > shareAfter,
                    inputReady: model.inputReady,
                    freshFrame: frame.map { valid($0) && $0.metadata.receivedAt > shareAfter } ?? false)
                if streaming && leftApp == model.backgrounded && Date() > shareAfter {
                    let reason: ControlIssue?
                    if quietInput { reason = .silent }
                    else if checking { reason = .safety }
                    else if !model.inputReady { reason = .touch }
                    else if state == .paused { reason = .screen }
                    else { reason = nil }
                    let currentIssue = wait.update(reason,now:ProcessInfo.processInfo.systemUptime)
                    if currentIssue != issue { issue = currentIssue }
                } else { wait = ControlWait() }
                // App transitions and pending feedback aren't capture stalls.
                diagnostics.tick(unavailable:state == .paused && streaming && Date() > shareAfter &&
                                 leftApp == model.backgrounded && (frame == nil || frame.map(valid) == false))
                switch state {
                case .disconnected:
                    stop(data.readyState == .open ? "手机控制已断开。" : "实时通道已关闭。",
                         data.readyState == .open ? .phoneDisconnected : .channelClosed)
                    return
                case .paused:
                    // A late frame must not erase the cursor between down and up.
                    if !model.inputReady || (frame != nil && frame?.glideGeometry == nil) {
                        cancelContact()
                        if frameTime != .distantPast {
                            transition = UUID()
                            frameGate.signal()
                            cursor = GlideCursor(width:cursor.width,height:cursor.height)
                        }
                    }
                    frameTime = .distantPast
                case .ready:
                    guard let f = frame, f.metadata.receivedAt > processed else { continue }
                    let stamp = f.metadata.receivedAt
                    let prior = sampled
                    guard stamp > sampled else { continue }
                    sampled = stamp
                    // Exclude the screenshot already in flight at a sharing boundary.
                    guard prior > shareAfter || feedback.pending != nil else { continue }
                    guard !actionInFlight, feedback.canSample(previous:prior,frame:stamp) else { continue }
                    let urgent = feedback.pending != nil || touching || frameTime <= max(lastAction,shareAfter)
                    guard pacing.shouldRender(stamp,urgent:urgent) else { continue }
                    let started = ProcessInfo.processInfo.systemUptime
                    let before = transition
                    // Always submit the first new frame after input, during a drag,
                    // or refresh a still screen after 250 ms of recent activity.
                    let compare = feedback.pending == nil && !touching && frameTime > max(lastAction,shareAfter)
                        && stamp.timeIntervalSince(frameTime) < (stamp.timeIntervalSince(lastAction) < 2 ? 0.25 : 1)
                    let pending = feedback.pending
                    let result = await renderer.prepare(f.image,time:stamp,compareWith:compare ? frameTime : nil,
                                                        tapTarget:feedback.target,reference:frameTime)
                    guard !Task.isCancelled, before == transition, streaming,
                          leftApp == model.backgrounded, stamp > shareAfter,
                          model.inputReady, model.session?.id == device?.id,
                          data.readyState == .open, valid(f), model.latestFrame.map(valid) == true else { continue }
                    guard !actionInFlight, pending == feedback.pending, stamp > lastAction, let result else { continue }
                    pacing.rendered(duplicate:result.duplicate)
                    if pending != nil {
                        let accepted = confirmation?.accepts(result.sample,at:stamp,switchChanged:result.switchChanged) == true
                        if !accepted || !feedback.ready(previous:prior,frame:stamp,switchChanged:result.switchChanged) {
                            traceCaptureWait += 1
                            if traceCaptureWait == 1 || traceCaptureWait % 30 == 0 {
                                SupportTrace.log(.capture,"画面尚未稳定或变化不足",.info,[.command:traceOrdinal,
                                    .skipped:traceCaptureWait,.accepted:accepted ? 1 : 0,.changed:result.switchChanged ? 1 : 0])
                            }
                            processed = stamp
                            diagnostics.render(since:started,skipped:true,moving:true)
                            continue
                        }
                    }
                    if result.duplicate && frameTime > lastAction && !touching {
                        processed = stamp
                        diagnostics.render(since:started,skipped:true)
                        continue
                    }
                    let pixel = result.buffer
                    processed = stamp
                    diagnostics.render(since:started,skipped:false)
                    publishedSample = result.sample
                    let rtc = RTCVideoFrame(buffer:RTCCVPixelBuffer(pixelBuffer:pixel),rotation:._0,
                        timeStampNs:Int64(ProcessInfo.processInfo.systemUptime*1e9))
                    source.capturer(capturer,didCapture:rtc)
                    if let lift = feedback.pending {
                        confirmedAction = lift
                        confirmation = nil
                        feedback.published(at:ProcessInfo.processInfo.systemUptime)
                    }
                    frameTime = stamp
                    if inputSince == .infinity { inputSince = ProcessInfo.processInfo.systemUptime }
                    frameGate.signal()
                    diagnostics.frame(age:-frameTime.timeIntervalSinceNow)
                    sentFrames += 1
                    if initialNavigation || instruction.prepared { await afterPublishedFrame(model) }
                }
            }
        }
        feedbackPump = Task(priority:.userInitiated) { [weak self] in
            for await item in listener.feedbackStream {
                guard !Task.isCancelled, let self else { return }
                self.receiveFastFeedback(item.feedback,arrival:item.arrival)
            }
        }
        for await bytes in listener.stream {
            try Task.checkCancellation()
            guard lease === inputLease, lease.begin() else { throw CancellationError() }
            defer { lease.complete() }
            try await receive(bytes.data,model,arrival:bytes.arrival)
        }
        try Task.checkCancellation()
        stop("通道已关闭。", .channelClosed)
    }

    private func receiveFastFeedback(_ feedback: FastFeedback, arrival: Double) {
        guard active else { return }
        switch feedback {
        case .ignore: return
        case .label(let progress):
            if !checking, arrival >= acceptingNotesSince { display(progress,arrival:arrival) }
            else { SupportTrace.log(.reply,"未显示进度更新",.info,[.safetyCheck:checking ? 1 : 0,.arrivalOK:arrival >= acceptingNotesSince ? 1 : 0]) }
        case .inkBatch(let commands):
            diagnostics.batch()
            SupportTrace.log(.reply,"收到快速回复批次",.info,[.batchCount:commands.count,.queueMs:SupportTrace.since(arrival)])
            var batchReply: SessionNote?
            func flushReply() {
                guard let reply = batchReply else { return }
                batchReply = nil
                guard !recovery.suppresses(reply,at:arrival) else { SupportTrace.log(.reply,"屏幕恢复期间合并了服务端求助",.warning); return }
                display(reply,arrival:arrival)
                ReplyInbox.shared.receive(SavedReply(id:UUID(),date:Date(),note:reply))
            }
            defer { flushReply() }
            let allowed = streaming && arrival >= acceptingNotesSince
            for (index,cmd) in commands.enumerated() {
                if let result = receipts[cmd.id] { SupportTrace.log(.reply,"复用回复回执，未重复展示"); replies?.append(result); continue }
                let began = ProcessInfo.processInfo.systemUptime
                let handled = allowed && (cmd.note != nil || cmd.isClear)
                if handled {
                    if let reply = cmd.note {
                        if reply.kind == .done {
                            SupportTrace.log(.reply,"已静默处理完成提示")
                            // Suppress routine action confirmations; acknowledge silently.
                        } else {
                            if let prior = batchReply, reply.kind == .reply {
                                batchReply = prior.appending(reply)
                            } else {
                                flushReply()
                                batchReply = reply
                            }
                            if !ReplyPipeline.nextInkCommandCoalesces(in:commands,after:index,receipts:receipts,allowed:allowed) {
                                flushReply()
                            }
                        }
                    } else if ReplyPipeline.shouldClearNote(note) {
                        display(nil)
                    }
                }
                if !handled {
                    SupportTrace.log(.reply,"未处理回复",.warning,[.streaming:streaming ? 1 : 0,.arrivalOK:arrival >= acceptingNotesSince ? 1 : 0])
                    diagnostics.record(.feedback,allowed ? .unsupported : .paused,since:began,arrival:arrival)
                }
                var result: [String:Any] = ["command_id":cmd.id,"status":handled ? "succeeded" : "failed",
                    "timestamp":Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)]
                if !handled { result["code"] = "execution_failed" }
                receipts[cmd.id] = result
                replies?.append(result)
            }
            flushReply()
        }
    }

    private func setScreenGeometry(_ geometry: GlideScreenGeometry) {
        screenGeometry = geometry
        let pixels = geometry.displayedPixels
        cursor = GlideCursor(width:720,height:2 * Int((360 * Double(pixels.height) / Double(pixels.width)).rounded()))
    }

    private func isFresh(_ frame: RemoteDisplayFrame) -> Bool {
        GlideControlState.captureIsFresh(frame.metadata.receivedAt,now:Date())
    }

    private func valid(_ frame: RemoteDisplayFrame) -> Bool {
        guard displayCapture?.usable == true, frameModel?.inputRevision == inputRevision,
              let geometry = frame.glideGeometry else { return false }
        return geometry == screenGeometry && isFresh(frame)
    }

    private func traceState(_ model: ProbeModel, serial: Int, arrival: Double, kind: String?) -> [TraceMetric:Int] {
        let frame = model.latestFrame
        let time = Date()
        var fields: [TraceMetric:Int] = [.command:serial, .queueMs:SupportTrace.since(arrival)]
        fields[.ageMs] = frameTime == .distantPast ? -1 : SupportTrace.ms(time.timeIntervalSince(frameTime))
        fields[.sinceInputMs] = lastAction == .distantPast ? -1 : SupportTrace.ms(time.timeIntervalSince(lastAction))
        fields[.streaming] = streaming ? 1 : 0
        fields[.outside] = leftApp ? 1 : 0
        fields[.background] = model.backgrounded ? 1 : 0
        fields[.safetyCheck] = checking ? 1 : 0
        fields[.hasDevice] = device == nil ? 0 : 1
        fields[.sameDevice] = device != nil && model.session?.id == device?.id ? 1 : 0
        fields[.inputReady] = model.inputReady ? 1 : 0
        fields[.fresh] = frame.map(isFresh) == true ? 1 : 0
        fields[.publishedFresh] = GlideControlState.captureIsFresh(frameTime,now:time) ? 1 : 0
        fields[.geometry] = screenGeometry != nil && frame?.glideGeometry == screenGeometry ? 1 : 0
        fields[.usable] = displayCapture?.usable == true ? 1 : 0
        fields[.revisionMatches] = frameModel?.inputRevision == inputRevision ? 1 : 0
        fields[.frameAfterInput] = frameTime > max(lastAction,shareAfter) ? 1 : 0
        fields[.arrivalOK] = arrival >= inputSince ? 1 : 0
        fields[.orderOK] = feedback.accepts(arrival:arrival,kind:kind) ? 1 : 0
        fields[.pending] = feedback.pending != nil ? 1 : 0
        return fields
    }

    private func receive(_ bytes: Data, _ model: ProbeModel, arrival: Double) async throws {
        failure = .invalidEvent
        guard let event = try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else { return }
        if let progress = SessionNote.label(event) {
            if !checking, arrival >= acceptingNotesSince { display(progress,arrival:arrival) }
            else { SupportTrace.log(.reply,"未显示进度更新",.info,[.safetyCheck:checking ? 1 : 0,.arrivalOK:arrival >= acceptingNotesSince ? 1 : 0]) }
            return
        }
        switch event["type"] as? String {
        case "computer.safety.started":
            SupportTrace.log(.command,"安全检查开始",.info,[.command:traceOrdinal])
            cancelText()
            initialNavigation = false
            checking = true
            requireNewFrame()
            return
        case "computer.safety.finished":
            let result = SessionCheck.decode(event)
            SupportTrace.log(.command,"服务检查结果",.info,[.command:traceOrdinal,.state:result.decision.rawValue,.kind:result.kind])
            requireNewFrame()
            switch result.decision {
            case .blocked:
                SupportTrace.log(.command,"服务明确阻止操作",.warning,[.command:traceOrdinal])
                failure = .safetyBlocked
                throw GlideError("OpenAI 已阻止此操作。")
            case .owner:
                failure = .confirmation
                throw GlideError("此请求需要你确认，操作已停止。")
            case .unknown, .failed:
                checking = true
                message = "等待服务确认，已暂停操作。"
            case .allowed, .completed:
                if checking && streaming { message = micMuted ? "已静音，屏幕仍在共享" : "请继续说话。" }
                checking = false
            }
            return
        case "error":
            diagnostics.serviceError(event,arrival:arrival)
            SupportTrace.log(.session,"服务端返回错误",.error,[.command:traceOrdinal],tags:[diagnostics.lastServiceCode])
            if callRecovery.recover(event, checkingSafety: checking) {
                SupportTrace.log(.session,"尝试恢复会话，保留回执且不重放")
                cancelText()
                initialNavigation = false
                // Keep receipts. An error is never permission to replay an action.
                launcher.cancelLaunch()
                cancelContact()
                transition = UUID()
                cursor = GlideCursor(width:cursor.width,height:cursor.height)
                clearObservation()
                frameTime = .distantPast
                if streaming { shareAfter = Date() }
                frameGate.signal()
                return
            }
            failure = .serviceError
            throw GlideError(diagnostics.lastServiceCode.message(afterAction:recordedFirstPhoneAction))
        case "session.created":
            callRecovery.accepted = true; return
        case "session.closed":
            failure = .serviceEnded
            throw GlideError("Skydive 已结束会话。")
        case "computer.commands":
            callRecovery.accepted = true
            diagnostics.batch()
        default: return
        }
        let updates = (event["updates"] as? [[String:Any]] ?? []).filter { $0["op"] as? String == "ready" }
        SupportTrace.log(.command,"收到指令批次",.info,[.batchCount:updates.count,.queueMs:SupportTrace.since(arrival)])
        var batchReply: SessionNote?
        func flushReply() {
            guard let reply = batchReply else { return }
            batchReply = nil
            guard !recovery.suppresses(reply,at:arrival) else { SupportTrace.log(.reply,"屏幕恢复期间合并了服务端求助",.warning); return }
            display(reply,arrival:arrival)
            ReplyInbox.shared.receive(SavedReply(id:UUID(),date:Date(),note:reply))
        }
        defer { flushReply() }
        for (index,item) in updates.enumerated() {
            try Task.checkCancellation()
            guard let id = item["command_id"] as? String, !id.isEmpty,
                  let body = item["command"] as? [String:Any] else { throw GlideError("指令无效。") }
            if let result = receipts[id] {
                SupportTrace.log(.receipt,"重复指令，返回原回执，不再执行",.warning,[.command:traceReceipts[id] ?? 0])
                replies?.append(result)
                continue
            }
            let kind = body["type"] as? String
            if kind != "computer.ink" { flushReply() }
            let began = ProcessInfo.processInfo.systemUptime
            let launch = QuickLaunch.parse(body)
            let actionKind: GlideReport.Kind
            if launch != nil { actionKind = .launch }
            else { actionKind = GlideCursor.requestsHome(body) ? .home : .init(command:kind) }
            // Text replies never enter the touch or keyboard decoder.
            if kind == "computer.ink" || kind == "computer.annotations.clear" {
                let reply = SessionNote.ink(body)
                let allowed = streaming && arrival >= acceptingNotesSince
                let handled = allowed && (reply != nil || kind == "computer.annotations.clear")
                if handled {
                    if let reply {
                        if reply.kind == .done {
                            SupportTrace.log(.reply,"已静默处理完成提示")
                            // Suppress routine action confirmations; acknowledge silently.
                        } else {
                            if let prior = batchReply, reply.kind == .reply {
                                batchReply = prior.appending(reply)
                            } else {
                                flushReply()
                                batchReply = reply
                            }
                            if !ReplyPipeline.nextInkCoalesces(in:updates,after:index,receipts:receipts,allowed:allowed) {
                                flushReply()
                            }
                        }
                    } else if ReplyPipeline.shouldClearNote(note) { display(nil) }
                }
                if !handled {
                    SupportTrace.log(.reply,"未处理回复",.warning,[.streaming:streaming ? 1 : 0,.arrivalOK:arrival >= acceptingNotesSince ? 1 : 0])
                    diagnostics.record(.feedback,allowed ? .unsupported : .paused,since:began,arrival:arrival)
                }
                var result: [String:Any] = ["command_id":id,"status":handled ? "succeeded" : "failed",
                    "timestamp":Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)]
                if !handled { result["code"] = "execution_failed" }
                receipts[id] = result
                replies?.append(result)
                continue
            }
            traceOrdinal += 1
            let serial = traceOrdinal
            traceCommandAt = began
            if SupportTrace.enabled {
                if traceReceipts.count >= 1024 { traceReceipts.removeAll(keepingCapacity:true) }
                traceReceipts[id] = serial
                SupportTrace.log(.command,"收到待执行指令",.info,
                    traceState(model,serial:serial,arrival:arrival,kind:kind),tags:[actionKind])
            }
            defer {
                if Task.isCancelled { SupportTrace.log(.command,"指令处理任务被取消",.warning,[.command:serial],tags:[actionKind]) }
            }
            if kind == "computer.confirm" {
                SupportTrace.log(.command,"服务要求用户确认，停止自动操作",.warning,[.command:serial])
                diagnostics.record(actionKind,.ended,since:began)
                failure = .confirmation
                throw GlideError("此请求需要你确认，操作已停止。") }
            if kind == "computer.hangup" {
                diagnostics.record(actionKind,.ended,since:began)
                stop("语音助手已结束通话。", .hangup); return
            }
            var linkPath: GlideReport.LinkPath?
            var pickupMs: Int?
            var serviceMs: Int?
            var unconfirmed = false
            var scrollStep: GlideReport.Scroll?
            var screenDelay: TimeInterval?
            var tapPoint: CGPoint?
            var tapped = false
            var navigated = false
            var verticalScroll = false
            var issue: GlideReport.Result = .paused
            let before = inputs
            var deliveryStarted = false
            var receipt: [String:Any] = ["command_id":id,"status":"succeeded"]
            do {
                let current = transition
                guard streaming, !actionInFlight, leftApp == model.backgrounded,
                      launch != nil || GlideCursor.permitsCommand(body, outsideApp:leftApp) else { throw GlideError("屏幕控制已暂停。") }
                guard arrival >= inputSince, feedback.accepts(arrival:arrival,kind:kind) else {
                    issue = .oldView
                    throw GlideError("正在等待基于最新屏幕画面的指令。")
                }
                // The server can batch a tap and subsequent typing. Give the next
                // frame time to arrive instead of rejecting all but the first input.
                let until = ContinuousClock.now.advanced(by:.milliseconds(1200))
                try await frameGate.wait(until:until) {
                    frameTime <= max(lastAction,shareAfter) && transition == current
                }
                diagnostics.frameWait(since:began)
                if SupportTrace.enabled && (actionKind == .click || SupportTrace.since(began) >= 100) {
                    var fields = traceState(model,serial:serial,arrival:arrival,kind:kind)
                    fields[.sameView] = transition == current ? 1 : 0
                    fields[.elapsedMs] = SupportTrace.since(began)
                    SupportTrace.log(.capture,"等待操作前的新画面结束",.info,fields,tags:[actionKind])
                }
                issue = transition != current ? .screenChanged : (!model.inputReady ? .inputUnavailable : .frameTimeout)
                guard transition == current, streaming, leftApp == model.backgrounded,
                      frameTime > max(lastAction,shareAfter), let geometry = screenGeometry,
                      model.latestFrame.map(valid) == true else { throw GlideError("屏幕画面已变化。") }
                issue = actionKind == .unknown ? .unsupported : .invalidAction
                let verticalDrag = cursor.isVerticalDrag
                let reference = dragReference ?? publishedSample
                if kind == "computer.wait" || kind == "computer.sleep" {
                    let seconds = (body["duration"] ?? body["seconds"]) as? Double ?? ((body["ms"] as? Double ?? 250) / 1000)
                    try await Task.sleep(for:.seconds(min(2,max(0,seconds))))
                } else if kind == "computer.inspect" {
                    // Frames are sent continuously by the capture task.
                } else if let events = try cursor.contact(body) {
                    issue = checking ? .safetyCheck : .inputUnavailable
                    guard !checking, leftApp, model.backgrounded, let device, model.inputReady,
                          model.session?.id == device.id, model.latestFrame.map(valid) == true else {
                        throw GlideError("触控不可用。")
                    }
                    issue = .deliveryFailed
                    if !touching {
                        dragReference = reference
                        contactStart = began
                        lastMovement = 0
                    }
                    // Let vertical lists stop under the finger. Keep paging
                    // gestures quick and retain the longer icon drop hold.
                    let longPress = began-contactStart >= 0.5
                    if kind == "computer.release", lastMovement > 0, longPress || verticalDrag {
                        let remaining = (longPress ? 0.16 : 0.12) - (began-lastMovement)
                        if remaining > 0 { try await Task.sleep(for:.seconds(remaining)) }
                        guard transition == current, touching else { throw GlideError("已取消拖动。") }
                    }
                    touching = true
                    resetTouchTimeout()
                    deliveryStarted = true
                    SupportTrace.log(.touch,"开始传递连续手势",.info,[.command:serial,.count:events.count],tags:[actionKind])
                    let motionStart = ContinuousClock.now
                    for (i,event) in events.enumerated() {
                        // Schedule against the start of this segment so transport
                        // delays do not compound with an extra delay at every point.
                        if i > 0 {
                            try await Task.sleep(until:motionStart.advanced(by:.milliseconds(i*22)),clock:.continuous)
                        }
                        try Task.checkCancellation()
                        guard transition == current, streaming, leftApp, model.backgrounded, model.inputReady,
                              model.session?.id == device.id, model.latestFrame.map(valid) == true else {
                            throw GlideError("触控已中断。")
                        }
                        try await device.command(geometry.command(for:event))
                    }
                    try Task.checkCancellation()
                    guard transition == current else { throw GlideError("触控已中断。") }
                    inputs += 1
                    if kind == "computer.move" { lastMovement = ProcessInfo.processInfo.systemUptime }
                    if kind == "computer.release" {
                        navigated = true
                        dragReference = nil
                        verticalScroll = verticalDrag
                        touching = false
                        contactTimeout?.cancel()
                        lastAction = Date()
                    }
                } else if let launch {
                    guard opening == .quick else {
                        issue = .unsupported
                        SupportTrace.log(.command,"桌面模式拒绝直接启动，等待新的点按指令",.info,[.command:serial])
                        throw GlideError("请回到桌面，观察后轻点图标。")
                    }
                    issue = checking ? .safetyCheck : .inputUnavailable
                    guard !checking, !touching, cursor.dragStart == nil, model.inputReady,
                          let device, model.session?.id == device.id, model.latestFrame.map(valid) == true,
                          Date().timeIntervalSince(frameTime) < 1.5,
                          !failedLaunches.contains(launch) else { throw GlideError("无法启动应用。") }
                    // An open callback acknowledges the handoff only. Require a fresh
                    // view before accepting another command, even across scene changes.
                    actionInFlight = true
                    defer { actionInFlight = false }
                    let sessionID = generation
                    let (opened,path) = try await launcher.openApp(launch) {
                        streaming && displayCapture?.usable == true && !checking && generation == sessionID && model.session?.id == device.id
                    }
                    linkPath = path
                    pickupMs = launcher.pickupMs
                    serviceMs = launcher.serviceMs
                    SupportTrace.log(.command,"直接启动应用返回",opened ? .info : .warning,
                        [.command:serial,.accepted:opened ? 1 : 0,.pickupMs:pickupMs ?? -1,
                         .serviceMs:serviceMs ?? -1,.elapsedMs:SupportTrace.since(began)],tags:[path])
                    try Task.checkCancellation()
                    guard sessionID == generation, streaming else { throw GlideError("会话已更改。") }
                    if path.blocksRepeat { failedLaunches.insert(launch) }
                    issue = .deliveryFailed
                    guard opened || path.needsVerification else { throw GlideError("请根据屏幕画面操作。") }
                    // A timed-out request may still have foregrounded the app.
                    // Keep the navigation fence until a post-launch image is sent.
                    if opened { inputs += 1 }
                    else {
                        unconfirmed = true
                        failedInputs += 1
                        receipt["status"] = "failed"
                        receipt["code"] = "execution_failed"
                    }
                    navigated = true
                    lastAction = Date()
                    shareAfter = lastAction
                    frameTime = .distantPast
                } else if GlideCursor.requestsHome(body) {
                    issue = checking ? .safetyCheck : .inputUnavailable
                    guard !checking, let device, model.session?.id == device.id, model.inputReady,
                          frameTime > lastAction,
                          Date().timeIntervalSince(frameTime) < 1.5, model.latestFrame.map(valid) == true
                    else { throw GlideError("无法返回主屏幕。") }
                    issue = .deliveryFailed
                    actionInFlight = true
                    defer { actionInFlight = false }
                    try await device.command(.buttonTap(.home))
                    try Task.checkCancellation()
                    inputs += 1
                    lastAction = Date()
                    navigated = true
                    shareAfter = lastAction
                    frameTime = .distantPast
                    cursor = GlideCursor(width:cursor.width,height:cursor.height)
                } else if let action = try cursor.decode(body,onClickRejected:{ reason in
                    SupportTrace.log(.touch,"点击参数未通过本机检查",.warning,[.command:serial],tags:[reason])
                }) {
                    issue = checking ? .safetyCheck : .inputUnavailable
                    guard !checking, let device, frameTime > lastAction,
                          GlideControlState.captureIsFresh(frameTime,now:Date()) else { throw GlideError("无法输入。") }
                    if case let .tap(x,y) = action { tapped = true; tapPoint = CGPoint(x:x,y:y) }
                    issue = .deliveryFailed
                    if case let .swipe(x,y,endX,endY,_) = action {
                        navigated = true
                        if kind == "computer.scroll" {
                            let distance = abs(endY-y)
                            if abs(endX-x) > distance { scrollStep = .horizontal }
                            else if distance < 0.15 { scrollStep = endY < y ? .fineDown : .fineUp }
                            else if distance < 0.4 { scrollStep = endY < y ? .normalDown : .normalUp }
                            else { scrollStep = endY < y ? .largeDown : .largeUp }
                        }
                        verticalScroll = kind != "computer.hotkey" && abs(endY-y) > abs(endX-x)
                    }
                    // Keep partial gestures and text out of the next actionable view.
                    actionInFlight = true
                    defer { actionInFlight = false }
                    let contextIsValid = { @MainActor in
                        self.transition == current && self.streaming && self.leftApp && model.backgrounded && model.inputReady &&
                        // Publication is frozen until delivery completes. Validate the
                        // latest capture, including orientation and input revision.
                        model.session?.id == device.id && model.latestFrame.map(self.valid) == true
                     }
                    deliveryStarted = true
                    SupportTrace.log(.touch,"进入输入传递阶段",.info,[.command:serial,
                        .elapsedMs:SupportTrace.since(began),.ready:contextIsValid() ? 1 : 0],tags:[actionKind])
                    if case let .typeText(text) = action, LiveText.needsPaste(text) {
                        guard contextIsValid() else { throw GlideError("屏幕画面已变化。") }
                        try await PairedLauncher.withStagedText(text) {
                            guard contextIsValid() else { throw GlideError("屏幕画面已变化。") }
                            try await KeyRelease.send {
                                try await device.command(.keyTap(.character("v"), modifiers: [.command]))
                            }
                        }
                    } else {
                        try await PhoneInputDelivery.deliver(action,settleVertical:kind != "computer.hotkey",acknowledgesKeyRelease:true,contextIsValid:contextIsValid,send:{ event in
                            let command = try geometry.command(for:event)
                            if case .tap = event {
                                SupportTrace.log(.touch,"调用设备触控接口",.info,[.command:serial,.elapsedMs:SupportTrace.since(began)])
                            }
                            if case .character = event {
                                try await KeyRelease.send { try await device.command(command) }
                            } else {
                                try await device.command(command)
                            }
                            if case .tap = event {
                                SupportTrace.log(.touch,"设备触控接口已返回",.info,[.command:serial,.elapsedMs:SupportTrace.since(began)])
                            }
                        })
                    }
                    try Task.checkCancellation()
                    inputs += 1; lastAction = Date()
                }
                try Task.checkCancellation()
                if inputs > before {
                    SupportTrace.log(.touch,"输入传递完成，尚未确认画面",.info,[.command:serial,.elapsedMs:SupportTrace.since(began)],tags:[actionKind])
                }
                if inputs > before && streaming {
                    if note?.kind == .help || note?.kind == .done { display(nil) }
                }
                if (navigated || tapped) && streaming {
                    if note == nil {
                        display(SessionNote(.progress,verticalScroll ? "正在滚动…" : "正在检查屏幕…"))
                    }
                    let sentAt = lastAction
                    confirmedAction = nil
                    traceCaptureWait = 0
                    let handoff = launch != nil || GlideCursor.requestsHome(body)
                    let motion: ScreenConfirmation.Kind = verticalScroll || scrollStep != nil ? .scroll : .navigation
                    confirmation = ScreenConfirmation(before:reference,kind:tapped ? .tap : (handoff ? .launch : motion))
                    feedback.began(at:lastAction,tap:tapped,target:tapPoint)
                    if navigated { cursor = GlideCursor(width:cursor.width,height:cursor.height) }
                    // Wait for a post-input image before acknowledging a tap or lift. If
                    // capture stalls, retain the guard against stale input.
                    let timeout = ContinuousClock.now.advanced(by:.milliseconds(2600))
                    try await frameGate.wait(until:timeout) {
                        feedback.pending != nil && streaming
                    }
                    // Slow captures may not have produced a comparable pair yet.
                    // Allow one bounded recovery for any input, waking on publication.
                    if feedback.pending == sentAt, streaming, confirmation?.needsRecovery == true {
                        SupportTrace.log(.capture,"首次画面确认超时，延长等待",.warning,[.command:serial,.limitMs:2600,.skipped:traceCaptureWait])
                        try await frameGate.wait(until:timeout.advanced(by:.milliseconds(2600))) {
                            feedback.pending == sentAt && streaming
                        }
                    }
                    if feedback.pending != nil && streaming {
                        let unchanged = confirmation?.unchanged == true
                        SupportTrace.log(.capture,"未确认画面变化",.warning,[.command:serial,.unchanged:unchanged ? 1 : 0,.skipped:traceCaptureWait,.elapsedMs:SupportTrace.since(began)])
                        if !unchanged { diagnostics.navigationTimeout() }
                        // Do not certify a no-op or replay it. Require a new observation
                        // before accepting any further input, including queued commands.
                        confirmation = nil
                        feedback.published(at:ProcessInfo.processInfo.systemUptime)
                        inputSince = .infinity
                        shareAfter = Date()
                        frameTime = .distantPast
                        issue = unchanged ? .noVisibleChange : .frameTimeout
                        throw GlideError("输入后屏幕没有明显变化。")
                    }
                    guard confirmedAction == sentAt, streaming else {
                        issue = .screenChanged
                        throw GlideError("画面观察已中断。")
                    }
                    // Delivery alone does not prove the previous problem cleared.
                    lastHelp = nil
                    recovery = ScreenRecovery()
                    screenDelay = Date().timeIntervalSince(sentAt)
                    SupportTrace.log(.capture,"操作后画面确认通过",.info,[.command:serial,.skipped:traceCaptureWait,.elapsedMs:SupportTrace.ms(screenDelay ?? 0)])
                }
                let outcome: GlideReport.Result = unconfirmed ? .deliveryFailed : (inputs > before ? .accepted : .processed)
                SupportTrace.log(.command,"指令处理完成",unconfirmed ? .warning : .info,
                    [.command:serial,.elapsedMs:SupportTrace.since(began),.sent:inputs > before ? 1 : 0,
                     .confirmed:screenDelay == nil ? 0 : 1],tags:[actionKind,outcome])
                diagnostics.record(actionKind,outcome,since:began,arrival:arrival,scroll:scrollStep,
                                   link:linkPath,pickupMs:pickupMs,serviceMs:serviceMs)
                if let screenDelay {
                    if tapped { diagnostics.tapFrame(delay:screenDelay) }
                    else { diagnostics.navigationFrame(delay:screenDelay) }
                }
                if outcome == .accepted { callRecovery.actionSucceeded() }
                if outcome == .accepted && !recordedFirstPhoneAction {
                    recordedFirstPhoneAction = true
                }
            } catch {
                try Task.checkCancellation()
                if actionKind == .click, issue == .invalidAction, cursor.dragStart != nil {
                    SupportTrace.log(.touch,"连续手势尚未结束，无法单击",.warning,[.command:serial])
                }
                cancelContact()
                if let delivery = error as? PhoneInputDelivery.Failure {
                    switch delivery {
                    case .contextChanged: issue = .contextChanged
                    case .invalidAction: issue = .invalidAction
                    }
                }
                if SupportTrace.enabled {
                    var fields = traceState(model,serial:serial,arrival:arrival,kind:kind)
                    fields[.permitted] = launch != nil || GlideCursor.permitsCommand(body,outsideApp:leftApp) ? 1 : 0
                    fields[.attempt] = deliveryStarted ? 1 : 0
                    fields[.sent] = inputs > before ? 1 : 0
                    fields[.elapsedMs] = SupportTrace.since(began)
                    SupportTrace.log(.command,"指令未完成",.warning,fields,tags:[actionKind,issue])
                    if issue == .deliveryFailed { SupportTrace.failure(.touch,"输入传递异常",error,command:serial) }
                }
                diagnostics.record(actionKind,issue,since:began,arrival:arrival,scroll:scrollStep,link:linkPath,pickupMs:pickupMs,serviceMs:serviceMs)
                if streaming && arrival >= acceptingNotesSince && !checking {
                    switch issue {
                    case .unsupported,
                         .invalidAction where actionKind != .click:
                        if launch == nil { display(SessionNote(.help,"我无法在这台 iPhone 上执行此操作。")) }
                    case .invalidAction, .inputUnavailable, .frameTimeout, .screenChanged, .noVisibleChange,
                         .deliveryFailed where launch == nil:
                        if note?.kind == .progress { display(nil) }
                        if recovery.missed(at:ProcessInfo.processInfo.systemUptime) {
                            display(SessionNote(.help,"请先在手机上核对最后一次操作，再继续。"))
                        }
                    default: break
                    }
                }
                // Keep stale commands blocked. Use the previously accepted
                // failure receipt without replaying input on a changed screen.
                if issue != .oldView { failedInputs += 1 }
                receipt["status"] = "failed"
                receipt["code"] = "execution_failed"
            }
            receipt["timestamp"] = Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)
            receipts[id] = receipt; replies?.append(receipt)
        }
    }
}
