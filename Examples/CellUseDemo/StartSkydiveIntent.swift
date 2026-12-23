// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import AppIntents
import Foundation

private enum ShortcutLaunchError: LocalizedError {
    case needsForeground
    var errorDescription: String? { "当前无法打开共享面板，请解锁 iPhone 后在 Skydive 里轻点“开始共享”。" }
}

struct StartSkydiveIntent: AppIntent {
    static let title: LocalizedStringResource = "启动 Skydive"
    static let description = IntentDescription("先检查会话。只在需要开始新共享时打开 Skydive，按你的选择向 OpenAI 共享屏幕和麦克风音频。")
    static var supportedModes: IntentModes { .foreground(.dynamic) }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    @MainActor func perform() async throws -> some IntentResult {
        let launch = SkydiveLaunch.shared
        try Task.checkCancellation()
        guard launch.reserve() else {
            SupportTrace.log(.app,"快捷启动已合并，保留当前界面",.info,
                [.active:launch.sessionActive ? 1 : 0,.pending:launch.preparing ? 1 : 0])
            return .result()
        }
        defer { launch.finishPresentation() }
        if systemContext.currentMode == .background {
            guard systemContext.currentMode.canContinueInForeground else {
                SupportTrace.log(.app,"系统暂不允许显示共享面板",.warning)
                throw ShortcutLaunchError.needsForeground
            }
            SupportTrace.log(.app,"新会话需要前台确认共享")
            do {
                try await continueInForeground("打开 Skydive 确认屏幕共享？",alwaysConfirm:false)
            } catch {
                SupportTrace.failure(.app,"未完成快捷启动的前台切换",error)
                throw error
            }
        }
        try Task.checkCancellation()
        if !launch.request() {
            SupportTrace.log(.app,"前台切换期间状态已改变，忽略旧请求")
        }
        return .result()
    }
}

struct SkydiveShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartSkydiveIntent(), phrases: [
            "启动\(.applicationName)",
            "在\(.applicationName)中开始会话"
        ], shortTitle: "启动 Skydive", systemImageName: "waveform")
    }
}
