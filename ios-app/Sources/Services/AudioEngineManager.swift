import AVFoundation
import Foundation
import Observation

/// 音频收音防串音模式
public enum AudioRoutingMode: String, CaseIterable, Identifiable {
    case headphoneMeasurement = "耳机高保真"
    case speakerAEC = "外放防串音(AEC)"

    public var id: String { rawValue }
}

/// 统一低延迟音频引擎：
/// 1. 自由练声仪模式：低延迟麦克风采集 + 10ms 实时 MPM 音高推送；
/// 2. KTV 跟唱模式：同步播放纯伴奏轨 + 可选原唱引导轨，支持升降调 (±6 半音)、变速 (0.75x-1.25x)、
///    耳机高保真 / 外放硬件 AEC 防串音切换，并同步录制高质量干声文件供赛后逐句复盘。
@MainActor
@Observable
public final class AudioEngineManager {
    // MARK: - Published UI State
    public var isRunning: Bool = false
    public var isPlayingSong: Bool = false
    public var currentTime: Double = 0.0
    public var songDuration: Double = 0.0

    public var currentPitchFrame: PitchFrame = PitchFrame(
        time: 0, frequency: 0, midi: 0, confidence: 0, rmsDb: -90, isVoiced: false
    )
    public var livePitchHistory: [PitchFrame] = []

    // KTV 调音台参数
    public var routingMode: AudioRoutingMode = .headphoneMeasurement
    public var guideVocalVolume: Float = 0.0        // 0 = 纯伴奏，0.5~1.0 = 原唱引导
    public var accompanimentVolume: Float = 0.85
    public var pitchShiftSemitones: Float = 0.0 {   // -6 ... +6
        didSet { updateTimePitchNodes() }
    }
    public var playbackRate: Float = 1.0 {          // 0.75 ... 1.25
        didSet { updateTimePitchNodes() }
    }
    public var lastErrorMessage: String?

    // MARK: - Private Audio Graph
    private let engine = AVAudioEngine()
    private let accompanimentPlayer = AVAudioPlayerNode()
    private let vocalGuidePlayer = AVAudioPlayerNode()
    private let accompanimentTimePitch = AVAudioUnitTimePitch()
    private let vocalTimePitch = AVAudioUnitTimePitch()
    private let playbackMixer = AVAudioMixerNode()

    private var accompanimentFile: AVAudioFile?
    private var vocalGuideFile: AVAudioFile?
    private var recordingFile: AVAudioFile?

    private let pitchTracker = RealtimePitchTracker(frameSize: 2048)
    private var ringBuffer: [Float] = []
    private let hopSize: Int = 512
    private var totalCapturedSamples: Int64 = 0
    private var recordedFrames: [PitchFrame] = []
    private var playStartTimeOffset: Double = 0.0
    private var progressTimer: Timer?
    private var sessionStartDate: Date?
    private var onPitchFrameCallback: ((PitchFrame) -> Void)?

    public init() {
        setupAudioGraph()
    }

    private func setupAudioGraph() {
        engine.attach(accompanimentPlayer)
        engine.attach(vocalGuidePlayer)
        engine.attach(accompanimentTimePitch)
        engine.attach(vocalTimePitch)
        engine.attach(playbackMixer)

        engine.connect(accompanimentPlayer, to: accompanimentTimePitch, format: nil)
        engine.connect(vocalGuidePlayer, to: vocalTimePitch, format: nil)
        engine.connect(accompanimentTimePitch, to: playbackMixer, format: nil)
        engine.connect(vocalTimePitch, to: playbackMixer, format: nil)
        engine.connect(playbackMixer, to: engine.mainMixerNode, format: nil)
    }

    public func updateVolumes() {
        accompanimentPlayer.volume = accompanimentVolume
        vocalGuidePlayer.volume = guideVocalVolume
    }

    private func updateTimePitchNodes() {
        let cents = pitchShiftSemitones * 100.0
        accompanimentTimePitch.pitch = cents
        vocalTimePitch.pitch = cents
        accompanimentTimePitch.rate = playbackRate
        vocalTimePitch.rate = playbackRate
    }

