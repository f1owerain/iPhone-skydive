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
