// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
@MainActor final class PairedLauncher {
    private static let launchGate = SignalGate()

    // Native completions run on the transport worker. A closure formed on
    // MainActor can trap at the C entry point, before it can schedule a Task.
    private nonisolated static func launchFinished(_ id: UInt64) {
        Task { @MainActor in PairedLauncher.launchGate.signal() }
    }

    private var pendingLaunch: UInt64?
    private(set) var pickupMs: Int?
    private(set) var serviceMs: Int?
    func cancelLaunch() {
        if let id = pendingLaunch { _ = skydive_launch_poll(id,true) }
        pendingLaunch = nil
        Self.launchGate.signal()
    }

    // Staging writes the system clipboard. Only the caller sends Command-V,
    // after checking the view again. A failed/ambiguous paste is never retried.
    static func withStagedText(_ text: String, paste: () async throws -> Void) async throws {
        try Task.checkCancellation()
        guard LiveText.accepts(text) else { throw GlideError("不支持这段文字。") }
        let id = Array(text.utf8).withUnsafeBufferPointer {
            skyphone_stage_text($0.baseAddress,$0.count)
        }
        guard id != 0 else { throw GlideError("剪贴板不可用。") }
        // Clearing the request releases the native clipboard guard after key-up.
        defer { _ = skydive_launch_poll(id,true) }
        skydive_watch_launch(id) { @Sendable id in PairedLauncher.launchFinished(id) }
        try await launchGate.wait(until:ContinuousClock.now.advanced(by:.seconds(3))) {
            skydive_launch_poll(id,false) == 0
        }
        try Task.checkCancellation()
        guard skydive_launch_poll(id,false) == 1 else { throw GlideError("剪贴板不可用。") }
        try await paste()
    }

    // The app service can bring an existing app forward without needing
    // that app to register a URL scheme. Only a fresh screen verifies it.
    func openApp(_ app:QuickLaunch, valid: () -> Bool) async throws -> (Bool,GlideReport.LinkPath) {
        pickupMs = nil
        serviceMs = nil
        try Task.checkCancellation()
        guard valid() else { throw GlideError("已取消启动。") }
        guard skydive_launch_available() else { return (false,.serviceUnavailable) }
        let id: UInt64
        switch app {
        case .installedApp(let name):
            id = Array(name.utf8).withUnsafeBufferPointer {
                skydive_launch_begin_named($0.baseAddress,$0.count)
            }
        default:
            guard let target = app.pairedTarget else { return (false,.launchRejected) }
            id = skydive_launch_begin(target)
        }
        guard id != 0 else { return (false,.launchExpired) }
        pendingLaunch = id
        defer {
            if pendingLaunch == id {
                let pickup = skydive_launch_ms(id,false)
                let service = skydive_launch_ms(id,true)
                if pickup >= 0 { pickupMs = Int(pickup) }
                if service >= 0 { serviceMs = Int(service) }
                cancelLaunch()
            }
        }
        let deadline = ContinuousClock.now.advanced(by:.milliseconds(4000))
        skydive_watch_launch(id) { @Sendable id in PairedLauncher.launchFinished(id) }
        try await Self.launchGate.wait(until:deadline) {
            pendingLaunch == id && valid() && skydive_launch_poll(id,false) == 0
        }
        if pendingLaunch == id && valid() {
            try Task.checkCancellation()
            switch skydive_launch_poll(id,false) {
            case 1: return (true,.paired)
            case -2: return (false,.serviceUnavailable)
            case -3: return (false,.launchRejected)
            case 0:
                return (false,.launchTimeout)
            case -4: return (false,.launchTimeout)
            case -5: return (false,.appNotMatched)
            default: return (false,.launchExpired)
            }
        }
        throw GlideError("已取消启动。")
    }
}


// A successful DeviceSession command only means enqueued. The native worker
// signals after key-up, or reports failure if the queue is discarded.
@MainActor enum KeyRelease {
    private static let gate = SignalGate()
    private static var next: UInt64 = 0
    private static var active: UInt64?
    private static var released: Bool?

    private nonisolated static func finished(_ token: UInt64, _ success: Bool) {
        Task { @MainActor in
            guard active == token else { return }
            released = success
            gate.signal()
        }
    }

    static func send(_ enqueue: () async throws -> Void) async throws {
        guard active == nil else { throw GlideError("键盘正忙。") }
        next &+= 1
        let id = next
        active = id
        released = nil
        defer {
            active = nil
            skydive_cancel_key(id)
        }
        guard skydive_track_key(id, { @Sendable token, success in KeyRelease.finished(token,success) }) else { throw GlideError("键盘不可用。") }
        try await enqueue()
        try await gate.wait(until:ContinuousClock.now.advanced(by:.seconds(1))) { released == nil }
        try Task.checkCancellation()
        guard released == true else { throw GlideError("未能确认按键已松开。") }
    }
}
