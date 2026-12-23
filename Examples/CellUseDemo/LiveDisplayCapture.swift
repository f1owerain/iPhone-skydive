import UIKit
import os
import CoreImage
@preconcurrency import ScreenCaptureKit

// Preserve the paired feed for geometry, foreground checks and still-image confirmation.
@MainActor final class LiveDisplayCapture: NSObject, SCContentSharingPickerObserver {
    private var source: SCStream?
    private var output: LiveDisplayOutput?
    private var attempt = SharingAttempt(now: ProcessInfo.processInfo.systemUptime)
    private var closed: Bool { attempt.phase == .ended }
    private var observing = false
    private var fail: (() -> Void)?
    private var onGap: (() -> Void)?
    private var deliver: ((CGImage, Date) -> Void)?
    private var watcher: Task<Void, Never>?
    private var interrupted = false
    var usable: Bool { attempt.ready(active: true, capturing: source?.isCapturing == true) }

    func open(deliver: @escaping (CGImage, Date) -> Void, onGap: @escaping () -> Void, fail: @escaping () -> Void) async throws {
        self.fail = fail
        self.onGap = onGap
        self.deliver = deliver
        let picker = SCContentSharingPicker.shared
        guard picker.isAvailable else { throw CancellationError() }
        observing = true
        picker.add(self)
        var config = SCContentSharingPickerConfiguration()
        config.showsMicrophoneControl = false
        picker.defaultConfiguration = config
        picker.isActive = true
        picker.present(using: .display)
        var connected = false
        defer { if !connected { close() } }
        while !attempt.expired(now: ProcessInfo.processInfo.systemUptime) {
            try Task.checkCancellation()
            if closed { throw CancellationError() }
            if usable && UIApplication.shared.applicationState == .active {
                connected = true
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CancellationError()
    }
    private func abort() {
        guard !closed else { return }
        let callback = fail
        close()
        callback?()
    }
    func close() {
        guard attempt.end() else { return }
        watcher?.cancel()
        watcher = nil
        deliver = nil
        fail = nil
        onGap = nil
        let picker = SCContentSharingPicker.shared
        if observing {
            picker.remove(self)
            picker.isActive = false
            observing = false
        }
        if let source { Task { try? await source.stopCapture() } }
        source = nil
        output = nil
    }
    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in if !closed { abort() } }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in if !closed { abort() } }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor [self] in
            guard !closed else { return }
            guard filter.style == .display else { abort(); return }
            guard attempt.select(now: ProcessInfo.processInfo.systemUptime) else { return }
            let config = SCStreamConfiguration()
            config.capturesAudio = false
            config.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
            config.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
            let sink = LiveDisplayOutput { [weak self] image, date, terminal in
                guard let self, !self.closed else { return }
                if terminal { self.abort(); return }
                switch self.attempt.observe(complete: image != nil, at: date.timeIntervalSinceReferenceDate) {
                case .ignored: return
                case .interrupted:
                    self.interrupted = true
                    self.onGap?()
                    return
                case .waiting: self.interrupted = true; return
                case .complete: self.interrupted = false
                }
                guard let image else { return }
                if self.usable { self.deliver?(image,date) }
            }
            let stream = SCStream(filter:filter, configuration:config, delegate:sink)
            output = sink
            source = stream
            do {
                try stream.addStreamOutput(sink, type:.screen, sampleHandlerQueue:DispatchQueue(label:"live.sck", qos:.userInitiated))
                try await stream.startCapture()
                guard attempt.start() else { try? await stream.stopCapture(); return }
                watcher = Task { [weak self] in
                    var gaps = 0
                    while !Task.isCancelled {
                        try? await Task.sleep(for:.milliseconds(100))
                        guard let self, !self.closed else { return }
                        gaps = self.interrupted ? gaps + 1 : 0
                        if !stream.isCapturing || gaps > 100 { self.abort(); return }
                    }
                }
            } catch { abort() }
        }
    }
}

private final class LiveDisplayOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let context = CIContext(options:[.cacheIntermediates:false,.useSoftwareRenderer:true])
    private let receive: @MainActor @Sendable (CGImage?,Date,Bool) -> Void
    private let pending = OSAllocatedUnfairLock(initialState: SharingMailbox<CGImage>())
    init(_ receive: @escaping @MainActor @Sendable (CGImage?,Date,Bool) -> Void) { self.receive = receive }

    private func submit(_ image: CGImage?, at stamp: Date, stopped: Bool = false) {
        guard pending.withLock({ $0.offer(image, at: stamp, stopped: stopped) }) else { return }
        Task { @MainActor in
            let batch = pending.withLock { $0.take() }
            if batch.stopped { receive(nil, Date(), true); return }
            if let gap = batch.gap { receive(nil, gap, false) }
            if let (image, date) = batch.frame { receive(image, date, false) }
        }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        submit(nil, at: Date(), stopped: true)
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let stamp = Date()
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary:false) as? [[SCStreamFrameInfo:Any]])?.first
        guard let raw = info?[.status] as? NSNumber, let status = SCFrameStatus(rawValue:raw.intValue) else { return }
        if status == .idle { return }
        guard status == .complete, let pixels = sample.imageBuffer else {
            submit(nil, at: stamp, stopped: status == .stopped)
            return
        }
        let frame = CIImage(cvPixelBuffer:pixels)
        guard let image = context.createCGImage(frame,from:frame.extent) else { return }
        submit(image, at: stamp)
    }
}
