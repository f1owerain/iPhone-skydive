import SwiftUI
import UIKit

enum FaultMark: String, CaseIterable, TraceLabel {
    case tap = "点击没反应", english = "英文求助或反复等待", voice = "听不到或说不了话"
    case disconnected = "连接中断", other = "其他异常"
}

struct FaultMarkerMenu: View {
    let recorded: () -> Void
    var body: some View {
        ForEach(FaultMark.allCases, id:\.self) { issue in
            Button(issue.rawValue) {
                guard SupportTrace.enabled else { return }
                SupportTrace.log(.marker, "用户标记", .mark, tags:[issue])
                recorded()
            }
        }
    }
}

struct SupportLogView: View {
    let live: GlideLive
    @State private var enabled = SupportTrace.enabled
    @State private var snapshot: TraceSnapshot?
    @State private var scope = TraceRange.recent
    @State private var area: TraceArea?
    @State private var problems = false
    @State private var busy = false
    @State private var confirmClear = false
    @State private var sheet: DiagnosticExport?
    @State private var temporaryFile: URL?
    @State private var message = ""
    @State private var refreshID = 0
    @Environment(\.scenePhase) private var phase

    private func refresh() { refreshID &+= 1 }

    private func share() {
        guard !busy, !live.active else { return }
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do {
                let url = try await SupportTrace.shared.export(scope)
                guard !live.active, phase == .active else {
                    SupportTrace.shared.discard(url)
                    message = "请在结束会话后，保持这个页面打开并重试。"
                    return
                }
                temporaryFile = url
                sheet = DiagnosticExport(url:url)
            } catch TraceExportError.noMarker {
                message = "还没有保留的问题标记，请先标记或改选其他范围。"
            } catch TraceExportError.empty {
                message = "所选时间内没有记录，请选择其他时间范围。"
            } catch {
                message = "无法生成文件，请检查剩余空间并解锁手机后重试。"
            }
        }
    }

    private func clear() {
        busy = true
        Task {
            defer { busy = false; refresh() }
            do {
                live.forgetTraceContext()
                try await SupportTrace.shared.clear()
                snapshot = nil
                scope = .recent
                message = enabled ? "已清空。新发生的事件会继续记录。" : "已清空。"
            } catch { message = "未能全部清空，请解锁手机后重试。" }
        }
    }

    var body: some View {
        List {
            Section {
                Toggle("记录诊断日志", isOn:Binding(get:{ enabled },set:{ next in
                    enabled = next
                    SupportContext.shared.setEnabled(next)
                    if !next { live.forgetTraceContext() }
                    if next && live.active { SupportTrace.log(.session,"在现有会话中开启记录",.begin) }
                    message = next ? "已开始记录新事件。" : "已停止记录，原有日志仍可导出或删除。"
                    refresh()
                }))
                Menu {
                    FaultMarkerMenu {
                        scope = .marker
                        message = "请核对最近标记时间。可以导出标记前后各 10 分钟的记录。"
                        refresh()
                    }
                } label: {
                    Label("标记刚才的问题", systemImage:"flag.fill")
                }.disabled(!enabled)
                if let snapshot {
                    if let mark = snapshot.lastMark {
                        LabeledContent("最近标记", value:mark.formatted(date:.abbreviated,time:.standard))
                    }
                    LabeledContent("日志占用", value:ByteCountFormatter.string(fromByteCount:Int64(snapshot.bytes),countStyle:.decimal))
                    if snapshot.writeErrors > 0 || snapshot.lost > 0 {
                        Text("本次启动有 \(snapshot.writeErrors) 次写入异常，因排队丢弃 \(snapshot.lost) 条。")
                            .foregroundStyle(.orange)
                    }
                }
            } footer: {
                Text("自动保留最近 7 天，最多 100 MB。长按首页顶部的 Skydive 标志也能标记问题。只记录状态、操作类别、耗时和错误码，不记录截图、录音、文字内容、点击坐标、账号、密钥或网络地址。")
            }
            Section {
                Picker("时间范围",selection:$scope) {
                    ForEach(TraceRange.allCases,id:\.self) { range in
                        Text(range.rawValue).tag(range)
                    }
                }
                Button(action:share) {
                    Label("导出诊断文件",systemImage:"square.and.arrow.up")
                }.disabled(busy || live.active)
                if busy { ProgressView("正在处理…") }
                if !message.isEmpty { Text(message).font(.footnote) }
            } footer: {
                Text(live.active ? "请先结束会话，再查看或导出日志。"
                     : "只在你选择分享时导出。文件含时间和操作类别，请只发给信任的人。可在分享面板选择“存储到‘文件’”。导出包含所选时间内的所有类别，不受下方筛选影响。")
            }
            if !live.active {
                Section("最近事件") {
                    Picker("类别",selection:$area) {
                        Text("全部").tag(nil as TraceArea?)
                        ForEach(TraceArea.allCases,id:\.self) { item in
                            Text(item.rawValue).tag(Optional(item))
                        }
                    }.onChange(of:area) { _,_ in refresh() }
                    Toggle("只看异常和标记",isOn:$problems).onChange(of:problems) { _,_ in refresh() }
                    if let snapshot {
                        if snapshot.rows.isEmpty { Text("暂无符合条件的记录").foregroundStyle(.secondary) }
                        ForEach(snapshot.rows,id:\.selfID) { row in
                            DisclosureGroup {
                                Text(row.details).font(.caption.monospaced()).textSelection(.enabled)
                            } label: {
                                VStack(alignment:.leading,spacing:4) {
                                    Text("\(row.area.rawValue) · \(row.event)").font(.subheadline)
                                    if let note = row.summary {
                                        Text(note).font(.footnote).foregroundStyle(.secondary)
                                    }
                                    Text("\(row.time.formatted(date:.abbreviated,time:.standard)) · \(row.level.rawValue)")
                                        .font(.caption).foregroundStyle(row.tint)
                                }
                            }
                        }
                    }
                }
            }
            Section {
                Button("清空诊断日志",role:.destructive) { confirmClear = true }.disabled(busy)
            } footer: { Text("此页最多显示最新 160 条匹配记录。清空不会删除“用量与历史记录”里的会话报告，也不会删除你已导出到其他位置的文件。") }
        }
        .navigationTitle("诊断日志").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("刷新") { refresh() }.disabled(busy) }
        .task(id:refreshID) {
            do {
                let updated = try await SupportTrace.shared.snapshot(area:area, problemsOnly:problems)
                guard !Task.isCancelled else { return }
                snapshot = updated
            } catch { if !Task.isCancelled { message = "无法读取日志，请解锁手机后重试。" } }
        }
        .alert("清空本机诊断日志？",isPresented:$confirmClear) {
            Button("清空",role:.destructive,action:clear)
            Button("取消",role:.cancel) {}
        }
        .sheet(item:$sheet,onDismiss:{
            if let url = temporaryFile { SupportTrace.shared.discard(url) }
            temporaryFile = nil
        }) { item in DiagnosticShare(url:item.url) }
    }
}

