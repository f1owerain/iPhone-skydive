// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
@preconcurrency import BackgroundTasks
import Foundation
import PhoneProbeCore
import UIKit

/// One finite, foreground-initiated pairing operation. Never queue a stale request.
@MainActor
final class PairingBackgroundWork {
    private var pendingHandoff: (() -> Void)?
    private var identifier: String?
    private var task: BGContinuedProcessingTask?
    private var phase: PairingAttempt.Phase = .starting
    private var heartbeat: Task<Void, Never>?
    private let heartbeatInterval: Duration
    // iOS marks a continued task stalled, then expires it, when its progress
    // stops moving (about 35 seconds in 106 and 108). Waiting for someone to
    // approve pairing is real, bounded work, so report time spent in the phase.
    // PairingAttempt still owns the deadline that ends the wait.
    static let unitsPerPhase: Int64 = 60
    static let phases: Int64 = 5
    var running: Bool { task != nil }

    init(heartbeat: Duration = .seconds(5)) { heartbeatInterval = heartbeat }

    func start(granted: @escaping @MainActor () -> Void,
               expired: @escaping @MainActor () -> Void) {
        finish(success: false)
        phase = .starting
        // Reading instructions can take longer than the grant. Request once when
        // leaving the foreground, while this user-initiated pairing is in flight.
        pendingHandoff = { [weak self] in
            self?.submit(granted: granted, expired: expired)
        }
    }

    func prepareForSettings() {
        // Permission sheets can make the app inactive before the service is ready.
        // Keep the one-shot request armed for the actual Settings handoff.
        guard phase == .awaitingApproval || phase == .peerConnected,
              UIApplication.shared.applicationState != .background else { return }
        let request = pendingHandoff
        pendingHandoff = nil
        request?()
    }

    private func submit(granted: @escaping @MainActor () -> Void,
                        expired: @escaping @MainActor () -> Void) {
        guard UIApplication.shared.applicationState != .background,
              let bundle = Bundle.main.bundleIdentifier else {
            return
        }
        // A free signing tool may change the bundle identifier. Fall back to
        // the ordinary background lease instead of registering an invalid task.
        #if os(iOS)
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        guard permitted?.contains(bundle + ".probe.*") == true else { return }
        #endif
        let id = bundle + ".probe." + UUID().uuidString
        identifier = id
        let scheduler = BGTaskScheduler.shared
        guard scheduler.register(forTaskWithIdentifier: id, using: .main, launchHandler: { [weak self] received in
            MainActor.assumeIsolated {
                guard let self, self.identifier == id, self.task == nil,
                      let work = received as? BGContinuedProcessingTask else {
                    received.setTaskCompleted(success: false)
                    return
                }
                self.task = work
                work.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        guard let self, self.identifier == id else { return }
                        expired()
                        self.finish(success: false)
                    }
                }
                work.progress.totalUnitCount = Self.phases * Self.unitsPerPhase
                self.update(self.phase)
                self.startHeartbeat(id)
                granted()
            }
        }) else {
            identifier = nil
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "正在与 Skydive 配对",
                                                        subtitle: "正在启动配对")
        request.strategy = .fail
        Task { [weak self] in
            guard self?.identifier == id else { return }
            do {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
                if self?.identifier != id { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id) }
            } catch {
                guard let self, self.identifier == id, self.task == nil else { return }
                self.identifier = nil
            }
        }
    }

    func update(_ next: PairingAttempt.Phase) {
        phase = next
        // Advertising may start between resign-active and entering background.
        // Already in background, use the short lease and retain the request
        // for a later foreground handoff of the same live challenge.
        if next == .awaitingApproval, UIApplication.shared.applicationState == .inactive { prepareForSettings() }
        guard let task else { return }
        let status = Self.status(next)
        task.updateTitle("正在与 Skydive 配对", subtitle: status.1)
        // Progress never moves backwards.
        task.progress.completedUnitCount = max(task.progress.completedUnitCount, status.0 * Self.unitsPerPhase)
    }

    private static func status(_ phase: PairingAttempt.Phase) -> (Int64, String) {
        switch phase {
        case .starting: (1, "正在启动配对")
        case .awaitingApproval: (2, "在设置中打开开发者模式")
        case .peerConnected: (3, "在设置中完成配对")
        case .saving: (4, "正在保存配对")
        case .saved, .ready: (5, "配对已保存")
        }
    }

    private func startHeartbeat(_ id: String) {
        heartbeat?.cancel()
        let interval = heartbeatInterval
        heartbeat = Task { @MainActor [weak self] in
            while true {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, self.identifier == id, let work = self.task else { return }
                // Stay inside the current phase. Only a real milestone moves to the next.
                let ceiling = min((Self.status(self.phase).0 + 1) * Self.unitsPerPhase,
                                  Self.phases * Self.unitsPerPhase) - 1
                if work.progress.completedUnitCount < ceiling {
                    work.progress.completedUnitCount += 1
                }
            }
        }
    }

    func finish(success: Bool) {
        pendingHandoff = nil
        heartbeat?.cancel()
        heartbeat = nil
        guard let id = identifier else { return }
        identifier = nil
        if let work = task {
            task = nil
            work.expirationHandler = nil
            work.setTaskCompleted(success: success)
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
        }
    }
}
