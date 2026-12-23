// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import SwiftUI

struct ReviewerDemo: View {
    @Bindable var model: ProbeModel
    @Environment(\.dismiss) private var dismiss
    @State private var phoneSetup = false
    @State private var stopping = false

    var body: some View {
        NavigationStack {
            List {
                Section("练习会话") {
                    NavigationLink("试用示例语音指令") {
                        ReviewerPracticeSession()
                    }
                    Text("通过预设的计算器示例了解如何聆听指令、执行操作并显示回复。演示使用示例数据。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("在这台 iPhone 上进行实际检查") {
                    NavigationLink("测试麦克风") {
                        MicrophoneCheck()
                    }
                    NavigationLink("测试屏幕与触控") {
                        ReviewerPhoneCheck(model: model) {
                            phoneSetup = true
                        }
                    }
                    .accessibilityIdentifier("reviewer.phoneCheck")
                    Text("麦克风检查在本机完成。屏幕与触控检查需要已配对且开启开发者模式的真实 iPhone，并且只轻点本应用内的测试目标。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("完整 Skydive 会话") {
                    Text("在首页连接能使用 Skydive 的 ChatGPT 账号，即可测试实时 AI、画面传输和跨应用控制。")
                }
            }
            .navigationTitle("审核演示")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成", action: close).disabled(stopping)
                }
            }
            .sheet(isPresented: $phoneSetup) {
                NavigationStack { PhoneSetup(model: model) }
            }
        }
        .interactiveDismissDisabled()
    }

    private func close() {
        guard !stopping else { return }
        stopping = true
        Task {
            if model.initialized || model.hasSession || model.localConnection.status == .connected {
                await model.stop()
                model.localConnection.disconnect()
            }
            dismiss()
        }
    }
}

private struct ReviewerPhoneCheck: View {
    @Bindable var model: ProbeModel
    let openSetup: () -> Void
    @State private var target = ProbeTargetControl()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                #if targetEnvironment(simulator)
                ContentUnavailableView("需要真实的 iPhone", systemImage: "iphone",
                    description: Text("模拟器中可试用示例语音指令。配对、屏幕采集和触控需要真实 iPhone。"))
                #else
                if model.phoneReady {
                    Text(model.challenge)
                        .font(.system(size: 30, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .accessibilityLabel("屏幕验证标记 \(model.challenge)")
                    ProbeTargetButton(control: target, activated: model.selfTapPassed) {
                        model.testTargetActivated()
                    }.frame(height: 54)
                    Button("检查屏幕与触控") { model.runSelfTap(target: target) }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.testing)
                    Text("请停留在此页面，让应用自动轻点目标。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text(model.message).accessibilityIdentifier("reviewer.phoneResult")
                } else {
                    Text("请按手机设置指引连接这台 iPhone，然后返回此处。")
                    Button("打开手机设置", action: openSetup).buttonStyle(.borderedProminent)
                }
                #endif
            }.padding(24).frame(maxWidth: .infinity)
        }
        .multilineTextAlignment(.center)
        .navigationTitle("屏幕与触控")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ReviewerPracticeSession: View {
    @State private var state = Phase.idle

    private enum Phase {
        case idle, listening, paused, reply, finished
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Label("预设练习会话", systemImage: "play.rectangle")
                    .font(.headline).foregroundStyle(.secondary)
                switch state {
                case .idle:
                    Text("无需登录或共享屏幕及麦克风，即可练习会话控制。")
                    Button("开始练习会话") { state = .listening }.buttonStyle(.borderedProminent)
                case .listening:
                    Text("正在听").font(.title.bold())
                    Button("播放示例请求“在计算器中输入 7”") { state = .reply }
                        .buttonStyle(.borderedProminent)
                    Button("暂停练习") { state = .paused }
                case .paused:
                    Text("已暂停").font(.title.bold())
                    Button("继续练习") { state = .listening }.buttonStyle(.borderedProminent)
                case .reply:
                    Text("7").font(.system(size: 72, weight: .light, design: .monospaced))
                        .accessibilityLabel("计算器示例结果为 7")
                    Text("示例回复“我已在计算器中输入 7。”")
                    Button("再试一次") { state = .listening }
                case .finished:
                    Text("练习会话已结束").font(.title.bold())
                    Button("重新开始") { state = .idle }
                }
                if state == .listening || state == .paused || state == .reply {
                    Button("结束练习", role: .destructive) { state = .finished }
                }
            }.padding(24).frame(maxWidth: .infinity)
        }
        .multilineTextAlignment(.center)
        .navigationTitle("示例语音指令")
        .navigationBarTitleDisplayMode(.inline)
    }
}
