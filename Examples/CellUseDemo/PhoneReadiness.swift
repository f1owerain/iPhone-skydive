// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import SwiftUI
import DeviceHubClient
import DeviceHubCore
import AVFAudio
import UIKit
import UserNotifications

@MainActor struct PhoneReadiness: View {
    let model: ProbeModel
    let live: GlideLive
    let account: GlideAccount
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var mic = "正在检查"
    @State private var notices = "正在检查"
    @State private var asking = false
    @State private var showPhone = false
    @State private var showTest = false
    @AppStorage("glide.connectedOnce") private var returning = false
    @AppStorage("practice.lastResult.124") private var lastCheck = "未测试"

    private func refresh() async {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: mic = "已允许"
        case .denied: mic = "请在设置中允许"
        default: mic = "待申请"
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: notices = "已允许"
        case .notDetermined: notices = "待申请"
        default: notices = "已关闭"
        }
    }

    private var canPair: Bool {
        !account.skydiveAccessDenied && !account.needsAccessDecision && !account.needsInitialCheck(returning:returning)
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("麦克风", value: mic)
                LabeledContent("通知（可选）", value: notices)
                Button("一键申请基础权限") {
                    asking = true
                    Task { @MainActor in
                        defer { asking = false }
                        _ = await AVAudioApplication.requestRecordPermission()
                        guard !live.active else { return }
                        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound])
                        await refresh()
                    }
                }.disabled(asking)
                Button("打开 Skydive 系统设置") {
                    if let url = URL(string:UIApplication.openSettingsURLString) { openURL(url) }
                }
            } header: { Text("1 · 授权") } footer: {
                Text("麦克风用于语音指令。通知用于接收提示。联网检测时按系统提示允许本地网络。屏幕共享仍须本人每次确认。")
            }
            Section {
                LabeledContent("ChatGPT", value: account.signedIn ? "已登录" : "未登录")
                LabeledContent("当前设备", value: model.readyToStream ? "画面与输入就绪" : "尚未就绪")
                NavigationLink("网络诊断") { NetworkDiagnosticsView(model:model) }
                Button("配对或重新连接") { showPhone = true }.disabled(!canPair)
                if !canPair { Text("请先在首页完成账号权限检查。").font(.footnote) }
            } header: { Text("2 · 连接这台 iPhone") } footer: {
                Text("保留小火箭，分别检查网站、本机回环和配对。若没有有效路径，回到网络诊断查看失败阶段。")
            }
            Section {
                NavigationLink("测试麦克风") { MicrophoneCheck() }
                Button("测试轻点、滑动和输入") { showTest = true }
                LabeledContent("上次触控练习",value:lastCheck)
                NavigationLink("全部应用与试开") { PairedAppsView(model:model,live:live) }
                NavigationLink("诊断日志与导出") { SupportLogView(live:live) }
            } header: { Text("3 · 本机自检") } footer: {
                Text("自检不会创建实时会话。试开只验证本机启动路径，不能代替系统对每个应用的权限确认。")
            }
        }
        .navigationTitle("授权与自检")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(live.active)
        .task(id:phase) { if phase == .active { await refresh() } }
        .sheet(isPresented:$showPhone) { NavigationStack { PhoneSetup(model:model) } }
        .sheet(isPresented:$showTest) { PhoneTapCheck(model:model) }
    }
}

@MainActor struct PairedAppsView: View {
    let model: ProbeModel
    let live: GlideLive
    @Environment(\.scenePhase) private var phase
    @State private var names: [String] = []
    @State private var query = ""
    @State private var hint = "请先完成手机配对，再读取本机可识别的应用。"
    @State private var selection: String?
    @State private var operation: Task<Void, Never>?
    @State private var launcher = PairedLauncher()
    @State private var owner: UUID?
    @State private var request = UUID()

    private var eligible: Bool {
        !live.active && phase == .active && !model.testing && !model.closing &&
            !model.pairing && model.agentRun?.active != true
    }

    private func cancel() {
        request = UUID()
        operation?.cancel()
        operation = nil
        launcher.cancelLaunch()
        if let owner, model.session?.id.rawValue == owner, !live.active, !model.closing {
            model.disconnectAfterLiveStop()
        }
        owner = nil
    }

