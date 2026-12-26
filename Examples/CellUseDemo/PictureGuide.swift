// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

/// This mode has no access to a phone session, input pipeline or app launcher.
enum PictureResponse: Equatable {
    case words(String), clear, end, reject

    static func parse(_ body: [String: Any]) -> Self {
        switch body["type"] as? String {
        case "computer.ink":
            guard let note = SessionNote.ink(body) else { return .reject }
            return .words(String(note.text.prefix(4000)))
        case "computer.annotations.clear": return .clear
        case "computer.hangup": return .end
        default: return .reject
        }
    }
}

#if os(iOS)
import AVFoundation
import CoreVideo
import ImageIO
import PhotosUI
import SwiftUI
@preconcurrency import WebRTC

private final class PictureEvents: NSObject, RTCDataChannelDelegate {
    let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    override init() {
        (stream, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(64))
        super.init()
    }
    func dataChannelDidChangeState(_ channel: RTCDataChannel) {
        if channel.readyState == .closed { finish() }
    }
    func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if buffer.data.count > 512 * 1024 { finish(); return }
        if case .dropped = continuation.yield(buffer.data) { finish() }
    }
    func finish() { continuation.finish() }
}

@MainActor @Observable private final class PictureCall {
    var status = ""
    var reply = ""
    private(set) var busy = false
    private(set) var ready = false
    private(set) var listening = false
    private var generation = UUID()
    private var work: Task<Void, Never>?
    private var frames: Task<Void, Never>?
    private var peer: RTCPeerConnection?
    private var factory: RTCPeerConnectionFactory?
    private var channel: RTCDataChannel?
    private var listener: PictureEvents?
    private var capture: SkydiveAudio?
    private var microphone: RTCAudioTrack?
    private var ownsAudio = false
    private var sent = Set<String>()
    private var origin = 0.0

