#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
# Exercise the actual pairing lifecycle with deterministic substitutes for iOS scheduling.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/Scheduler.swift" <<'SWIFT'
import Foundation
@MainActor final class UIApplication {
    static let shared = UIApplication()
    enum State { case active, inactive, background }
    var applicationState = State.active
}
class BGTask {
    var completions: [Bool] = []
    func setTaskCompleted(success: Bool) { completions.append(success) }
}
class BGContinuedProcessingTask: BGTask {
    var expirationHandler: (() -> Void)?
    let progress = Progress(totalUnitCount: 0)
    func updateTitle(_ title: String, subtitle: String) {}
}
final class BGContinuedProcessingTaskRequest {
    enum Strategy { case fail, queue }
    let identifier, title, subtitle: String
    init(identifier:String, title:String, subtitle:String) { self.identifier=identifier; self.title=title; self.subtitle=subtitle }
    var strategy = Strategy.queue
}
@MainActor final class BGTaskScheduler {
    static let shared = BGTaskScheduler()
    var callbacks: [(BGTask) -> Void] = []
    var refuse = false
    var reject = false
    var rejections = 0
    var cancelled: [String] = []
    func register(forTaskWithIdentifier: String, using: DispatchQueue, launchHandler: @escaping (BGTask) -> Void) -> Bool {
        guard !refuse else { return false }
        callbacks.append(launchHandler)
        return true
    }
    func submitTaskRequest(_ request: BGContinuedProcessingTaskRequest) async throws {
        precondition(request.strategy == .fail)
        if reject { rejections += 1; throw CancellationError() }
    }
    func cancel(taskRequestWithIdentifier id: String) { cancelled.append(id) }
}
@main struct LifecycleCheck {
    @MainActor static func main() async throws {
        let scheduler = BGTaskScheduler.shared
        // An hour keeps the heartbeat out of the scheduler checks.
        let work = PairingBackgroundWork(heartbeat: .seconds(3600))
        var grants=0, expirations=0
        func arm() {
            work.start(granted:{grants += 1}, expired:{expirations += 1})
        }
        func begin() {
            arm()
            work.update(.awaitingApproval)
            work.prepareForSettings()
        }
        arm()
        work.update(.awaitingApproval)
        precondition(scheduler.callbacks.isEmpty)
        work.finish(success:false)
        work.prepareForSettings()
        precondition(scheduler.callbacks.isEmpty)
        // A permission interruption before code issuance preserves the request.
        arm()
        UIApplication.shared.applicationState = .inactive
        work.prepareForSettings()
        precondition(scheduler.callbacks.isEmpty)
        UIApplication.shared.applicationState = .active
        work.update(.awaitingApproval)
        precondition(scheduler.callbacks.isEmpty)
        work.prepareForSettings() // UIKit willResignActive, still foreground.
        UIApplication.shared.applicationState = .inactive
        work.prepareForSettings() // SwiftUI callback for the same departure.
        precondition(scheduler.callbacks.count == 1)
        work.finish(success:false)
        // A code arriving while inactive needs no further transition.
        arm()
        work.prepareForSettings()
        work.update(.awaitingApproval)
        precondition(scheduler.callbacks.count == 2)
        work.finish(success:false)
        scheduler.refuse = true
        begin()
        precondition(!work.running && grants == 0)
        scheduler.refuse = false
        scheduler.reject = true
        begin()
        for _ in 0..<100 where scheduler.rejections == 0 { await Task.yield() }
        precondition(scheduler.rejections == 1 && !work.running && grants == 0)
        scheduler.reject = false
        begin()
        let old = scheduler.callbacks.last!
        UIApplication.shared.applicationState = .active
        arm()
        work.update(.awaitingApproval)
        let beforeHandoff = scheduler.callbacks.count
        work.prepareForSettings()
        precondition(scheduler.callbacks.count == beforeHandoff + 1)
        let stale=BGContinuedProcessingTask()
        old(stale)
        precondition(!work.running && stale.completions == [false] && grants == 0)
        let registrations = scheduler.callbacks.count
        work.prepareForSettings()
        precondition(scheduler.callbacks.count == registrations)
        let active=BGContinuedProcessingTask()
        scheduler.callbacks.last!(active)
        precondition(work.running && active.progress.completedUnitCount == 120 && grants == 1)
        let lateExpiration=active.expirationHandler!
        work.update(.peerConnected)
        work.update(.saving)
        work.update(.saved)
        precondition(active.progress.completedUnitCount == 300 && active.progress.totalUnitCount == 300)
        work.finish(success:true)
        work.finish(success:false)
        precondition(active.completions == [true] && !work.running)
        begin()
        let final=BGContinuedProcessingTask()
        scheduler.callbacks.last!(final)
        lateExpiration()
        await Task.yield()
        precondition(work.running && expirations == 0)
        final.expirationHandler?()
        for _ in 0..<100 where work.running { await Task.yield() }
        precondition(!work.running && expirations == 1 && final.completions == [false])
        // No scheduling from background. Keep the next real departure eligible.
        let count = scheduler.callbacks.count
        UIApplication.shared.applicationState = .background
        begin()
        precondition(scheduler.callbacks.count == count)
        UIApplication.shared.applicationState = .inactive
        work.prepareForSettings()
        precondition(scheduler.callbacks.count == count+1)
        work.finish(success:false)
        // Waiting for the code must keep moving without reaching the next phase.
        UIApplication.shared.applicationState = .inactive
        let waiting = PairingBackgroundWork(heartbeat: .milliseconds(1))
        waiting.start(granted:{}, expired:{})
        waiting.update(.awaitingApproval)
        waiting.prepareForSettings()
        let slow = BGContinuedProcessingTask()
        scheduler.callbacks.last!(slow)
        precondition(slow.progress.completedUnitCount == 120)
        for _ in 0..<2000 where slow.progress.completedUnitCount < 179 { try await Task.sleep(for: .milliseconds(1)) }
        try await Task.sleep(for: .milliseconds(20))
        precondition(slow.progress.completedUnitCount == 179)
        waiting.update(.peerConnected)
        precondition(slow.progress.completedUnitCount >= 180)
        waiting.finish(success:true)
        let stopped = slow.progress.completedUnitCount
        try await Task.sleep(for: .milliseconds(20))
        precondition(slow.progress.completedUnitCount == stopped && slow.completions == [true])
        print("Pairing scheduler fallback, stale callbacks, progress and cleanup passed")
    }
}
SWIFT
sed -e '/^.*import BackgroundTasks/d' -e '/^import UIKit/d' -e '/^import PhoneProbeCore/d' \
    -e 's/let bundle = Bundle.main.bundleIdentifier/let bundle = Optional("test.skyphone")/' \
    Examples/CellUseDemo/PairingBackgroundWork.swift > "$tmp/Work.swift"
swiftc -swift-version 6 "$tmp/"*.swift Runtime/Sources/PhoneProbeCore/PairingAttempt.swift -o "$tmp/run"
"$tmp/run"
