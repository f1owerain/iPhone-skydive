// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import AVFoundation
import NaturalLanguage
import Observation
import SkyVoice
import SwiftUI

/// The opt-in is local. No reply text is written to disk or sent to a TTS service.
@MainActor @Observable final class SpokenReplies {
    private static let key = "glide.speakReplies"
    private let folder = URL.applicationSupportDirectory.appending(path: "SkyPhoneVoice/v1")
    private(set) var enabled = UserDefaults.standard.bool(forKey: key)
    private(set) var playing = false
    private(set) var speakerMuted = false
    private(set) var progress: Int?
    private(set) var failed = false
    @ObservationIgnored private lazy var voice = ReplyVoice(folder)
    @ObservationIgnored private var preparation: Task<Void,Never>?
    @ObservationIgnored private var turn: Task<Void,Never>?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var player: AVAudioPlayerNode?
    @ObservationIgnored private var lifecycle = VoiceRouteLifecycle()
    @ObservationIgnored private var routeObserver: NSObjectProtocol?
    @ObservationIgnored private var configObserver: NSObjectProtocol?
    @ObservationIgnored private var recovery: Task<Void,Never>?
    @ObservationIgnored private var playbackID = UUID()
    @ObservationIgnored private var unmute: (() -> Void)?
    @ObservationIgnored private var policy = ReplyPolicy()
    private static let format = AVAudioFormat(standardFormatWithSampleRate: ReplyVoice.sampleRate, channels: 1)!

    func setEnabled(_ on: Bool) {
        enabled = on
        UserDefaults.standard.set(on, forKey: Self.key)
        if on { prepare() }
        else {
            preparation?.cancel()
            preparation = nil
            progress = nil
            failed = false
            interrupt()
            finish()
        }
    }

    func prepare() {
        guard enabled, preparation == nil else { return }
        failed = false
        progress = 0
        preparation = Task { [self] in
            do {
                try await VoiceFiles.download(to: folder) { [weak self] value in
                    let percent = Int(value * 100)
                    Task { @MainActor in
                        guard let self, let old = self.progress else { return }
                        self.progress = max(old,percent)
                    }
                }
                try Task.checkCancellation()
                try await voice.load()
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                preparation = nil
            }
            if !Task.isCancelled { progress = nil }
        }
    }

