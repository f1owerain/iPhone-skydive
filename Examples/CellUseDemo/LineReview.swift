// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

// Fixed labels only. The worker never returns addresses, names or raw errors.
struct LineReview: Codable, Sendable {
    let winner: Int
    let results: [String]

    var verifiedIndex: Int? {
        guard results.indices.contains(winner), results[winner] == "ok" else { return nil }
        return winner
    }

    var checked: Int { results.filter { !$0.isEmpty && $0 != "cancelled" }.count }

    var explanation: String {
        if verifiedIndex != nil {
            return "服务器证书和域名已通过检查。尚未使用节点密码，切换后再检查 ChatGPT。"
        }
        let names = [("name", "域名不匹配"), ("trust", "证书不受信任"), ("date", "证书不在有效期"),
                     ("certificate", "证书验证失败"), ("dns", "域名解析失败"), ("connection", "无法连接"),
                     ("timeout", "超时"), ("handshake", "握手中断"), ("address", "地址不适用"), ("invalid", "配置无效")]
        let counts = names.compactMap { key, label -> String? in
            let count = results.filter { $0 == key }.count
            return count == 0 ? nil : "\(label) \(count)"
        }
        guard !counts.isEmpty else { return "本次没有取得检查结果。请保持原 VPN。" }
        return "已检查 \(checked) 条，" + counts.joined(separator: "，") + "。已保留当前 VPN。"
    }
}

#if SKYDIVE_EMBEDDED_VPN || LINE_REVIEW_TESTS
struct InternetNode: Codable, Sendable, Identifiable {
    let id: String
    let name: String
    let kind: String
    let udp: Bool
    let payload: Data
}

struct SubscriptionList: Codable, Sendable {
    let failure: String?
    let enforced: Int?
    let blocked: Int?
    let unsupported: Int?
    let duplicates: Int?
    let nodes: [InternetNode]
    let skipped: Int
    let rules: Data
    let ruleCount: Int
    let skippedRules: Int

    var summary: String {
        var parts = ["已导入 \(nodes.count) 条"]
        if let enforced, enforced > 0 { parts.append("\(enforced) 条已改用严格证书验证") }
        if let blocked, blocked > 0 { parts.append("证书选项冲突 \(blocked)") }
        if let unsupported, unsupported > 0 { parts.append("不支持的传输 \(unsupported)") }
        if let duplicates, duplicates > 0 { parts.append("重复 \(duplicates)") }
        let other = skipped - (blocked ?? 0) - (unsupported ?? 0) - (duplicates ?? 0)
        if other > 0 { parts.append("其他跳过 \(other)") }
        return parts.joined(separator: "，") + "。"
    }
}

// Names, payloads and addresses live only for this operation. The UI only
// retains fixed messages and counts. A node selection never grants VPN consent.
struct ReviewMessages {
    var batch = ""
    var page = ""
    var current = ""

    mutating func clear(keepBatch: Bool = false) {
        if !keepBatch { batch = ""; page = "" }
        current = ""
    }
}

@MainActor enum LineSearch {
    struct Outcome {
        let list: SubscriptionList
        let node: InternetNode
        let clash: Bool
        let verified: Bool
        let summary: String
        let maySave: Bool
    }

    // Match the Go verifier's target, independent of labels and passwords.
    // Only reuse a negative name result within one explicit two-format check.
    private struct Identity: Hashable {
        private struct Fields: Decodable {
            let server: String
            let port: Int
            let sni: String?
        }
        let host: String
        let port: Int
        let name: String

        init?(_ node: InternetNode) {
            guard let f = try? JSONDecoder().decode(Fields.self, from: node.payload) else { return nil }
            host = f.server.lowercased()
            port = f.port
            name = (f.sni ?? f.server).lowercased()
        }
    }

    static func inspect(_ nodes: [InternetNode],
                        test: @MainActor ([InternetNode]) async throws -> LineReview) async throws -> LineReview {
        try Task.checkCancellation()
        guard !nodes.isEmpty, nodes.count <= 48 else { throw URLError(.cannotParseResponse) }
        let report = try await test(nodes)
        try Task.checkCancellation()
        guard report.results.count == nodes.count else { throw URLError(.cannotParseResponse) }
        return report
    }