    private func perform(_ name: String?) {
        guard eligible, operation == nil else { return }
        let token = UUID()
        request = token
        if name == nil { names = [] }
        hint = name == nil ? "正在连接手机并读取应用…" : "正在请求试开…"
        operation = Task { @MainActor in
            defer { if token == request { operation = nil } }
            do {
                let prior = model.session?.id
                try await model.restorePhone()
                guard token == request, eligible, let sessionID = model.session?.id else { throw CancellationError() }
                if sessionID != prior { owner = sessionID.rawValue }
                for _ in 0..<30 {
                    if skydive_launch_available() { break }
                    try await Task.sleep(for:.milliseconds(100))
                }
                @MainActor func current() -> Bool {
                    eligible && !Task.isCancelled && request == token && model.session?.id == sessionID && model.readyToStream
                }
                guard current() else { throw CancellationError() }
                if let name {
                    let (accepted, _) = try await launcher.openApp(.installedApp(name),valid:current)
                    guard token == request else { return }
                    hint = accepted ? "启动服务已受理，请以实际打开的界面为准。" : "无法唯一匹配或启动，请从桌面点按。"
                } else {
                    let id = skydive_apps_begin()
                    guard id != 0 else { throw GlideError("启动服务尚未就绪。") }
                    defer { _ = skydive_launch_poll(id,true) }
                    for _ in 0..<80 {
                        if skydive_launch_poll(id,false) != 0 { break }
                        try await Task.sleep(for:.milliseconds(50))
                        guard current() else { throw CancellationError() }
                    }
                    guard current(), skydive_launch_poll(id,false) == 1 else { throw GlideError("应用读取失败。") }
                    let count = skydive_apps_read(id,nil,0)
                    guard count > 0, count <= 524288 else { throw GlideError("没有可试开的应用。") }
                    var bytes = [UInt8](repeating:0,count:count)
                    let copied = bytes.withUnsafeMutableBufferPointer { skydive_apps_read(id,$0.baseAddress,$0.count) }
                    guard copied == count, let text = String(bytes:bytes,encoding:.utf8) else { throw GlideError("读取失败。") }
                    names = text.split(separator:"\n").map { String($0) }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                    hint = "找到 \(names.count) 个可按名称试开的应用。"
                }
            } catch {
                if token == request { hint = "未能完成，请先在手机控制中配对，确认画面和输入就绪后重试。" }
            }
        }
    }

    var body: some View {
        List {
            Section {
                Button(names.isEmpty ? "读取本机应用" : "刷新列表") { perform(nil) }
                    .disabled(!eligible || operation != nil)
                if operation != nil { Button("取消",role:.cancel) { cancel(); hint = "已取消。" } }
                Text(hint)
            } footer: {
                Text("列表来自已配对设备，仅本页使用。隐藏、内部、轻 App 和同名歧义项不列出。试开不会授权，也不会开启共享。权限请在 iPhone 设置 → App 中查看。")
            }
            ForEach(names.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) },id:\.self) { name in
                Button { selection = name } label: {
                    HStack { Text(verbatim:name).foregroundStyle(.primary); Spacer(); Text("试开") }
                }.disabled(!eligible || operation != nil)
            }
        }
        .searchable(text:$query,prompt:"按应用名称搜索")
        .navigationTitle("全部应用与试开")
        .privacySensitive()
        .confirmationDialog("试开选中的应用？",isPresented:Binding(get:{ selection != nil },set:{ if !$0 { selection = nil } }),
                            titleVisibility:.visible,presenting:selection) { name in
            Button("打开 \(name)") { perform(name) }
            Button("取消",role:.cancel) {}
        }
        .onChange(of:phase) { _, next in
            if next != .active {
                if operation != nil { hint = "已离开本页，请以实际打开的界面为准。" }
                cancel()
                if next == .background { names = []; query = ""; selection = nil }
            }
        }
        .onChange(of:live.active) { _, active in if active { cancel(); names = [] } }
        .onDisappear { cancel(); names = [] }
    }
}