    /// 配置 iOS AVAudioSession（自动区分耳机高保真测量模式与外放硬件回声消除模式）
    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        let mode: AVAudioSession.Mode = (routingMode == .speakerAEC) ? .voiceChat : .measurement
        var options: AVAudioSession.CategoryOptions = [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
        if routingMode == .headphoneMeasurement {
            options.remove(.defaultToSpeaker)
        }

        try session.setCategory(.playAndRecord, mode: mode, options: options)
        try session.setPreferredIOBufferDuration(0.0058) // ~256 samples @ 44.1kHz 低延迟
        try session.setPreferredSampleRate(48_000)
        try session.setActive(true)

        // 仅在状态变化时切换 VoiceProcessing 硬件回声消除，避免触发音频会话重置
        let wantAEC = (routingMode == .speakerAEC)
        if engine.inputNode.isVoiceProcessingEnabled != wantAEC {
            try? engine.inputNode.setVoiceProcessingEnabled(wantAEC)
        }
    }

    /// 请求麦克风权限
    public func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    // MARK: - 1. 自由练声仪模式（仅实时测音高，不播伴奏）
    public func startLiveTuner() async {
        stop()
        guard await requestMicrophonePermission() else {
            lastErrorMessage = "请在系统设置中允许访问麦克风以识别音高。"
            return
        }

        do {
            try configureAudioSession()
            pitchTracker.resetState()
            ringBuffer.removeAll(keepingCapacity: true)
            livePitchHistory.removeAll(keepingCapacity: true)
            recordedFrames.removeAll(keepingCapacity: true)
            totalCapturedSamples = 0
            sessionStartDate = Date()

            installMicrophoneTap(recordingURL: nil)
            engine.prepare()
            try engine.start()
            isRunning = true
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "启动音频引擎失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 2. KTV 跟唱模式（双轨播放 + 实时音高 + 干声录制）
    public func startSingAlong(
        accompanimentURL: URL,
        vocalGuideURL: URL?,
        recordingOutputURL: URL,
        onFrame: ((PitchFrame) -> Void)? = nil
    ) async {
        stop()
        guard await requestMicrophonePermission() else {
            lastErrorMessage = "请在系统设置中允许访问麦克风以进行 K 歌打分。"
            return
        }

        do {
            try configureAudioSession()

            let accFile = try AVAudioFile(forReading: accompanimentURL)
            self.accompanimentFile = accFile
            self.songDuration = Double(accFile.length) / accFile.processingFormat.sampleRate

            if let vURL = vocalGuideURL, FileManager.default.fileExists(atPath: vURL.path) {
                self.vocalGuideFile = try AVAudioFile(forReading: vURL)
            } else {
                self.vocalGuideFile = nil
            }

            pitchTracker.resetState()
            ringBuffer.removeAll(keepingCapacity: true)
            livePitchHistory.removeAll(keepingCapacity: true)
            recordedFrames.removeAll(keepingCapacity: true)
            totalCapturedSamples = 0
            currentTime = 0
            playStartTimeOffset = 0
            onPitchFrameCallback = onFrame

            // 重新连接匹配采样率的伴奏/原唱轨
            engine.disconnectNodeOutput(accompanimentPlayer)
            engine.disconnectNodeOutput(vocalGuidePlayer)
            engine.connect(accompanimentPlayer, to: accompanimentTimePitch, format: accFile.processingFormat)
            if let vFile = vocalGuideFile {
                engine.connect(vocalGuidePlayer, to: vocalTimePitch, format: vFile.processingFormat)
            }

            installMicrophoneTap(recordingURL: recordingOutputURL)
            updateVolumes()
            updateTimePitchNodes()

            engine.prepare()
            try engine.start()

            accompanimentPlayer.scheduleFile(accFile, at: nil, completionHandler: nil)
            if let vFile = vocalGuideFile {
                vocalGuidePlayer.scheduleFile(vFile, at: nil, completionHandler: nil)
            }

            // 同一个渲染时刻同步起播双轨，保证原唱与伴奏 0 采样偏移
            let startSampleTime = AVAudioTime(hostTime: mach_absolute_time() + 2_000_000)
            accompanimentPlayer.play(at: startSampleTime)
            if vocalGuideFile != nil {
                vocalGuidePlayer.play(at: startSampleTime)
            }

            sessionStartDate = Date()
            isRunning = true
            isPlayingSong = true
            lastErrorMessage = nil
            startProgressTimer()
        } catch {
            lastErrorMessage = "启动 K 歌跟唱失败：\(error.localizedDescription)"
        }
    }

    /// 停止采集与播放，并返回本次跟唱录制的全部用户音高帧
    @discardableResult
    public func stop() -> [PitchFrame] {
        progressTimer?.invalidate()
        progressTimer = nil

        if isRunning {
            engine.inputNode.removeTap(onBus: 0)
        }
        accompanimentPlayer.stop()
        vocalGuidePlayer.stop()
        engine.stop()

        recordingFile = nil
        isRunning = false
        isPlayingSong = false
        onPitchFrameCallback = nil

        let captured = recordedFrames
        return captured
    }

    private func installMicrophoneTap(recordingURL: URL?) {
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        let sampleRate = inputFormat.sampleRate > 0 ? inputFormat.sampleRate : 48_000

        if let recURL = recordingURL {
            try? FileManager.default.removeItem(at: recURL)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            recordingFile = try? AVAudioFile(forWriting: recURL, settings: settings)
        }

        let writerFile = recordingFile
        let sessionLatency = AVAudioSession.sharedInstance().inputLatency
            + AVAudioSession.sharedInstance().outputLatency

        inputNode.removeTap(onBus: 0)
        // format 传 nil 让 AVAudioEngine 自动匹配真实硬件/蓝牙输入格式，避免 0 通道或采样率变化抛 NSException
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            // 写入干声录音（后台音频线程直接落盘，避免跨线程访问 @MainActor 属性）
            if let file = writerFile {
                try? file.write(from: buffer)
            }

            guard let self, let channelData = buffer.floatChannelData?[0] else { return }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }
            let actualRate = buffer.format.sampleRate > 0 ? buffer.format.sampleRate : sampleRate
            let chunk = Array(UnsafeBufferPointer(start: channelData, count: frameLength))

            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.consumeAudioChunk(chunk, sampleRate: actualRate, ioLatency: sessionLatency)
            }
        }
    }

    private func consumeAudioChunk(_ chunk: [Float], sampleRate: Double, ioLatency: Double) {
        ringBuffer.append(contentsOf: chunk)
        let frameSize = pitchTracker.frameSize

        while ringBuffer.count >= frameSize {
            let window = Array(ringBuffer.prefix(frameSize))
            ringBuffer.removeFirst(hopSize)
            totalCapturedSamples += Int64(hopSize)

            // 使用伴奏时钟或采样时钟并扣除硬件 IO 延迟
            let rawTime: Double
            if isPlayingSong {
                rawTime = max(0.0, currentTime - ioLatency)
            } else {
                rawTime = Double(totalCapturedSamples) / sampleRate
            }

            let frame = pitchTracker.processRealtimeFrame(
                samples: window,
                sampleRate: sampleRate,
                timestamp: rawTime
            )

            currentPitchFrame = frame
            recordedFrames.append(frame)
            livePitchHistory.append(frame)
            if livePitchHistory.count > 600 {
                livePitchHistory.removeFirst(livePitchHistory.count - 600)
            }
            onPitchFrameCallback?(frame)
        }
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlayingSong else { return }
                if let nodeTime = self.accompanimentPlayer.lastRenderTime,
                   let playerTime = self.accompanimentPlayer.playerTime(forNodeTime: nodeTime) {
                    let t = self.playStartTimeOffset + Double(playerTime.sampleTime) / playerTime.sampleRate
                    self.currentTime = max(0, min(self.songDuration, t))
                }
            }
        }
    }
}
