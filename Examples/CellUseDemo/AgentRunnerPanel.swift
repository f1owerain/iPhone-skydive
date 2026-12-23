// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import SwiftUI
import UIKit

struct AgentRunnerPanel: View {
    let run: OnDeviceAgentRun
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自动操作演示 · \(run.demo)").font(.headline)
            Text("状态为\(run.report.runner.status.displayName)")
            Text("执行方式为\(run.report.executionMode)，等待 \(run.report.minimumBackgroundSeconds, specifier: "%.0f") 秒后首次判断")
                .font(.caption)
            Text("已提供 \(run.report.runner.observations.count) 帧画面，已接受 \(run.report.runner.acceptedInputCount) 次输入，等待 \(run.report.runner.waitCount) 次")
                .font(.caption)
            if let reason = run.report.runner.stopReason { Text("已停止，原因是\(reason)").foregroundStyle(.orange) }
            Text("本次用预设脚本测试运行环境。脚本不会解读截图，请自行核对结果。")
                .font(.caption)
            if run.demo == "calculator", let image = run.intermediateImage {
                Text("第一次轻点后，确认是否显示 7")
                Image(uiImage: UIImage(cgImage: image.image))
                    .resizable().scaledToFit().frame(maxHeight: 240).privacySensitive()
            }
            if let image = run.finalImage {
                Text(run.demo == "calculator" ? "第二次轻点后，确认是否显示 77" : "输入后，请检查屏幕上的结果")
                Image(uiImage: UIImage(cgImage: image.image))
                    .resizable().scaledToFit().frame(maxHeight: 240).privacySensitive()
                if run.demo == "calculator" {
                    Button("我看到数字从 0 变为 7，再变为 77", action: run.confirmDemoResult)
                        .buttonStyle(.borderedProminent).disabled(run.report.runner.status != .completed)
                } else {
                    Button(run.demo == "swipe" ? "“设置”列表已滚动" : "草稿内容与测试文本完全一致", action: run.confirmControlResult)
                        .buttonStyle(.borderedProminent).disabled(run.report.runner.status != .completed)
                }
            }
            if run.report.userConfirmedZeroSevenSeventySeven || run.report.userConfirmedControlResult { Text("已记录你的确认。请打开“查看报告”并发送报告。").font(.caption) }
        }
    }
}
