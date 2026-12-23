// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

// Keep timings, app build and fixed categories only. No command payloads or message text.
struct GlideReport: Codable, Sendable {
    enum End: String, Codable {
        case stopped, setupInterrupted, connectionFailed, phoneDisconnected, channelClosed
        case serviceEnded, serviceError, confirmation, safetyBlocked, hangup, invalidEvent, replyFailed
    }
    // Keep service errors local and avoid storing raw payloads or identifiers.
    enum ServiceCode: String {
        case invalid_event, invalid_request_error, invalid_session, client_upgrade_required
        case server_error, internal_error, rate_limit_exceeded, rate_limit_error, insufficient_quota
        case usage_limit_reached, session_expired, session_timeout, authentication_error, invalid_parameter
        case unclassified

        func message(afterAction: Bool) -> String {
            let reason: String
            switch self {
            case .rate_limit_exceeded, .rate_limit_error:
                reason = "ChatGPT 正在限制本次会话的请求频率。"
            case .usage_limit_reached, .insufficient_quota:
                reason = "ChatGPT 提示用量已达上限。"
            default:
                return "服务返回错误。请先检查上一步操作再重新开始。"
            }
            return reason + (afterAction ? "请先核对最后一次操作，稍后再试。" : "请稍后重试。")
        }
    }
    enum Kind: String, Codable {
        case launch, shortcut, home, move, click, drag, hold, scroll, hotkey, press, text, release
        case wait, sleep, inspect, confirm, hangup, feedback, unknown
        init(command: String?) {
            guard let command, command.hasPrefix("computer.") else { self = .unknown; return }
            self = Kind(rawValue:String(command.dropFirst(9))) ?? .unknown
        }
    }
    enum Result: String, Codable {
        case accepted, processed, ended, paused, oldView, frameTimeout, noVisibleChange, screenChanged, safetyCheck
        case controlChanged, unreadable
        case inputUnavailable, invalidAction, unsupported, deliveryFailed, contextChanged
    }
    enum LinkPath: String, Codable {
        var blocksRepeat: Bool { self == .serviceUnavailable || self == .launchRejected || self == .appNotMatched }
        var needsVerification: Bool { self == .launchTimeout || self == .launchExpired || self == .launchRejected }
        case alarmShortcut
        case paired, serviceUnavailable, launchRejected, launchTimeout, launchExpired, appNotMatched
        case foreground, background, foregroundUnknown, backgroundUnknown
        case foregroundUniversal, backgroundUniversal
        var label: String {
            switch self {
            case .alarmShortcut: "闹钟快捷指令"
            case .paired: "已接受通过配对启动应用的请求"
            case .serviceUnavailable: "应用服务不可用"
            case .launchRejected: "应用服务拒绝启动或未能确认启动"
            case .launchTimeout: "应用服务超时"
            case .launchExpired: "启动请求已过期"
            case .appNotMatched: "未找到唯一匹配的已安装应用"
            case .foreground: "前台 · 已注册链接"
            case .background: "后台 · 已注册链接"
            case .foregroundUnknown: "前台 · 未识别的链接"
            case .backgroundUnknown: "后台 · 未识别的链接"
            case .foregroundUniversal: "前台 · 改用通用链接"
            case .backgroundUniversal: "后台 · 改用通用链接"
            }
        }
    }
    enum Scroll: String, Codable { case fineUp, fineDown, normalUp, normalDown, largeUp, largeDown, horizontal }
    enum Notice: String, Codable { case help, progress, done, reply, cleared }
    struct Action: Codable {
        let atMs: Int
        let durationMs: Int
        let kind: Kind
        let result: Result
        var scroll: Scroll?
        var notice: Notice?
        var islandRequested: Bool?
        var screenMs: Int?
        var queueMs: Int?
        var batch: Int?
        var timedOut: Bool?
        var link: LinkPath?
        var pickupMs: Int?
        var serviceMs: Int?
    }
    // Never persist event identifiers, free-form messages or server payloads.
    var serviceCode: String?
    var serviceErrorCount: Int?
    var errorReferencesLastReply: Bool?
    var errorAfterReplyMs: Int?
    var errorQueueMs: Int?
    var startedAt: Date?
    var build: String?
    var usageChange: [AccountUsage.Change]?
    struct Performance: Codable {
        var rendered = 0, skipped = 0, renderMs = 0
        var batches = 0, frameWaitMs = 0, commandMs = 0, sleepMs = 0
        var inputFrames: Int?
        var deliveredFrames: Int?
        var microphoneSignal: Bool?
        var inputMuted: Bool?
        var builtInInput: Bool?
        var recordingOnlySignal: Bool?
        var inputStatus: Int32?
        var audioPackets: Int?
        var videoPackets: Int?
        var audioSampleMs: Int?
        var signalDetected: Bool?
        var audioRestarts: Int?
        var tapFrames: Int?
        var tapDelayMs: Int?
        var movingFrames: Int?
        var settleLimitHits: Int?
        var navigationFrames: Int?
        var navigationDelayMs: Int?
        var navigationTimeouts: Int?
        var firstInputMs: Int?
        var lastInputMs: Int?
        var inputSpanMs: Int? {
            guard let firstInputMs, let lastInputMs, lastInputMs > firstInputMs else { return nil }
            return lastInputMs - firstInputMs
        }
    }
    var performance: Performance?
    var end: End?
    var durationMs = 0, sharingMs = 0, frames = 0, maxFrameAgeMs = 0
    var connectionMs: Int?
    var phoneSetupMs: Int?
    var firstSoundMs: Int?
    var frameAgeTotalMs = 0, interruptions = 0, pauses = 0, stalls = 0
    var accepted = 0, declined = 0, omitted = 0
    var actions = [Action]()
    var fps: Double { sharingMs > 0 ? Double(frames)*1000/Double(sharingMs) : 0 }
    var meanFrameAgeMs: Int { frames > 0 ? frameAgeTotalMs/frames : 0 }
}

