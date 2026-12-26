#!/usr/bin/env python3
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
"""Validate both build variants and a specific unsigned device IPA."""
import plistlib
import re
import struct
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
                  'opening == .quick && pairedLaunchAvailable ? Self.launch : Self.desktop']:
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
    require(all(item in diagnostics for item in ("网络诊断", "ChatGPT", "Bonjour", "本机 VPN 回环")),
            "Missing independent diagnostics")
    panel = source("Examples/CellUseDemo/LocalVPNView.swift")
    require(all(t in panel for t in ("#if SKYDIVE_EMBEDDED_VPN", "request(.start)", "request(.internet)",
            ".alert(item: $pending)", "request.context.stillValid", "eligible: { eligible() }",
            "model.embeddedVPN.stopOwnProfile()", "openInternetProxy(afterConfirmation:", "inspectRoute(peer:",
            "model.checkVPNReachability()", "testflight.apple.com/join/wYbNqWHp", "免费签名版",
            "DDIPrefetch.isCached()", "try await DDIPrefetch.fetch()", "取消下载", "预下载准备文件")),
            "Missing manual switch gate or Local VPN checks")
    require("model.embeddedVPN.connect(" in panel and panel.count(".embeddedVPN.connect(") == 1,
            "Unexpected VPN start path")
    require("private var manualSwitch = false" in panel and "manualSwitch || action == .stop" in panel and
            "manualSwitch || request.action == .stop" in panel and "if manualSwitch { modes }" in panel,
            "Manual VPN controls must be locked on entry and confirmed again")
    home = source("Examples/CellUseDemo/GlideHome.swift")
    connection = source("Examples/CellUseDemo/HomeConnection.swift")
    relay = source("Examples/CellUseDemo/HomeRelay.swift")
    require('if offerHomeConnect { requestHomeConnection() }' in home and
            'Text("允许并记住")' in home and 'Button(action: returnFromHome)' in home and
            'Button("忘记家庭模式授权")' in panel and "homeEnabled = true" in home,
            "Home mode must be user initiated and revocable")
    require(connection.index('try await relay.preflight()') < connection.index('try await activate(model)') <
            connection.index('ShadowrocketConnection.inspectRoute') < connection.index('ChatGPTReachability.afterSwitch()') <
            connection.index('model.restorePhone(requireLoopback: true)') and
            'launch: .local' in connection and 'context.stillValid' in connection and
            'HomeRelay.current() == relay' in connection and 'live.start(' not in connection and
            'proxy.allowFailover = false' in relay and 'configuration.allowsCellularAccess = false' in relay,
            "Home route, preflight or consent checks missing")
    imports = source("Examples/CellUseDemo/SkydiveSubscription.swift")
    single = imports.split("static func single(", 1)[-1].split("private static func parse(", 1)[0]
    require("if checkNodes { nodeImport }" in panel and
            'launch.rules = singleMode ? Data("[]".utf8) : rules' in imports and
            "try parse(Data(value.utf8))" in single and "list.nodes.count == 1" in single and
            not any(t in single for t in ("URLSession", "UIPasteboard", "LocalSecrets", "UserDefaults")),
            "Single-node import must stay local and isolated from subscription rules")
    require("guard opening == .quick" in source("Examples/CellUseDemo/GlideLive.swift") and
            "case .unknown, .failed:" in source("Examples/CellUseDemo/GlideLive.swift"),
            "Missing launch gating or inconclusive check handling")
    for path in (root / "Examples/CellUseDemo").glob("*.swift"):
        if path.name == "LocalVPNView.swift":
            continue
        data = path.read_text(encoding="utf-8")
        require(not any(t in data for t in (".embeddedVPN.connect(", "openInternetProxy(",
                "startVPNTunnel(", "stopVPNTunnel(", ".embeddedVPN.recover", ".embeddedVPN.renew")),
                "Unexpected VPN side effect: " + path.name)
    require("VPNRouteCheck.isOnThisDevice" in source("Runtime/Sources/PhoneProbeRouting/RoutedNativeClient.swift"),
            "Missing same-device validation")
    package = source("Package.swift")
    require('.target(name: "CellUseEmbeddedTunnel", dependencies: ["CellUseTunnel"])' in package
            and "CellUseEmbeddedTunnel" not in spec, "Embedded SDK must be separate from Personal Team")
    overlay = source("project-vpn.yml")
    require(all(t in overlay for t in ("- project.yml", "GlideTunnel:", "- target: GlideTunnel",
            "SKYDIVE_EMBEDDED_VPN", "Templates/EmbeddedTunnel/Host.entitlements",
            "Templates/EmbeddedTunnel/Tunnel.entitlements", "$(PROBE_BUNDLE_ID).tunnel")),
            "Incomplete embedded target")
    require(all(t in overlay for t in ("SKYDIVE_PROXY_EXTENSION", "libSkyProxy.a", "libSkyProfiles.a")),
            "Embedded networking archive configuration missing")
    require("@ViewBuilder\n    private var modes" in panel and "InternetChoice = .local" in panel and "book.launch(choice)" in panel
            and "request.launch" in panel and "if launch.scope == .local" in
            source("Sources/CellUseEmbeddedTunnel/CellUseTunnelController.swift"), "Missing manual rule selection")
    for name in ["Host", "Tunnel"]:
        entitlements = plistlib.loads((root / f"Templates/EmbeddedTunnel/{name}.entitlements").read_bytes())
        require(entitlements == {"com.apple.developer.networking.networkextension": ["packet-tunnel-provider"]},
                "Unexpected Network Extension entitlement")
    info = plistlib.loads((root / "Config/Info.plist").read_bytes())
    for path in ("Templates/EmbeddedTunnel/Info.plist", "Config/Activity.plist"):
        ext = plistlib.loads((root / path).read_bytes())
        require(all(ext[key] == info[key] for key in ("CFBundleVersion", "CFBundleShortVersionString")),
                "Build number mismatch in " + path)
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
    print("Skydive Chinese UI, four prompt modes, shortcut, permissions, Personal Team and embedded VPN target checks passed")


