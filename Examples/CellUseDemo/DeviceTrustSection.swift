// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import SwiftUI

@MainActor
struct DeviceTrustSection: View {
    let model: ProbeModel
    let available: Bool
    let permitted: Bool
    @Binding var preparing: Bool
    @Environment(\.scenePhase) private var phase
    @AppStorage("skydive.deviceTrust.enrolled") private var enabled = false
    @AppStorage(DeviceTrust.statusKey) private var status = 0
    @State private var message = ""
    @State private var ticket: UUID?
    @State private var removing = false
    @State private var showingTest = false
    private var allowed: Bool { available && !showingTest && model.canEditPeer }

    var body: some View {
        Section("独立手机控制 · Wi-Fi") {
            if enabled {
                Label("已保存专用信任",systemImage:"iphone.gen3")
                Text(status > 1 ? "上次检查 · " + DeviceTrust.summary(status) : DeviceTrust.summary(status))
                Button("进入自检，测试轻点、滑动和输入") { showingTest = true }
                    .disabled(!allowed)
                Text("在自检页点一次「开始测试」即可。程序会先检查连接，全程不共享屏幕。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("移除专用信任",role:.destructive) { removing = true }
                    .disabled(!available || !model.canEditPeer)
            } else if preparing {
                ProgressView("请保持接线和解锁，按系统提示确认信任…")
                Button("取消本次准备",role:.cancel) { ticket = nil; preparing = false }
            } else {
                Text("只在首次设置时连接电脑，打开专用授权工具。配对后由这台 iPhone 直接验证开发服务。无需切换 VPN。")
                Button("一次性 USB 授权并打开自检") {
                    guard allowed else { return }
                    message = ""
                    preparing = true
                    ticket = UUID()
                }.disabled(!allowed)
                Text("这会授予 Skydive 设备开发权限。专用私钥保存在这台手机的钥匙串。确认信任后，在自检页点一次「开始测试」，保持竖屏并松手。测试只在此页进行，不启动共享。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !message.isEmpty { Text(message).font(.footnote) }
        }
        .sheet(isPresented:$showingTest) { PhoneTapCheck(model:model) }
        .alert("移除这台 iPhone 上的专用密钥？",isPresented:$removing) {
            Button("取消",role:.cancel) {}
            Button("移除",role:.destructive) {
                guard model.canEditPeer, !preparing else { return }
                do {
                    try DeviceTrust.remove()
                    message = "已删除应用中的专用密钥，原配对和 VPN 保留。"
                } catch { message = "无法移除专用密钥，请确认手机已解锁。" }
            }
        } message: { Text("移除后需要重新接线授权才能使用独立连接。此操作不会清除系统的信任列表。") }
        .task(id:ticket) {
            guard let token = ticket, preparing else { return }
            await enroll(token)
        }
        .onDisappear { ticket = nil; preparing = false }
    }

    private func enroll(_ token: UUID) async {
        defer { if ticket == token { ticket = nil; preparing = false } }
        do {
            guard permitted, phase == .active, model.canEditPeer, !Task.isCancelled else { return }
            if model.discoveryActive || model.initialized { await model.stop() }
            guard ticket == token, !Task.isCancelled, phase == .active, model.canEditPeer else { return }
            let item = try DeviceTrust.begin()
            defer { item.clean() }
            let limit = ContinuousClock.now.advanced(by:.seconds(240))
            while ContinuousClock.now < limit {
                try await Task.sleep(for:.milliseconds(500))
                guard ticket == token, !Task.isCancelled, permitted else { return }
                if phase == .background { throw DeviceTrust.Problem.cancelled }
                guard phase == .active, model.canEditPeer else { continue }
                if try DeviceTrust.accept(item) {
                    SupportTrace.log(.network,"独立连接授权完成",.info,[.accepted:1])
                    message = ""
                    preparing = false
                    showingTest = true
                    return
                }
            }
            throw DeviceTrust.Problem.expired
        } catch is CancellationError { return }
        catch DeviceTrust.Problem.cancelled { message = "准备已停止。保留原配对和当前 VPN。" }
        catch DeviceTrust.Problem.expired { message = "没有及时收到电脑的授权结果，本次请求已失效。" }
        catch { message = "无法保存本次专用信任。请检查电脑工具的结果，原配对已保留。" }
    }
}
