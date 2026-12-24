// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import XCTest

// Physical device, English system UI and Chinese app UI, fresh app data, Developer Mode already on.
// Only reads Settings. Never change the switch or accept a pairing here.
final class DiscoveryTests: XCTestCase {
    // Also runs in Simulator. Stops before the system VPN prompt.
    @MainActor
    func testFirstRunBeforeVPN() throws {
        continueAfterFailure = false
        let bundle = try XCTUnwrap(Bundle(for: Self.self).object(forInfoDictionaryKey: "DiscoveryAppID") as? String)
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launch()
        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 10))
        app.buttons["设置"].tap()
        func openFirstRunSetup() {
            let phoneControl = app.buttons["手机控制"]
            XCTAssertTrue(phoneControl.waitForExistence(timeout: 5))
            phoneControl.tap()
            XCTAssertTrue(app.staticTexts["小火箭（Shadowrocket）"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["继续"].exists)
            XCTAssertFalse(app.staticTexts["开启开发者模式"].exists)
            XCTAssertFalse(app.buttons["开始配对"].exists)
        }
        openFirstRunSetup()
        app.buttons["关闭"].tap()
        openFirstRunSetup()
        app.buttons["关闭"].tap()
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testVPNChoice() throws {
        continueAfterFailure = false
        let bundle = try XCTUnwrap(Bundle(for: Self.self).object(forInfoDictionaryKey: "DiscoveryAppID") as? String)
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-simulateSetupVPN", "-simulateVPNConflict", "-simulateDiscoveryDenied"]
        app.launch()
        for label in ["设置", "手机控制", "继续"] {
            XCTAssertTrue(app.buttons[label].waitForExistence(timeout: 10))
            app.buttons[label].tap()
        }
        let connect = app.buttons["打开小火箭"]
        XCTAssertTrue(connect.waitForExistence(timeout: 6))
        XCTAssertTrue(app.navigationBars["手机设置"].buttons["vpnChoiceCancel"].exists)
        XCTAssertTrue(app.staticTexts["是否手动打开小火箭？"].exists)
        XCTAssertFalse(app.staticTexts["可能有其他 VPN 正在运行"].exists)
        XCTAssertFalse(app.staticTexts["正在设置 Skydive"].exists)
        XCTAssertFalse(app.buttons["保留我的 VPN"].exists)
        XCTAssertFalse(app.switches["先下载设置文件"].exists)
        XCTAssertFalse(app.staticTexts["已在使用小火箭？"].exists)
        XCTAssertFalse(app.buttons["打开 Skydive 设置"].exists)
        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.lifetime = .keepAlways
        add(preview)
        app.buttons["我需要保留当前 VPN"].tap()
        XCTAssertTrue(app.staticTexts["已在使用小火箭？"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["vpnMissingRouteHelp"].exists)
        XCTAssertFalse(connect.exists)
        app.buttons["vpnChoiceBack"].tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 3))
        app.buttons["vpnChoiceCancel"].tap()
        XCTAssertTrue(app.buttons["继续"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["打开 Skydive 设置"].exists)
        app.buttons["继续"].tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 6))
        connect.tap()
        XCTAssertTrue(app.buttons["打开 Skydive 设置"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testDiscoveryDenialOffersSettingsWithoutManualExpansion() throws {
        continueAfterFailure = false
        let bundle = try XCTUnwrap(Bundle(for: Self.self).object(forInfoDictionaryKey: "DiscoveryAppID") as? String)
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-simulateSetupVPN", "-simulateDiscoveryDenied"]
        app.launch()
        for label in ["设置", "手机控制", "继续"] {
            XCTAssertTrue(app.buttons[label].waitForExistence(timeout: 10))
            app.buttons[label].tap()
        }
        XCTAssertTrue(app.buttons["打开 Skydive 设置"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["打开小火箭"].exists)
        XCTAssertFalse(app.staticTexts["可能有其他 VPN 正在运行"].exists)
        XCTAssertTrue(app.staticTexts["允许访问本地网络"].exists)
        XCTAssertFalse(app.buttons["继续"].exists)
        XCTAssertFalse(app.buttons["重试"].exists)
        app.buttons["需要帮助？"].tap()
        XCTAssertTrue(app.buttons["重试"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["开发者模式帮助"].exists)
        app.buttons["重试"].tap()
        XCTAssertTrue(app.buttons["打开 Skydive 设置"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["开始配对"].exists)
    }

    @MainActor
    func testMissingSettingRetriesAndShowsNetworkHelp() throws {
        continueAfterFailure = false
        let bundle = try XCTUnwrap(Bundle(for: Self.self).object(forInfoDictionaryKey: "DiscoveryAppID") as? String)
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-simulateSetupVPN"]
        app.launch()
        func tap(_ label: String) {
            let button = app.buttons[label]
            XCTAssertTrue(button.waitForExistence(timeout: 10))
            button.tap()
        }
        tap("设置")
        tap("手机控制")
        tap("继续")
        let help = "看不到开发者模式？"
        let retry = "重新尝试显示开发者模式"
        XCTAssertTrue(app.buttons[help].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons[retry].exists)
        XCTAssertFalse(app.buttons["仍然找不到？"].exists)
        tap(help)
        XCTAssertTrue(app.buttons[retry].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["重新检查设置"].waitForExistence(timeout: 5))
        let retryPath = NSPredicate(format: "label CONTAINS %@", "重新打开“设置 → 隐私与安全性 → 开发者模式”")
        XCTAssertTrue(app.staticTexts.matching(retryPath).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["使用 Mac 设置（可选）"].exists)
        tap(help)
        XCTAssertTrue(app.buttons[retry].waitForNonExistence(timeout: 5))
        tap(help)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: app.buttons[retry])
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 25), .completed)
        tap(retry)
        tap("仍然找不到？")
        XCTAssertTrue(app.staticTexts["使用 Mac 设置（可选）"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["在 Xcode 中开始配对"].exists)
        let network = app.staticTexts["先检查这台 iPhone"]
        XCTAssertTrue(network.exists)
        XCTAssertLessThan(network.frame.minY, app.staticTexts["使用 Mac 设置（可选）"].frame.minY)
        XCTAssertTrue(app.staticTexts["检查无线局域网"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["允许访问本地网络"].exists)
        tap("在这台 iPhone 上重试")
        XCTAssertTrue(app.staticTexts["检查无线局域网"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["仍然找不到？"].exists)
        XCTAssertFalse(app.staticTexts["你的配对码"].exists)
        tap("继续")
        XCTAssertTrue(app.staticTexts["在设置中批准配对"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["隐私与安全性 → 开发者模式"].exists)
        XCTAssertFalse(app.staticTexts["你的配对码"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format:"label MATCHES %@", "^[0-9]{6}$")).firstMatch.exists)
        XCTAssertTrue(app.buttons["配对帮助"].exists)
        XCTAssertFalse(app.buttons["重新开始配对"].exists)
        XCTAssertFalse(app.staticTexts["小火箭（Shadowrocket）"].exists)
    }

    #endif

    @MainActor
    func testDiscovery() throws {
        continueAfterFailure = false
        let bundle = try XCTUnwrap(Bundle(for: Self.self).object(forInfoDictionaryKey: "DiscoveryAppID") as? String)
        let app = XCUIApplication(bundleIdentifier: bundle)
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        app.terminate()
        settings.activate()

        func openRow(_ item: XCUIElement) {
            for _ in 0..<12 {
                if item.exists && item.isHittable {
                    item.tap()
                    return
                }
                settings.swipeUp()
            }
            XCTFail("Settings row did not become visible.")
        }
        if !settings.switches["Developer Mode"].exists {
            if !settings.staticTexts["Developer Mode"].exists {
                openRow(settings.staticTexts["Privacy & Security"])
            }
            openRow(settings.staticTexts["Developer Mode"])
        }
        XCTAssertTrue(settings.switches["Developer Mode"].waitForExistence(timeout: 3))
        let host = settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] 'Pair with Skydive'")).firstMatch
        XCTAssertFalse(host.exists, "Stop any existing Skydive pairing first.")

        app.launch()
        func tap(_ button: XCUIElement) {
            XCTAssertTrue(button.waitForExistence(timeout: 10))
            button.tap()
        }
        tap(app.buttons["设置"])
        tap(app.buttons["手机控制"])
        // Requires a previously approved tunnel profile on the test device.
        if app.staticTexts["小火箭（Shadowrocket）"].waitForExistence(timeout: 2) {
            tap(app.buttons["继续"])
        }
        let spring = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = spring.alerts.firstMatch
        if alert.buttons["Allow"].waitForExistence(timeout: 3),
           alert.label.localizedCaseInsensitiveContains("local network") {
            alert.buttons["Allow"].tap()
        }
        XCTAssertTrue(app.buttons["看不到开发者模式？"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["你的配对码"].exists)
        settings.activate()
        XCTAssertTrue(host.waitForExistence(timeout: 22))
        app.activate()
        tap(app.buttons["看不到开发者模式？"])
        XCTAssertTrue(app.buttons["仍然找不到？"].waitForExistence(timeout: 5))
        settings.activate()
        XCTAssertTrue(host.waitForExistence(timeout: 22))
        app.activate()
        tap(app.buttons["关闭"])
        settings.activate()
        XCTAssertTrue(host.waitForNonExistence(timeout: 10))
    }
}
