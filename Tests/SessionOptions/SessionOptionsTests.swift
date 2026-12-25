import Foundation

@main struct SessionOptionsTests {
    @MainActor static func main() throws {
        let name = "SkydiveTests." + UUID().uuidString
        let prefs = UserDefaults(suiteName:name)!
        defer { prefs.removePersistentDomain(forName:name) }
        precondition(SessionPrompt.load(from:prefs).mode == .controls)
        precondition(SessionPromptMode.allCases == [.empty,.iphone,.controls,.custom])
        let sample = "  一句自定义文字\n\"test\" {{width}} 🪂  "
        for mode in SessionPromptMode.allCases {
            let input = SessionPrompt(mode:mode,custom:sample)
            precondition(input.save(to:prefs))
            let saved = SessionPrompt.load(from:prefs)
            precondition(saved == input)
            for paired in [true,false] {
                let payload = saved.session(width:720,height:1500,pairedLaunchAvailable:paired)
                let data = try JSONSerialization.data(withJSONObject:payload)
                let result = try JSONSerialization.jsonObject(with:data) as! [String:Any]
                let spec = result["computer"] as! [String:Any]
                precondition(spec["platform"] as? String == "windows")
                precondition(result["type"] as? String == "skydive")
                let context = result["context"] as? String
                switch mode {
                case .empty:
                    precondition(result["context"] == nil)
                case .iphone:
                    precondition(context == "这是一部 iPhone。")
                case .controls:
                    let text = context!
                    precondition(text.contains("iPhone") && text.contains("720×1500"))
                    precondition(!text.contains("[[skydive:open:") && text.contains("文件夹"))
                    var quick = saved
                    quick.opening = .quick
                    precondition(quick.save(to:prefs))
                    precondition(SessionPrompt.load(from:prefs).opening == .quick)
                    let quickText = quick.context(width:720,height:1500,pairedLaunchAvailable:paired)!
                    precondition(quickText.contains("[[skydive:open:") == paired)
                    precondition(quickText.contains("文件夹") == !paired)
                    precondition(text.contains("computer.click") && text.contains("computer.text"))
                case .custom:
                    precondition(context == sample)
                }
                if mode != .custom { precondition(!String(decoding:data,as:UTF8.self).contains("一句自定义文字")) }
            }
        }
        let blank = SessionPrompt(mode:.custom,custom:" \t\n")
        precondition(!blank.save(to:prefs))
        precondition(SessionPrompt.load(from:prefs).custom == sample)
        precondition(SessionPrompt(mode:.empty).save(to:prefs))
        precondition(SessionPrompt.load(from:prefs).custom.isEmpty)
        prefs.set("unknown",forKey:SessionPrompt.modeKey)
        precondition(SessionPrompt.load(from:prefs).mode == .controls)

        precondition(SessionCheck.decode([:]).decision == .completed)
        precondition(SessionCheck.decode(["outcome":NSNull()]).kind == 2)
        precondition(SessionCheck.decode(["outcome":"not_a_verdict"]).decision == .unknown)
        precondition(SessionCheck.decode(["outcome":["allowed":true,"denied":true]]).decision == .blocked)
        precondition(SessionCheck.decode(["outcome":"ok","requires_user_confirmation":true]).decision == .owner)
        precondition(SessionCheck.decode(["status":"error"]).decision == .failed)
        precondition(SessionCheck.decode(["outcome":["verdict":"allowed"]]).decision == .allowed)
        precondition(SessionCheck.decode(["outcome":"allowed","decision":"denied"]).decision == .blocked)
        precondition(SessionCheck.decode(["outcome":["more":false]]).decision == .unknown)
        precondition(SessionCheck.decode(["outcome":42]).kind == 4)
        var typed = TypedInstruction()
        typed.set("  打开计算器  ")
        let packet = typed.take()
        precondition(packet?["text"] == "打开计算器" && packet?["type"] == "input.text.append")
        precondition(packet?["source"] == "typed" && typed.take() == nil)
        typed.set("   ")
        precondition(!typed.prepared)
        typed.set(String(repeating:"字",count:1601))
        precondition(!typed.prepared)
        typed.set("未发送")
        typed.discard()
        precondition(!typed.prepared)
        let launch = SkydiveLaunch()
        launch.sessionChanged(true)
        precondition(!launch.reserve(now:1))
        launch.sessionChanged(false)
        launch.preparationChanged(true)
        precondition(!launch.reserve(now:2))
        launch.preparationChanged(false)
        precondition(launch.reserve(now:3))
        precondition(!launch.reserve(now:3.1))
        launch.finishPresentation() // user cancelled the transition
        precondition(!launch.consume(now:4))
        precondition(launch.reserve(now:5))
        launch.sessionChanged(true) // another entry point won the race
        launch.sessionChanged(false)
        precondition(!launch.request(now:6))
        launch.finishPresentation()
        precondition(launch.reserve(now:7))
        precondition(launch.request(now:8))
        launch.finishPresentation()
        precondition(!launch.reserve(now:8.1))
        precondition(launch.consume(now:9))
        precondition(!launch.consume(now:9.1))
        precondition(launch.reserve(now:10))
        precondition(launch.request(now:11))
        launch.finishPresentation()
        precondition(!launch.consume(now:22))
        precondition(launch.reserve(now:23))
        precondition(launch.request(now:24))
        launch.finishPresentation()
        launch.preparationChanged(true)
        precondition(launch.pending == nil)
        print("All four prompt modes, persistence and shortcut handoff passed")
    }
}
