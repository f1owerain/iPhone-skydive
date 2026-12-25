// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

// Only explicitly opted-in, finite enums can supply diagnostic labels.
// No API accepts a dynamic message, payload, file, target, URL or screenshot.
protocol TraceLabel { var rawValue: String { get } }

enum TraceArea: String, Codable, Sendable, CaseIterable {
    case app = "应用", network = "网络", account = "登录与权限", vpn = "小火箭"
    case setup = "设备设置", pairing = "配对", link = "连接", session = "会话"
    case capture = "屏幕采集", command = "指令", touch = "触控", receipt = "回执"
    case reply = "回复", voice = "朗读", audio = "麦克风", alert = "通知", marker = "问题标记"
}

enum TraceLevel: String, Codable, Sendable {
    case info = "记录", warning = "注意", error = "异常", mark = "标记", begin = "开始", end = "结束"
}

// Numeric values only. No coordinates, user/device IDs, message IDs, key presses or audio.
enum TraceMetric: String, Sendable {
    case ipv4Attempts, ipv6Attempts, distinctAddresses
    case settingsOffered, rePairOffered, advertisedAddresses, localAddresses, alternateAddress
    case elapsedMs, queueMs, ageMs, limitMs, intervalMs, sinceInputMs, sinceCommandMs, repeats
    case pickupMs, serviceMs, command, batchCount, ordinal, count, attempt, http, networkError, audioError, errorCode
    case major, minor, patch, build, schema, lowPower, thermal, active, wasActive, protectedData
    case wifi, cellular, wired, expensive, constrained, reachable, confirmed, reused, connected
    case signedIn, denied, paired, manual, fromShortcut, ready, streaming, paused, outside, background
    case state, kind, safetyCheck, hasDevice, sameDevice, inputReady, fresh, sameView, geometry, usable
    case permitted, publishedFresh, revisionMatches, frameAfterInput, orderOK, arrivalOK, pending, recovery, unchanged
    case sent, acknowledged, changed, frames, skipped, videoPackets, audioPackets, inputFrames
    case forwarded, muted, signal, audioReady, audioRestarts, interruptions, stalls, accepted, declined
    case server, chinese, latin, help, waiting, repeated, playing, speakerMuted, enabled, supported
    case localeFallback, shortened, notified, island, available, cancelled, dropped
}

struct TraceRow: Codable, Sendable {
    let time: Date
    let launch: String       // random per process, never used for network calls
    let session: Int
    let seq: Int
    let elapsedMs: Int
    let area: TraceArea
    let level: TraceLevel
    let event: String
    let labels: [String]?
    let metrics: [String:Int]?
}

enum TraceRange: String, CaseIterable, Sendable {
    case recent = "最近 30 分钟", marker = "最近标记前后 10 分钟", day = "最近 24 小时", all = "全部保留记录"
}

struct TraceSnapshot: Sendable {
    let rows: [TraceRow]
    let bytes: Int
    let files: Int
    let lastMark: Date?
    let writeErrors: Int
    let lost: Int
}

enum TraceExportError: Error { case empty, noMarker, unavailable }

final class SupportTrace: @unchecked Sendable {
    static let shared = SupportTrace()
    static let maxBytes = 100_000_000
    static let retention: TimeInterval = 7 * 86_400
    private static let preference = "skydive.privateDiagnostics.v1.enabled"
    static var enabled: Bool { shared.lock.withLock { shared.on } }
    static var now: Double { ProcessInfo.processInfo.systemUptime }
    static func ms(_ seconds: Double) -> Int {
        guard seconds.isFinite else { return -1 }
        return Int((min(864_000, max(0, seconds)) * 1000).rounded())
    }
    static func since(_ start: Double) -> Int { ms(now - start) }

    static func log(_ area: TraceArea, _ event: StaticString, _ level: TraceLevel = .info,
                    _ values: [TraceMetric:Int] = [:], tags: [any TraceLabel] = []) {
        shared.record(area, event, level, values, tags: tags)
    }
    // Never copy localizedDescription, NSError.userInfo or arbitrary domains.
    static func failure(_ area: TraceArea, _ site: StaticString, _ error: Error, command: Int? = nil) {
        let ns = error as NSError
        let cancelled = error is CancellationError || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
        var fields: [TraceMetric:Int] = [.cancelled: cancelled ? 1 : 0]
        if let command { fields[.command] = command }
        if ns.domain == NSURLErrorDomain { fields[.networkError] = ns.code }
        if ns.domain == NSOSStatusErrorDomain { fields[.audioError] = ns.code }
        if ns.domain == NSPOSIXErrorDomain || ns.domain == NSCocoaErrorDomain { fields[.errorCode] = ns.code }
        log(area, site, cancelled ? .info : .error, fields)
    }

