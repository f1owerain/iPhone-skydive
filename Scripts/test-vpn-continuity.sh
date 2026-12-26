#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Exercise the actual local check cleanup with deterministic route ownership.
sed -n '/^enum DiscoveryIssue:/,/^}/p' Examples/CellUseDemo/GlideReconnect.swift > "$tmp/check.swift"
sed -n '/^enum PhoneSetupRecovery:/,/^}/p' Examples/CellUseDemo/PhoneSetup.swift >> "$tmp/check.swift"
cat >> "$tmp/check.swift" <<'SWIFT'
import Foundation
enum SupportTrace {
    enum Area { case touch }
    enum Level { case warning }
    enum Metric: Hashable { case state }
    static func log(_ area: Area, _ text: String, _ level: Level? = nil, _ metrics: [Metric:Int] = [:]) {}
}
@MainActor final class Fixture {
    enum Phase { case active }
    var phase = Phase.active
    var running = true, passed = false, interrupted = false, status = ""
    struct Session {
        struct Device {
            struct ID { var rawValue = "phone-a" }
            var id = ID()
        }
        var device = Device()
        var id = 1
    }
    var session: Session? = Session()
    var lastPhone: String? = "phone-a"
    var recovery = PhoneSetupRecovery.verification
    var onTap: (() -> Void)?
    var target = 0
    var lastCheck = "", followUps = 0, rejectFollowUp = false
    func checkSwipeAndKeys() async throws {
        followUps += 1
        if rejectFollowUp { throw CancellationError() }
    }
    var model: Fixture { self }
    var localConnection: Fixture { self }
    var vpnChoice: Fixture { self }
    var agentRun: Fixture? { nil }
    var latestFrame: Fixture? { self }
    var metadata: Fixture { self }
    var receivedAt: Date { .distantFuture }
    var active = false, pairing = false, closing = false, testing = false
    var manualStartGeneration: UInt64 = 12
    var selfTapPassed = false, startsProfile = false, cancelled = false
    var message = "", lastSelfTapBlocker: String?
    var disconnected = false, stopped = false
    struct Checkpoint {
        var deviceTrustCode: Int? = 17
        var guidance: String? = "系统未允许本机连接"
    }
    struct Route { var checkpoint = Checkpoint() }
    struct Failure { var route = Route() }
    var failedPhoneCheck: Failure?
    func confirm() async -> Bool { !cancelled }
    func restorePhone() async throws {
        guard !cancelled else { throw CancellationError() }
        if failedPhoneCheck != nil { throw DiscoveryIssue.verificationFailed }
        if startsProfile { manualStartGeneration += 1 }
    }
    var challenge = "01234567"
    var checks = 0, submitted = 0, misses = 0
    var replaceChallenge = false
    func runSelfTap(target: Int) {
        checks += 1
        if checks <= misses {
            lastSelfTapBlocker = "markerNotFound"
            if replaceChallenge { challenge = "76543210" }
            return
        }
        submitted += 1
        onTap?()
        if misses > 0 { selfTapPassed = true }
        lastSelfTapBlocker = selfTapPassed ? nil : "unverified"
    }
    func cancelSelfTap() {}
    func stop() async { stopped = true }
    func clearVPNWarning() {}
    func disconnect() { disconnected = true }

