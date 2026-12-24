#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -eu
# Starting a display stream has coincided with system-wide mic silence.
# Require explicit screenshots at every app-side client construction site.
calls=$(grep -h 'NativeSessionClient.deviceHubLive(' Examples/CellUseDemo/*.swift)
test -n "$calls"
if echo "$calls" | grep -vF 'NativeSessionClient.deviceHubLive(probeScreenshots: true)'; then
    echo "Unexpected screen transport" >&2
    exit 1
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Compile the production coordinator against a deterministic phone and tunnel.
grep -A1 'case .developerImageUnavailable, .developerImageIncompatible:' Examples/CellUseDemo/GlideHome.swift | grep -qF '设置 → 手机控制 → 重新连接 → 准备 iPhone'
sed -e '/^import PhoneProbeCore/d' -e '/func waitForPhone/,$s/Task.sleep(for: min(.*$/ContinuousClock.poll()/' -e '/^import DeviceHub/d' -e '/^import NetworkExtension/d' -e 's/UserDefaults.standard/MockDefaults.shared/g' Examples/CellUseDemo/GlideReconnect.swift > "$tmp/reconnect.swift"
cat > "$tmp/test.swift" <<'SWIFT'
import Foundation
// Replace only time and polling in waitForPhone. Keep its production budgets.
@MainActor enum ContinuousClock {
    typealias Instant = _Concurrency.ContinuousClock.Instant
    static var now = _Concurrency.ContinuousClock.now
    static var pause = false
    static var tick: (() -> Void)?
    static func poll() async throws {
        try Task.checkCancellation()
        now = now.advanced(by:.seconds(1))
        tick?()
        if pause { try await Task.sleep(for: .seconds(5)) }
        await Task.yield()
    }
}
@MainActor var owner: UInt64 = 0
@MainActor var armed = false
@MainActor var clearedRequests = 0
@MainActor func skyphone_prepare_ddi(_ id: UnsafePointer<CChar>?) -> UInt64 {
    guard owner == 0 else { return 0 }
    precondition(id.map { String(cString:$0) } == "two")
    owner = UInt64(clearedRequests + 1)
    return owner
}
@MainActor func skyphone_arm_ddi(_ token: UInt64) -> Bool {
    precondition(token != 0 && token == owner && !armed)
    armed = true
    return true
}
@MainActor func skyphone_ddi_stage(_ token: UInt64) -> UInt8 {
    precondition(token != 0 && token == owner)
    return armed ? 5 : 1
}
@MainActor func skyphone_finish_ddi(_ token: UInt64) {
    precondition(token != 0 && token == owner)
    owner = 0
    armed = false
    clearedRequests += 1
}
@MainActor final class MockDefaults {
    static let shared = MockDefaults()
    var values = [String:Any]()
    func string(forKey key:String) -> String? { values[key] as? String }
    func set(_ value:Any,forKey key:String) { values[key] = value }
}
struct DeviceSummary {
    struct ID: Equatable { let rawValue:String }
    enum State { case reachable, unavailable }
    let id:ID
    var reachability:State = .reachable
}
struct Frame {
    struct Metadata {
        enum Orientation { case portrait, landscape }
        var receivedAt = Date()
        var orientation = Orientation.portrait
    }
    var metadata = Metadata()
}
@MainActor final class Tunnel {
    enum Status { case connected, disconnected }
    var status = Status.connected
    var calls = 0
    var recover: (() -> Void)?
    var recoveries = 0
    var usingExistingRoute = false
    var renewal: (() -> Void)?
    var renewals = 0
    func renewStalledRoute(until deadline:ContinuousClock.Instant, eligible: @MainActor () -> Bool) async throws -> Bool {
        precondition(!usingExistingRoute)
        guard let renewal, eligible(), ContinuousClock.now < deadline else { return false }
        renewals += 1
        renewal()
        return true
    }
    func recoverInterruptedStart() async throws -> Bool {
        recoveries += 1
        guard let recover else { throw DiscoveryIssue.vpnDisconnected }
        recover()
        return status == .connected
    }
    func connect(displayName:String) async throws { calls += 1 }
}
@MainActor final class ProbeModel {
    struct Agent { var active = false }
    var agentRun:Agent?
    var latestFrame:Frame?
    var hasSession = false, pairing = false, connecting = false, closing = false
    var initialized = false, backgrounded = false, canStart = true, discoveryActive = false
    var inputReady = true, layoutReady = true
    var phoneReady:Bool { hasSession && latestFrame != nil && inputReady && layoutReady }
    let localConnection = Tunnel()
    enum Route { case direct, skyPhone }
    var routeMode = Route.skyPhone
    var waitingForPhone = false
    var canDiscoverPhone: Bool { routeMode == .direct || localConnection.status == .connected }
    func selectControlRoute() async throws { try await localConnection.connect(displayName:"Skydive") }
    var devices = [DeviceSummary(id:.init(rawValue:"one"))]
    var opened:String?
    enum Failure { case peerAuthenticationFailed, pairingRejected, secureConnectionFailed }
    var lastFailure: Failure?
    var fail = false, stall = false
    var openedAt: _Concurrency.ContinuousClock.Instant?
    var frameOrientation = Frame.Metadata.Orientation.portrait
    var stops = 0, restarts = 0, discoverySnapshots = 0, connects = 0
    var publishSnapshot = true, rejectOnRestart = false, disconnectOnRestart = false
    var immediateResult: String?
    var verificationResult: (Int, String)?
    func captureConnectionFailure(for device: DeviceSummary, stage: PhoneCheck?) async {}
    func verification(for id: String) async -> (Int, String)? { verificationResult }
    func restartPhoneDiscovery(mode: Route? = nil) async throws {
        if let mode { routeMode = mode }
        restarts += 1
        verificationResult = nil // RouteDiagnostics.replaceDiscovery discards the previous browser's result.
        startDiscovery()
        if publishSnapshot { discoverySnapshots += 1 }
        if let immediateResult { verificationResult = (10, immediateResult) }
        if rejectOnRestart { verificationResult = (7, "rejected") }
        if disconnectOnRestart { localConnection.status = .disconnected }
    }
    var denied = false
    struct Probe { let denied: Bool; func stop() {} }
    func phoneNetworkProbe() -> Probe { Probe(denied: denied) }

    func stop() async { stops += 1; discoveryActive = false; hasSession = false; latestFrame = nil }
    func prepare() async { initialized = true }
    func startDiscovery() { discoveryActive = true }
    func connect(to device:DeviceSummary) {
        connects += 1
        lastFailure = nil
        opened = device.id.rawValue
        openedAt = ContinuousClock.now
        if stall { connecting = true; return }
        if !fail { hasSession = true; latestFrame = Frame(metadata: .init(orientation: frameOrientation)) }
    }
}
enum DeviceHubError { case developerImageUnavailable, developerImageIncompatible, developerModeDisabled, peerAuthenticationFailed }
@main struct Test {
    @MainActor static func main() async throws {
        precondition(offersPhonePreparation(.developerImageUnavailable))
        precondition(offersPhonePreparation(.developerImageIncompatible))
        precondition(!offersPhonePreparation(.developerModeDisabled))
        precondition(!offersPhonePreparation(.peerAuthenticationFailed))
        precondition(!offersPhonePreparation(nil))
        let direct = ProbeModel()
        direct.discoveryActive = true
        direct.routeMode = .direct
        direct.localConnection.status = .disconnected
        direct.devices[0].reachability = .unavailable
        let directStart = ContinuousClock.now
        ContinuousClock.tick = {
            if directStart.duration(to: ContinuousClock.now) == .seconds(1) {
                direct.verificationResult = (1, "started")
            } else {
                direct.verificationResult = (2, "succeeded")
                direct.devices[0].reachability = .reachable
            }
        }
        try await direct.waitForPhone(direct.devices[0])
        precondition(direct.readyToStream && direct.connects == 1 && direct.localConnection.calls == 0)
        precondition(direct.localConnection.status == .disconnected && !direct.waitingForPhone)
        ContinuousClock.tick = nil
        // A direct check may finish before the first poll, including when a
        // stale device snapshot still says reachable.
        for status in ["rejected", "failed", "exhausted", "unavailable", "unreachable", "timeout", "transport"] {
            let early = ProbeModel()
            early.routeMode = .direct
            early.discoveryActive = true
            early.localConnection.status = .disconnected
            early.verificationResult = (2,status)
            early.immediateResult = "succeeded"
            let retry = ["unreachable","timeout","transport"].contains(status)
            do {
                try await early.waitForPhone(early.devices[0])
                precondition(retry && early.restarts == 1 && early.connects == 1)
            } catch let problem as DiscoveryIssue {
                precondition(!retry && early.restarts == 0 && early.connects == 0)
                precondition(problem == (status == "rejected" ? .verificationRejected : .verificationFailed))
            }
            precondition(early.localConnection.calls == 0 && early.localConnection.renewals == 0)
        }
        print("Direct verification before poll one, retryable transport and terminal failure checks passed")
        for status in ["unreachable","timeout","transport","rejected","failed"] {
            let f = ProbeModel()
            f.localConnection.usingExistingRoute = true
            f.discoveryActive = true
            f.verificationResult = (1,status)
            f.immediateResult = "succeeded"
            do {
                try await f.waitForPhone(f.devices[0])
                precondition(!["rejected","failed"].contains(status) && f.restarts == 1 && f.connects == 1)
            } catch let issue as DiscoveryIssue {
                precondition(["rejected","failed"].contains(status) && f.restarts == 0 && f.connects == 0)
                precondition(issue == (status == "rejected" ? .verificationRejected : .verificationFailed))
            }
            precondition(f.routeMode == .skyPhone && f.localConnection.renewals == 0 && f.localConnection.calls == 0)
        }
        print("Retained verified VPN on one transient retry and stopped immediately at identity failures")
        let stalled = ProbeModel()
        stalled.discoveryActive = true
        stalled.devices[0].reachability = .unavailable
        let target = stalled.devices[0]
        let began = ContinuousClock.now
        stalled.stall = true
        stalled.verificationResult = (1, "rejected") // old evidence must not fail a fresh attempt
        ContinuousClock.tick = {
            if began.duration(to: ContinuousClock.now) == .seconds(4) {
                stalled.devices[0].reachability = .reachable
            }
        }
        do { try await stalled.waitForPhone(target); fatalError() } catch GlideReconnectError.unavailable {}
        precondition(stalled.restarts == 1 && stalled.opened == "one")
        precondition(stalled.openedAt!.duration(to:ContinuousClock.now) == .seconds(6))
        precondition(began.duration(to: ContinuousClock.now) == .seconds(10))
        let rejected = ProbeModel()
        rejected.discoveryActive = true
        rejected.devices[0].reachability = .unavailable
        let verificationStart = ContinuousClock.now
        ContinuousClock.tick = { rejected.verificationResult = (2, "rejected") }
        do { try await rejected.waitForPhone(target); fatalError() } catch DiscoveryIssue.verificationRejected {}
        precondition(rejected.restarts == 0 && rejected.opened == nil)
        precondition(verificationStart.duration(to: ContinuousClock.now) == .seconds(1))
        ContinuousClock.tick = nil
        let all = ProbeModel()
        all.devices[0].reachability = .unavailable
        all.discoveryActive = true
        all.stall = true
        let origin = ContinuousClock.now
        ContinuousClock.tick = {
            switch origin.duration(to:ContinuousClock.now).components.seconds {
            case 1: all.devices[0].reachability = .reachable
            case 2: all.hasSession = true
            case 3: all.latestFrame = Frame(metadata:.init(receivedAt:.distantPast))
            case 4: all.latestFrame = Frame(); all.inputReady = false
            case 5: all.inputReady = true; all.layoutReady = false
            case 6: all.layoutReady = true
            default: fatalError()
            }
        }
        var stages: [PhoneCheck] = []
        try await all.waitForPhone(target, check: { stages.append($0) })
        precondition(stages == [.discovery, .connection, .firstFrame, .freshFrame, .touch, .controls])
        precondition(origin.duration(to: ContinuousClock.now) == .seconds(6))
        ContinuousClock.tick = nil
        rejected.denied = true
        do { try await rejected.waitForPhone(target); fatalError() } catch DiscoveryIssue.localNetworkDenied {}
        rejected.denied = false
        rejected.localConnection.status = .disconnected
        do { try await rejected.waitForPhone(target); fatalError() } catch DiscoveryIssue.vpnDisconnected {}
        // Time spent waiting for a frame or controls shares the same deadline.
        for gate in [PhoneCheck.firstFrame, .freshFrame, .touch, .controls] {
            let pending = ProbeModel()
            pending.discoveryActive = true
            pending.stall = true
            let started = ContinuousClock.now
            ContinuousClock.tick = {
                pending.hasSession = true
                if gate != .firstFrame { pending.latestFrame = Frame() }
                if gate == .freshFrame { pending.latestFrame?.metadata.receivedAt = .distantPast }
                pending.inputReady = gate != .touch
                pending.layoutReady = gate != .controls
            }
            var lastGate: PhoneCheck?
            do { try await pending.waitForPhone(target, check: { lastGate = $0 }); fatalError() } catch GlideReconnectError.unavailable {}
            precondition(lastGate == gate)
            precondition(started.duration(to: ContinuousClock.now) == .seconds(10))
        }
        ContinuousClock.tick = nil
        let recovered = ProbeModel()
        recovered.discoveryActive = false
        recovered.devices[0].reachability = .unavailable
        ContinuousClock.tick = { if recovered.restarts == 1 { recovered.devices[0].reachability = .reachable } }
        try await recovered.waitForPhone(target)
        precondition(recovered.readyToStream && recovered.restarts == 1)
        ContinuousClock.tick = nil
        MockDefaults.shared.values = [:]
        let probe = ProbeModel()
        precondition(probe.pendingPhoneCheck == .connection)
        probe.hasSession = true
        precondition(probe.pendingPhoneCheck == .firstFrame)
        probe.latestFrame = Frame(metadata:.init(receivedAt:Date(timeIntervalSinceNow:-3)))
        precondition(probe.pendingPhoneCheck == .freshFrame)
        probe.latestFrame = Frame()
        probe.inputReady = false
        precondition(probe.pendingPhoneCheck == .touch)
        probe.inputReady = true
        probe.layoutReady = false
        precondition(probe.pendingPhoneCheck == .controls)
        probe.layoutReady = true
        precondition(probe.pendingPhoneCheck == nil)
        let model = ProbeModel()
        try await model.restorePhone()
        precondition(model.opened == "one" && model.readyToStream)
        try await model.restorePhone()
        precondition(model.localConnection.calls == 1)
        model.latestFrame = nil
        Task { @MainActor in model.latestFrame = Frame() }
        try await model.restorePhone()
        precondition(model.localConnection.calls == 1)
        model.latestFrame?.metadata.receivedAt = .distantPast
        model.devices.insert(.init(id:.init(rawValue:"two")),at:0)
        try await model.restorePhone()
        precondition(model.localConnection.calls == 2 && model.opened == "one")
        await model.stop()
        model.opened = nil
        model.devices.removeLast()
        do { try await model.restorePhone(); fatalError() } catch GlideReconnectError.choose {}
        precondition(model.opened == nil)
        MockDefaults.shared.values = [:]
        model.devices.append(.init(id:.init(rawValue:"three")))
        do { try await model.restorePhone(); fatalError() } catch GlideReconnectError.choose {}
        model.devices.removeLast()
        model.devices[0].reachability = .unavailable
        ContinuousClock.tick = { withUnsafeCurrentTask { $0?.cancel() } }
        let task = Task { try await model.restorePhone() }
        do { try await task.value; fatalError() } catch is CancellationError {}
        precondition(model.opened == nil)
        // A different reachable phone cannot extend discovery or receive consent.
        let unavailable = model.devices[0]
        model.devices.append(.init(id:.init(rawValue:"other")))
        for preparing in [false, true] {
            let start = ContinuousClock.now
            ContinuousClock.tick = { precondition(!armed) }
            var discoverySteps: [PreparationStep] = []
            do {
                try await model.waitForPhone(unavailable, preparingImage:preparing, progress:{ discoverySteps.append($0) })
                fatalError("Unreachable phone reported ready")
            } catch DiscoveryIssue.noResponse {}
            precondition(discoverySteps == (preparing ? [.connecting] : []))
            precondition(start.duration(to:ContinuousClock.now) == .seconds(preparing ? 25 : 5))
            precondition(model.opened == nil && owner == 0)
        }
        precondition(clearedRequests == 1)
        model.devices.removeLast()
        // A phone discovered at second 24 gets its entire preparation window.
        let start = ContinuousClock.now
        model.stall = true
        ContinuousClock.tick = {
            if start.duration(to:ContinuousClock.now) == .seconds(24) {
                precondition(!armed)
                model.devices[0].reachability = .reachable
            }
        }
        do {
            try await model.waitForPhone(unavailable, preparingImage:true)
            fatalError("Stalled preparation reported ready")
        } catch GlideReconnectError.unavailable {}
        precondition(model.opened == "two" && start.duration(to:model.openedAt!) == .seconds(24))
        precondition(model.openedAt!.duration(to:ContinuousClock.now) == .seconds(270))
        precondition(owner == 0 && clearedRequests == 2)
        ContinuousClock.tick = nil
        model.connecting = false
        let ordinary = ContinuousClock.now
        var checks: [PhoneCheck] = []
        do { try await model.waitForPhone(model.devices[0], check:{ checks.append($0) }); fatalError() }
        catch GlideReconnectError.unavailable {}
        precondition(checks == [.discovery, .connection])
        precondition(ordinary.duration(to:ContinuousClock.now) == .seconds(10))
        model.connecting = false
        model.opened = nil
        ContinuousClock.pause = true
        let first = Task { try await model.waitForPhone(model.devices[0], preparingImage:true) }
        for _ in 0..<1000 where !armed { await Task.yield() }
        precondition(armed)
        let original = owner
        let second = ProbeModel()
        do { try await second.waitForPhone(second.devices[0], preparingImage:true); fatalError() }
        catch GlideReconnectError.busy {}
        precondition(original != 0 && owner == original && armed && second.opened == nil)
        first.cancel()
        ContinuousClock.pause = false
        do { try await first.value; fatalError() } catch is CancellationError {}
        precondition(owner == 0 && !armed && clearedRequests == 3)
        model.connecting = false
        model.stall = false
        model.fail = true
        var steps: [PreparationStep] = []
        do {
            try await model.waitForPhone(model.devices[0], preparingImage:true, progress:{ steps.append($0) })
            fatalError("Failed preparation reported ready")
        } catch GlideReconnectError.unavailable {}
        precondition(steps == [.connecting, .signing])
        precondition(steps[1].recovery.contains("Apple"))
        precondition(owner == 0 && clearedRequests == 4)
        do { try await model.restorePhone(); fatalError() } catch GlideReconnectError.unavailable {}
        model.fail = false
        try await model.waitForPhone(model.devices[0], preparingImage:true)
        precondition(model.readyToStream && owner == 0 && !armed && clearedRequests == 5)
        await model.stop()
        MockDefaults.shared.values = [:]
        model.devices = []
        do { try await model.restorePhone(); fatalError() } catch GlideReconnectError.pairing {}
        let idle = ProbeModel()
        idle.initialized = true
        idle.discoveryActive = false
        try await idle.restorePhone()
        precondition(idle.stops == 0 && idle.readyToStream)
        await idle.stop()
        try await idle.restorePhone()
        precondition(idle.readyToStream && idle.opened == "one")
        let landscape = ProbeModel()
        landscape.frameOrientation = .landscape
        try await landscape.restorePhone()
        precondition(landscape.readyToStream && landscape.latestFrame?.metadata.orientation == .landscape)
        landscape.latestFrame?.metadata.receivedAt = .distantPast
        precondition(!landscape.readyToStream)
        try await landscape.restorePhone()
        precondition(landscape.readyToStream && landscape.latestFrame?.metadata.orientation == .landscape)
        precondition(owner == 0 && clearedRequests == 5)
        // Fail a saved session at the first-frame gate. Reopen only after
        // teardown and a new availability snapshot, with the original budget.
        for mode in ["recover", "repeat", "stale", "rejected", "nativeReject", "new", "expired",
                     "connect", "newConnect", "lateReject", "lostVPN", "background"] {
            let phone = ProbeModel()
            phone.discoveryActive = true
            phone.publishSnapshot = mode != "stale"
            phone.rejectOnRestart = mode == "lateReject"
            phone.disconnectOnRestart = mode == "lostVPN"
            phone.stall = true
            let start = ContinuousClock.now
            var checks: [PhoneCheck] = []
            ContinuousClock.tick = {
                if phone.closing { phone.closing = false; return }
                if phone.connecting {
                    phone.connecting = false
                    if ["connect", "newConnect"].contains(mode) && phone.connects == 1 {
                        phone.lastFailure = .secureConnectionFailed
                        return
                    }
                    phone.hasSession = true
                    if ["recover","new","connect","newConnect"].contains(mode) && phone.connects == 2 { phone.latestFrame = Frame() }
                } else if phone.hasSession && (phone.connects == 1 || mode != "expired") {
                    phone.hasSession = false
                    phone.closing = true
                    if mode == "background" { phone.backgrounded = true }
                    if mode == "nativeReject" { phone.verificationResult = (3,"rejected") }
                    phone.lastFailure = mode == "rejected" ? .peerAuthenticationFailed : .secureConnectionFailed
                }
            }
            do {
                try await phone.waitForPhone(target, check:{ checks.append($0) })
                precondition(["recover","new","connect","newConnect"].contains(mode) && phone.readyToStream)
            } catch DiscoveryIssue.verificationRejected { precondition(["rejected","nativeReject","lateReject"].contains(mode)) }
              catch DiscoveryIssue.vpnDisconnected { precondition(mode == "lostVPN") }
              catch DiscoveryIssue.noResponse { precondition(mode == "stale") }
              catch GlideReconnectError.unavailable { precondition(["repeat","background","expired"].contains(mode)) }
            ContinuousClock.tick = nil
            precondition(phone.restarts == (["background","rejected","nativeReject"].contains(mode) ? 0 : 1))
            precondition(phone.connects == (["recover","new","connect","newConnect","repeat","expired"].contains(mode) ? 2 : 1))
            precondition(phone.opened == "one" && phone.stops == 0)
            if mode == "repeat" { precondition(checks.last == .firstFrame) }
            if ["expired","stale"].contains(mode) { precondition(start.duration(to:ContinuousClock.now) == .seconds(10)) }
        }
        for mode in ["transport", "timeout", "unreachable", "rejected", "failed", "repeat", "stale", "started", "late", "lateReject"] {
            let phone = ProbeModel()
            phone.discoveryActive = true
            phone.devices[0].reachability = .unavailable
            phone.publishSnapshot = mode != "stale"
            let start = ContinuousClock.now
            ContinuousClock.tick = {
                let seconds = start.duration(to: ContinuousClock.now).components.seconds
                if seconds == 1 {
                    let initial = ["started","late"].contains(mode) ? "started" :
                        (["repeat","stale","lateReject"].contains(mode) ? "transport" : mode)
                    phone.verificationResult = (1, initial)
                    if mode == "rejected" { phone.devices[0].reachability = .reachable }
                } else if mode == "late" && seconds == 4 {
                    phone.verificationResult = (2, "timeout")
                } else if phone.restarts == 1 && (mode != "late" || seconds == 6) {
                    phone.devices[0].reachability = .reachable
                    phone.verificationResult = (3, mode == "repeat" ? "transport" : mode == "lateReject" ? "rejected" : "succeeded")
                } else if mode == "repeat" && phone.restarts == 2 {
                    phone.verificationResult = (4,"transport")
                } else if mode == "started" && seconds == 4 {
                    phone.devices[0].reachability = .reachable
                    phone.verificationResult = (2, "succeeded")
                }
            }
            do {
                try await phone.waitForPhone(target)
                precondition(["transport","timeout","unreachable","started","late"].contains(mode))
                precondition(phone.connects == 1 && phone.opened == "one")
            } catch DiscoveryIssue.verificationRejected { precondition(["rejected","lateReject"].contains(mode) && phone.connects == 0) }
              catch DiscoveryIssue.verificationFailed { precondition(["failed","repeat"].contains(mode) && phone.connects == 0) }
              catch DiscoveryIssue.noResponse { precondition(mode == "stale" && phone.connects == 0) }
            ContinuousClock.tick = nil
            let terminal = ["rejected","failed","started"].contains(mode)
            precondition(phone.routeMode == (terminal ? .skyPhone : .direct))
            precondition(phone.restarts == (terminal ? 0 : mode == "repeat" ? 2 : 1))
            precondition(start.duration(to: ContinuousClock.now) <= .seconds(10))
        }
        // Renewal is unavailable on shared or ambiguous paths. One delayed
        // browser may recover within the existing budget without replacing VPN.
        for mode in ["new","saved","lateSuccess","rejected","failed","cancel","background","stale","repeat"] {
            let phone = ProbeModel()
            phone.discoveryActive = true
            phone.devices[0].reachability = .unavailable
            phone.localConnection.usingExistingRoute = mode != "new"
            let start = ContinuousClock.now
            ContinuousClock.tick = {
                let t = Int(start.duration(to: ContinuousClock.now).components.seconds)
                if t <= 2 {
                    phone.verificationResult = (t,"transport")
                } else if t == 3 {
                    precondition(phone.restarts == 1 && phone.connects == 0)
                    phone.devices[0].reachability = .reachable
                    phone.publishSnapshot = mode != "stale"
                    if mode == "background" { phone.backgrounded = true }
                    if mode == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
                    phone.verificationResult = (t, ["failed","rejected"].contains(mode) ? mode :
                        mode == "lateSuccess" ? "succeeded" : "timeout")
                } else {
                    phone.verificationResult = (t,mode == "repeat" ? "transport" : "succeeded")
                }
            }
            let attempt = Task { @MainActor in try await phone.waitForPhone(target) }
            do {
                try await attempt.value
                precondition(["new","saved","lateSuccess"].contains(mode) && phone.readyToStream)
            } catch DiscoveryIssue.verificationRejected { precondition(mode == "rejected") }
              catch DiscoveryIssue.verificationFailed { precondition(["failed","background","repeat"].contains(mode)) }
              catch DiscoveryIssue.noResponse { precondition(mode == "stale") }
              catch is CancellationError { precondition(mode == "cancel") }
            ContinuousClock.tick = nil
            precondition(phone.localConnection.renewals == 0 && phone.localConnection.calls == 0)
            precondition(phone.restarts == (["new","saved","repeat","stale"].contains(mode) ? 2 : 1))
            precondition(phone.connects == (["new","saved","lateSuccess"].contains(mode) ? 1 : 0))
            precondition(start.duration(to:ContinuousClock.now) <= .seconds(10))
        }
        // A first-frame failure must get a fresh positive verification even
        // if the browser publishes a reachable snapshot immediately.
        for mode in ["verified","stale","rejected"] {
            let phone = ProbeModel()
            phone.discoveryActive = true
            phone.stall = true
            phone.localConnection.renewal = {}
            ContinuousClock.tick = {
                if phone.connecting {
                    phone.connecting = false
                    phone.hasSession = true
                    if phone.connects == 2 { phone.latestFrame = Frame() }
                } else if phone.hasSession {
                    phone.hasSession = false
                    phone.lastFailure = .secureConnectionFailed
                } else if phone.restarts > 0 && mode != "stale" {
                    phone.verificationResult = (1, mode == "rejected" ? "rejected" : "succeeded")
                }
            }
            do {
                try await phone.waitForPhone(target)
                precondition(mode == "verified" && phone.readyToStream && phone.connects == 2)
            } catch DiscoveryIssue.verificationRejected { precondition(mode == "rejected" && phone.connects == 1) }
              catch DiscoveryIssue.noResponse { precondition(mode == "stale" && phone.connects == 1) }
            precondition(phone.localConnection.renewals == 1)
            ContinuousClock.tick = nil
        }
        for mode in ["recover","twice","limit","rejected","shared","cancel","background"] {
            let phone = ProbeModel()
            phone.discoveryActive = true
            phone.devices[0].reachability = .unavailable
            phone.localConnection.usingExistingRoute = mode == "shared"
            let start = ContinuousClock.now
            phone.localConnection.renewal = {
                if mode == "rejected" { phone.verificationResult = (99,"rejected") }
                if mode == "background" { phone.backgrounded = true }
                if mode == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
            }
            ContinuousClock.tick = {
                let succeeds = (mode == "recover" && phone.localConnection.renewals == 1) ||
                               (mode == "twice" && phone.localConnection.renewals == 2)
                phone.verificationResult = (phone.restarts + 1, succeeds ? "succeeded" : "timeout")
                if succeeds { phone.devices[0].reachability = .reachable }
            }
            let attempt = Task { @MainActor in try await phone.waitForPhone(target) }
            do {
                try await attempt.value
                precondition(["recover","twice"].contains(mode) && phone.connects == 1 && phone.readyToStream)
            } catch is CancellationError { precondition(mode == "cancel") }
              catch DiscoveryIssue.verificationFailed { precondition(["limit","shared"].contains(mode)) }
              catch DiscoveryIssue.verificationRejected { precondition(mode == "rejected") }
              catch GlideReconnectError.unavailable { precondition(mode == "background") }
            ContinuousClock.tick = nil
            precondition(phone.localConnection.renewals == (mode == "shared" ? 0 : ["twice","limit"].contains(mode) ? 2 : 1))
            if !["recover","twice"].contains(mode) { precondition(phone.connects == 0) }
            precondition(start.duration(to:ContinuousClock.now) <= .seconds(10))
        }
        // The previous snapshot can still show reachable during a new verification.
        let checking = ProbeModel()
        checking.discoveryActive = true
        checking.verificationResult = (1, "started")
        ContinuousClock.tick = { checking.verificationResult = (2, "rejected") }
        do { try await checking.waitForPhone(target); fatalError("opened before verification finished") }
        catch DiscoveryIssue.verificationRejected { precondition(checking.connects == 0) }
        ContinuousClock.tick = nil
        for mode in ["ok","stale","stillDown","directAfterLoss","cancel","rejectDuringRecovery","rejectOnRecoveryRestart","failDuringRecovery","unreachableOnRecoveryRestart"] {
            let phone = ProbeModel()
            phone.discoveryActive = true
            phone.devices[0].reachability = .unavailable
            phone.localConnection.status = .disconnected
            phone.localConnection.recover = { [unowned phone] in
                if !["stillDown","directAfterLoss"].contains(mode) { phone.localConnection.status = .connected }
                if mode == "directAfterLoss" { phone.immediateResult = "succeeded" }
                if mode != "stillDown" { phone.devices[0].reachability = .reachable }
                if mode == "cancel" { phone.backgrounded = true }
                if mode == "stale" { phone.publishSnapshot = false }
                if mode == "rejectOnRecoveryRestart" { phone.immediateResult = "rejected" }
                if mode == "unreachableOnRecoveryRestart" { phone.immediateResult = "unreachable" }
                if mode == "failDuringRecovery" { phone.verificationResult = (9, "failed") }
                if mode == "rejectDuringRecovery" { phone.verificationResult = (9, "rejected") }
            }
            do {
                try await phone.waitForPhone(phone.devices[0])
                precondition(["ok","directAfterLoss"].contains(mode) && phone.connects == 1)
                precondition(phone.routeMode == (mode == "ok" ? .skyPhone : .direct))
            } catch {
                precondition(!["ok","directAfterLoss"].contains(mode) && phone.connects == 0, mode)
                if mode == "rejectOnRecoveryRestart" { precondition(error as? DiscoveryIssue == .verificationRejected) }
                if ["unreachableOnRecoveryRestart","failDuringRecovery"].contains(mode) {
                    precondition(error as? DiscoveryIssue == .verificationFailed)
                }
            }
            if mode == "stillDown" { precondition(phone.routeMode == .direct && phone.connects == 0) }
            if mode == "rejectDuringRecovery" { precondition(phone.restarts == 1) } // only the initial browser refresh
            precondition(phone.localConnection.recoveries == 1)
        }
        print("Discovery and preparation deadlines, overlap, cancellation, cleanup, reconnect, repeated screenshot sessions and landscape frame freshness passed")
    }
}
SWIFT
swiftc -swift-version 6 "$tmp/reconnect.swift" "$tmp/test.swift" -o "$tmp/test"
"$tmp/test"
