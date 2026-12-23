// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import SwiftUI

struct SharingGuide: View {
    @Environment(\.dismiss) private var dismiss
    let proceed: () -> Void
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing:12) {
                    Image(systemName:"rectangle.on.rectangle")
                        .font(.system(size:42,weight:.medium))
                        .foregroundStyle(.blue)
                        .accessibilityHidden(true)
                    Text("共享屏幕前").font(.title2.bold())
                    Text("先收起含有隐私信息的通知，确认屏幕上没有密码或验证码。")
                        .multilineTextAlignment(.center)
                }
                .padding(20).frame(maxWidth:.infinity)
                .background(.blue.opacity(0.08),in:RoundedRectangle(cornerRadius:22))
                VStack(alignment:.leading,spacing:10) {
                    Text("轻点一次“共享整个屏幕”。").font(.headline)
                    Text("等待倒计时结束。如果面板仍在，请轻点面板外部返回 Skydive。")
                    Text("“停止共享”会结束会话。关闭面板后，在 Skydive 中轻点“开始共享”重试。")
                }
                Text("开始会话后，OpenAI 将收到你的麦克风音频和整个屏幕的画面，包括屏幕上显示的通知。")
                    .font(.body).fixedSize(horizontal: false, vertical: true)
                Button("继续共享屏幕") { proceed(); dismiss() }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                Button("取消") { dismiss() }
            }.padding()
        }
    }
}