@MainActor final class GlideDiagnostics {
    private let file: URL
    private let store = DiagnosticsStore()
    private var usageTask: Task<Void,Never>?
    private var baseline: AccountUsage?

    func waitForUsage() async { await usageTask?.value }

    func measureStart(_ meter: Task<AccountUsage?,Never>) {
        usageTask?.cancel()
        baseline = nil
        usageTask = Task {
            let snapshot = await meter.value
            guard !Task.isCancelled, report.connectionMs == nil else { return }
            baseline = snapshot
        }
    }

    func measureEnd(_ account: GlideAccount) {
        usageTask?.cancel()
        guard let baseline else { return }
        usageTask = Task {
            do { try await Task.sleep(for:.seconds(2)) } catch { return }
            guard let after = await account.usage(), !Task.isCancelled else { return }
            report.usageChange = after.changes(since:baseline)
            persistSync(report)
        }
    }
    private var lastReply: (id: String, sent: Double)?
    func sentReply(id: String, at time: Double) {
        lastReply = (id,time)
    }
    var lastServiceCode: GlideReport.ServiceCode {
        report.serviceCode.flatMap(GlideReport.ServiceCode.init(rawValue:)) ?? .unclassified
    }

    func terminalServiceCode(for end: GlideReport.End) -> GlideReport.ServiceCode? {
        end == .serviceError ? lastServiceCode : nil
    }

    func serviceError(_ event: [String:Any], arrival: Double) {
        report.serviceErrorCount = (report.serviceErrorCount ?? 0) + 1
        report.errorReferencesLastReply = nil
        report.errorAfterReplyMs = nil
        let detail = event["error"] as? [String:Any]
        let candidates = [detail?["code"],event["code"],detail?["type"],event["error"]]
        let code = candidates.compactMap { ($0 as? String).flatMap(GlideReport.ServiceCode.init(rawValue:)) }.first
        report.serviceCode = (code ?? .unclassified).rawValue
        report.errorQueueMs = max(0,Int((ProcessInfo.processInfo.systemUptime-arrival)*1000))
        if let lastReply {
            report.errorAfterReplyMs = Int((arrival-lastReply.sent)*1000)
            if let ref = (detail?["event_id"] ?? event["client_event_id"]) as? String {
                report.errorReferencesLastReply = ref == lastReply.id
            }
        }
    }
    private var report = GlideReport()
    private var origin = 0.0, lastWrite = 0.0
    private var sharingSince: Int?
    private var stalled = false
    private var elapsed: Int { Int((ProcessInfo.processInfo.systemUptime-origin)*1000) }

