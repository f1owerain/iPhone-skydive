import Foundation

@main
struct SupportLogTests {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        func make(_ name:String, limit:Int = 100_000, size:Int = 512_000) -> SupportTrace {
            SupportTrace(directory:root.appending(path:name), exportDirectory:root.appending(path:name+"-export"),
                         limit:limit, segmentSize:size, preferences:nil)
        }
        precondition(SupportTrace.maxBytes == 100_000_000 && SupportTrace.retention == 604_800)
        var replies = ReplyTrace()
        let secret = "SENSITIVE_KEY_817301"
        let first = replies.observe("Need help. Wait " + secret, server:true, now:1)
        let second = replies.observe("Need help. Wait " + secret, server:true, now:3)
        precondition(first[.latin] == 1 && first[.chinese] == 0 && first[.help] == 1 && first[.waiting] == 1)
        precondition(second[.repeats] == 2 && second[.intervalMs] == 2000)
        let local = replies.observe("Need help. Wait " + secret, server:false, now:4)
        let chinese = replies.observe("请稍等",server:true,now:5)
        let expired = replies.observe("Need help. Wait " + secret, server:true, now:100)
        precondition(local[.repeats] == 1 && expired[.repeated] == 0 && chinese[.chinese] == 1)
        let long = String(repeating:"a",count:301)
        _ = replies.observe(long+"1",server:true,now:103)
        let different = replies.observe(long+"2",server:true,now:104)
        precondition(different[.repeated] == 0)

        let ledger = make("records")
        let now = Date()
        ledger.record(.app,"过期事件",at:now.addingTimeInterval(-604_900))
        ledger.record(.app,"早期事件",at:now.addingTimeInterval(-100_000))
        ledger.record(.app,"昨日事件",at:now.addingTimeInterval(-3600))
        ledger.record(.session,"启动测试",.begin,at:now.addingTimeInterval(-910))
        ledger.record(.reply,"提示到达",.warning,second,at:now.addingTimeInterval(-20))
        ledger.record(.marker,"用户标记",.mark,at:now.addingTimeInterval(-10))
        ledger.record(.session,"结束测试",.end)
        ledger.record(.app,"会话之外")
        let summary = try await ledger.snapshot()
        precondition(summary.rows.count == 7 && summary.lastMark != nil && summary.writeErrors == 0)
        precondition(summary.rows[0].session == 0 && summary.rows[1].session == 1)
        let issues = try await ledger.snapshot(area:.reply,problemsOnly:true)
        precondition(issues.rows.count == 1 && issues.rows.first?.metrics?["repeats"] == 2)

        for (scope,count) in [(TraceRange.all,7),(.day,6),(.recent,5),(.marker,4)] {
            let url = try await ledger.export(scope)
            let output = try String(contentsOf:url,encoding:.utf8)
            let lines = output.split(separator:"\n").filter { $0.hasPrefix("{") }
            precondition(lines.count == count && !output.contains(secret) && !output.contains("过期事件"))
            precondition(!output.contains("hashValue") && !output.contains("Need help"))
            ledger.discard(url)
            _ = try await ledger.snapshot()
            precondition(!FileManager.default.fileExists(atPath:url.path))
        }
        ledger.setEnabled(false)
        ledger.record(.app,"不应写入")
        let disabled = try await ledger.snapshot()
        precondition(disabled.rows.count == 7)

        // A killed process can leave an incomplete last line. Keep prior complete rows.
        let folder = root.appending(path:"records")
        let file = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.last!
        let tail = try FileHandle(forWritingTo:file)
        try tail.seekToEnd()
        try tail.write(contentsOf:Data("{\"metrics\":".utf8))
        try tail.close()
        let reopened = make("records")
        let restored = try await reopened.snapshot()
        precondition(restored.rows.count == 7 && restored.lastMark != nil)
        let evidence = try await reopened.export(.marker)
        let text = try String(contentsOf:evidence,encoding:.utf8)
        precondition(text.contains("跳过 1 条") && text.contains("提示到达"))
        try await reopened.clear()
        let empty = try await reopened.snapshot()
        precondition(empty.rows.isEmpty && empty.bytes == 0 && empty.lastMark == nil)
        precondition(!FileManager.default.fileExists(atPath:evidence.path))
        do { _ = try await reopened.export(.marker); fatalError("missing marker") }
        catch TraceExportError.noMarker {}
        do { _ = try await reopened.export(.all); fatalError("empty range") }
        catch TraceExportError.empty {}
        let bounded = make("bounded",limit:4200,size:700)
        bounded.record(.marker,"首条标记",.mark)
        for i in 0..<200 { bounded.record(.app,"容量轮转",.info,[.ordinal:i]) }
        let compact = try await bounded.snapshot()
        precondition(compact.bytes <= 4200 && compact.files > 1 && compact.lastMark == nil)
        precondition(compact.rows.first?.metrics?["ordinal"] == 199)
        let concurrent = make("concurrent",limit:1_000_000)
        DispatchQueue.concurrentPerform(iterations:400) { n in
            concurrent.record(.app,"并发测试",.info,[.ordinal:n])
        }
        let sample = try await concurrent.snapshot()
        precondition(sample.rows.count == 160 && sample.rows.first?.seq == 400)
        let full = try await concurrent.export(.all)
        let all = try String(contentsOf:full,encoding:.utf8)
        precondition(all.contains("共 400 条"))
        print("SupportTrace and ReplyTrace checks passed")
    }
}
