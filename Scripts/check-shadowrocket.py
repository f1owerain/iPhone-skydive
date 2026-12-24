#!/usr/bin/env python3
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
"""Check trial source configuration and, when supplied, an unsigned IPA."""
import plistlib
import re
import sys
import zipfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]


def require(valid, message):
    if not valid:
        raise SystemExit(message)


def source(path):
    return (root / path).read_text(encoding="utf-8")


def check_language(info):
    require(info.get("CFBundleDevelopmentRegion") == "zh-Hans" and
            "zh-Hans" in info.get("CFBundleLocalizations", []), "Expected simplified Chinese")


def check_info(info, bundle):
    check_language(info)
    for permission in ("NSCameraUsageDescription", "NSMicrophoneUsageDescription", "NSLocalNetworkUsageDescription"):
        require(re.search("[一-鿿]", info[permission]), "Untranslated permission: " + permission)
    require(info["CFBundleName"] == info["CFBundleDisplayName"] == "Skydive", "Unexpected app name")
    require(info["CFBundleIdentifier"] == bundle, "Unexpected app identifier")
    require(info["BGTaskSchedulerPermittedIdentifiers"] == [bundle + ".probe.*"],
            "Background task pattern does not match bundle")
    require(info["CFBundleURLTypes"][0]["CFBundleURLSchemes"] == ["skyphone-rocket-trial"],
            "Unexpected reply scheme")


def check_session_settings():
    app = "Examples/CellUseDemo/"
    prompt = source(app + "SessionPrompt.swift")
    view = source(app + "SessionPromptView.swift")
    account = source(app + "GlideAccount.swift")
    for token in ['"platform":"windows"', 'case empty, iphone, controls, custom',
                  'case .empty: return nil', 'case .iphone: return Self.identity',
                  'static let identity = "这是一部 iPhone。"', 'var mode: SessionPromptMode = .controls',
                  'return canSave ? custom : nil', 'result["context"] = text',
                  'pairedLaunchAvailable ? Self.template : Self.actions']:
        require(token in prompt, "Unexpected session option: " + token)
    require("SessionPrompt.load()" in account and "prompt.session(" in account and
            '"context":' not in account, "Live request bypasses saved prompt options")
    require("SessionPromptMode.allCases" in view and "TextEditor(text:$draft.custom)" in view
            and "draft.save()" in view, "Missing prompt editor")
    require("SupportTrace" not in prompt and not any("draft" in line or "custom" in line
            for line in view.splitlines() if "SupportTrace." in line), "Prompt text in diagnostics")
    intent = source(app + "StartSkydiveIntent.swift")
    require(".foreground(.dynamic)" in intent and ".foreground(.immediate)" not in intent
            and "launch.reserve()" in intent and "continueInForeground(" in intent
            and "launch.request()" in intent
            and intent.index("launch.reserve()") < intent.index("continueInForeground(") < intent.index("launch.request()"),
            "Unexpected foreground transition order")
    live = source(app + "GlideLive.swift")
    require("sessionChanged(active)" in live and 'case "computer.safety.finished"' in live
            and "failure = .safetyBlocked" in live, "Missing session state or service checks")
    cursor = source(app + "GlideCommands.swift")
    require("0.055" not in cursor and "n.isFinite, n >= 0, n < Double(limit)" in cursor,
            "Invalid edge or bounds checks")


