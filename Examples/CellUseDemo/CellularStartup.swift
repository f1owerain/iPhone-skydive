// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Network
import SwiftUI

// Only an explicit user retry can start local control. Path changes never
// start sharing, reconnect, or alter the owner's radio settings.
enum CellularStartup: Equatable {
    case pause, resume

    enum Path: Equatable {
        case wifi, cellular, offline, unknown

        init(wifi: Bool?, cellular: Bool?) {
            if wifi == true { self = .wifi }
            else if wifi == false, let cellular { self = cellular ? .cellular : .offline }
            else { self = .unknown }
        }

        // A default path can be the local tunnel even without internet.
        // Probe the two underlying interfaces only on the recovery path.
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
                try await Task.sleep(for: .seconds(2))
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

    static func eligible(_ status: String?) -> Bool {
        status == "unreachable" || status == "transport" || status == "timeout"
    }

    func accepts(_ path: Path) -> Bool {
        switch self {
        case .pause: path == .offline || path == .wifi
        case .resume: path == .cellular || path == .wifi
        }
    }
}

struct CellularStartupView: View {
    let step: CellularStartup
    let working: Bool
    let message: String
    let cancel: () -> Void
    let proceed: () -> Void
    private var ready: Bool { step == .resume }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 16) {
                        Spacer(minLength: 16)
                        Image("LaunchBloom").resizable().frame(width:126,height:126)
                            .overlay(alignment:.bottomTrailing) {
                                Image(systemName:ready ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                                    .font(.title2.bold()).foregroundStyle(ready ? Color.green : Color.blue)
                                    .padding(9).background(.white,in:Circle())
                            }.accessibilityHidden(true)
                        Text(ready ? "手机控制已就绪" : "打开飞行模式")
                            .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Text(ready
                             ? "关闭飞行模式或重新打开蜂窝数据。网络恢复后，轻点“开始共享”。"
                             : "在控制中心打开飞行模式，保持无线局域网关闭。返回后，在离线状态下轻点“重试连接”。")
                        if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
                        Spacer(minLength:16)
                        Text(ready
                             ? "开始会话后，OpenAI 将收到你的麦克风音频和整个屏幕的画面，包括屏幕上显示的通知。"
                             : "飞行模式会中断通话。你也可以关闭蜂窝数据或连接无线局域网。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button(action:proceed) {
                            Text(working ? "正在检查…" : ready ? "开始共享" : "重试连接")
                                .font(.headline).frame(maxWidth:.infinity,minHeight:44)
                        }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).disabled(working)
                    }.multilineTextAlignment(.center).padding(22)
                        .frame(maxWidth:420).frame(maxWidth:.infinity,minHeight:geo.size.height)
                }.scrollBounceBehavior(.basedOnSize)
            }
            .background(LinearGradient(colors:[Color(red:0.87,green:0.93,blue:1),.white],startPoint:.top,endPoint:.bottom).ignoresSafeArea())
            .navigationTitle("手机控制").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction) { Button("取消",action:cancel) } }
        }
    }
}