    init(directory: URL = URL.applicationSupportDirectory.appending(path:"Glide")) {
        file = directory.appending(path:"last-run.json")
    }
    func load() -> GlideReport? {
        store.drain()
        guard let data = try? Data(contentsOf:file) else { return nil }
        return try? JSONDecoder().decode(GlideReport.self,from:data)
    }
    private var archives: [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at:file.deletingLastPathComponent(),
            includingPropertiesForKeys:nil)) ?? []
        return urls.filter { $0.lastPathComponent.hasPrefix("session-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    func history() -> [GlideReport] {
        store.drain()
        return ([file] + archives).prefix(20).compactMap { url in
            guard let data = try? Data(contentsOf:url),
                  var record = try? JSONDecoder().decode(GlideReport.self,from:data) else { return nil }
            if record.startedAt == nil {
                record.startedAt = try? url.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
            }
            return record
        }
    }
    private func archiveLast() {
        store.drain()
        let fs = FileManager.default
        guard fs.fileExists(atPath:file.path) else { return }
        let next = (archives.first.flatMap { Int($0.deletingPathExtension().lastPathComponent.dropFirst(8)) } ?? 0) + 1
        let path = file.deletingLastPathComponent().appending(path:String(format:"session-%012ld.json",next))
        do {
            try fs.copyItem(at:file,to:path)
            for older in archives.dropFirst(19) { try fs.removeItem(at:older) }
        } catch { print("无法归档上一次运行记录。") }
    }
    func delete() throws {
        usageTask?.cancel()
        let items = archives + [file]
        try store.clearSync {
            for item in items where FileManager.default.fileExists(atPath:item.path) {
                try FileManager.default.removeItem(at:item)
            }
        }
    }
    func start(at uptime: Double, tappedAt: Double? = nil) {
        usageTask?.cancel()
        archiveLast()
        lastReply = nil
        origin = uptime
        report = GlideReport()
        report.startedAt = Date()
        report.build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String
        report.performance = .init()
        report.performance?.movingFrames = 0
        report.performance?.settleLimitHits = 0
        report.performance?.tapFrames = 0
        report.performance?.tapDelayMs = 0
        if let tappedAt { report.phoneSetupMs = max(0,Int((uptime-tappedAt)*1000)) }
        sharingSince = nil
        stalled = false
        lastWrite = ProcessInfo.processInfo.systemUptime
        persistSync(report)
    }
    func connected() { report.connectionMs = elapsed }
    func firstSound() {
        if report.firstSoundMs == nil, let setup = report.phoneSetupMs {
            report.firstSoundMs = setup + elapsed
        }
    }
    func interruption() { report.interruptions += 1; save() }
    func sharing(_ on: Bool) {
        if on { sharingSince = elapsed }
        else if let start = sharingSince {
            report.sharingMs += elapsed-start
            sharingSince = nil
            report.pauses += 1
            save()
        }
    }
    func tick(unavailable: Bool) {
        if unavailable && !stalled && sharingSince != nil { report.stalls += 1 }
        stalled = unavailable
        if ProcessInfo.processInfo.systemUptime-lastWrite >= 5 { save() }
    }
    func route(muted: Bool, builtIn: Bool, recordingOnly: Bool, signal: Bool) {
        if report.performance?.inputMuted != true { report.performance?.inputMuted = muted }
        report.performance?.builtInInput = builtIn
        if recordingOnly && report.performance?.recordingOnlySignal != true {
            report.performance?.recordingOnlySignal = signal
        }
    }
    func input(frames: Int, forwarded: Int, signal: Bool, status: Int32) {
        let prior = report.performance?.inputFrames ?? 0
        let sent = report.performance?.deliveredFrames ?? 0
        report.performance?.inputFrames = max(prior,frames)
        report.performance?.deliveredFrames = max(sent,forwarded)
        if report.performance?.microphoneSignal != true { report.performance?.microphoneSignal = signal }
        if status != 0 { report.performance?.inputStatus = status }
    }
    func media(audio: Int, video: Int, seconds: Double?, energy: Double?) {
        report.performance?.audioPackets = audio
        report.performance?.videoPackets = video
        if let seconds, seconds.isFinite && (0...86400).contains(seconds) {
            report.performance?.audioSampleMs = Int(seconds*1000)
        }
        if let energy, energy.isFinite, report.performance?.signalDetected != true {
            report.performance?.signalDetected = energy > 0
        }
    }
    func restartedAudio() {
        let count = report.performance?.audioRestarts ?? 0
        report.performance?.audioRestarts = count + 1
    }
    private func markScreen(delay: TimeInterval) {
        guard let index = report.actions.lastIndex(where:{ $0.result == .accepted || $0.link?.needsVerification == true }) else { return }
        report.actions[index].screenMs = Int(max(0,delay)*1000)
    }
    func tapFrame(delay: TimeInterval) {
        markScreen(delay:delay)
        report.performance?.tapFrames? += 1
        report.performance?.tapDelayMs? += Int(delay*1000)
    }
    func render(since start: Double, skipped: Bool, moving: Bool = false, settleLimit: Bool = false) {
        if settleLimit { report.performance?.settleLimitHits? += 1 }
        if moving { report.performance?.movingFrames? += 1 }
        report.performance?.rendered += 1
        report.performance?.renderMs += Int((ProcessInfo.processInfo.systemUptime-start)*1000)
        if skipped && !moving { report.performance?.skipped += 1 }
    }
    func navigationFrame(delay:TimeInterval) {
        markScreen(delay:delay)
        guard var perf = report.performance else { return }
        perf.navigationFrames = (perf.navigationFrames ?? 0)+1
        perf.navigationDelayMs = (perf.navigationDelayMs ?? 0)+Int(max(0,delay)*1000)
        report.performance = perf
    }
    func navigationTimeout() {
        let count = report.performance?.navigationTimeouts ?? 0
        report.performance?.navigationTimeouts = count+1
    }
    func batch() { report.performance?.batches += 1 }
    func frameWait(since start: Double) {
        report.performance?.frameWaitMs += Int((ProcessInfo.processInfo.systemUptime-start)*1000)
    }
    func frame(age: TimeInterval) {
        let ms = Int(max(0,age)*1000)
        report.frames += 1
        report.frameAgeTotalMs += ms
        report.maxFrameAgeMs = max(ms,report.maxFrameAgeMs)
    }
    func record(_ kind: GlideReport.Kind, _ result: GlideReport.Result, since start: Double, arrival: Double? = nil, scroll: GlideReport.Scroll? = nil, notice: GlideReport.Notice? = nil, islandRequested: Bool? = nil, link: GlideReport.LinkPath? = nil, pickupMs: Int? = nil, serviceMs: Int? = nil) {
        let at = Int((start-origin)*1000)
        let end = elapsed
        report.performance?.commandMs += end-at
        if (kind == .sleep || kind == .wait) && result == .processed {
            report.performance?.sleepMs += end-at
        }
        switch result {
        case .accepted:
            report.accepted += 1
            if report.performance?.firstInputMs == nil { report.performance?.firstInputMs = at }
            report.performance?.lastInputMs = end
        case .processed, .ended: break
        default: report.declined += 1
        }
        if report.actions.count >= 512 { report.actions.removeFirst(); report.omitted += 1 }
        report.actions.append(.init(atMs:at,durationMs:end-at,kind:kind,result:result,
                                    scroll:scroll,notice:notice,islandRequested:islandRequested,queueMs:arrival.map { max(0,Int((start-$0)*1000)) },
                                    batch:report.performance?.batches,timedOut:result == .frameTimeout ? true : nil,link:link,pickupMs:pickupMs,serviceMs:serviceMs))
    }
    func finish(_ reason: GlideReport.End) {
        report.end = reason
        report.durationMs = elapsed
        if let start = sharingSince { report.sharingMs += report.durationMs-start }
        sharingSince = nil
        persistSync(report)
    }
    private func save() {
        lastWrite = ProcessInfo.processInfo.systemUptime
        var snapshot = report
        snapshot.durationMs = elapsed
        if let start = sharingSince { snapshot.sharingMs += snapshot.durationMs-start }
        // Keep periodic checkpoints off the main actor so live replies and waveform updates never stall on flash I/O.
        store.saveAsync(snapshot,to:file)
    }
    private func persistSync(_ snapshot: GlideReport) {
        store.saveSync(snapshot,to:file)
    }
}

