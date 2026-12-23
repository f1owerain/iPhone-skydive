import Foundation

// Classify bounded, transient text here. Only booleans, counts and time deltas enter
// the journal. Swift's per-process comparison hash never leaves this in-memory window.
struct ReplyTrace {
    private struct Seen {
        let token: Int
        let at: Double
        let server: Bool
        let count: Int
    }
    private var window = [Seen]()
    mutating func observe(_ text: String, server: Bool, now: Double) -> [TraceMetric:Int] {
        let sample = String(text.prefix(300)).lowercased()
        let latin = sample.unicodeScalars.contains { (97...122).contains($0.value) }
        let han = sample.unicodeScalars.contains {
            (0x3400...0x9FFF).contains($0.value) || (0x20000...0x2FA1F).contains($0.value)
        }
        let help = ["help","stuck","assist","帮助","帮忙","协助","卡住"].contains { sample.contains($0) }
        let wait = ["wait","hold on","one moment","等一下","等待","稍等","请稍"].contains { sample.contains($0) }
        // Long replies can share the same opening. Compare the full text in that case.
        let token = text.utf8.count > 300 ? text.hashValue :
            sample.trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters)).hashValue
        window.removeAll { now - $0.at > 90 || now < $0.at }
        let prior = window.last { $0.token == token && $0.server == server }
        let repeats = (prior?.count ?? 0) + 1
        window.append(Seen(token:token,at:now,server:server,count:repeats))
        if window.count > 24 { window.removeFirst() }
        var metrics: [TraceMetric:Int] = [
            .server:server ? 1 : 0, .chinese:han ? 1 : 0, .latin:latin ? 1 : 0,
            .help:help ? 1 : 0, .waiting:wait ? 1 : 0,
            .repeated:prior == nil ? 0 : 1, .repeats:repeats]
        if let prior { metrics[.intervalMs] = SupportTrace.ms(now-prior.at) }
        return metrics
    }
}

enum SpokenLocale: String, TraceLabel {
    case english, chinese, french, hindi, spanish, other
    init(_ code: String) {
        switch code {
        case "en": self = .english
        case "zh": self = .chinese
        case "fr": self = .french
        case "es": self = .spanish
        case "hi": self = .hindi
        default: self = .other
        }
    }
}