    static func find(first: SubscriptionList, clash: Bool, selected: String,
                     automatic: Bool, allowSecond: Bool,
                     other: @MainActor () async throws -> SubscriptionList,
                     test: @MainActor ([InternetNode]) async throws -> LineReview) async throws -> Outcome {
        try Task.checkCancellation()
        guard let choice = first.nodes.first(where: { $0.id == selected }) ?? first.nodes.first else {
            throw URLError(.cannotParseResponse)
        }
        guard automatic, choice.kind == "trojan" else {
            return Outcome(list: first, node: choice, clash: clash, verified: false, summary: "", maySave: true)
        }
        let entries = [choice] + first.nodes.filter { $0.kind == "trojan" && $0.id != choice.id }
        let candidates = Array(entries.prefix(48))
        let primary = try await inspect(candidates, test: test)
        let title = clash ? "Clash" : "小火箭"
        let alternate = clash ? "小火箭" : "Clash"
        var summary = "\(title)格式 · \(primary.explanation)"
        if entries.count > 48 { summary += " 本轮仅选前 48 条。" }
        if let i = primary.verifiedIndex {
            return Outcome(list: first, node: candidates[i], clash: clash, verified: true, summary: summary, maySave: true)
        }
        func keepFirst(_ extra: String) -> Outcome {
            Outcome(list: first, node: choice, clash: clash, verified: false, summary: summary + extra, maySave: false)
        }
        guard allowSecond else { return keepFirst("") }
        let second: SubscriptionList
        do {
            try Task.checkCancellation()
            second = try await other()
            try Task.checkCancellation()
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            return keepFirst("\n\(alternate)格式 · 未能取得可解析的列表。")
        }

        let failedNames = Set(candidates.indices.compactMap { i in
            primary.results[i] == "name" ? Identity(candidates[i]) : nil
        })
        let options = second.nodes.filter { $0.kind == "trojan" }
        guard !options.isEmpty else { return keepFirst("\n\(alternate)格式 · 没有可比较的 Trojan 线路。") }
        let fresh = options.filter { item in
            guard let identity = Identity(item) else { return true }
            return !failedNames.contains(identity)
        }
        let skipped = options.count - fresh.count
        var extra = "\n\(alternate)格式 · "
        if skipped > 0 { extra += "\(skipped) 条与上面域名不匹配的线路相同，已跳过。" }
        guard !fresh.isEmpty else { return keepFirst(extra) }
        let more = Array(fresh.prefix(48))
        let report = try await inspect(more, test: test)
        extra += report.explanation
        if fresh.count > 48 { extra += " 本轮仅选前 48 条。" }
        guard let i = report.verifiedIndex else { return keepFirst(extra) }
        return Outcome(list: second, node: more[i], clash: !clash, verified: true,
                       summary: summary + extra + "\n已选用\(alternate)格式。节点和规则来自同一份返回内容。", maySave: true)
    }
}
#endif

#if SKYDIVE_EMBEDDED_VPN
enum LineCheck {
    static func run(_ data: Data) async throws -> LineReview {
        try Task.checkCancellation()
        let id = UInt64.random(in: 1...UInt64.max)
        guard data.count <= 1 << 20, SkyCheckBegin(id) == 1 else { throw URLError(.cannotParseResponse) }
        defer { SkyCheckCancel(id) }
        let result = try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) { () throws -> LineReview in
                try data.withUnsafeBytes { bytes in
                    guard let answer = SkyCheckRun(id, bytes.baseAddress, Int32(bytes.count)) else {
                        throw URLError(.cannotParseResponse)
                    }
                    defer { free(answer) }
                    return try JSONDecoder().decode(LineReview.self, from: Data(bytes: answer, count: strlen(answer)))
                }
            }.value
        } onCancel: {
            SkyCheckCancel(id)
        }
        try Task.checkCancellation()
        return result
    }
}
#endif
