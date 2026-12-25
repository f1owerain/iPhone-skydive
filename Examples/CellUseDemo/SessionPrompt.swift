import Foundation

/// Only the optional client context is configurable. Session type, transport,
/// available controls and service-side defaults do not depend on this selection.
enum SessionPromptMode: String, CaseIterable, Sendable {
    case empty, iphone, controls, custom

    var title: String {
        switch self {
        case .empty: "不附加提示词"
        case .iphone: "只说明是 iPhone"
        case .controls: "手机操作说明"
        case .custom: "自定义"
        }
    }
}

/// One-shot text for this call. No draft or request IDs are persisted.
struct TypedInstruction {
    private var pending: String?
    var prepared: Bool { pending != nil }

    mutating func discard() { pending = nil }
    mutating func set(_ raw: String) {
        let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        pending = text.isEmpty || text.count > 1600 ? nil : text
    }
    mutating func take() -> [String:String]? {
        guard let text = pending else { return nil }
        pending = nil
        return ["type":"input.text.append","source":"typed","text":text,
                "submission_id":UUID().uuidString,
                "event_id":"event_" + UUID().uuidString.replacingOccurrences(of:"-",with:"")]
    }
}

enum AppOpening: String, CaseIterable, Sendable {
    case desktop, quick
    static let key = "skydive.appOpening.v1"
    static func load(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .desktop
    }
    var title: String { self == .desktop ? "桌面点击优先" : "快速启动" }
}

struct SessionPrompt: Equatable, Sendable {
    var opening: AppOpening = .desktop
    static let modeKey = "skydive.sessionPrompt.mode.v1"
    private static let textKey = "skydive.sessionPrompt.text.v1"
    var mode: SessionPromptMode = .controls
    var custom = ""

    static func load(from defaults: UserDefaults = .standard) -> Self {
        let mode = defaults.string(forKey:modeKey).flatMap(SessionPromptMode.init(rawValue:)) ?? .controls
        return Self(opening:.load(from:defaults),mode:mode,custom:defaults.string(forKey:textKey) ?? "")
    }

    var canSave: Bool {
        mode != .custom || !custom.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    }

    @discardableResult func save(to defaults: UserDefaults = .standard) -> Bool {
        guard canSave else { return false }
        if custom.isEmpty { defaults.removeObject(forKey:Self.textKey) }
        else { defaults.set(custom,forKey:Self.textKey) }
        defaults.set(opening.rawValue,forKey:AppOpening.key)
        defaults.set(mode.rawValue,forKey:Self.modeKey)
        return true
    }

    static let identity = "这是一部 iPhone。"
    static let actions = """
    受控设备是 iPhone。坐标原点在当前图像左上角，旋转后画面尺寸可能变化。
    起始画面可能是主屏幕或用户指定的应用，请先观察。computer.press 的 key 为 home 时返回 iPhone 主屏幕，主屏幕下滑可打开搜索。
    其他应用中的 computer.click 左键单击对应轻点，computer.drag 对应滑动，computer.hold、computer.move、computer.release 对应连续触摸。
    computer.scroll 的 dy 为负时滚向后面的内容，为正时滚向前面的内容，dx 对应横向滚动。
    computer.text 可向已聚焦的输入框输入单行 Unicode 文字，容量为 4096 个 UTF-8 字节，长文本和非 ASCII 文本通过剪贴板粘贴。
    computer.ink 的 text1 文字显示在 Skydive 和灵动岛，computer.hangup 结束会话。
    """
    static let launch = "配对启动可用时，将 [[skydive:open:应用显示名]] 作为 computer.text 的完整内容即可打开已安装的应用。时钟、地图和 Spotify 也分别支持 [[skydive:clock]]、[[skydive:maps]]、[[skydive:spotify]]。"
    // The editable copy omits any fixed resolution so it works after rotation.
    static let desktop = "打开应用时先看当前画面。若不在桌面，发 computer.press 的 home，再看新画面。轻点目标图标，遇到文件夹先点开再确认。找不到时翻页或用桌面搜索。每步等新画面，区分相似名称。不要发送直接启动标签。"
    var template: String { Self.actions + "\n" + (opening == .quick ? Self.launch : Self.desktop) }

    func context(width:Int, height:Int, pairedLaunchAvailable:Bool) -> String? {
        switch mode {
        case .empty: return nil
        case .iphone: return Self.identity
        case .controls:
            let base = Self.actions + "\n" + (opening == .quick && pairedLaunchAvailable ? Self.launch : Self.desktop)
            return base + "\n初始画面为 \(width)×\(height) 像素。"
        case .custom:
            // User text is never interpolated or treated as a command by the client.
            return canSave ? custom : nil
        }
    }

    func session(width:Int, height:Int, pairedLaunchAvailable:Bool) -> [String:Any] {
        let computer: [String:Any] = [
            "platform":"windows", "reasoning_effort":"low", "command_extensions":["hangup"],
            "drawing":["supported":["ink","annotations.clear"]], "previews":["label_text"],
            "timing":["sleep_mode":"relative","client_monotonic":true,"client_action_freshness":true]
        ]
        var result: [String:Any] = ["type":"skydive","computer":computer]
        if let text = context(width:width,height:height,pairedLaunchAvailable:pairedLaunchAvailable) {
            result["context"] = text
        }
        return result
    }
}
