// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
// No network, credentials, mobile device or keychain access.
import Foundation

@main struct SubscriptionReviewTests {
    static func node(_ n: Int, name: String = "first.example", port: Int = 443) -> InternetNode {
        let data = Data(#"{"server":"192.0.2.\#(n)","port":\#(port),"sni":"\#(name)"}"#.utf8)
        return InternetNode(id: "\(n)-\(name)-\(port)", name: "demo", kind: "trojan", udp: true, payload: data)
    }
    static func list(_ nodes: [InternetNode], rules: Int = 0) -> SubscriptionList {
        SubscriptionList(failure: nil, enforced: nil, blocked: nil, unsupported: nil,
                         duplicates: nil, nodes: nodes, skipped: 0, rules: Data(), ruleCount: rules, skippedRules: 0)
    }

    @MainActor static func main() async throws {
        let a = node(1)
        let b = node(2)
        let alternate = node(1, name: "alternate.example")
        let newPort = node(2, port: 8443)
        let primary = list([a, b], rules: 5)
        var tests = 0
        var downloads = 0
        let best = try await LineSearch.find(first: primary, clash: true, selected: b.id,
            automatic: true, allowSecond: true, other: {
                downloads += 1
                return list([a, alternate, newPort], rules: 2)
            }, test: { candidates in
                tests += 1
                if tests == 1 {
                    precondition(candidates.map(\.id) == [b.id, a.id])
                    return LineReview(winner: -1, results: ["name", "name"])
                }
                precondition(candidates.map(\.id) == [alternate.id, newPort.id])
                return LineReview(winner: 0, results: ["ok", "cancelled"])
            })
        precondition(best.node.id == alternate.id && best.verified && best.maySave)
        precondition(best.list.ruleCount == 2 && !best.clash && tests == 2 && downloads == 1)
        precondition(!best.summary.contains(".example") && !best.summary.contains("192.0.2."))
        let many = list((1...29).map { node($0) })
        tests = 0
        let same = try await LineSearch.find(first: many, clash: false, selected: "",
            automatic: true, allowSecond: true, other: { many }, test: { candidates in
                tests += 1
                return LineReview(winner: -1, results: Array(repeating: "name", count: candidates.count))
            })
        precondition(tests == 1 && !same.verified && !same.maySave && !same.clash)
        precondition(same.summary.contains("域名不匹配 29") && same.summary.contains("已跳过"))
        let early = try await LineSearch.find(first: primary, clash: true, selected: "",
            automatic: true, allowSecond: true, other: { fatalError("extra download") },
            test: { _ in LineReview(winner: 1, results: ["name", "ok"]) })
        precondition(early.node.id == b.id && early.clash && early.verified && early.maySave)
        let manual = try await LineSearch.find(first: primary, clash: true, selected: "",
            automatic: false, allowSecond: true, other: { fatalError("manual download") },
            test: { _ in fatalError("manual check") })
        precondition(manual.maySave && !manual.verified && manual.summary.isEmpty)
        let once = try await LineSearch.find(first: many, clash: true, selected: "",
            automatic: true, allowSecond: false, other: { fatalError("third format") },
            test: { nodes in LineReview(winner: -1, results: Array(repeating: "timeout", count: nodes.count)) })
        precondition(!once.maySave && once.summary.contains("超时 29"))
        let failed = try await LineSearch.find(first: primary, clash: true, selected: "",
            automatic: true, allowSecond: true, other: { throw URLError(.timedOut) },
            test: { _ in LineReview(winner: -1, results: ["name", "trust"]) })
        precondition(!failed.maySave && failed.clash && failed.list.ruleCount == 5 && !failed.verified)
        do {
            _ = try await LineSearch.find(first: primary, clash: false, selected: "",
                automatic: true, allowSecond: true, other: { throw CancellationError() },
                test: { _ in LineReview(winner: -1, results: ["name", "trust"]) })
            fatalError("lost cancellation")
        } catch is CancellationError {}
        let capped = try await LineSearch.find(first: list((1...62).map { node($0) }), clash: true, selected: "",
            automatic: true, allowSecond: true, other: { list([a]) }, test: { candidates in
                precondition(candidates.count == 48 || candidates.count == 1)
                return LineReview(winner: -1, results: Array(repeating: "timeout", count: candidates.count))
            })
        precondition(!capped.maySave && capped.summary.contains("超时 48") && capped.summary.contains("超时 1"))
        var states = ReviewMessages()
        states.batch = same.summary
        states.page = "cached"
        states.current = "single"
        states.clear(keepBatch: true)
        precondition(states.batch == same.summary && states.page == "cached" && states.current.isEmpty)
        states.clear()
        precondition(states.batch.isEmpty && states.page.isEmpty && states.current.isEmpty)
        print("Verified 127 format retry, certificate name deduplication, selection, scope, cancellation and persistence rules")
    }
}