private final class DiagnosticsStore: @unchecked Sendable {
    private let queue = DispatchQueue(label:"skydive.diagnostics.store",qos:.utility)
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var directoryPrepared = false

    func saveAsync(_ snapshot: GlideReport, to file: URL) {
        let ticket: UInt64 = lock.withLock {
            generation &+= 1
            return generation
        }
        queue.async {
            let latest = self.lock.withLock { self.generation }
            guard ticket == latest else { return }
            self.writeOnQueue(snapshot,to:file)
        }
    }

    func saveSync(_ snapshot: GlideReport, to file: URL) {
        lock.withLock { generation &+= 1 }
        queue.sync {
            self.writeOnQueue(snapshot,to:file)
        }
    }

    func clearSync(_ body: @Sendable () throws -> Void) throws {
        lock.withLock { generation &+= 1 }
        try queue.sync {
            self.directoryPrepared = false
            try body()
        }
    }

    func drain() {
        queue.sync {}
    }

    private func writeOnQueue(_ snapshot: GlideReport, to file: URL) {
        do {
            if !directoryPrepared {
                var directory = file.deletingLastPathComponent()
                try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                var attributes = URLResourceValues()
                attributes.isExcludedFromBackup = true
                try directory.setResourceValues(attributes)
                directoryPrepared = true
            }
            let data = try JSONEncoder().encode(snapshot)
            #if os(iOS)
            try data.write(to:file,options:[.atomic,.completeFileProtection])
            #else
            try data.write(to:file,options:.atomic)
            #endif
        } catch {
            directoryPrepared = false
            // A storage failure must never interrupt phone control.
            print("无法将诊断信息保存到本机。")
        }
    }
}

