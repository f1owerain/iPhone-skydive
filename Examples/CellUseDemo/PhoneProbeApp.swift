// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import PhoneProbeCore
import SwiftUI
import UIKit

@main
struct PhoneProbeApp: App {
    @Environment(\.scenePhase) private var phase
    init() {
        SupportContext.shared.start()
        SessionActivity.clearPreviousSessions()
        ContinuedWork.shared.prepareConfiguration()
    }
    var body: some Scene {
        WindowGroup {
            GlideHome()
                .onChange(of:phase,initial:true) { _, next in SupportContext.shared.phase(next) }
                .onReceive(NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    SupportTrace.log(.app,"系统内存警告",.warning)
                }
                .onReceive(NotificationCenter.default.publisher(for:ProcessInfo.thermalStateDidChangeNotification)) { _ in
                    SupportTrace.log(.app,"温度状态变化",.info,[.thermal:ProcessInfo.processInfo.thermalState.rawValue])
                }
                .onReceive(NotificationCenter.default.publisher(for:UIApplication.willTerminateNotification)) { _ in
                    SupportTrace.log(.app,"系统发出退出通知")
                }
        }
    }
}