    // lock protects admission and queue depth only. File access and mutable file state
    // are confined to io. Even bursts of events cannot build up an unbounded queue.
    private let lock = NSLock()
    private var on: Bool
    private var pending = 0
    private var dropped = 0
    private let io = DispatchQueue(label: "skydive.support.local", qos: .utility)
    private let dir: URL
    private let exports: URL
    private let limit: Int
    private let segmentSize: Int
    private let retentionSeconds: Double
    private let defaults: UserDefaults?
    private let launch = String(UUID().uuidString.prefix(8))
    private let started = SupportTrace.now
    private var index = 0
    private var session = 0
    private var sessionCount = 0
    private var losses = 0
    private var errors = 0
    private var lastMark: Date?
    private var markIndexReady = false
    private var handle: FileHandle?
    private var loaded = false
    private var total = 0
    private var nextPrune = Date.distantPast
    private struct Segment {
        let url: URL
        let created: Date
        var size: Int
    }
    private var segments = [Segment]()
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .millisecondsSince1970
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return enc
    }()
    private let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .millisecondsSince1970
        return dec
    }()

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "SkydiveTrace-v1"),
         exportDirectory: URL = URL.cachesDirectory.appending(path: "SkydiveTraceExports-v1"),
         limit: Int = SupportTrace.maxBytes, retention: Double = SupportTrace.retention,
         segmentSize: Int = 512_000, preferences: UserDefaults? = .standard) {
        dir = directory
        exports = exportDirectory
        self.limit = limit
        self.segmentSize = min(limit, segmentSize)
        self.retentionSeconds = retention
        defaults = preferences
        on = preferences?.object(forKey: Self.preference) as? Bool ?? true
        io.async {
            do {
                try self.discardExports()
                try self.prepare()
                try self.trim(at: Date(), adding: 0)
            } catch { self.didFail() }
        }
    }

    func setEnabled(_ value: Bool) {
        lock.withLock {
            on = value
            if !value {
                dropped = 0
                io.async { self.close(); self.session = 0 }
            }
        }
        defaults?.set(value, forKey: Self.preference)
        if value { record(.app, "已开启诊断日志") }
    }

    func record(_ area: TraceArea, _ event: StaticString, _ level: TraceLevel = .info,
                _ fields: [TraceMetric:Int] = [:], tags: [any TraceLabel] = [],
                at date: Date = Date()) {
        let instant = Self.since(started)
        let labels = tags.map(\.rawValue)
        let title = String(describing: event)
        lock.withLock {
            guard on else { return }
            guard pending < 2048 || (level != .info && pending < 2112) else { dropped += 1; return }
            pending += 1
            let missed = dropped
            dropped = 0
            io.async {
                defer { self.lock.withLock { self.pending -= 1 } }
                do {
                    var info = Dictionary(uniqueKeysWithValues:fields.map { ($0.key.rawValue,$0.value) })
                    if missed > 0 { info["dropped"] = missed }
                    if area == .session && level == .begin { self.sessionCount += 1; self.session = self.sessionCount }
                    self.losses += missed
                    self.index += 1
                    let row = TraceRow(time:date, launch:self.launch, session:self.session, seq:self.index,
                        elapsedMs:instant, area:area, level:level, event:title,
                        labels:labels.isEmpty ? nil : labels, metrics:info.isEmpty ? nil : info)
                    if area == .session && level == .end { self.session = 0 }
                    try self.append(row)
                    if level == .mark { self.lastMark = date; self.markIndexReady = true }
                } catch { self.didFail() }
            }
        }
    }

    private func makeDirectory(_ url: URL) throws {
        var folder = url
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories:true)
        #if os(iOS)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        try FileManager.default.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],
                                              ofItemAtPath:folder.path)
        #endif
    }

    private func createFile(_ url: URL) throws {
        #if os(iOS)
        try Data().write(to:url,options:[.withoutOverwriting,.completeFileProtectionUntilFirstUserAuthentication])
        #else
        try Data().write(to:url,options:.withoutOverwriting)
        #endif
    }

    private func close() {
        try? handle?.close()
        handle = nil
    }
    private func didFail() {
        errors += 1
        close()
        loaded = false
    }

    private func prepare() throws {
        guard !loaded else { return }
        try makeDirectory(dir)
        let files = try FileManager.default.contentsOfDirectory(at:dir,
            includingPropertiesForKeys:[.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        var found = [Segment]()
        for file in files where file.pathExtension == "jsonl" {
            let attrs = try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
                  let prefix = file.lastPathComponent.split(separator:"-").first,
                  let ms = Int64(prefix), let size = attrs.fileSize else { continue }
            found.append(Segment(url:file, created:Date(timeIntervalSince1970:Double(ms)/1000), size:size))
        }
        segments = found.sorted { $0.created < $1.created }
        total = found.reduce(0) { $0 + $1.size }
        loaded = true
    }

    private func trim(at date: Date, adding bytes: Int) throws {
        let cutoff = date.addingTimeInterval(-retentionSeconds)
        while let first = segments.first, first.created < cutoff || total + bytes > limit {
            if segments.count == 1 { close() }
            try FileManager.default.removeItem(at:first.url)
            total -= first.size
            segments.removeFirst()
            lastMark = nil
            markIndexReady = false
        }
        nextPrune = date.addingTimeInterval(60)
    }

    private func append(_ row: TraceRow) throws {
        try prepare()
        var line = try encoder.encode(row)
        line.append(10)
        guard line.count <= limit else { throw TraceExportError.unavailable }
        if row.time >= nextPrune || total + line.count > limit {
            try trim(at:row.time, adding:line.count)
        }
        if let tail = segments.last, tail.size + line.count > segmentSize ||
            row.time.timeIntervalSince(tail.created) > 900 || row.time < tail.created { close() }
        if handle == nil {
            let name = "\(Int64(row.time.timeIntervalSince1970 * 1000))-\(UUID().uuidString).jsonl"
            let file = dir.appending(path:name)
            try createFile(file)
            handle = try FileHandle(forWritingTo:file)
            segments.append(Segment(url:file,created:row.time,size:0))
        }
        guard let file = handle else { throw TraceExportError.unavailable }
        try file.write(contentsOf:line)
        total += line.count
        segments[segments.count-1].size += line.count
        if row.level == .mark || row.level == .error { try file.synchronize() }
    }

    private func recentMark() throws -> Date? {
        if markIndexReady { return lastMark }
        let token = Data("\"level\":\"标记\"".utf8)
        for part in segments.reversed() {
            let data = try Data(contentsOf:part.url)
            guard data.range(of:token) != nil else { continue }
            for line in data.split(separator:10).reversed() {
                if let row = try? decoder.decode(TraceRow.self,from:Data(line)), row.level == .mark {
                    markIndexReady = true
                    lastMark = row.time
                    return row.time
                }
            }
        }
        markIndexReady = true
        return nil
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            io.async {
                do { continuation.resume(returning:try operation()) }
                catch { continuation.resume(throwing:error) }
            }
        }
    }

    func snapshot(area: TraceArea? = nil, problemsOnly: Bool = false) async throws -> TraceSnapshot {
        try await perform {
            try self.prepare()
            try self.trim(at:Date(),adding:0)
            var rows = [TraceRow]()
            let problemTokens = [TraceLevel.warning,.error,.mark].map { Data("\"level\":\"\($0.rawValue)\"".utf8) }
            let token = area.map { Data("\"area\":\"\($0.rawValue)\"".utf8) }
            outer: for part in self.segments.reversed() {
                let data = try Data(contentsOf:part.url)
                if let token, data.range(of:token) == nil { continue }
                if problemsOnly && !problemTokens.contains(where:{ data.range(of:$0) != nil }) { continue }
                for line in data.split(separator:10).reversed() {
                    if let token, line.range(of:token) == nil { continue }
                    if problemsOnly && !problemTokens.contains(where:{ line.range(of:$0) != nil }) { continue }
                    guard let row = try? self.decoder.decode(TraceRow.self,from:Data(line)) else { continue }
                    guard area == nil || row.area == area else { continue }
                    if problemsOnly && ![.warning,.error,.mark].contains(row.level) { continue }
                    rows.append(row)
                    if rows.count >= 160 { break outer }
                }
            }
            return TraceSnapshot(rows:rows, bytes:self.total, files:self.segments.count,
                                 lastMark:try self.recentMark(), writeErrors:self.errors, lost:self.losses)
        }
    }

    func prune() {
        io.async {
            do {
                try self.prepare()
                try self.trim(at:Date(),adding:0)
            } catch { self.didFail() }
        }
    }

    // Stream one bounded chunk at a time, preserving all categories around a fault.
    // Preview filters must not silently remove the evidence immediately before a tap.
    func export(_ scope: TraceRange, at now: Date = Date()) async throws -> URL {
        try await perform {
            try self.prepare()
            try self.trim(at:now,adding:0)
            let lower: Date
            var upper = now
            switch scope {
            case .recent: lower = now.addingTimeInterval(-1800)
            case .day: lower = now.addingTimeInterval(-86400)
            case .all: lower = now.addingTimeInterval(-self.retentionSeconds)
            case .marker:
                guard let mark = try self.recentMark() else { throw TraceExportError.noMarker }
                lower = mark.addingTimeInterval(-600)
                upper = min(now,mark.addingTimeInterval(600))
            }
            try self.discardExports()
            try self.makeDirectory(self.exports)
            let url = self.exports.appending(path:"Skydive-诊断-\(Int(now.timeIntervalSince1970)).txt")
            try self.createFile(url)
            var success = false
            defer { if !success { try? FileManager.default.removeItem(at:url) } }
            let target = try FileHandle(forWritingTo:url)
            defer { try? target.close() }
            let stamp = ISO8601DateFormatter()
            let header = """
            Skydive 本地诊断 v1 · \(scope.rawValue)
            UTC \(stamp.string(from:lower)) 至 \(stamp.string(from:upper))
            每行一个 JSON 事件。time 为 Unix 毫秒，elapsedMs 为本次启动后的毫秒数。
            launch 为本次启动的随机短码，session 为会话序号（0 表示会话外），seq 为事件顺序。
            command 仅为会话内的流水号。布尔值 1 表示是，0 表示否。-1 表示未知。
            触控发送成功不代表目标生效。画面发生变化也不能证明点中了预期按钮。
            本次启动的写入错误 \(self.errors) 次，排队丢弃 \(self.losses) 条。

            """
            try target.write(contentsOf:Data(header.utf8))
            var count = 0
            var invalid = 0
            for part in self.segments where part.created <= upper {
                guard part.created.addingTimeInterval(901) >= lower else { continue }
                let data = try Data(contentsOf:part.url)
                var chunk = Data()
                for line in data.split(separator:10) {
                    guard let row = try? self.decoder.decode(TraceRow.self,from:Data(line)) else {
                        invalid += 1
                        continue
                    }
                    guard row.time >= lower, row.time <= upper else { continue }
                    chunk.append(try self.encoder.encode(row))
                    chunk.append(10)
                    count += 1
                }
                if !chunk.isEmpty { try target.write(contentsOf:chunk) }
            }
            guard count > 0 else { throw TraceExportError.empty }
            try target.write(contentsOf:Data("共 \(count) 条，跳过 \(invalid) 条不完整记录。\n".utf8))
            try target.synchronize()
            success = true
            return url
        }
    }

    private func discardExports() throws {
        if FileManager.default.fileExists(atPath:exports.path) {
            try FileManager.default.removeItem(at:exports)
        }
    }
    func discard(_ url: URL) {
        io.async {
            guard url.deletingLastPathComponent().standardizedFileURL.path == self.exports.standardizedFileURL.path else { return }
            try? FileManager.default.removeItem(at:url)
        }
    }

    func clear() async throws {
        try await perform {
            self.close()
            self.loaded = false
            self.segments.removeAll()
            self.total = 0
            self.lastMark = nil
            self.markIndexReady = false
            try self.discardExports()
            if FileManager.default.fileExists(atPath:self.dir.path) { try FileManager.default.removeItem(at:self.dir) }
            self.errors = 0
            self.losses = 0
            self.lock.withLock { self.dropped = 0 }
        }
    }
}
