// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation
import Network

// The path snapshot describes available interfaces. Never require it for
// starting a connection or use it as proof of internet or device reachability.
enum CellularStartup {
    enum Path: Equatable, Sendable {
        case wifi, cellular, offline, unknown

        var label: String {
            switch self {
            case .wifi: "Wi-Fi 可用"
            case .cellular: "仅蜂窝数据可用"
            case .offline: "Wi-Fi 和蜂窝均不可用"
            case .unknown: "暂时无法判断"
            }
        }

        init(wifi: Bool?, cellular: Bool?) {
            if wifi == true { self = .wifi }
            else if wifi == false, let cellular { self = cellular ? .cellular : .offline }
            else { self = .unknown }
        }

        // A default path can be the local tunnel even without internet.
        // Sample both underlying interfaces independently.
        static func sample() async -> Self {
            let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
            let cell = NWPathMonitor(requiredInterfaceType: .cellular)
            let (stream, sink) = AsyncStream<(Bool, NWPath.Status)>.makeStream()
            wifi.pathUpdateHandler = { sink.yield((true, $0.status)) }
            cell.pathUpdateHandler = { sink.yield((false, $0.status)) }
            let queue = DispatchQueue(label: "skyphone.startup.interfaces")
            wifi.start(queue: queue)
            cell.start(queue: queue)
            let limit = Task {
                try await Task.sleep(for: .milliseconds(750))
                sink.finish()
            }
            defer { limit.cancel(); wifi.cancel(); cell.cancel(); sink.finish() }
            var w: NWPath.Status?, c: NWPath.Status?
            for await (isWiFi, status) in stream {
                if isWiFi { w = status } else { c = status }
                if let w, let c {
                    func available(_ value: NWPath.Status) -> Bool? {
                        value == .satisfied ? true : value == .unsatisfied ? false : nil
                    }
                    return Self(wifi: available(w), cellular: available(c))
                }
            }
            return .unknown
        }
    }
}