def check_ipa(path, embedded):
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
        activity_path = app + "PlugIns/SkydiveActivity.appex/Info.plist"
        tunnel_path = app + "PlugIns/GlideTunnel.appex/Info.plist"
        require(set(plugins) == ({activity_path, tunnel_path} if embedded else {activity_path}),
                "Incorrect extensions for selected signing variant")
        if embedded:
            tunnel = plistlib.loads(archive.read(tunnel_path))
            require(tunnel["CFBundleIdentifier"] == bundle + ".tunnel" and
                    tunnel["CFBundleVersion"] == info["CFBundleVersion"] and
                    tunnel["CFBundleShortVersionString"] == info["CFBundleShortVersionString"] and
                    tunnel["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.networkextension.packet-tunnel"
                    and tunnel["NSExtension"]["NSExtensionPrincipalClass"] == "GlideTunnel.PacketTunnelProvider",
                    "Incorrect embedded packet tunnel")
            require(app + "PlugIns/GlideTunnel.appex/NetworkLicenses.txt" in names, "Missing network licenses")
            engine = archive.read(app + "PlugIns/GlideTunnel.appex/" + tunnel["CFBundleExecutable"])
            require(b"skydive.local/network/provider" in engine or b"SkyProxyStart" in engine,
                    "Missing compiled TUN forwarding engine")
        for plist in [app + "Info.plist", *plugins]:
            metadata = plistlib.loads(archive.read(plist))
            binary = archive.read(plist.removesuffix("Info.plist") + metadata["CFBundleExecutable"])
            require(struct.unpack_from("<II", binary) == (0xFEEDFACF, 0x0100000C), "Expected arm64 executable")
            if plist == app + "Info.plist":
                require((b"NETunnelProviderManager" in binary) == embedded,
                        "Unexpected host Network Extension manager linkage")
        activity = plistlib.loads(archive.read(activity_path))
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
            require("mixpanel" not in item.lower() and (embedded or "glidetunnel" not in item.lower()), "Unexpected component")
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
        check_ipa(Path(sys.argv[1]), "--embedded" in sys.argv[2:])
