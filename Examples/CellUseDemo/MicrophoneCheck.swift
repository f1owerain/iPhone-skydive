// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import SwiftUI
import AVFoundation
import Accelerate

enum PhoneMic {
    static func activate(alternate: Bool = false, playback: Bool = false) throws {
        let audio = AVAudioSession.sharedInstance()
        if playback {
            try audio.setCategory(.playAndRecord, mode:.measurement, options:[.defaultToSpeaker,.allowBluetoothHFP,.mixWithOthers])
        } else {
            try audio.setCategory(.record, mode:.measurement)
        }
        try? audio.setPreferredSampleRate(48000)
        try? audio.setPreferredIOBufferDuration(0.01)
        try audio.setActive(true)
        if let mic = audio.availableInputs?.first(where:{ $0.portType == .builtInMic }) {
            try audio.setPreferredInput(mic)
            if alternate, let front = mic.dataSources?.first(where:{ $0.orientation == .front && $0.dataSourceID != mic.selectedDataSource?.dataSourceID }) {
                try? mic.setPreferredDataSource(front)
            }
        }
    }
}

// A standalone check with no WebRTC, screen capture or file output.
struct MicrophoneCheck: View {
    @Environment(\.scenePhase) private var phase
    @State private var running = false
    @State private var muted = false
    @State private var result = "请在 5 秒测试期间说几句话。"
    @State private var peak: Float = 0
    var body: some View {
        VStack(spacing:24) {
            Image(systemName:running ? "waveform" : "mic").font(.system(size:52)).foregroundStyle(.blue)
            Text(result).font(.title3.weight(.medium)).multilineTextAlignment(.center)
            ProgressView(value:min(1,peak * 8)).accessibilityLabel("麦克风峰值音量")
            Button(muted ? "取消静音并测试" : running ? "停止测试" : "测试麦克风") {
                if muted {
                    do { try AVAudioApplication.shared.setInputMuted(false); muted = false }
                    catch { result = "无法取消此应用的静音。"; return }
                }
                running.toggle()
            }.buttonStyle(.borderedProminent)
            Text("测试仅在这台 iPhone 上进行，不会保存或发送音频。其他音频可能暂停。")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(32).navigationTitle("麦克风")
        .onChange(of:phase) { _, next in if next == .background { running = false } }
        .task(id:running) { if running { await check() } }
    }

    private func check() async {
        defer { running = false }
        SupportTrace.log(.audio,"开始麦克风自检")
        peak = 0
        guard await AVAudioApplication.requestRecordPermission() else {
            SupportTrace.log(.audio,"麦克风自检无录音权限",.warning)
            result = "请在设置中允许 Skydive 使用麦克风。"; return
        }
        guard !Task.isCancelled, phase == .active else { return }
        muted = AVAudioApplication.shared.isInputMuted
        guard !muted else {
            SupportTrace.log(.audio,"麦克风自检发现静音",.warning)
            result = "Skydive 的麦克风已静音。"; return
        }
        let engine = AVAudioEngine()
        let session = AVAudioSession.sharedInstance()
        defer {
            engine.stop()
            try? session.setPreferredInput(nil)
            try? session.setActive(false,options:.notifyOthersOnDeactivation)
        }
        do {
            try PhoneMic.activate()
            let node = engine.inputNode
            let format = node.outputFormat(forBus:0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                SupportTrace.log(.audio,"自检未找到麦克风",.warning)
                result = "没有可用的麦克风。"; return
            }
            let (levels, sink) = AsyncStream<Float>.makeStream(bufferingPolicy:.bufferingNewest(1))
            node.installTap(onBus:0,bufferSize:2048,format:format,block:Self.meter(sink))
            defer { node.removeTap(onBus:0); sink.finish() }
            try engine.start()
            result = "现在请说话…"
            let timeout = Task {
                try await Task.sleep(for:.seconds(5))
                sink.finish()
            }
            defer { timeout.cancel() }
            var received = false
            for await level in levels {
                received = true
                peak = max(peak,level)
            }
            SupportTrace.log(.audio,"麦克风自检结束",.info,[.cancelled:Task.isCancelled ? 1 : 0,
                .available:received ? 1 : 0,.signal:peak > 3.0/32768 ? 1 : 0])
            if Task.isCancelled { result = "测试已停止。" }
            else if !received { result = "麦克风未能启动。" }
            else { result = peak > 3.0/32768 ? "已检测到声音" : "iPhone 未采集到声音。" }
        } catch {
            SupportTrace.failure(.audio,"麦克风自检启动失败",error)
            result = "无法启动麦克风。\(error.localizedDescription)"
        }
    }

    nonisolated private static func meter(_ sink: AsyncStream<Float>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in
            guard let samples = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            var value: Float = 0
            vDSP_maxmgv(samples[0],1,&value,vDSP_Length(buffer.frameLength))
            sink.yield(value)
        }
    }
}
