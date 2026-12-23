// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import SwiftUI
import UIKit

struct SequencePanel: View {
    let model: ProbeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("两步操作结果 · 0 → 7 → 77").font(.headline)
            Text("当前进度为\(model.sequence.status)").font(.callout)
            if let reason = model.sequence.stopReason {
                Text("已停止，原因是\(reason)").foregroundStyle(.orange)
            }
            Text("两次轻点位置固定，每次都有发送回执，两次之间会更新画面。请自行核对数字，本测试不使用文字识别或参考图匹配。").font(.caption)
            ForEach(model.sequence.actions, id: \.step) { action in
                HStack {
                    Image(systemName: action.commandAccepted ? "checkmark.circle.fill" : "circle")
                    Text("第 \(action.step) 次轻点，\(action.commandAccepted ? "已接受" : action.commandAttempted ? "已尝试" : "未尝试")")
                    if let seconds = action.commandBackgroundSeconds {
                        Text("\(seconds, specifier: "%.2f") 秒").monospacedDigit()
                    }
                }.font(.callout)
            }
            if let intermediate = model.sequenceIntermediate {
                Text("两次轻点之间的截图，请确认是否显示 7").font(.subheadline.bold())
                Image(uiImage: UIImage(cgImage: intermediate.image))
                    .resizable().scaledToFit().frame(maxHeight: 240).privacySensitive()
            }
            if let result = model.sequenceResult {
                Text("第二次轻点后，确认是否显示 77").font(.subheadline.bold())
                Image(uiImage: UIImage(cgImage: result.image))
                    .resizable().scaledToFit().frame(maxHeight: 300).privacySensitive()
                Button("我看到数字从 0 变为 7，再变为 77", action: model.confirmSequenceResult)
                    .buttonStyle(.borderedProminent)
                Text(model.sequence.userConfirmedZeroSevenSeventySeven
                     ? "已记录你的确认。请打开“查看报告”并发送报告。"
                     : "仅在确实按此顺序变化时确认。仅凭画面变化无法证明结果为 77。")
                    .font(.caption)
            }
        }
    }
}
