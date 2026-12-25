import SwiftUI

struct SessionPromptView: View {
    let live: GlideLive
    private let original: SessionPrompt
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SessionPrompt
    @State private var confirmation: Decision?
    @FocusState private var editing: Bool

    private enum Decision: String, Identifiable {
        case replace, clear, discard
        var id: String { rawValue }
    }

    init(live: GlideLive) {
        self.live = live
        let saved = SessionPrompt.load()
        original = saved
        _draft = State(initialValue:saved)
    }

    var body: some View {
        Form {
            if live.active {
                Text("请先结束当前会话，再查看或修改提示词。")
            } else {
                Section {
                    Picker("打开应用的方式", selection: $draft.opening) {
                        ForEach(AppOpening.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("打开应用的方式")
                } footer: {
                    Text(draft.opening == .desktop
                         ? "先回主屏幕，翻页或点开文件夹，观察后轻点图标。直接启动指令不会执行。"
                         : "允许通过已配对的本机服务按名称打开应用。不可用时仍能从桌面点按。")
                }
                choices
                preview
                if draft.mode != .custom && !draft.custom.isEmpty {
                    Section {
                        Button("清除保存的自定义内容",role:.destructive) { confirmation = .clear }
                    } footer: {
                        Text("换到其他选项会保留自定义内容，但不会发送它。清除后请点“保存”。")
                    }
                }
            }
        }
        .navigationTitle("内置提示词")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(draft != original)
        .interactiveDismissDisabled(draft != original)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            if draft != original {
                ToolbarItem(placement:.cancellationAction) {
                    Button("取消") { confirmation = .discard }
                }
            }
            ToolbarItem(placement:.confirmationAction) {
                Button("保存") {
                    guard !live.active, draft.save() else { return }
                    SupportTrace.log(.app,"已更新会话提示词设置")
                    dismiss()
                }
                .disabled(live.active || !draft.canSave || draft == original)
            }
            ToolbarItemGroup(placement:.keyboard) {
                Spacer()
                Button("收起键盘") { editing = false }
            }
        }
        .alert(item:$confirmation) { decision in
            switch decision {
            case .replace:
                Alert(title:Text("用手机操作说明覆盖当前草稿？"),
                      primaryButton:.destructive(Text("覆盖")) {
                          draft.mode = .custom
                          draft.custom = draft.template
                      },
                      secondaryButton:.cancel(Text("取消")))
            case .clear:
                Alert(title:Text("清空自定义内容？"),
                      message:Text("保存后生效。自定义内容清空后，可改选其他模式或重新填写。"),
                      primaryButton:.destructive(Text("清空")) { draft.custom = "" },
                      secondaryButton:.cancel(Text("取消")))
            case .discard:
                Alert(title:Text("放弃未保存的改动？"),
                      primaryButton:.destructive(Text("放弃修改")) { dismiss() },
                      secondaryButton:.cancel(Text("继续编辑")))
            }
        }
    }

    private var choices: some View {
        Section {
            ForEach(SessionPromptMode.allCases,id:\.self) { option in
                Button {
                    editing = false
                    draft.mode = option
                } label: {
                    HStack {
                        Text(option.title).foregroundStyle(.primary)
                        if option == .controls {
                            Text("默认").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if draft.mode == option {
                            Image(systemName:"checkmark").foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(draft.mode == option ? .isSelected : [])
            }
        } header: {
            Text("新会话使用的附加提示词")
        } footer: {
            Text("保存后从下次新会话开始使用。四种模式都使用 Windows 指令格式。这里控制手机额外发送的文字，服务端规则和系统权限仍然有效。")
        }
    }

    @ViewBuilder private var preview: some View {
        switch draft.mode {
        case .empty:
            Section("发送内容") {
                Text("不发送附加提示词。助手可能按电脑界面理解屏幕，部分手机操作可能失败。")
            }
        case .iphone:
            Section("只发送这句话") {
                Text(verbatim:SessionPrompt.identity).textSelection(.enabled)
            }
        case .controls:
            Section {
                Text(verbatim:draft.template).font(.callout).textSelection(.enabled)
                Button("复制到自定义并编辑") { useTemplate() }
            } header: {
                Text("手机操作说明")
            } footer: {
                Text("建立会话时自动补充画面宽高。快速启动不可用时会改用桌面点击说明。")
            }
        case .custom:
            Section {
                TextEditor(text:$draft.custom)
                    .frame(minHeight:200)
                    .focused($editing)
                    .privacySensitive()
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityLabel("自定义提示词")
                if !draft.canSave {
                    Text("输入提示词或使用下方的手机操作说明。留空可改选“不附加提示词”。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("填入手机操作说明") { useTemplate() }
                if !draft.custom.isEmpty {
                    Button("清空内容",role:.destructive) { confirmation = .clear }
                }
            } header: {
                Text("自定义提示词")
            } footer: {
                Text("只发送你写的文字，不自动拼接其他说明。内容保存在本机，使用此选项建立会话时会发给 OpenAI。诊断日志不保存正文。请勿填写密码、验证码、密钥或隐私信息。")
            }
        }
    }

    private func useTemplate() {
        if draft.custom.isEmpty || draft.custom == draft.template {
            draft.mode = .custom
            draft.custom = draft.template
        } else {
            confirmation = .replace
        }
    }
}