    // Render only the decoded pixels, excluding the file, GPS and EXIF.
    private func pixels(_ image: CGImage) throws -> CVPixelBuffer {
        let w = max(2, image.width & ~1), h = max(2, image.height & ~1)
        var item: CVPixelBuffer?
        let flags = [kCVPixelBufferCGImageCompatibilityKey: true,
                     kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil,w,h,kCVPixelFormatType_32BGRA,flags,&item) == kCVReturnSuccess,
              let item, CVPixelBufferLockBaseAddress(item, []) == kCVReturnSuccess else {
            throw GlideError("无法准备这张截图。")
        }
        defer { CVPixelBufferUnlockBaseAddress(item, []) }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let canvas = CGContext(data: CVPixelBufferGetBaseAddress(item), width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(item),
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else { throw GlideError("无法绘制图片。") }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        canvas.setFillColor(UIColor.white.cgColor)
        canvas.fill(rect)
        canvas.draw(image, in: rect)
        return item
    }

    func stop(_ message: String = "已结束。") {
        generation = UUID()
        work?.cancel(); work = nil
        frames?.cancel(); frames = nil
        microphone?.isEnabled = false
        capture?.stopCapture()
        listener?.finish()
        channel?.delegate = nil
        channel?.close()
        peer?.close()
        channel = nil; listener = nil; microphone = nil; peer = nil; factory = nil; capture = nil
        if ownsAudio { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        ownsAudio = false
        ready = false; busy = false; listening = false
        sent.removeAll()
        status = message
    }

    private func send(_ event: [String: Any]) -> Bool {
        guard ready, let data = try? JSONSerialization.data(withJSONObject: event) else { return false }
        return channel?.sendData(RTCDataBuffer(data: data, isBinary: false)) == true
    }

    func ask(_ text: String) -> Bool {
        var instruction = TypedInstruction()
        instruction.set(text)
        guard let event = instruction.take(), ready, send(event) else { return false }
        status = "问题已发送。"
        return true
    }

    func start(account: GlideAccount, image: CGImage, text: String, voice: Bool) {
        guard !busy, account.signedIn, !account.skydiveAccessDenied, !account.requiresAccessRecheck,
              !account.needsAccessDecision, UIApplication.shared.applicationState == .active else { return }
        busy = true
        status = "正在连接 ChatGPT…"
        reply = ""
        let id = UUID()
        generation = id
        work = Task { @MainActor in
            do {
                try await connect(account: account, image: image, text: text, voice: voice)
                if id == generation { stop("指导已结束。") }
            } catch {
                guard id == generation else { return }
                if error is SkydiveAccessDenied { stop("账号未获会话权限，请返回首页检查。") }
                else if let issue = error as? GlideError { stop(issue.message) }
                else { stop("指导连接中断，原 VPN 未改变。") }
            }
        }
    }

    private func connect(account: GlideAccount, image: CGImage, text: String, voice: Bool) async throws {
        let pixel = try pixels(image)
        if voice {
            guard await AVAudioApplication.requestRecordPermission() else {
                throw GlideError("未开启麦克风，可改用打字。")
            }
            try Task.checkCancellation()
            guard UIApplication.shared.applicationState == .active else { throw CancellationError() }
            try GlideLive.activateAudio()
            ownsAudio = true
        }
        GlideLive.prepareRTC()
        let io = SkydiveAudio()
        capture = io
        let f = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory(), audioDevice: io)
        factory = f
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = f.peerConnection(with: config, constraints: constraints, delegate: nil) else {
            throw GlideError("无法创建实时连接。")
        }
        peer = pc
        let mic = f.audioTrack(withTrackId: "mic")
        mic.isEnabled = false
        microphone = mic
        let source = f.videoSource(forScreenCast: true)
        let capturer = RTCVideoCapturer(delegate: source)
        let video = f.videoTrack(with: source, trackId: "screen")
        let outbound = RTCRtpTransceiverInit()
        outbound.direction = .sendOnly
        let dc = RTCDataChannelConfiguration()
        dc.isNegotiated = true
        dc.channelId = 0
        dc.isOrdered = true
        guard pc.add(mic, streamIds: ["glide"]) != nil,
              pc.addTransceiver(with: video, init: outbound) != nil,
              let wire = pc.dataChannel(forLabel: "", configuration: dc) else { throw GlideError("无法建立媒体通道。") }
        channel = wire
        let incoming = PictureEvents()
        listener = incoming
        wire.delegate = incoming
        let offer = try await pc.offer(for: constraints)
        try Task.checkCancellation()
        try await pc.setLocalDescription(offer)
        for _ in 0..<150 where pc.iceGatheringState != .complete { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        let answer = try await account.answer(pc.localDescription?.sdp ?? offer.sdp,
            width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel),
            pairedLaunchAvailable: false, trace: SessionConnection(), guidance: true)
        try Task.checkCancellation()
        try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
        for _ in 0..<750 where wire.readyState != .open { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        guard wire.readyState == .open, UIApplication.shared.applicationState == .active else {
            throw GlideError("网站已回应，但实时通道未就绪。请检查当前网络。")
        }
        origin = ProcessInfo.processInfo.systemUptime
        ready = true
        frames = Task { @MainActor in
            while !Task.isCancelled && UIApplication.shared.applicationState == .active {
                let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixel),rotation: ._0,
                    timeStampNs: Int64(ProcessInfo.processInfo.systemUptime * 1e9))
                source.capturer(capturer, didCapture: frame)
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
        if voice {
            guard io.startCapture() else { throw GlideError("麦克风暂不可用，可改用打字。") }
            mic.isEnabled = true
            listening = true
        }
        status = voice ? "正在听，只分享上方图片。" : "已连接，麦克风关闭。"
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try await Task.sleep(for: .milliseconds(450))
            guard ask(text) else { throw GlideError("问题发送失败。") }
        }
        for await data in incoming.stream {
            try Task.checkCancellation()
            if try consume(data) { return }
        }
    }

    private func consume(_ data: Data) throws -> Bool {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        switch obj["type"] as? String {
        case "session.closed": return true
        case "error": throw GlideError("本次指导请求未完成，请结束后再试。")
        case "computer.safety.started", "computer.safety.finished":
            throw GlideError("服务要求安全检查，已停止指导。")
        case "computer.commands": break
        default: return false
        }
        let updates = obj["updates"] as? [[String: Any]] ?? []
        var results = [[String: Any]]()
        var end = false
        for item in updates where item["op"] as? String == "ready" {
            guard let id = item["command_id"] as? String, !id.isEmpty,
                  let body = item["command"] as? [String: Any] else { throw GlideError("未能读取回复。") }
            var handled = true
            switch PictureResponse.parse(body) {
            case .words(let text):
                if sent.insert(id).inserted {
                    reply = String((reply.isEmpty ? text : reply + "\n" + text).suffix(16000))
                    status = "已收到指导。"
                }
            case .clear: break
            case .end: end = true
            case .reject:
                handled = false
                status = "此模式只提供文字指导，未执行设备操作。"
            }
            var result: [String: Any] = ["command_id": id, "status": handled ? "succeeded" : "failed",
                "timestamp": Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)]
            if !handled { result["code"] = "execution_failed" }
            results.append(result)
        }
        if !results.isEmpty && !send(["type":"computer.command.results", "event_id": UUID().uuidString,
                                      "results":results, "held_modifiers":[String]()]) {
            throw GlideError("实时连接已断开。")
        }
        return end
    }
}

