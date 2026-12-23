// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import SwiftUI
import CellUse

struct GlidePanel: View {
    let model: ProbeModel
    @State private var vision = false
    @State private var command = "向下滚动"
    @State private var key = ""
    @State private var confirm = false
    @FocusState private var editing: Bool
    // Translate only the local UI syntax. Keep typed content and remote prompts intact.
    private var submittedCommand: String {
        vision ? command : GlideCommand.fromChineseUI(command)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("控制模式", selection: $vision) {
                Text("本地").tag(false)
                Text("OpenAI 视觉识别").tag(true)
            }.pickerStyle(.segmented)
            Text("需要我做什么？").font(.title2.bold())
            TextField("输入或听写指令", text: $command, axis: .vertical)
                .lineLimit(1...4).focused($editing).textFieldStyle(.roundedBorder)
            if vision {
                SecureField("OpenAI API 密钥", text: $key)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .textFieldStyle(.roundedBorder).privacySensitive().focused($editing)
                Text("最多执行 3 次操作。每一步都会将你的指令和完整截图发送给 OpenAI，并产生 API 费用。请只在不含敏感信息的测试页面使用。轻点位置可能有误。")
            } else {
                HStack {
                    ForEach(["向下滚动", "轻点 通用", "输入 Hello"], id: \.self) { sample in
                        Button(sample) { command = sample }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
                Text("可使用“向上滚动”“向下滚动”“轻点 通用”或“输入 Hello”。指令与内容之间留一个空格。轻点目标的文字应在屏幕上唯一。输入仅支持最多 32 个可打印的 ASCII 字符。本地模式下，屏幕画面只保留在本机。")
            }
            Text("请先准备好目标应用，启动后在 4 秒内切换过去。返回这里即可停止。")
                .font(.callout.bold())
            if let run = model.agentRun {
                Text("\(run.report.runner.status.displayName) · 已接受 \(run.report.runner.acceptedInputCount) 次输入").bold()
                if let reason = run.report.runner.stopReason { Text(reason) }
                Text(model.glideStatus)
                Text("关闭此页面并重新连接后，即可运行新任务。")
            } else {
                Button {
                    editing = false
                    confirm = true
                } label: {
                    Label("开始任务", systemImage: "play.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!model.canArmControlDemo || (vision ? key.isEmpty || command.isEmpty : GlideCommand.local(submittedCommand) == nil && LabelAgent.label(submittedCommand) == nil))
                if !model.canArmControlDemo { Text("请返回手机设置进行连接。").foregroundStyle(.secondary) }
            }
        }
        .font(.subheadline)
        .padding().background(.indigo.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        .confirmationDialog(vision ? "向 OpenAI 发送截图并允许最多 3 次操作？" : "允许在下一个应用中执行一次操作？", isPresented: $confirm, titleVisibility: .visible) {
            Button("开始并切换应用") {
                model.armGlide(goal: submittedCommand, key: vision ? key.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
                key = ""
            }
        }
    }
}
