// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import SwiftUI

/// One request per visible screen. Dismissal, backgrounding and caller
/// cancellation all preserve the current connection.
@MainActor @Observable
final class VPNChoice {
    private(set) var presented = false
    @ObservationIgnored private var answer: AsyncStream<Bool>.Continuation?

    func confirm() async -> Bool {
        guard !presented, !Task.isCancelled else { return false }
        let (stream, sink) = AsyncStream<Bool>.makeStream()
        answer = sink
        presented = true
        SupportTrace.log(.vpn,"等待用户确认切换连接")
        defer {
            answer = nil
            presented = false
            sink.finish()
        }
        for await allow in stream {
            guard !Task.isCancelled else { return false }
            SupportTrace.log(.vpn,"用户选择已返回",.info,[.accepted:allow ? 1 : 0])
            return allow
        }
        return false
    }

    func resolve(_ allow: Bool) {
        answer?.yield(allow)
        answer?.finish()
        answer = nil
    }
}

extension View {
    /// Replace only the contents of the enclosing navigation stack. Keep the
    /// owning view and its connection task alive until the decision returns.
    func inlineVPNChoice(_ choice: VPNChoice, offerDownload: Bool = false) -> some View {
        modifier(InlineVPNChoice(choice: choice, offerDownload: offerDownload))
    }
}

private struct InlineVPNChoice: ViewModifier {
    let choice: VPNChoice
    let offerDownload: Bool
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        ZStack {
            if choice.presented {
                VPNConflictScreen(offerDownload: offerDownload) { allow in
                    choice.resolve(allow && phase == .active)
                }
            } else {
                content
            }
        }
        .onChange(of: phase) { _, next in
            if next == .background { choice.resolve(false) }
        }
        .onDisappear { choice.resolve(false) }
    }
}

struct VPNConflictScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    let offerDownload: Bool
    let finish: (Bool) -> Void
    @State private var cached = false
    @State private var showingHelp = false
    @State private var downloading = false
    @State private var failed = false
    @Environment(\.scenePhase) private var phase

    private var needsFiles: Bool { offerDownload && !cached }
    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if showingHelp {
                    VStack(alignment: .leading, spacing: 16) {
                        Button("返回") { showingHelp = false }
                            .accessibilityIdentifier("vpnChoiceBack")
                            .frame(minHeight: 44)
                        Text("使用当前 VPN")
                            .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Text("Skydive 无法通过当前 VPN 连接这台设备。如果工作或使用 ChatGPT 需要此 VPN，请轻点“取消”以保持连接。")
                        Text("已在使用小火箭？").font(.headline)
                        Text("在小火箭的“设置”中向下滚动到“其他”或“杂项”。若有“包含路由 10.7.0.1/32”，请开启该选项，重新连接小火箭，再返回 Skydive 重试。")
                        Text("找不到开关？请轻点“取消”以保留当前 VPN，然后前往 App Store 检查小火箭更新。")
                            .accessibilityIdentifier("vpnMissingRouteHelp")
                        Link("在 App Store 中查看 Shadowrocket", destination: URL(string: "https://apps.apple.com/app/id932747118")!)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("vpnShadowrocketStore")
                        Text("可选的付费应用，代理服务需另行购买。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 36, weight: .medium))
                        .foregroundStyle(.white).frame(width: 86, height: 86)
                        .background(LinearGradient(colors: [.cyan, .blue, .indigo],
                            startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                        .shadow(color: .blue.opacity(0.2), radius: 14, y: 7).accessibilityHidden(true)
                    VStack(spacing: 10) {
                        Text("使用小火箭连接").font(.title.bold()).tracking(-0.6)
                            .accessibilityAddTraits(.isHeader)
                        Text("请在小火箭中开启“包含路由 10.7.0.1/32”，连接后返回这里。")
                            .foregroundStyle(.secondary)
                    }.multilineTextAlignment(.center)
                    if downloading {
                        ProgressView("正在下载并检查设置文件…")
                        Text("文件准备好之前，当前 VPN 会保持连接。")
                    } else {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "info.circle").foregroundStyle(.blue).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 8) {
                                Text("可能有其他 VPN 正在运行").font(.headline)
                                Text("打开小火箭可能会断开其他 VPN。轻点“取消”可保留当前连接。")
                            }
                        }
                        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
                        if failed {
                            Text("下载失败。当前 VPN 未改变。你可以重试，也可以立即切换并在设置过程中下载文件。")
                        } else if needsFiles {
                            Text("切换之前，Skydive 会从 GitHub 或 jsDelivr 下载最多 21 MB 的设置文件。")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
            }.padding(.horizontal, 24).padding(.vertical, 20).frame(maxWidth: .infinity)
        }
        .id(showingHelp)
        .background(LinearGradient(
            colors: [colorScheme == .dark ? Color.blue.opacity(0.15) : Color(red: 0.9, green: 0.95, blue: 1),
                     Color(uiColor: .systemBackground)], startPoint: .top, endPoint: .bottom
        ).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if !downloading && !showingHelp {
                VStack(spacing: 8) {
                    Button {
                        if needsFiles { downloading = true }
                        else { finish(true) }
                    } label: {
                        Text(failed ? "重新下载" : "打开小火箭")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 56)
                            .foregroundStyle(.white)
                            .background(Color(red: 0.14, green: 0.35, blue: 0.88), in: RoundedRectangle(cornerRadius: 20))
                    }
                    if failed {
                        Button("打开小火箭，稍后下载") { finish(true) }.frame(minHeight: 44)
                    }
                    Button { showingHelp = true } label: {
                        HStack {
                            Text("我需要保留当前 VPN")
                            Image(systemName: "chevron.right").accessibilityHidden(true)
                        }.frame(minHeight: 44)
                    }
                }.padding(.horizontal, 24).padding(.vertical, 12)
            }
        }
        .navigationTitle("手机设置").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消", role: .cancel) { finish(false) }
                    .accessibilityIdentifier("vpnChoiceCancel")
            }
        }
        .task {
            if offerDownload { cached = await DDIPrefetch.isCached() }
        }
        .task(id: downloading) {
            guard downloading else { return }
            do {
                try await DDIPrefetch.fetch()
                try Task.checkCancellation()
                finish(phase == .active)
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                downloading = false
            }
        }
    }
}

struct VPNRecoveryActions: View {
    let model: ProbeModel
    var showCheckAgain = true
    let disconnect: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if showCheckAgain {
                Button { model.checkVPNReachability() } label: {
                    Label(model.checkingVPN ? "正在检查…" : "重新检查", systemImage:"arrow.clockwise")
                        .frame(minHeight:44)
                }.disabled(model.checkingVPN)
            }
            Button("断开手机控制", role:.destructive) {
                disconnect()
            }.frame(minHeight:44)
        }.font(.subheadline.weight(.semibold))
    }
}
