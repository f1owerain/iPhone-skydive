// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation
import Network
import PhoneProbeCore
import SwiftUI
import UIKit

extension GlideCursor.ClickRejection: TraceLabel {}
extension GlideReport.Kind: TraceLabel {}
extension GlideReport.Result: TraceLabel {}
extension GlideReport.Notice: TraceLabel {}
extension GlideReport.End: TraceLabel {}
extension GlideReport.LinkPath: TraceLabel {}
extension GlideReport.ServiceCode: TraceLabel {}
extension SessionConnection.Stage: TraceLabel {}
extension SessionConnection.ForbiddenCode: TraceLabel {}
extension SessionConnection.ForbiddenBody: TraceLabel {}
extension SessionConnection.DenialWrite: TraceLabel {}
extension ControlIssue: TraceLabel {}
extension SessionNote.Kind: TraceLabel {}
extension SkydiveAvailability: TraceLabel {}
extension SkydiveAvailability.Failure: TraceLabel {}
extension SetupJourney.Reason: TraceLabel {}
extension SetupJourney.ConnectionSource: TraceLabel {}
extension PairingAttempt.Failure: TraceLabel {}
extension PairingAttempt.Phase: TraceLabel {}
extension PairingAttempt.CancellationSource: TraceLabel {}
extension PhoneCheck: TraceLabel {}
extension RouteDiagnostics.Checkpoint: TraceLabel {}
extension PhoneSetup.Stage: TraceLabel {}
extension DiscoveryIssue: TraceLabel {}
extension GlideReconnectError: TraceLabel {}

@MainActor final class SupportContext {
    static let shared = SupportContext()
    private var pathMonitor: NWPathMonitor?
    private var previous: [TraceMetric:Int]?
    private var heartbeat: Task<Void,Never>?
    private var foreground = false

    func start() {
        guard SupportTrace.enabled, pathMonitor == nil else { return }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String
        SupportTrace.log(.app,"诊断开始",.info,[
            .major:version.majorVersion, .minor:version.minorVersion, .patch:version.patchVersion,
            .schema:1, .build:Int(build ?? "") ?? 0,
            .lowPower:ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0,
            .thermal:ProcessInfo.processInfo.thermalState.rawValue])
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let state: [TraceMetric:Int] = [
                .reachable:path.status == .satisfied ? 1 : 0,
                .wifi:path.usesInterfaceType(.wifi) ? 1 : 0,
                .cellular:path.usesInterfaceType(.cellular) ? 1 : 0,
                .wired:path.usesInterfaceType(.wiredEthernet) ? 1 : 0,
                .expensive:path.isExpensive ? 1 : 0, .constrained:path.isConstrained ? 1 : 0]
            Task { @MainActor in
                guard let self, self.pathMonitor != nil, state != self.previous else { return }
                self.previous = state
                SupportTrace.log(.network,"系统网络路径变化",state[.reachable] == 1 ? .info : .warning,state)
            }
        }
        monitor.start(queue:DispatchQueue(label:"skydive.support.network",qos:.utility))
        watch()
    }

    func setEnabled(_ on: Bool) {
        SupportTrace.shared.setEnabled(on)
        if on { start() }
        else {
            pathMonitor?.cancel()
            pathMonitor = nil
            heartbeat?.cancel()
            heartbeat = nil
            previous = nil
        }
    }

    func phase(_ phase: ScenePhase) {
        foreground = phase == .active
        switch phase {
        case .active:
            SupportTrace.shared.prune()
            SupportTrace.log(.app,"回到前台",.info,[
                .protectedData:UIApplication.shared.isProtectedDataAvailable ? 1 : 0,
                .lowPower:ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0,
                .thermal:ProcessInfo.processInfo.thermalState.rawValue])
        case .inactive: SupportTrace.log(.app,"暂时失去焦点")
        case .background: SupportTrace.log(.app,"进入后台")
        @unknown default: break
        }
        watch()
    }

    private func watch() {
        heartbeat?.cancel()
        guard foreground, SupportTrace.enabled else { return }
        heartbeat = Task {
            var tick = 0
            while !Task.isCancelled {
                let start = SupportTrace.now
                do { try await Task.sleep(for:.seconds(2)) } catch { return }
                guard foreground, !Task.isCancelled else { return }
                let delay = SupportTrace.since(start) - 2000
                if delay >= 750 { SupportTrace.log(.app,"前台主线程调度延迟",.warning,[.elapsedMs:delay]) }
                tick += 1
                if tick % 150 == 0 { SupportTrace.shared.prune() }
            }
        }
    }
}

enum SelfTapReason: String, TraceLabel {
    case backgrounded, noSession, inputNotReady, noFrame, notPortrait
    case targetGeometryUnavailable, targetOccluded, targetOffscreen, staleFrame
    case markerNotFound, readinessChanged, frameExpiredDuringOCR, targetMovedDuringOCR
    case unverified, checkFailed, unknown
}