private extension TraceRow {
    var selfID: String { "\(launch)-\(seq)" }
    var tint: Color {
        switch level {
        case .error: .red
        case .warning: .orange
        case .mark: .blue
        default: .secondary
        }
    }
    var summary: String? {
        let info = metrics ?? [:]
        if level == .mark { return labels?.first }
        if event == "服务检查结果" {
            let states = [1:"允许",2:"明确阻止",3:"检查完成",4:"需要本人确认",5:"等待明确判定",6:"检查失败"]
            return states[info["state"] ?? 0]
        }
        if event == "其他媒体播放状态" { return info["playing"] == 1 ? "让出回复声音，保留收音" : "播放结束" }
        if event == "提示到达" {
            var parts = [info["server"] == 1 ? "服务端" : "本机"]
            if info["chinese"] == 1 { parts.append("含汉字") }
            else if info["latin"] == 1 { parts.append("有拉丁字母，未见汉字") }
            if info["help"] == 1 || labels?.contains("help") == true { parts.append("求助") }
            if info["waiting"] == 1 { parts.append("等待") }
            if let n = info["repeats"], n > 1 { parts.append("近期第 \(n) 次") }
            return parts.joined(separator:" · ")
        }
        if event == "选择朗读语言", info["supported"] == 0 { return "当前语音不支持该语言，未朗读" }
        if event == "点击参数未通过本机检查" || event == "指令未完成" {
            let hints = ["systemEdge":"进入屏幕上下边缘限制区", "multipleClicks":"只支持单击",
                         "modifiers":"不支持修饰键", "unsupportedButton":"不支持这个按键",
                         "missingPosition":"缺少位置", "invalidPosition":"位置无效或越界",
                         "oldView":"仍在等待上一步或指令早于新画面", "frameTimeout":"未及时收到合适的新画面",
                         "inputUnavailable":"触控或画面暂时不可用", "noVisibleChange":"未观察到明显变化",
                         "safetyCheck":"安全检查进行中", "contextChanged":"传递期间状态已变化",
                         "screenChanged":"屏幕状态已变化", "deliveryFailed":"输入传递异常"]
            if info["permitted"] == 0 { return "Skydive 在前台，不能远程点击自己的控件" }
            return labels?.compactMap { hints[$0] }.first
        }
        return nil
    }
    var details: String {
        let fields = (metrics ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        return (["启动 \(launch) · 会话 \(session) · #\(seq) · +\(elapsedMs) ms"] + (labels ?? []) + fields).joined(separator:"\n")
    }
}

private struct DiagnosticExport: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct DiagnosticShare: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context:Context) -> UIActivityViewController {
        UIActivityViewController(activityItems:[url],applicationActivities:nil)
    }
    func updateUIViewController(_ controller:UIActivityViewController,context:Context) {}
}