    static func run() async {
        let denied = Fixture()
        denied.failedPhoneCheck = Failure()
        await denied.check()
        precondition(denied.status == "系统未允许本机连接" && !denied.passed && denied.stopped)
        precondition(!denied.disconnected && denied.checks == 0 && denied.submitted == 0 && denied.followUps == 0)
        for fresh in [true, false] {
            for success in [true, false] {
                let f = Fixture()
                f.startsProfile = fresh
                f.selfTapPassed = success
                await f.check()
                precondition(f.passed == success && f.stopped)
                precondition(f.followUps == (success ? 1 : 0))
                precondition(f.lastCheck == (success ? "三项通过" : "本次未通过"))
                precondition(f.recovery == (success ? .none : .verification))
                precondition(f.disconnected == (fresh && !success))
            }
        }
        for fresh in [true, false] {
            let partial = Fixture()
            partial.startsProfile = fresh
            partial.selfTapPassed = true
            partial.rejectFollowUp = true
            await partial.check()
            precondition(!partial.passed && partial.stopped && partial.disconnected == fresh)
            precondition(partial.lastCheck == "轻点通过" && partial.followUps == 1)
        }
        for state in [PhoneSetupRecovery.none, .vpn, .pairAgain] {
            let f = Fixture()
            f.recovery = state
            f.selfTapPassed = true
            await f.check()
            precondition(f.passed && f.recovery == state)
        }
        let changes: [(Fixture) -> Void] = [
            { $0.lastPhone = "phone-b" }, { $0.session?.device.id.rawValue = "phone-b" },
            { $0.session?.id = 2 }, { $0.session = nil }, { $0.challenge = "other" },
            { $0.interrupted = true }, { $0.closing = true }
        ]
        for change in changes {
            let f = Fixture()
            f.selfTapPassed = true
            f.onTap = { [unowned f] in change(f) }
            await f.check()
            precondition(f.recovery == .verification && !f.passed && f.followUps == 0)
        }
        let newer = Fixture()
        newer.selfTapPassed = true
        newer.onTap = { [unowned newer] in newer.recovery = .pairAgain }
        await newer.check()
        precondition(newer.recovery == .pairAgain)
        for missing in 1...3 {
            let f = Fixture()
            f.misses = missing
            await f.check()
            precondition(f.checks == min(3,missing+1))
            precondition(f.passed == (missing < 3))
            precondition(f.recovery == (missing < 3 ? .none : .verification))
            precondition(f.submitted == (missing < 3 ? 1 : 0))
            if missing == 3 { precondition(f.status.contains("未发送轻点指令")) }
        }
        let changed = Fixture()
        changed.misses = 1
        changed.replaceChallenge = true
        await changed.check()
        precondition(changed.checks == 1 && changed.submitted == 0 && !changed.passed)
        let noAck = Fixture()
        await noAck.check()
        precondition(noAck.checks == 1 && noAck.submitted == 1 && !noAck.passed)
        let cancel = Fixture()
        cancel.cancelled = true
        await cancel.check()
        precondition(!cancel.passed && !cancel.disconnected && cancel.recovery == .verification)
    }
SWIFT
sed -n '/^    private func check() async {/,/^    }$/p' Examples/CellUseDemo/GlideHome.swift >> "$tmp/check.swift"
cat >> "$tmp/check.swift" <<'SWIFT'
}
@main struct Main {
    static func main() async {
        await Fixture.run()
        print("VPN continuity checks passed")
    }
}
SWIFT
swiftc -swift-version 6 -parse-as-library "$tmp/check.swift" -o "$tmp/check"
"$tmp/check"

# Finishing setup must never initiate a test tap or start sharing.
python3 - <<'PY'
from pathlib import Path
home = Path("Examples/CellUseDemo/GlideHome.swift").read_text()
setup = Path("Examples/CellUseDemo/PhoneSetup.swift").read_text()
sheet = home.split('.sheet(isPresented:$setup',1)[1].split('.sheet(',1)[0]
assert 'PhoneSetup(' in sheet and 'PhoneTapCheck(' not in sheet and 'startSession()' not in sheet
assert 'onFirstReady' not in setup and 'SetupTapPanel' not in home
assert 'case .tapCheck: PhoneTapCheck(model: model)' in home
PY