    func begin() {
        finish()
        guard enabled else { return }
        prepare()
        let session = lifecycle.start()
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in self?.routeChanged(session) }
        }
        startOutput(session)
    }

    private func routeChanged(_ session: UUID) {
        guard lifecycle.accepts(session) else { return }
        // Even if the engine survives, output may have moved to a loudspeaker.
        interrupt()
        recovery?.cancel()
        recovery = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
            self?.startOutput(session)
        }
    }

    private func startOutput(_ session: UUID) {
        guard lifecycle.accepts(session), engine?.isRunning != true,
              AVAudioSession.sharedInstance().category == .playAndRecord else { return }
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        player = nil
        engine = nil
        let audio = AVAudioEngine(), node = AVAudioPlayerNode()
        audio.attach(node)
        do {
            try audio.connectNode(node, to: audio.mainMixerNode, format: Self.format)
            try audio.start()
        } catch { return }
        engine = audio
        player = node
        let identity = ObjectIdentifier(audio)
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audio, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let current = self.engine, ObjectIdentifier(current) == identity else { return }
                self.routeChanged(session)
            }
        }
    }

    private var suppressesMic: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.isEmpty || !outputs.allSatisfy { [.headphones,.bluetoothHFP,.bluetoothLE].contains($0.portType) }
    }

    func say(_ reply: String, mute: @escaping @MainActor (Bool) -> Void) {
        guard !AVAudioSession.sharedInstance().isOtherAudioPlaying else {
            SupportTrace.log(.voice,"其他媒体正在播放，保留文字回复并让出扬声器")
            return
        }
        guard enabled, progress == nil, !failed, let session = lifecycle.session else {
            SupportTrace.log(.voice,"朗读未就绪",.info,[.enabled:enabled ? 1 : 0,.pending:progress == nil ? 0 : 1,
                .available:failed ? 0 : 1, .active:lifecycle.session == nil ? 0 : 1])
            return
        }
        startOutput(session)
        guard engine?.isRunning == true, let player else {
            SupportTrace.log(.voice,"音频输出引擎不可用",.warning)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard let text = policy.next(reply, now: now) else {
            SupportTrace.log(.voice,"空白或短时间重复的朗读已跳过")
            return
        }
        let locale = Locale.current.language.languageCode?.identifier ?? "en"
        let detected = text.count >= 12 ? NLLanguageRecognizer.dominantLanguage(for:text)?.rawValue : nil
        let language = detected ?? locale
        let supported = ReplyVoice.speaks(language)
        SupportTrace.log(.voice,"选择朗读语言",supported ? .info : .warning,
            [.supported:supported ? 1 : 0,.localeFallback:detected == nil ? 1 : 0],tags:[SpokenLocale(language)])
        guard supported else { return }
        interrupt()
        let id = playbackID
        turn = Task {
            do {
                try await Task.sleep(for:.milliseconds(200))
                var samples = try await voice.sound(for:text,language:language)
                try Task.checkCancellation()
                if !ReplyPolicy.fitsPlayback(seconds: Double(samples.count) / ReplyVoice.sampleRate, suppressesMic: suppressesMic) {
                    SupportTrace.log(.voice,"完整回复过长，改播简短提示",.warning,[.shortened:1],tags:[SpokenLocale(language)])
                    samples = try await voice.sound(for: ReplyPolicy.shortCue(language), language: language)
                }
                try Task.checkCancellation()
                guard !AVAudioSession.sharedInstance().isOtherAudioPlaying,
                      playbackID == id, lifecycle.accepts(session), self.player === player,
                      ReplyPolicy.fitsPlayback(seconds: Double(samples.count) / ReplyVoice.sampleRate, suppressesMic: suppressesMic),
                      engine?.isRunning == true, !samples.isEmpty,
                      let buffer = AVAudioPCMBuffer(pcmFormat:Self.format,frameCapacity:AVAudioFrameCount(samples.count)) else { return }
                buffer.frameLength = buffer.frameCapacity
                samples.withUnsafeBufferPointer {
                    buffer.floatChannelData![0].update(from:$0.baseAddress!,count:$0.count)
                }
                // Keep the underlying capture alive. Only suppress the outgoing track on speaker.
                if suppressesMic {
                    speakerMuted = true
                    mute(true)
                    unmute = { mute(false) }
                }
                playing = true
                schedule(buffer, on: player, id: id)
                try player.playAudio()
                SupportTrace.log(.voice,"已请求播放",.info,[.speakerMuted:speakerMuted ? 1 : 0,.elapsedMs:SupportTrace.since(now)],tags:[SpokenLocale(language)])
                // A route interruption can drop the completion. Never leave the mic muted.
                try await Task.sleep(for:.seconds(Double(samples.count) / ReplyVoice.sampleRate + 1.5))
            } catch {
                if !Task.isCancelled { SupportTrace.failure(.voice,"声音合成或播放失败",error) }
            }
            if !Task.isCancelled { interrupt() }
        }
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, on player: AVAudioPlayerNode, id: UUID) {
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for:.milliseconds(250))
                guard self?.playbackID == id else { return }
                self?.interrupt()
            }
        }
    }

    func interrupt() {
        if playing || speakerMuted { SupportTrace.log(.voice,"朗读结束或中断",.info,[.speakerMuted:speakerMuted ? 1 : 0]) }
        playbackID = UUID()
        turn?.cancel()
        turn = nil
        player?.stop()
        playing = false
        let restore = unmute
        unmute = nil
        speakerMuted = false
        restore?()
    }

    func finish() {
        lifecycle.end()
        recovery?.cancel()
        recovery = nil
        for observer in [routeObserver,configObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        routeObserver = nil
        configObserver = nil
        unmute = nil // Capture is being torn down.
        interrupt()
        engine?.stop()
        player = nil
        engine = nil
        policy = ReplyPolicy()
    }
}

struct SpeakRepliesSwitch: View {
    let speech: SpokenReplies
    var body: some View {
        VStack(spacing: 4) {
            Toggle(isOn: Binding(get: { speech.enabled }, set: speech.setEnabled)) {
                Label("朗读回复",systemImage:"speaker.wave.2")
            }.accessibilityIdentifier("speakReplies")
            if let percent = speech.progress {
                Text("正在准备语音… \(percent)%").font(.footnote)
            } else if speech.failed {
                Button("重新下载语音") { speech.prepare() }
            }
        }.frame(maxWidth:340).padding(.bottom,16).task {
            if speech.enabled && !speech.failed { speech.prepare() }
        }
    }
}
