// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

struct AccountUsage: Decodable {
    struct Limits: Decodable {
        let primary_window: Window?
        let secondary_window: Window?
    }
    struct Window: Decodable {
        let used_percent: Double
        let limit_window_seconds: Int
        let reset_at: Int

        var label: String {
            let seconds = limit_window_seconds
            if seconds == 604800 { return "每周" }
            if seconds % 3600 == 0 { return "\(seconds/3600) 小时" }
            return "\(seconds/60) 分钟"
        }
        var remaining: String { (1-used_percent/100).formatted(.percent.precision(.fractionLength(0...2))) }
    }
    let rate_limit: Limits
    var windows: [Window] {
        [rate_limit.primary_window,rate_limit.secondary_window].compactMap { $0 }.filter {
            (0...100).contains($0.used_percent) && $0.limit_window_seconds > 0 && $0.reset_at > 0
        }
    }

    struct Change: Codable, Sendable {
        let seconds: Int
        let points: Double
    }
    func changes(since before: AccountUsage) -> [Change] {
        windows.compactMap { current in
            guard let start = before.windows.first(where:{
                $0.limit_window_seconds == current.limit_window_seconds && $0.reset_at == current.reset_at
            }), current.used_percent >= start.used_percent else { return nil }
            return Change(seconds:current.limit_window_seconds,points:current.used_percent-start.used_percent)
        }
    }
}