# Exercise the actual recovery visibility and button action without a device.
src=Examples/CellUseDemo
sed -n '/^enum DiscoveryIssue:/,/^}/p' "$src/GlideReconnect.swift" > "$tmp/offer.swift"
sed -n '/^enum PhoneSetupRecovery:/,/^}/p' "$src/PhoneSetup.swift" >> "$tmp/offer.swift"
cat >> "$tmp/offer.swift" <<'SWIFT'
final class Home {
    var returning = true, phoneReady = false, signedIn = true, busy = false, checkingAccess = false
    var model: Home { self }
    var recovery = PhoneSetupRecovery.none
    var availability: Availability?
    enum Availability { case unavailable }
    var needsInitialCheck = false, skydiveAccessDenied = false, needsAccessDecision = false
    var requiresAccessRecheck = false, showVPNWarning = false, active = false, setup = false
    var cellularStep: Int?, reconnect: Int?
    var account: Home { self }
    var live: Home { self }
    var problem = "", message = "", restoreFailed = false, localTest = false
    var action: (() -> Void)?
    func Button(_ label: String, action: @escaping () -> Void) {
        precondition(label == "测试手机控制")
        self.action = action
    }
SWIFT
home=Examples/CellUseDemo/GlideHome.swift
sed -n '/^    private var hasPhone:/p; /^    private var canStart:/p; /^    private var resumingSetup:/,/^    }$/p; /^    private var actionTitle:/,/^    }$/p' "$home" >> "$tmp/offer.swift"
sed -n '/^    private var offerSessionTest: Bool {/,/^    }$/p' "$home" >> "$tmp/offer.swift"
echo '    var title: String { actionTitle }; var resume: Bool { resumingSetup }; func render() { action = nil; if offerSessionTest {' >> "$tmp/offer.swift"
sed -n '/} else if offerSessionTest {/ { n; p; }' "$home" >> "$tmp/offer.swift"
cat >> "$tmp/offer.swift" <<'SWIFT'
    } }
}
let home = Home()
func expectOffer(_ expected: Bool) {
    home.render()
    precondition((home.action != nil) == expected && !home.localTest)
}
precondition(home.title == "开始共享" && !home.resume)
home.returning = false
precondition(home.title == "设置手机控制")
home.returning = true
home.phoneReady = true
for issue in [DiscoveryIssue.verificationFailed, .verificationRejected, .vpnDisconnected] {
    let reason = PhoneSetupRecovery(issue:issue)!
    home.recovery = PhoneSetupRecovery(rawValue:reason.rawValue)!
    precondition(home.title == "继续设置" && home.resume)
    expectOffer(issue == .verificationFailed)
    home.skydiveAccessDenied = true
    precondition(home.title == "重新检查权限" && !home.resume)
    expectOffer(false)
    home.skydiveAccessDenied = false
    home.showVPNWarning = true
    precondition(!home.resume)
    expectOffer(false)
    home.showVPNWarning = false
}
precondition(PhoneSetupRecovery(issue:.verificationRejected) == .pairAgain)
precondition(PhoneSetupRecovery(issue:.vpnDisconnected) == .vpn)
precondition(PhoneSetupRecovery(issue:.localNetworkDenied) == nil)
home.phoneReady = false
home.recovery = .none
precondition(home.title == "开始共享" && !home.resume)
expectOffer(false)
home.message = "Skydive 无法读取屏幕。"
expectOffer(true)
for key in [\Home.active, \.setup, \.checkingAccess, \.skydiveAccessDenied,
            \.requiresAccessRecheck, \.needsAccessDecision, \.showVPNWarning] {
    home[keyPath:key] = true
    expectOffer(false)
    home[keyPath:key] = false
}
home.reconnect = 1
expectOffer(false)
home.reconnect = nil
home.message = ""
expectOffer(false)
home.problem = "Couldn’t reach this iPhone."
expectOffer(false)
home.restoreFailed = true
expectOffer(true)
home.action?()
precondition(home.localTest)
print("Optional session test visibility and explicit presentation passed")
SWIFT
swift "$tmp/offer.swift"
python3 - <<'PY'
from pathlib import Path
home = Path("Examples/CellUseDemo/GlideHome.swift").read_text()
panel = home.split('struct PhoneTapCheck:',1)[1].split('private func check() async',1)[0]
assert '@State private var running = false' in panel
assert panel.count('running = true') == 1
assert 'Button {' in panel.split('running = true')[0].split('VStack(spacing: 12)')[-1]
assert 'if running { await check() }' in panel and 'runSelfTap(' not in panel
PY