@MainActor struct PictureGuideView: View {
    let account: GlideAccount
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var call = PictureCall()
    @State private var selection: PhotosPickerItem?
    @State private var image: CGImage?
    @State private var draft = ""
    @State private var voice = false

    private var question: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let image {
                        Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 220)
                            .privacySensitive()
                    }
                    if !call.busy {
                        let hasPicture = image != nil
                        PhotosPicker(selection: $selection, matching: .images) {
                            Label(hasPicture ? "更换图片" : "选一张截图", systemImage: "photo")
                        }
                        Toggle("使用麦克风", isOn: $voice)
                    }
                } footer: {
                    Text("保留当前 VPN，不控制手机。开始后将这张图片、提问和已开启的麦克风音频发送给 ChatGPT，使用账号额度。切到后台会结束。")
                }
                Section {
                    TextField("想知道下一步怎么做？", text: $draft, axis: .vertical)
                        .lineLimit(1...4).privacySensitive().disabled(call.busy && !call.ready)
                    if question.count > 1600 { Text("问题请控制在 1600 字以内。").foregroundStyle(.secondary) }
                    if !call.busy {
                        Button(voice ? "发送图片并开始语音" : "发送图片和问题") {
                            guard let image else { return }
                            call.start(account: account, image: image, text: question, voice: voice)
                        }.disabled(image == nil || (!voice && question.isEmpty) || question.count > 1600)
                    } else {
                        if call.ready {
                            Button("继续提问") { if call.ask(question) { draft = "" } }
                                .disabled(question.isEmpty || question.count > 1600)
                        } else { ProgressView("准备指导…") }
                        Button("结束指导", role: .destructive) { call.stop() }
                    }
                    if call.listening { Label("麦克风已开启", systemImage: "mic.fill").foregroundStyle(.orange) }
                    if !call.status.isEmpty { Text(call.status).font(.footnote) }
                }
                if !call.reply.isEmpty {
                    Section("回复") { Text(call.reply).textSelection(.enabled).privacySensitive() }
                }
            }
            .navigationTitle("看图指导")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("关闭") { call.stop(); dismiss() } }
            .task(id: selection) {
                guard let selection, !call.busy else { return }
                image = nil
                call.reply = ""
                call.status = "正在读取图片…"
                let data = try? await selection.loadTransferable(type: Data.self)
                guard !Task.isCancelled else { return }
                guard let data, data.count <= 32 * 1024 * 1024,
                      let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                    call.status = "无法读取，请选一张小于 32 MB 的图片。"
                    return
                }
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                               kCGImageSourceCreateThumbnailWithTransform: true,
                               kCGImageSourceThumbnailMaxPixelSize: 1440]
                image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                call.status = image == nil ? "图片无法解码。" : "图片仅在本机预览，尚未发送。"
            }
            .onChange(of: call.ready) { _, ready in if ready { draft = "" } }
            .onChange(of: phase) { _, new in
                if call.busy && (new == .background || (new != .active && call.ready)) {
                    call.stop("已暂停发送并结束指导。")
                }
            }
            .onDisappear { call.stop() }
        }
    }
}
#endif