def check_project():
    check_session_settings()
    spec = source("project.yml")
    require("GlideTunnel" not in spec and "CODE_SIGN_ENTITLEMENTS" not in spec,
            "Trial still has a privileged target or entitlement")
    require("- target: SkydiveActivity" in spec, "Missing Live Activity")
    require("ShadowrocketConnection(" in source("Examples/CellUseDemo/ProbeModel.swift"),
            "Unexpected route controller")
    route = source("Sources/CellUseTunnel/ShadowrocketConnection.swift")
    require(route.count("shadowrocket://connect") == 1 and "ExistingLocalRoute.verify(peer: deviceAddress)" in route,
            "Expected one fixed launch URL and verified local route")
    model = source("Examples/CellUseDemo/ProbeModel.swift")
    require("localConnection.probeExisting()" in model and "localConnection.connect(" not in model and
            "localConnection.useDeviceAddress(vpnPeer)" in model,
            "Automatic discovery must not launch a VPN")
    diagnostics = source("Examples/CellUseDemo/NetworkDiagnosticsView.swift")
    require(all(item in diagnostics for item in ("网络诊断", "ChatGPT", "Bonjour", "choice.confirm()",
            "canOfferManualStart", "confirmSwitch: { false }")), "Missing diagnostics or manual start guard")
    require("VPNRouteCheck.isOnThisDevice" in source("Runtime/Sources/PhoneProbeRouting/RoutedNativeClient.swift"),
            "Missing same-device validation")
    package = source("Package.swift")
    for name in ["CellUsePacketTunnelProvider.swift", "CellUseTunnelController.swift"]:
        require(name in package.split("exclude: [", 1)[1].split("]", 1)[0],
                "Provider included in trial build")
    check_info(plistlib.loads((root / "Config/Info.plist").read_bytes()), "$(PRODUCT_BUNDLE_IDENTIFIER)")
    require(plistlib.loads((root / "Config/Activity.plist").read_bytes())["CFBundleDisplayName"] == "Skydive",
            "Unexpected Live Activity name")
    require('text="Skydive"' in source("Examples/CellUseDemo/Launch.storyboard"), "Unexpected launch name")
    check_language(plistlib.loads((root / "Config/Activity.plist").read_bytes()))
    require("developmentLanguage: zh-Hans" in spec, "Unexpected development language")
    samples = {
        "CellUseDemo/GlideHome.swift": ["内置提示词", "网络诊断", "诊断日志", "连接 ChatGPT", "手机控制", "开始共享", "设置", "用量与历史记录"],
        "CellUseDemo/PhoneSetup.swift": ["在设置中批准配对", "重试配对", "准备 iPhone", "允许访问本地网络"],
        "CellUseDemo/VPNChoice.swift": ["打开小火箭", "我需要保留当前 VPN", "10.7.0.1/32"],
        "CellUseDemo/SessionNotifications.swift": ["发送测试通知", "通知中心"],
        "CellUseDemo/StartSkydiveIntent.swift": ["启动 Skydive", r"\(.applicationName)"],
        "SharedBrand/SessionNote.swift": ["连接中断", "需要确认"],
        "SkydiveActivity/SkydiveWidget.swift": ["阅读完整回复"],
    }
    for path, labels in samples.items():
        body = source("Examples/" + path)
        for label in labels:
            require(label in body, f"Missing {label} in {path}")
    permissions = source("Examples/CellUseDemo/zh-Hans.lproj/InfoPlist.strings")
    info = plistlib.loads((root / "Config/Info.plist").read_bytes())
    for key, text in info.items():
        if key.endswith("UsageDescription"):
            require(f'"{key}" = "{text}";' in permissions, "Permission mismatch: " + key)
    print("Skydive Chinese UI, four prompt modes, shortcut, permissions, trial target and Shadowrocket source checks passed")


def check_ipa(path):
    app = "Payload/CellUseDemo.app/"
    with zipfile.ZipFile(path) as archive:
        require(archive.testzip() is None, "Broken zip archive")
        names = archive.namelist()
        require(len(names) == len(set(names)), "Duplicate archive entry")
        require(not any(x.endswith("embedded.mobileprovision") for x in names),
                "Expected an unsigned archive")
        info = plistlib.loads(archive.read(app + "Info.plist"))
        bundle = info["CFBundleIdentifier"]
        require(bundle == "com.skyphone.rockettrial", "Expected the trial bundle ID")
        check_info(info, bundle)
        expected = plistlib.loads((root / "Config/Info.plist").read_bytes())
        require(info.get("CFBundleVersion") == expected["CFBundleVersion"], "Unexpected IPA build number")
        plugins = [n for n in names if n.endswith(".appex/Info.plist")]
        require(len(plugins) == 1, "Expected exactly one extension")
        activity = plistlib.loads(archive.read(plugins[0]))
        check_language(activity)
        require(activity.get("CFBundleVersion") == info["CFBundleVersion"], "Extension build mismatch")
        require(any(n.endswith("/zh-Hans.lproj/InfoPlist.strings") for n in names),
                "Chinese permission strings were not packaged")
        require(activity["CFBundleDisplayName"] == "Skydive", "Unexpected packaged Live Activity name")
        require(activity["CFBundleIdentifier"] == bundle + ".activity" and
                activity["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.widgetkit-extension",
                "Unexpected extension type")
        found_launch = False
        for item in names:
            require(not re.search(r"glidetunnel|mixpanel", item, re.I), "Unexpected component")
            if not (item.startswith(app) and "/" not in item[len(app):]):
                continue
            if not (item == app + info["CFBundleExecutable"] or item.endswith(".dylib")):
                continue
            data = archive.read(item)
            require(not re.search(rb"mixpanel|skyphoneanalytics|anandxyz|/api/feedback", data, re.I),
                    "Unexpected analytics or submission code")
            found_launch |= b"shadowrocket://connect" in data
        require(found_launch, "Missing Shadowrocket link in compiled app")
        print("Unsigned IPA structure and client binary checks passed")


if __name__ == "__main__":
    check_project()
    if len(sys.argv) > 1:
        check_ipa(Path(sys.argv[1]))