// Present localized labels without changing any stored Codable value.
extension GlideReport.End {
    var displayName: String {
        switch self {
        case .stopped: "用户已停止"
        case .setupInterrupted: "设置中断"
        case .connectionFailed: "连接失败"
        case .phoneDisconnected: "手机已断开"
        case .channelClosed: "通道已关闭"
        case .serviceEnded: "服务已结束"
        case .serviceError: "服务出错"
        case .confirmation: "等待确认"
        case .safetyBlocked: "安全检查已拦截"
        case .hangup: "通话已结束"
        case .invalidEvent: "事件无效"
        case .replyFailed: "回复失败"
        }
    }
}

extension GlideReport.Kind {
    var displayName: String {
        switch self {
        case .launch: "启动应用"
        case .shortcut: "快捷指令"
        case .home: "主屏幕"
        case .move: "移动"
        case .click: "轻点"
        case .drag: "拖动"
        case .hold: "长按"
        case .scroll: "滚动"
        case .hotkey: "快捷键"
        case .press: "按键"
        case .text: "输入文字"
        case .release: "松开"
        case .wait: "等待"
        case .sleep: "暂停等待"
        case .inspect: "检查"
        case .confirm: "确认"
        case .hangup: "挂断"
        case .feedback: "反馈"
        case .unknown: "未知操作"
        }
    }
}

extension GlideReport.Result {
    var displayName: String {
        switch self {
        case .accepted: "已接受"
        case .processed: "已处理"
        case .ended: "已结束"
        case .paused: "已暂停"
        case .oldView: "画面已过期"
        case .frameTimeout: "等待画面超时"
        case .noVisibleChange: "无明显变化"
        case .screenChanged: "画面已变化"
        case .safetyCheck: "安全检查"
        case .controlChanged: "控制状态已变化"
        case .unreadable: "无法读取"
        case .inputUnavailable: "输入不可用"
        case .invalidAction: "操作无效"
        case .unsupported: "不支持"
        case .deliveryFailed: "发送失败"
        case .contextChanged: "操作环境已变化"
        }
    }
}

extension GlideReport.Scroll {
    var displayName: String {
        switch self {
        case .fineUp: "小幅向上"
        case .fineDown: "小幅向下"
        case .normalUp: "向上"
        case .normalDown: "向下"
        case .largeUp: "大幅向上"
        case .largeDown: "大幅向下"
        case .horizontal: "水平滚动"
        }
    }
}

extension GlideReport.Notice {
    var displayName: String {
        switch self {
        case .help: "请求协助"
        case .progress: "进度"
        case .done: "已完成"
        case .reply: "回复"
        case .cleared: "已清除"
        }
    }
}
