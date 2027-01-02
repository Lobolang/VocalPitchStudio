import AVFoundation
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// 全局防息屏管理器（按原因引用计数，唱歌/实时识音/回放/AI分离期间保持屏幕常亮，停止或暂停自动恢复系统息屏）
@MainActor
public enum ScreenAwakeKeeper {
    private static var activeReasons: Set<String> = []

    public static func setActive(_ active: Bool, reason: String) {
        if active {
            activeReasons.insert(reason)
        } else {
            activeReasons.remove(reason)
        }
        reapply(forceRefresh: false)
    }

    public static func reapply(forceRefresh: Bool = true) {
        #if canImport(UIKit)
        let shouldDisable = !activeReasons.isEmpty
        if forceRefresh && shouldDisable {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        if UIApplication.shared.isIdleTimerDisabled != shouldDisable {
            UIApplication.shared.isIdleTimerDisabled = shouldDisable
        }
        #endif
    }
}

/// 音频收音防串音模式（短命名，单行绝不换行）
public enum AudioRoutingMode: String, CaseIterable, Identifiable {
    case headphoneMeasurement = "耳机"
    case speakerAEC = "防串音"

    public var id: String { rawValue }
}

/// 单次跟唱或 A–B 扒唱的采集快照（包含音高帧、对应干声文件、歌曲起点偏移与录制倍速）
public struct RecordedTakeSnapshot: Sendable {
    public let frames: [PitchFrame]
    public let audioURL: URL?
    public let startTimeSec: Double
    public let playbackRate: Double

    public init(frames: [PitchFrame], audioURL: URL?, startTimeSec: Double, playbackRate: Double) {
        self.frames = frames
        self.audioURL = audioURL
        self.startTimeSec = startTimeSec
        self.playbackRate = playbackRate
    }
}

/// 统一低延迟音频引擎（v1.3 加固版）：
/// 1. 自由练声仪模式：10ms 实时 MPM 音高识别 + 写入系统临时缓存供“当次即时回放”（不永久保存，清空/新录/退出即物理删除）；
/// 2. KTV 跟唱模式：修复外放路由到听筒导致声音太小的问题、修复调度时钟过期偶发卡住进度条的问题；
///    支持独立背景音乐开关 + 原唱引导开关 + 升降调 + 语速 + 暂停/继续。
@MainActor
@Observable
public final class AudioEngineManager {
    // MARK: - Published UI State
    public var isRunning: Bool = false {
        didSet { updateScreenAwake() }
    }
    public var isPlayingSong: Bool = false
    public var isPaused: Bool = false {
        didSet { updateScreenAwake() }
    }
    public var currentTime: Double = 0.0
    public var songDuration: Double = 0.0

    public var currentPitchFrame: PitchFrame = PitchFrame(
        time: 0, frequency: 0, midi: 0, confidence: 0, rmsDb: -90, isVoiced: false
    )
    public var livePitchHistory: [PitchFrame] = []

    // 练声仪当次临时录音回放状态（绝不永久保存，v1.8 支持暂停、继续与竖线拖动定位）
    public var hasLiveRecording: Bool = false
    public var isPlayingLiveRecording: Bool = false {
        didSet { updateScreenAwake() }
    }
    public var livePlaybackTime: Double?
    public var liveRecordingDuration: Double = 0.0

    // KTV 调音台参数（默认开启外放防串音，插耳机自动切高保真耳机模式）
    public var routingMode: AudioRoutingMode = .speakerAEC
    public var isAccompanimentEnabled: Bool = true {
        didSet { updateVolumes() }
    }
    public var isGuideVocalEnabled: Bool = false {
        didSet { updateVolumes() }
    }
    public var guideVocalVolume: Float = 0.65 {
        didSet { updateVolumes() }
    }
    public var accompanimentVolume: Float = 1.0 {
        didSet { updateVolumes() }
    }
    public var pitchShiftSemitones: Float = 0.0 {
        didSet { updateTimePitchNodes() }
    }
    public var playbackRate: Float = 1.0 {
        didSet { updateTimePitchNodes() }
    }
    // v2.0 扒唱 A–B 区间循环状态
    public var isABLoopEnabled: Bool = false
    public var loopPointA: Double = 0.0
    public var loopPointB: Double = 0.0
    public var loopIterationCount: Int = 1
    public var lastErrorMessage: String?

    // MARK: - Private Audio Graph（每次启动按最新路由重建，彻底杜绝蓝牙/有线耳机切换残留格式触发 -10868）
    @ObservationIgnored private var engine = AVAudioEngine()
    @ObservationIgnored private var accompanimentPlayer = AVAudioPlayerNode()
    @ObservationIgnored private var vocalGuidePlayer = AVAudioPlayerNode()
    @ObservationIgnored private var accompanimentTimePitch = AVAudioUnitTimePitch()
    @ObservationIgnored private var vocalTimePitch = AVAudioUnitTimePitch()
    @ObservationIgnored private var playbackMixer = AVAudioMixerNode()
    @ObservationIgnored private var hasInputTap = false
    @ObservationIgnored private var hasSpeakerTap = false
    @ObservationIgnored private var routeChangeObserver: NSObjectProtocol?
    @ObservationIgnored private var engineConfigObserver: NSObjectProtocol?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var routeRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var isConfiguringSession = false
    @ObservationIgnored private var activeAccompanimentURL: URL?
    @ObservationIgnored private var activeVocalGuideURL: URL?

    @ObservationIgnored private var accompanimentFile: AVAudioFile?
    @ObservationIgnored private var vocalGuideFile: AVAudioFile?
    @ObservationIgnored private var tempReviewWriter: TimelineWavAudioWriter?
    @ObservationIgnored private let pauseFlag = AtomicPauseFlag()
    @ObservationIgnored private let songClock = AtomicSongClock()
    @ObservationIgnored private let speakerLevelMonitor = AtomicSpeakerLevel()

    // 练声仪临时回放播放器（仅存 tmp 目录，退出或新录自动物理删除）
    private var liveTempRecordingURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vps_live_tuner_session.wav")
    }
    private var livePlaybackPlayer: AVAudioPlayer?
    private var livePlaybackTimer: Timer?

    private var pitchTracker = RealtimePitchTracker(frameSize: 2048)
    private var lastFrameTimestamp: Double = -1.0
    private var ringBuffer: [Float] = []
    private var ringHead: Int = 0
    private let hopSize: Int = 512
    private var totalCapturedSamples: Int64 = 0
    private var recordedFrames: [PitchFrame] = []
    private var progressTimer: Timer?
    private var playbackWallStart: Date?
    private var seekOffsetSec: Double = 0.0
    private var pausedAccumulatedSec: Double = 0.0
    private var pauseBeganDate: Date?
    private var onPitchFrameCallback: ((PitchFrame) -> Void)?

    // v2.4.2 扒唱 A–B 分遍双缓冲录音与最新完整遍快照（循环回跳 A 点不丢上一遍完整成绩与干声）
    @ObservationIgnored private var primaryReviewAudioURL: URL?
    @ObservationIgnored private var altReviewAudioURL: URL?
    @ObservationIgnored private var activeAudioSlot: Int = 0
    @ObservationIgnored private var currentTakeStartTime: Double = 0.0
    @ObservationIgnored private var currentTakePlaybackRate: Double = 1.0
    @ObservationIgnored private var lastCompletedABFrames: [PitchFrame] = []
    @ObservationIgnored private var lastCompletedABAudioURL: URL?
    @ObservationIgnored private var lastCompletedABStartTime: Double = 0.0
    @ObservationIgnored private var lastCompletedABRate: Double = 1.0

    private var activeTakeAudioURL: URL? {
        activeAudioSlot == 0 ? primaryReviewAudioURL : altReviewAudioURL
    }

    public func currentRecordedFramesSnapshot() -> [PitchFrame] {
        recordedFrames
    }

    public init() {
        refreshAutoRoutingMode()
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let rawReason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) ?? .unknown
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleAudioRouteChange(reason: reason)
            }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let typeVal = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            let optVal = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleAudioInterruption(typeRaw: typeVal, optionsRaw: optVal)
            }
        }
    }

    deinit {
        if let obs = routeChangeObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = engineConfigObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = interruptionObserver { NotificationCenter.default.removeObserver(obs) }
    }

    private func handleAudioRouteChange(reason: AVAudioSession.RouteChangeReason) {
        refreshAutoRoutingMode()
        refreshDynamicMicGate()
        guard isRunning, !isConfiguringSession else { return }
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .override, .wakeFromSleep, .noSuitableRouteForCategory, .routeConfigurationChange:
            scheduleRouteRecovery()
        default:
            if !engine.isRunning {
                scheduleRouteRecovery()
            }
        }
    }

    private func handleAudioInterruption(typeRaw: UInt, optionsRaw: UInt) {
        guard let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            if isPlayingSong && !isPaused {
                pauseSingAlong()
            }
        case .ended:
            let opts = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            if isRunning && opts.contains(.shouldResume) {
                if isPlayingSong && isPaused {
                    resumeSingAlong()
                }
                scheduleRouteRecovery()
            }
        @unknown default:
            break
        }
    }

    private func scheduleRouteRecovery() {
        routeRecoveryTask?.cancel()
        routeRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let self, !Task.isCancelled, self.isRunning else { return }
            self.recoverActiveSessionAfterRouteChange()
        }
    }

    /// 演唱/练声期间热插拔有线/蓝牙耳机时，无感重建 AVAudioEngine 并从当前毫秒续播续录（不断音、不丢进度与干声）
    private func recoverActiveSessionAfterRouteChange() {
        guard isRunning, !isConfiguringSession else { return }
        if isPlayingSong {
            guard let accURL = activeAccompanimentURL else { return }
            let resumeTime = max(0.0, min(max(0.0, songDuration - 0.15), currentTime))
            let wasPaused = isPaused

            pauseFlag.set(true)
            isConfiguringSession = true
            defer { isConfiguringSession = false }

            do {
                let accFile = try AVAudioFile(forReading: accURL)
                self.accompanimentFile = accFile
                if let vURL = activeVocalGuideURL, FileManager.default.fileExists(atPath: vURL.path) {
                    self.vocalGuideFile = try AVAudioFile(forReading: vURL)
                } else {
                    self.vocalGuideFile = nil
                }

                let existingWriter = tempReviewWriter
                do {
                    try bootSingAlongGraph(
                        accFile: accFile,
                        vocalFile: vocalGuideFile,
                        tempRecordingURL: activeTakeAudioURL,
                        reuseWriter: existingWriter,
                        sessionOptions: [.allowBluetoothA2DP, .defaultToSpeaker]
                    )
                } catch {
                    do {
                        try bootSingAlongGraph(
                            accFile: accFile,
                            vocalFile: vocalGuideFile,
                            tempRecordingURL: activeTakeAudioURL,
                            reuseWriter: existingWriter,
                            sessionOptions: [.allowBluetooth, .defaultToSpeaker]
                        )
                    } catch {
                        try bootSingAlongGraph(
                            accFile: accFile,
                            vocalFile: vocalGuideFile,
                            tempRecordingURL: activeTakeAudioURL,
                            reuseWriter: existingWriter,
                            sessionOptions: [.defaultToSpeaker]
                        )
                    }
                }

                accompanimentPlayer.stop()
                vocalGuidePlayer.stop()
                let accRate = accFile.processingFormat.sampleRate
                let accStartFrame = AVAudioFramePosition(max(0.0, resumeTime * accRate))
                if accStartFrame < accFile.length {
                    let accRem = max(1, accFile.length - accStartFrame)
                    accompanimentPlayer.scheduleSegment(accFile, startingFrame: accStartFrame, frameCount: AVAudioFrameCount(accRem), at: nil, completionHandler: nil)
                }
                if let vFile = vocalGuideFile {
                    let vRate = vFile.processingFormat.sampleRate
                    let vStartFrame = AVAudioFramePosition(max(0.0, resumeTime * vRate))
                    if vStartFrame < vFile.length {
                        let vRem = max(1, vFile.length - vStartFrame)
                        vocalGuidePlayer.scheduleSegment(vFile, startingFrame: vStartFrame, frameCount: AVAudioFrameCount(vRem), at: nil, completionHandler: nil)
                    }
                }

                seekOffsetSec = resumeTime
                currentTime = resumeTime
                playbackWallStart = Date()
                pausedAccumulatedSec = 0
                pauseBeganDate = wasPaused ? Date() : nil
                pitchTracker.resetState()
                ringBuffer.removeAll(keepingCapacity: true)
                ringHead = 0
                lastFrameTimestamp = resumeTime - 0.01

                if !wasPaused {
                    accompanimentPlayer.play()
                    if vocalGuideFile != nil {
                        vocalGuidePlayer.play()
                    }
                    let sessionLatency = AVAudioSession.sharedInstance().inputLatency
                        + AVAudioSession.sharedInstance().outputLatency
                    songClock.anchorAfterSeekOrResume(
                        songTime: resumeTime,
                        takeStart: currentTakeStartTime,
                        rate: currentTakePlaybackRate,
                        ioLatency: sessionLatency
                    )
                    pauseFlag.set(false)
                }
                lastErrorMessage = nil
            } catch {
                lastErrorMessage = "音频路由切换恢复失败：\(error.localizedDescription)"
            }
        } else {
            // 练声仪模式热切换耳机：保留已有音高曲线与临时录音，重建引擎继续收音
            pauseFlag.set(true)
            isConfiguringSession = true
            defer { isConfiguringSession = false }

            let existingWriter = tempReviewWriter
            do {
                do {
                    try bootLiveTunerGraph(reuseWriter: existingWriter, sessionOptions: [.allowBluetoothA2DP, .defaultToSpeaker])
                } catch {
                    do {
                        try bootLiveTunerGraph(reuseWriter: existingWriter, sessionOptions: [.allowBluetooth, .defaultToSpeaker])
                    } catch {
                        try bootLiveTunerGraph(reuseWriter: existingWriter, sessionOptions: [.defaultToSpeaker])
                    }
                }
                pitchTracker.resetState()
                ringBuffer.removeAll(keepingCapacity: true)
                ringHead = 0
                pauseFlag.set(false)
                lastErrorMessage = nil
            } catch {
                lastErrorMessage = "耳机切换恢复收音失败：\(error.localizedDescription)"
            }
        }
    }

    private func updateScreenAwake() {
        let shouldKeepAwake = (isRunning && !isPaused) || isPlayingLiveRecording
        ScreenAwakeKeeper.setActive(shouldKeepAwake, reason: "audio_engine")
    }

    /// 每次启动音频前构建全新 AVAudioEngine 与节点（必须在 AVAudioSession 激活后调用，彻底避免蓝牙/有线耳机切换导致 -10868）
    private func rebuildFreshEngine(attachPlaybackNodes: Bool) {
        if hasInputTap {
            engine.inputNode.removeTap(onBus: 0)
            hasInputTap = false
        }
        if hasSpeakerTap {
            playbackMixer.removeTap(onBus: 0)
            hasSpeakerTap = false
        }
        if engine.isRunning {
            engine.stop()
        }

        if let obs = engineConfigObserver {
            NotificationCenter.default.removeObserver(obs)
            engineConfigObserver = nil
        }
        engine = AVAudioEngine()
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isConfiguringSession else { return }
                self.scheduleRouteRecovery()
            }
        }
        accompanimentPlayer = AVAudioPlayerNode()
        vocalGuidePlayer = AVAudioPlayerNode()
        accompanimentTimePitch = AVAudioUnitTimePitch()
        vocalTimePitch = AVAudioUnitTimePitch()
        playbackMixer = AVAudioMixerNode()

        if attachPlaybackNodes {
            engine.attach(accompanimentPlayer)
            engine.attach(vocalGuidePlayer)
            engine.attach(accompanimentTimePitch)
            engine.attach(vocalTimePitch)
            engine.attach(playbackMixer)
        }
    }

    public func updateVolumes() {
        accompanimentPlayer.volume = isAccompanimentEnabled ? accompanimentVolume : 0.0
        vocalGuidePlayer.volume = isGuideVocalEnabled ? guideVocalVolume : 0.0
        playbackMixer.outputVolume = 1.0
        refreshDynamicMicGate()
    }

    /// 按当前外放输出音量动态调整收音门限：
    /// - 耳机模式：超灵敏 -56 dB + 0.42 清晰度，极轻高音/假声丝滑捕捉；
    /// - 外放防串音模式：2 帧音高锁定拦截乱跳串音 + 柔和门限 + C4–C6 轻声高音专项放行！
    private func refreshDynamicMicGate() {
        guard isPlayingSong else { return }
        if routingMode == .headphoneMeasurement {
            pitchTracker = RealtimePitchTracker(
                frameSize: 2048,
                minFrequency: 60.0,
                maxFrequency: 1180.0,
                clarityThreshold: 0.42,
                rmsDbThreshold: -56.0,
                requireStableOnset: false
            )
        } else {
            let outVol: Float = max(
                isAccompanimentEnabled ? accompanimentVolume : 0.0,
                isGuideVocalEnabled ? guideVocalVolume : 0.0
            )
            // 配合 2 帧音高锁定防乱跳，默认门限 -42..-35 dB；仅当用户主动开启「外放轻声/气声友好门限」扩展时再放宽 10 dB
            let softOffset: Double = AIExtensionSettings.shared.enableSoftVoiceSpeakerGate ? -10.0 : 0.0
            let baseGate = -42.0 + Double(outVol) * 7.0 + softOffset
            pitchTracker = RealtimePitchTracker(
                frameSize: 2048,
                minFrequency: 90.0,
                maxFrequency: 1180.0,
                clarityThreshold: AIExtensionSettings.shared.enableSoftVoiceSpeakerGate ? 0.44 : 0.52,
                rmsDbThreshold: baseGate,
                requireStableOnset: !AIExtensionSettings.shared.enableSoftVoiceSpeakerGate
            )
        }
    }

    private func updateTimePitchNodes() {
        let cents = pitchShiftSemitones * 100.0
        accompanimentTimePitch.pitch = cents
        vocalTimePitch.pitch = cents
        let safeRate = max(0.5, min(1.5, playbackRate))
        accompanimentTimePitch.rate = safeRate
        vocalTimePitch.rate = safeRate
        // 原调 1.0x 时直通旁路 TimePitch，消除约 120ms 缓冲延迟并保持零音质损耗！
        let isIdentity = abs(pitchShiftSemitones) < 0.01 && abs(safeRate - 1.0) < 0.01
        accompanimentTimePitch.bypass = isIdentity
        vocalTimePitch.bypass = isIdentity
    }

    public func setABLoop(a: Double, b: Double, enabled: Bool) {
        let dur = max(1.0, songDuration > 0 ? songDuration : max(b, 8.0))
        let clampedA = max(0.0, min(dur - 0.8, a))
        let clampedB = max(clampedA + 0.8, min(dur, b))
        let changed = abs(loopPointA - clampedA) > 0.15 || abs(loopPointB - clampedB) > 0.15 || isABLoopEnabled != enabled
        loopPointA = clampedA
        loopPointB = clampedB
        isABLoopEnabled = enabled
        if changed {
            loopIterationCount = 1
            lastCompletedABFrames.removeAll(keepingCapacity: true)
            lastCompletedABAudioURL = nil
        }
    }

    public func clearABLoop() {
        isABLoopEnabled = false
        loopIterationCount = 1
        lastCompletedABFrames.removeAll(keepingCapacity: true)
        lastCompletedABAudioURL = nil
    }

    /// 自动检测当前是否连接了有线/蓝牙耳机（无耳机外放时自动建议启用硬件 AEC 防串音，避免录到手机伴奏误算分）
    public func refreshAutoRoutingMode() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let hasHeadphones = outputs.contains { out in
            out.portType == .headphones || out.portType == .bluetoothA2DP ||
            out.portType == .bluetoothHFP || out.portType == .bluetoothLE ||
            out.portType == .usbAudio
        }
        routingMode = hasHeadphones ? .headphoneMeasurement : .speakerAEC
    }

    /// 配置 iOS AVAudioSession（v2.0.6 蓝牙耳机 -10868 根治版）：
    /// - 主方案优先 .allowBluetoothA2DP + .defaultToSpeaker：蓝牙走 44.1/48kHz 立体声高保真 A2DP + 本机麦收高音；
    /// - 绝不强锁采样率（蓝牙 A2DP 常见 44.1kHz，强锁 48kHz 易与硬件冲突），并在激活后才新建 AVAudioEngine！
    private func configureAudioSession(
        forPlayback: Bool,
        sessionOptions: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP, .defaultToSpeaker]
    ) throws {
        let session = AVAudioSession.sharedInstance()

        try session.setCategory(.playAndRecord, mode: .default, options: sessionOptions)
        try? session.setPreferredIOBufferDuration(0.0116)
        try session.setActive(true)

        // 每次启音前自动同步当前真实路由（插/戴耳机立刻切耳机超灵敏模式，拔掉立刻切外放防串音）
        refreshAutoRoutingMode()

        let outVol: Float = forPlayback
            ? max(isAccompanimentEnabled ? accompanimentVolume : 0.0, isGuideVocalEnabled ? guideVocalVolume : 0.0)
            : 0.0
        let isSpeakerPlay = forPlayback && routingMode == .speakerAEC
        let softGateOn = isSpeakerPlay && AIExtensionSettings.shared.enableSoftVoiceSpeakerGate
        let micGate: Double = isSpeakerPlay ? (-42.0 + Double(outVol) * 7.0 + (softGateOn ? -10.0 : 0.0)) : -56.0
        let clarity: Double = isSpeakerPlay ? (softGateOn ? 0.44 : 0.52) : 0.42
        let minFreq: Double = isSpeakerPlay ? 90.0 : 60.0

        pitchTracker = RealtimePitchTracker(
            frameSize: 2048,
            minFrequency: minFreq,
            maxFrequency: 1180.0,
            clarityThreshold: clarity,
            rmsDbThreshold: micGate,
            requireStableOnset: isSpeakerPlay && !softGateOn
        )
    }

    public func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private func bootLiveTunerGraph(
        reuseWriter: TimelineWavAudioWriter? = nil,
        sessionOptions: AVAudioSession.CategoryOptions
    ) throws {
        try configureAudioSession(forPlayback: false, sessionOptions: sessionOptions)
        rebuildFreshEngine(attachPlaybackNodes: false)
        installMicrophoneTap(tempRecordingURL: liveTempRecordingURL, reuseWriter: reuseWriter)
        engine.prepare()
        try engine.start()
    }

    // MARK: - 1. 自由练声仪模式（支持当次临时录音即时回放，清空/重录/退出即删）
    public func startLiveTuner() async {
        stopLiveRecordingPlayback()
        stop()
        guard await requestMicrophonePermission() else {
            lastErrorMessage = "请在系统设置中允许访问麦克风以识别音高。"
            return
        }

        do {
            lastFrameTimestamp = -1.0
            ringBuffer.removeAll(keepingCapacity: true)
            ringHead = 0
            livePitchHistory.removeAll(keepingCapacity: true)
            recordedFrames.removeAll(keepingCapacity: true)
            totalCapturedSamples = 0
            hasLiveRecording = false
            livePlaybackTime = nil
            liveRecordingDuration = 0.0
            songClock.configureLiveTuner()
            pauseFlag.set(false)

            isConfiguringSession = true
            defer { isConfiguringSession = false }
            do {
                try bootLiveTunerGraph(sessionOptions: [.allowBluetoothA2DP, .defaultToSpeaker])
            } catch {
                // 部分蓝牙耳机若不支持 A2DP+录音混用，自动降级为通用蓝牙/扬声器兜底，绝不报错卡死
                do {
                    try bootLiveTunerGraph(sessionOptions: [.allowBluetooth, .defaultToSpeaker])
                } catch {
                    try bootLiveTunerGraph(sessionOptions: [.defaultToSpeaker])
                }
            }
            pitchTracker.resetState()
            isRunning = true
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "启动音频引擎失败：\(error.localizedDescription)"
            stop()
        }
    }

    /// 回放/暂停练声仪本次临时录音（同步驱动曲线黄色播放头竖线）
    public func toggleLiveRecordingPlayback() {
        if isPlayingLiveRecording {
            pauseLiveRecordingPlayback()
            return
        }
        let startT: Double
        if let cur = livePlaybackTime, liveRecordingDuration > 0.2, cur < liveRecordingDuration - 0.15 {
            startT = max(0, cur)
        } else {
            startT = 0.0
        }
        startLiveRecordingPlayback(from: startT)
    }

    public func startLiveRecordingPlayback(from targetSeconds: Double) {
        guard !isRunning, FileManager.default.fileExists(atPath: liveTempRecordingURL.path) else {
            hasLiveRecording = false
            return
        }

        do {
            if livePlaybackPlayer == nil {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setActive(true)
                let player = try AVAudioPlayer(contentsOf: liveTempRecordingURL)
                player.volume = 1.0
                player.prepareToPlay()
                livePlaybackPlayer = player
                liveRecordingDuration = max(player.duration, livePitchHistory.last?.time ?? 0)
            }
            guard let player = livePlaybackPlayer else { return }
            let clamped = max(0.0, min(max(0.0, player.duration - 0.05), targetSeconds))
            player.currentTime = clamped
            guard player.play() else { return }

            isPlayingLiveRecording = true
            livePlaybackTime = clamped

            livePlaybackTimer?.invalidate()
            livePlaybackTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let p = self.livePlaybackPlayer else { return }
                    if !p.isPlaying {
                        if (self.livePlaybackTime ?? 0) >= max(0, p.duration - 0.25) {
                            self.livePlaybackTime = p.duration
                        }
                        self.pauseLiveRecordingPlayback()
                    } else {
                        self.livePlaybackTime = p.currentTime
                    }
                }
            }
        } catch {
            lastErrorMessage = "回放失败：\(error.localizedDescription)"
            stopLiveRecordingPlayback()
        }
    }

    public func pauseLiveRecordingPlayback() {
        livePlaybackTimer?.invalidate()
        livePlaybackTimer = nil
        livePlaybackPlayer?.pause()
        isPlayingLiveRecording = false
    }

    /// 练声仪拖动竖线/进度条松手后一次性精准定位（避免拖动过程中反复 seek 导致卡顿）
    public func seekLiveRecording(to targetSeconds: Double, resume: Bool) {
        let maxDur = max(liveRecordingDuration, livePitchHistory.last?.time ?? 0.0)
        let clamped = max(0.0, min(max(0.0, maxDur), targetSeconds))
        livePlaybackTime = clamped
        if resume {
            startLiveRecordingPlayback(from: clamped)
        } else {
            livePlaybackPlayer?.currentTime = max(0.0, min(max(0.0, (livePlaybackPlayer?.duration ?? maxDur) - 0.05), clamped))
        }
    }

    public func stopLiveRecordingPlayback() {
        livePlaybackTimer?.invalidate()
        livePlaybackTimer = nil
        livePlaybackPlayer?.stop()
        livePlaybackPlayer = nil
        isPlayingLiveRecording = false
        livePlaybackTime = hasLiveRecording ? 0.0 : nil
    }

    public func deleteLiveTempRecording() {
        stopLiveRecordingPlayback()
        try? FileManager.default.removeItem(at: liveTempRecordingURL)
        hasLiveRecording = false
        liveRecordingDuration = 0.0
        livePlaybackTime = nil
    }

    private func bootSingAlongGraph(
        accFile: AVAudioFile,
        vocalFile: AVAudioFile?,
        tempRecordingURL: URL?,
        reuseWriter: TimelineWavAudioWriter? = nil,
        sessionOptions: AVAudioSession.CategoryOptions
    ) throws {
        try configureAudioSession(forPlayback: true, sessionOptions: sessionOptions)
        rebuildFreshEngine(attachPlaybackNodes: true)

        let accFmt = accFile.processingFormat
        engine.connect(accompanimentPlayer, to: accompanimentTimePitch, format: accFmt)
        engine.connect(accompanimentTimePitch, to: playbackMixer, format: accFmt)
        if let vFile = vocalFile {
            let vFmt = vFile.processingFormat
            engine.connect(vocalGuidePlayer, to: vocalTimePitch, format: vFmt)
            engine.connect(vocalTimePitch, to: playbackMixer, format: vFmt)
        }
        // playbackMixer -> mainMixerNode 使用 nil，让系统自动适配蓝牙 A2DP (44.1/48kHz) 或有线耳机/外放采样率
        engine.connect(playbackMixer, to: engine.mainMixerNode, format: nil)
        playbackMixer.outputVolume = 1.0
        engine.mainMixerNode.outputVolume = 1.0

        installMicrophoneTap(tempRecordingURL: tempRecordingURL, reuseWriter: reuseWriter)
        updateVolumes()
        updateTimePitchNodes()

        engine.prepare()
        // 仅外放模式在 prepare() 后挂载混音电平追踪；蓝牙/有线耳机模式跳过，彻底杜绝 -10868！
        if routingMode == .speakerAEC {
            installSpeakerOutputMonitorTap()
        } else {
            speakerLevelMonitor.reset()
        }
        try engine.start()
    }

    // MARK: - 2. KTV 跟唱模式（v2.0.6 蓝牙耳机 -10868 根治 + 3级路由容错 + v2.4.2 任意起点/A-B起点开唱）
    public func startSingAlong(
        accompanimentURL: URL,
        vocalGuideURL: URL?,
        tempRecordingURL: URL?,
        initialStartTime: Double = 0.0,
        onFrame: ((PitchFrame) -> Void)? = nil
    ) async {
        stopLiveRecordingPlayback()
        stop()
        guard await requestMicrophonePermission() else {
            lastErrorMessage = "请在系统设置中允许访问麦克风以进行 K 歌打分。"
            return
        }

        do {
            let accFile = try AVAudioFile(forReading: accompanimentURL)
            self.activeAccompanimentURL = accompanimentURL
            self.activeVocalGuideURL = vocalGuideURL
            self.accompanimentFile = accFile
            self.songDuration = Double(accFile.length) / accFile.processingFormat.sampleRate

            if let vURL = vocalGuideURL, FileManager.default.fileExists(atPath: vURL.path) {
                self.vocalGuideFile = try AVAudioFile(forReading: vURL)
            } else {
                self.vocalGuideFile = nil
            }

            let clampedStart = max(0.0, min(max(0.0, songDuration - 0.25), initialStartTime))
            lastFrameTimestamp = clampedStart - 0.01
            ringBuffer.removeAll(keepingCapacity: true)
            ringHead = 0
            livePitchHistory.removeAll(keepingCapacity: true)
            recordedFrames.removeAll(keepingCapacity: true)
            lastCompletedABFrames.removeAll(keepingCapacity: true)
            lastCompletedABAudioURL = nil
            primaryReviewAudioURL = tempRecordingURL
            altReviewAudioURL = tempRecordingURL.map { u in
                u.deletingPathExtension().appendingPathExtension("alt.wav")
            }
            if let alt = altReviewAudioURL { try? FileManager.default.removeItem(at: alt) }
            activeAudioSlot = 0
            currentTakeStartTime = clampedStart
            currentTakePlaybackRate = Double(playbackRate)

            totalCapturedSamples = 0
            loopIterationCount = 1
            currentTime = clampedStart
            seekOffsetSec = clampedStart
            pausedAccumulatedSec = 0
            pauseBeganDate = nil
            isPaused = false
            // 启动音轨前先暂停麦写入，待伴奏真正起播并锚定时间轴后再放开，消除启动延迟错位
            pauseFlag.set(true)
            onPitchFrameCallback = onFrame

            // 第 1 优先级：高保真立体声蓝牙 A2DP + 本机麦；若极少数蓝牙固件报 -10868 则自动无缝降级重试！
            isConfiguringSession = true
            defer { isConfiguringSession = false }
            do {
                try bootSingAlongGraph(
                    accFile: accFile,
                    vocalFile: vocalGuideFile,
                    tempRecordingURL: tempRecordingURL,
                    sessionOptions: [.allowBluetoothA2DP, .defaultToSpeaker]
                )
            } catch {
                do {
                    try bootSingAlongGraph(
                        accFile: accFile,
                        vocalFile: vocalGuideFile,
                        tempRecordingURL: tempRecordingURL,
                        sessionOptions: [.allowBluetooth, .defaultToSpeaker]
                    )
                } catch {
                    try bootSingAlongGraph(
                        accFile: accFile,
                        vocalFile: vocalGuideFile,
                        tempRecordingURL: tempRecordingURL,
                        sessionOptions: [.defaultToSpeaker]
                    )
                }
            }
            pitchTracker.resetState()

            accompanimentPlayer.stop()
            vocalGuidePlayer.stop()
            if clampedStart > 0.05 {
                let accRate = accFile.processingFormat.sampleRate
                let accStartFrame = AVAudioFramePosition(clampedStart * accRate)
                let accRem = max(1, accFile.length - accStartFrame)
                accompanimentPlayer.scheduleSegment(accFile, startingFrame: accStartFrame, frameCount: AVAudioFrameCount(accRem), at: nil, completionHandler: nil)
                if let vFile = vocalGuideFile {
                    let vRate = vFile.processingFormat.sampleRate
                    let vStartFrame = AVAudioFramePosition(clampedStart * vRate)
                    let vRem = max(1, vFile.length - vStartFrame)
                    if vStartFrame < vFile.length {
                        vocalGuidePlayer.scheduleSegment(vFile, startingFrame: vStartFrame, frameCount: AVAudioFrameCount(vRem), at: nil, completionHandler: nil)
                    }
                }
            } else {
                accompanimentPlayer.scheduleFile(accFile, at: nil, completionHandler: nil)
                if let vFile = vocalGuideFile {
                    vocalGuidePlayer.scheduleFile(vFile, at: nil, completionHandler: nil)
                }
            }

            // 直接安全起播，不再使用易在 Apple Silicon 过期的裸 mach_absolute_time 偏移
            accompanimentPlayer.play()
            if vocalGuideFile != nil {
                vocalGuidePlayer.play()
            }

            let sessionLatency = AVAudioSession.sharedInstance().inputLatency
                + AVAudioSession.sharedInstance().outputLatency
            songClock.configureSingAlong(
                songTime: clampedStart,
                takeStart: currentTakeStartTime,
                rate: currentTakePlaybackRate,
                ioLatency: sessionLatency
            )
            pauseFlag.set(false)

            playbackWallStart = Date()
            isRunning = true
            isPlayingSong = true
            lastErrorMessage = nil
            startProgressTimer()
        } catch {
            lastErrorMessage = "启动 K 歌跟唱失败：\(error.localizedDescription)"
            stop()
        }
    }

    public func pauseSingAlong() {
        guard isPlayingSong && !isPaused else { return }
        isPaused = true
        pauseFlag.set(true)
        pauseBeganDate = Date()
        accompanimentPlayer.pause()
        vocalGuidePlayer.pause()
    }

    public func resumeSingAlong() {
        guard isPlayingSong && isPaused else { return }
        if let began = pauseBeganDate {
            pausedAccumulatedSec += Date().timeIntervalSince(began)
            pauseBeganDate = nil
        }
        isPaused = false
        accompanimentPlayer.play()
        if vocalGuideFile != nil {
            vocalGuidePlayer.play()
        }
        let sessionLatency = AVAudioSession.sharedInstance().inputLatency
            + AVAudioSession.sharedInstance().outputLatency
        songClock.anchorAfterSeekOrResume(
            songTime: currentTime,
            takeStart: currentTakeStartTime,
            rate: currentTakePlaybackRate,
            ioLatency: sessionLatency
        )
        pauseFlag.set(false)
    }

    /// KTV 跟唱实时拖动进度条 / 快进快退 (±10s) / 音高卷帘横滑跳转：
    /// 双轨与干声 WAV 写入游标严格同步（快进自动补零静音，回退自动截断覆写），彻底杜绝复盘人声与原唱错位！
    public func seekSingAlong(to targetSeconds: Double, resetAudioTake: Bool = false) {
        guard isPlayingSong, let accFile = accompanimentFile else {
            currentTime = max(0, min(songDuration > 0 ? songDuration : max(targetSeconds, 1.0), targetSeconds))
            return
        }
        let prevTime = currentTime
        let clamped = max(0.0, min(max(0.0, songDuration - 0.1), targetSeconds))
        let wasPaused = isPaused

        pauseFlag.set(true)
        accompanimentPlayer.stop()
        vocalGuidePlayer.stop()

        if resetAudioTake, let writer = tempReviewWriter, let curURL = activeTakeAudioURL {
            writer.rotate(to: curURL)
            currentTakeStartTime = clamped
            currentTakePlaybackRate = Double(playbackRate)
        } else if let writer = tempReviewWriter {
            let safeRate = max(0.5, currentTakePlaybackRate)
            if clamped < currentTakeStartTime {
                // 回退到起唱点之前：全部旧帧都将被裁掉，直接把起唱点前移并清空重写
                currentTakeStartTime = clamped
                writer.truncate(toSample: 0)
            } else {
                let targetSample = Int64(max(0.0, ((clamped - currentTakeStartTime) / safeRate) * writer.targetSampleRate).rounded())
                if clamped < prevTime {
                    // 回退 (-10s / 往前拖)：截断旧尾段，新唱从该秒干净覆写
                    writer.truncate(toSample: targetSample)
                } else {
                    // 快进 (+10s / 往后拖)：跳过区间自动填充静音，后续演唱与原唱毫秒级严格对齐
                    writer.seekOrZeroFill(toSample: targetSample)
                }
            }
        }

        let accRate = accFile.processingFormat.sampleRate
        let accStartFrame = AVAudioFramePosition(max(0.0, clamped * accRate))
        let accRemaining = max(1, accFile.length - accStartFrame)
        if accStartFrame < accFile.length {
            accompanimentPlayer.scheduleSegment(
                accFile,
                startingFrame: accStartFrame,
                frameCount: AVAudioFrameCount(accRemaining),
                at: nil,
                completionHandler: nil
            )
        }

        if let vFile = vocalGuideFile {
            let vRate = vFile.processingFormat.sampleRate
            let vStartFrame = AVAudioFramePosition(max(0.0, clamped * vRate))
            let vRemaining = max(1, vFile.length - vStartFrame)
            if vStartFrame < vFile.length {
                vocalGuidePlayer.scheduleSegment(
                    vFile,
                    startingFrame: vStartFrame,
                    frameCount: AVAudioFrameCount(vRemaining),
                    at: nil,
                    completionHandler: nil
                )
            }
        }

        seekOffsetSec = clamped
        currentTime = clamped
        playbackWallStart = Date()
        pausedAccumulatedSec = 0
        pauseBeganDate = wasPaused ? Date() : nil

        pitchTracker.resetState()
        ringBuffer.removeAll(keepingCapacity: true)
        ringHead = 0
        lastFrameTimestamp = clamped - 0.01

        if clamped < prevTime {
            livePitchHistory.removeAll { $0.time > clamped }
            recordedFrames.removeAll { $0.time > clamped }
        }

        let sessionLatency = AVAudioSession.sharedInstance().inputLatency
            + AVAudioSession.sharedInstance().outputLatency
        songClock.anchorAfterSeekOrResume(
            songTime: clamped,
            takeStart: currentTakeStartTime,
            rate: currentTakePlaybackRate,
            ioLatency: sessionLatency
        )

        if !wasPaused {
            accompanimentPlayer.play()
            if vocalGuideFile != nil {
                vocalGuidePlayer.play()
            }
            pauseFlag.set(false)
        }
    }

    @discardableResult
    public func stop() -> [PitchFrame] {
        let wasLiveTuner = isRunning && !isPlayingSong
        routeRecoveryTask?.cancel()
        routeRecoveryTask = nil
        progressTimer?.invalidate()
        progressTimer = nil
        activeAccompanimentURL = nil
        activeVocalGuideURL = nil

        if hasInputTap {
            engine.inputNode.removeTap(onBus: 0)
            hasInputTap = false
        }
        if hasSpeakerTap {
            playbackMixer.removeTap(onBus: 0)
            hasSpeakerTap = false
        }
        speakerLevelMonitor.reset()
        if accompanimentPlayer.engine != nil {
            accompanimentPlayer.stop()
        }
        if vocalGuidePlayer.engine != nil {
            vocalGuidePlayer.stop()
        }
        if engine.isRunning {
            engine.stop()
        }

        tempReviewWriter?.close()
        tempReviewWriter = nil
        isRunning = false
        isPlayingSong = false
        isPaused = false
        pauseFlag.set(false)
        playbackWallStart = nil
        pauseBeganDate = nil
        onPitchFrameCallback = nil

        if wasLiveTuner {
            let exists = FileManager.default.fileExists(atPath: liveTempRecordingURL.path) && !livePitchHistory.isEmpty
            hasLiveRecording = exists
            if exists {
                if let p = try? AVAudioPlayer(contentsOf: liveTempRecordingURL) {
                    liveRecordingDuration = max(p.duration, livePitchHistory.last?.time ?? 0)
                } else {
                    liveRecordingDuration = livePitchHistory.last?.time ?? 0
                }
                livePlaybackTime = 0.0
            } else {
                liveRecordingDuration = 0.0
                livePlaybackTime = nil
            }
        }

        return recordedFrames
    }

    /// 停止采集并智能选择最佳单遍（在 A–B 扒唱刚循环回 A 点时自动保留上一遍完整唱段与纯净干声！）
    public func stopAndCollectTake(preferABRange: (Double, Double)? = nil) -> RecordedTakeSnapshot {
        let curAudioURL = activeTakeAudioURL
        let curStart = currentTakeStartTime
        let curRate = currentTakePlaybackRate
        let prevFrames = lastCompletedABFrames
        let prevAudioURL = lastCompletedABAudioURL
        let prevStart = lastCompletedABStartTime
        let prevRate = lastCompletedABRate

        let curFrames = stop()

        if let (a, b) = preferABRange {
            let span = max(0.8, b - a)
            let curInRange = curFrames.filter { $0.time >= a - 0.35 && $0.time <= b + 0.35 }
            let curVoiced = curInRange.filter { $0.isVoiced && $0.midi > 0 }
            let curCovered = (curInRange.last?.time ?? a) - (curInRange.first?.time ?? a)

            let prevInRange = prevFrames.filter { $0.time >= a - 0.35 && $0.time <= b + 0.35 }
            let prevVoiced = prevInRange.filter { $0.isVoiced && $0.midi > 0 }

            let shouldUsePrev = !prevVoiced.isEmpty && (curCovered < span * 0.42 || curVoiced.count < 12) && prevVoiced.count > curVoiced.count
            if shouldUsePrev {
                if let unused = curAudioURL, unused != prevAudioURL {
                    try? FileManager.default.removeItem(at: unused)
                }
                return RecordedTakeSnapshot(
                    frames: prevInRange,
                    audioURL: prevAudioURL,
                    startTimeSec: prevStart,
                    playbackRate: prevRate
                )
            }
            if let unused = prevAudioURL, unused != curAudioURL {
                try? FileManager.default.removeItem(at: unused)
            }
            return RecordedTakeSnapshot(
                frames: curInRange.isEmpty ? curFrames : curInRange,
                audioURL: curAudioURL,
                startTimeSec: curStart,
                playbackRate: curRate
            )
        }

        if let unused = prevAudioURL, unused != curAudioURL {
            try? FileManager.default.removeItem(at: unused)
        }
        return RecordedTakeSnapshot(
            frames: curFrames,
            audioURL: curAudioURL,
            startTimeSec: curStart,
            playbackRate: curRate
        )
    }

    /// 切换「正常跟唱 ↔ 扒唱精练」时彻底隔离并清空会话状态、音高轨与播放游标（绝不串进度或误触发打分）
    public func resetForModeSwitch(toTime: Double = 0.0) {
        _ = stop()
        if let alt = altReviewAudioURL {
            try? FileManager.default.removeItem(at: alt)
        }
        primaryReviewAudioURL = nil
        altReviewAudioURL = nil
        lastCompletedABFrames.removeAll(keepingCapacity: false)
        lastCompletedABAudioURL = nil
        livePitchHistory.removeAll(keepingCapacity: false)
        recordedFrames.removeAll(keepingCapacity: false)
        currentPitchFrame = PitchFrame(time: 0, frequency: 0, midi: 0, confidence: 0, rmsDb: -90, isVoiced: false)
        ringBuffer.removeAll(keepingCapacity: true)
        ringHead = 0
        totalCapturedSamples = 0
        loopIterationCount = 1
        let clamped = max(0.0, songDuration > 0 ? min(songDuration, toTime) : toTime)
        currentTime = clamped
        seekOffsetSec = clamped
        lastFrameTimestamp = clamped - 0.01
    }

    public func clearPitchHistory() {
        deleteLiveTempRecording()
        livePitchHistory.removeAll(keepingCapacity: false)
        recordedFrames.removeAll(keepingCapacity: false)
    }

    private func installMicrophoneTap(tempRecordingURL: URL?, reuseWriter: TimelineWavAudioWriter? = nil) {
        let inputNode = engine.inputNode
        let sessionRate = AVAudioSession.sharedInstance().sampleRate
        let fallbackRate = sessionRate > 8000 ? sessionRate : 48_000

        if let existing = reuseWriter {
            tempReviewWriter = existing
        } else {
            tempReviewWriter?.close()
            tempReviewWriter = tempRecordingURL.map { TimelineWavAudioWriter(url: $0) }
        }
        let writer = tempReviewWriter
        let pauseState = pauseFlag
        let clock = songClock
        let sessionLatency = max(0.0, min(0.25, AVAudioSession.sharedInstance().inputLatency
            + AVAudioSession.sharedInstance().outputLatency))

        if hasInputTap {
            inputNode.removeTap(onBus: 0)
            hasInputTap = false
        }
        // format: nil 由 AVAudioEngine 自动采用输入节点当前有效总线格式；TimelineWavAudioWriter 实时重采样写入 44.1kHz PCM WAV，兼容 16k/44.1k/48k 与任意进度跳转对齐！
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            if pauseState.get() { return }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }
            let actualRate = buffer.format.sampleRate > 0 ? buffer.format.sampleRate : fallbackRate

            if let w = writer {
                let clk = clock.snapshot()
                if clk.isSongMode && clk.needsSync {
                    let bufDur = Double(frameLength) / actualRate
                    let bufEndSong = clk.songNow - clk.ioLatency * clk.takeRate
                    let bufStartSong = bufEndSong - bufDur * clk.takeRate
                    if bufEndSong > clk.syncFloor {
                        if bufStartSong < clk.syncFloor {
                            let skipFrames = Int(((clk.syncFloor - bufStartSong) / clk.takeRate * actualRate).rounded())
                            let clampedSkip = max(0, min(frameLength, skipFrames))
                            let targetSample = Int64(max(0.0, ((clk.syncFloor - clk.takeStart) / clk.takeRate) * w.targetSampleRate).rounded())
                            w.seekOrZeroFill(toSample: targetSample)
                            if clampedSkip < frameLength {
                                w.write(buffer, skipInputFrames: clampedSkip)
                            }
                        } else {
                            let targetSample = Int64(max(0.0, ((bufStartSong - clk.takeStart) / clk.takeRate) * w.targetSampleRate).rounded())
                            w.seekOrZeroFill(toSample: targetSample)
                            w.write(buffer, skipInputFrames: 0)
                        }
                        clock.markSynced()
                    }
                } else {
                    w.write(buffer, skipInputFrames: 0)
                }
            }

            guard let self, let channelData = buffer.floatChannelData?[0] else { return }
            let chunk = Array(UnsafeBufferPointer(start: channelData, count: frameLength))

            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isPaused else { return }
                self.consumeAudioChunk(chunk, sampleRate: actualRate, ioLatency: sessionLatency)
            }
        }
        hasInputTap = true
    }

    private func consumeAudioChunk(_ chunk: [Float], sampleRate: Double, ioLatency: Double) {
        ringBuffer.append(contentsOf: chunk)
        let frameSize = pitchTracker.frameSize
        let available = ringBuffer.count - ringHead
        guard available >= frameSize else { return }

        // 计算本次回调需要切出的帧数，批量处理后一次性更新 @Observable，避免单次回调触发多次 SwiftUI 重绘造成卡顿！
        let numFrames = (available - frameSize) / hopSize + 1
        let hopDuration = Double(hopSize) / sampleRate
        let songHopDuration = hopDuration * Double(max(0.5, playbackRate))
        let anchorTime = isPlayingSong ? max(0.0, currentTime - ioLatency * Double(max(0.5, playbackRate))) : 0.0

        var batch: [PitchFrame] = []
        batch.reserveCapacity(numFrames)

        for idx in 0..<numFrames {
            let window = Array(ringBuffer[ringHead..<(ringHead + frameSize)])
            ringHead += hopSize
            totalCapturedSamples += Int64(hopSize)

            let rawTime: Double
            if isPlayingSong {
                let candidate = max(0.0, anchorTime - Double(numFrames - 1 - idx) * songHopDuration)
                rawTime = max(lastFrameTimestamp + 0.004, candidate)
            } else {
                rawTime = Double(totalCapturedSamples) / sampleRate
            }
            lastFrameTimestamp = rawTime

            let softGate = AIExtensionSettings.shared.enableSoftVoiceSpeakerGate
            let spkFloor: Double = (isPlayingSong && routingMode == .speakerAEC)
                ? (softGate ? max(-52.0, speakerLevelMonitor.get() - 22.0) : max(-42.0, speakerLevelMonitor.get() - 13.0))
                : -90.0
            let frame = pitchTracker.processRealtimeFrame(
                samples: window,
                sampleRate: sampleRate,
                timestamp: rawTime,
                dynamicRmsFloorDb: spkFloor
            )
            batch.append(frame)
        }

        // 定期压缩头部已消费样本，避免 O(N) 每帧搬移
        if ringHead > 16_384 {
            ringBuffer.removeFirst(ringHead)
            ringHead = 0
        }

        if let last = batch.last {
            currentPitchFrame = last
        }
        recordedFrames.append(contentsOf: batch)
        livePitchHistory.append(contentsOf: batch)
        if let cb = onPitchFrameCallback {
            for fr in batch { cb(fr) }
        }
    }

    /// 实时追踪外放混音总线输出电平（毫秒级快攻 + 200ms 房间余音缓释），用于外放防串音动态抬高门槛
    private func installSpeakerOutputMonitorTap() {
        if hasSpeakerTap {
            playbackMixer.removeTap(onBus: 0)
            hasSpeakerTap = false
        }
        speakerLevelMonitor.reset()
        let monitor = speakerLevelMonitor
        playbackMixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let ch = buffer.floatChannelData?[0] else { return }
            let n = Int(buffer.frameLength)
            guard n > 0 else { return }
            var sumSq: Double = 0
            let step = max(1, n / 256)
            var count = 0
            var i = 0
            while i < n {
                let s = Double(ch[i])
                sumSq += s * s
                count += 1
                i += step
            }
            let rms = sqrt(sumSq / Double(max(1, count)) + 1e-12)
            let db = 20.0 * log10(rms + 1e-12)
            monitor.update(db)
        }
        hasSpeakerTap = true
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlayingSong, !self.isPaused else { return }
                if let nodeTime = self.accompanimentPlayer.lastRenderTime,
                   nodeTime.isSampleTimeValid,
                   let playerTime = self.accompanimentPlayer.playerTime(forNodeTime: nodeTime),
                   playerTime.sampleRate > 0,
                   playerTime.sampleTime >= 0 {
                    let tpLatency = self.accompanimentTimePitch.bypass ? 0.0 : self.accompanimentTimePitch.latency
                    let t = self.seekOffsetSec + Double(playerTime.sampleTime) / playerTime.sampleRate - tpLatency
                    self.currentTime = max(0, min(self.songDuration, t))
                    self.songClock.updateRenderAnchor(songTime: self.currentTime, rate: Double(self.playbackRate))
                } else if let start = self.playbackWallStart {
                    // 音频节点预热兜底时钟，保证进度条绝不会卡死在 0:00
                    let elapsed = self.seekOffsetSec + (Date().timeIntervalSince(start) - self.pausedAccumulatedSec) * Double(self.playbackRate)
                    self.currentTime = max(0, min(self.songDuration, elapsed))
                    self.songClock.updateRenderAnchor(songTime: self.currentTime, rate: Double(self.playbackRate))
                }

                // v2.0 扒唱 A–B 区间自动无缝循环回跳（v2.4.2 同步保存本遍完整帧与双缓冲干声）
                if self.isABLoopEnabled && self.loopPointB > self.loopPointA + 0.6 {
                    if self.currentTime >= self.loopPointB - 0.04 {
                        self.captureCompletedABPassAndRotateAudio()
                        self.loopIterationCount += 1
                        self.seekSingAlong(to: self.loopPointA, resetAudioTake: false)
                    }
                }
            }
        }
    }

    private func captureCompletedABPassAndRotateAudio() {
        let a = loopPointA
        let b = loopPointB
        let passFrames = recordedFrames.filter { $0.time >= a - 0.40 && $0.time <= b + 0.40 }
        let voicedCount = passFrames.filter { $0.isVoiced && $0.midi > 0 }.count
        if voicedCount >= 6 {
            lastCompletedABFrames = passFrames
            lastCompletedABAudioURL = activeTakeAudioURL
            lastCompletedABStartTime = currentTakeStartTime
            lastCompletedABRate = currentTakePlaybackRate
            // 切换到另一块音频缓冲文件，确保上一遍完整干声安全封存不被覆写
            if primaryReviewAudioURL != nil && altReviewAudioURL != nil {
                activeAudioSlot = 1 - activeAudioSlot
            }
        }
        if let writer = tempReviewWriter, let nextURL = activeTakeAudioURL {
            pauseFlag.set(true)
            writer.rotate(to: nextURL)
        }
        currentTakeStartTime = a
        currentTakePlaybackRate = Double(playbackRate)
    }
}

private final class AtomicSpeakerLevel: @unchecked Sendable {
    private let lock = NSLock()
    private var smoothedDb: Double = -90.0

    func update(_ db: Double) {
        lock.lock()
        // 快攻慢释：外放突然响起立刻抬升门槛，音乐停顿后平滑回落以覆盖房间回声尾音
        if db > smoothedDb {
            smoothedDb = smoothedDb * 0.35 + db * 0.65
        } else {
            smoothedDb = smoothedDb * 0.86 + db * 0.14
        }
        lock.unlock()
    }

    func get() -> Double {
        lock.lock()
        let v = smoothedDb
        lock.unlock()
        return v
    }

    func reset() {
        lock.lock()
        smoothedDb = -90.0
        lock.unlock()
    }
}

private final class AtomicPauseFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var paused: Bool = false

    func set(_ value: Bool) {
        lock.lock()
        paused = value
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        let v = paused
        lock.unlock()
        return v
    }
}

/// 线程安全歌曲时间轴锚点（供音频采集线程毫秒级对齐干声 WAV 写入位置，彻底消除快进/回退/暂停/耳机热插拔错位）
private final class AtomicSongClock: @unchecked Sendable {
    private let lock = NSLock()
    private var isSongMode: Bool = false
    private var anchorSongSec: Double = 0.0
    private var anchorMonoSec: Double = 0.0
    private var playbackRate: Double = 1.0
    private var takeStartSec: Double = 0.0
    private var takeRate: Double = 1.0
    private var ioLatencySec: Double = 0.0
    private var needsSync: Bool = false
    private var syncFloorSongSec: Double = 0.0

    struct SyncSnapshot {
        let isSongMode: Bool
        let needsSync: Bool
        let songNow: Double
        let takeStart: Double
        let takeRate: Double
        let ioLatency: Double
        let syncFloor: Double
    }

    func configureLiveTuner() {
        lock.lock()
        isSongMode = false
        needsSync = false
        lock.unlock()
    }

    func configureSingAlong(songTime: Double, takeStart: Double, rate: Double, ioLatency: Double) {
        lock.lock()
        isSongMode = true
        anchorSongSec = songTime
        anchorMonoSec = ProcessInfo.processInfo.systemUptime
        playbackRate = max(0.5, min(1.5, rate))
        takeStartSec = takeStart
        takeRate = max(0.5, min(1.5, rate))
        ioLatencySec = max(0.0, min(0.25, ioLatency))
        needsSync = true
        syncFloorSongSec = songTime
        lock.unlock()
    }

    func updateRenderAnchor(songTime: Double, rate: Double) {
        lock.lock()
        if isSongMode {
            anchorSongSec = songTime
            anchorMonoSec = ProcessInfo.processInfo.systemUptime
            playbackRate = max(0.5, min(1.5, rate))
        }
        lock.unlock()
    }

    func anchorAfterSeekOrResume(songTime: Double, takeStart: Double, rate: Double, ioLatency: Double) {
        lock.lock()
        isSongMode = true
        anchorSongSec = songTime
        anchorMonoSec = ProcessInfo.processInfo.systemUptime
        playbackRate = max(0.5, min(1.5, rate))
        takeStartSec = takeStart
        takeRate = max(0.5, min(1.5, rate))
        ioLatencySec = max(0.0, min(0.25, ioLatency))
        needsSync = true
        syncFloorSongSec = songTime
        lock.unlock()
    }

    func snapshot() -> SyncSnapshot {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let est = anchorSongSec + max(0.0, now - anchorMonoSec) * playbackRate
        let snap = SyncSnapshot(
            isSongMode: isSongMode,
            needsSync: needsSync,
            songNow: est,
            takeStart: takeStartSec,
            takeRate: takeRate,
            ioLatency: ioLatencySec,
            syncFloor: syncFloorSongSec
        )
        lock.unlock()
        return snap
    }

    func markSynced() {
        lock.lock()
        needsSync = false
        lock.unlock()
    }
}

/// 可随机定位、与歌曲时间轴严格对齐的 44.1kHz 单声道 16-bit PCM WAV 写入器：
/// - 跟唱快进 (+10s / 拖动) 自动补零静音，回退 (-10s) 自动截断覆写，复盘人声与原唱始终毫秒级同步；
/// - 实时连续线性重采样兼容蓝牙 16kHz / 44.1kHz / 本机 48kHz 麦克风无缝热切换，零漂移零爆音。
public final class TimelineWavAudioWriter: @unchecked Sendable {
    public let targetSampleRate: Double
    private let lock = NSLock()
    private var url: URL
    private var handle: FileHandle?
    private var cursorSamples: Int64 = 0
    private var maxWrittenSamples: Int64 = 0
    private var failed = false

    private var lastInputRate: Double = 0
    private var prevSample: Float = 0
    private var hasPrevSample: Bool = false
    private var fracPos: Double = 0
    private let zeroChunk = Data(count: 16_384)
    private var maxAllowedSamples: Int64 { Int64(targetSampleRate * 1200.0) }

    public init(url: URL, targetSampleRate: Double = 44_100.0) {
        self.url = url
        self.targetSampleRate = targetSampleRate
        openLocked(url)
    }

    public func rotate(to newURL: URL) {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
        openLocked(newURL)
    }

    public func seekOrZeroFill(toSample target: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed, let fh = handle else { return }
        let clamped = max(0, min(maxAllowedSamples, target))
        resetResamplerLocked()
        if clamped > maxWrittenSamples {
            let gapSamples = clamped - maxWrittenSamples
            do {
                try fh.seek(toOffset: UInt64(44 + maxWrittenSamples * 2))
                try writeZeroBytesLocked(fh: fh, totalBytes: gapSamples * 2)
                maxWrittenSamples = clamped
                cursorSamples = clamped
            } catch {
                failed = true
            }
        } else {
            do {
                try fh.seek(toOffset: UInt64(44 + clamped * 2))
                cursorSamples = clamped
            } catch {
                failed = true
            }
        }
    }

    public func truncate(toSample target: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed, let fh = handle else { return }
        let clamped = max(0, min(maxAllowedSamples, target))
        resetResamplerLocked()
        do {
            if clamped < maxWrittenSamples {
                try fh.truncate(atOffset: UInt64(44 + clamped * 2))
                maxWrittenSamples = clamped
            } else if clamped > maxWrittenSamples {
                try fh.seek(toOffset: UInt64(44 + maxWrittenSamples * 2))
                try writeZeroBytesLocked(fh: fh, totalBytes: (clamped - maxWrittenSamples) * 2)
                maxWrittenSamples = clamped
            }
            try fh.seek(toOffset: UInt64(44 + clamped * 2))
            cursorSamples = clamped
        } catch {
            failed = true
        }
    }

    public func write(_ buffer: AVAudioPCMBuffer, skipInputFrames: Int = 0) {
        guard let ch0 = buffer.floatChannelData?[0] else { return }
        let totalFrames = Int(buffer.frameLength)
        guard skipInputFrames < totalFrames else { return }
        let inRate = buffer.format.sampleRate > 8000 ? buffer.format.sampleRate : targetSampleRate
        let slice = Array(UnsafeBufferPointer(start: ch0.advanced(by: skipInputFrames), count: totalFrames - skipInputFrames))
        writeMonoSamples(slice, inputSampleRate: inRate)
    }

    public func writeMonoSamples(_ samples: [Float], inputSampleRate: Double) {
        guard !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !failed, let fh = handle else { return }

        let inRate = inputSampleRate > 8000 ? inputSampleRate : targetSampleRate
        var outPCM: [Int16] = []

        if abs(inRate - targetSampleRate) < 1.0 {
            if abs(lastInputRate - inRate) >= 1.0 {
                resetResamplerLocked()
                lastInputRate = inRate
            }
            outPCM.reserveCapacity(samples.count)
            for s in samples {
                outPCM.append(Self.floatToInt16(s))
            }
        } else {
            if abs(lastInputRate - inRate) >= 1.0 {
                resetResamplerLocked()
                lastInputRate = inRate
            }
            let step = inRate / targetSampleRate
            let n = samples.count
            let estOut = Int(ceil(Double(n) / step)) + 4
            outPCM.reserveCapacity(estOut)

            let limit = Double(n - 1)
            while fracPos < limit {
                let idx = Int(floor(fracPos))
                let frac = Float(fracPos - Double(idx))
                let s0: Float
                let s1: Float
                if idx < 0 {
                    s0 = hasPrevSample ? prevSample : samples[0]
                    s1 = samples[0]
                } else {
                    s0 = samples[idx]
                    s1 = samples[min(n - 1, idx + 1)]
                }
                outPCM.append(Self.floatToInt16(s0 + (s1 - s0) * frac))
                fracPos += step
            }
            prevSample = samples[n - 1]
            hasPrevSample = true
            fracPos -= Double(n)
        }

        guard !outPCM.isEmpty else { return }
        let remain = maxAllowedSamples - cursorSamples
        guard remain > 0 else { return }
        let writeCount = min(Int64(outPCM.count), remain)
        let byteLen = Int(writeCount) * 2
        let data = outPCM.withUnsafeBytes { raw -> Data in
            Data(bytes: raw.baseAddress!, count: byteLen)
        }
        do {
            try fh.write(contentsOf: data)
            cursorSamples += writeCount
            if cursorSamples > maxWrittenSamples {
                maxWrittenSamples = cursorSamples
            }
        } catch {
            failed = true
        }
    }

    public func currentSampleCount() -> Int64 {
        lock.lock()
        let v = maxWrittenSamples
        lock.unlock()
        return v
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
    }

    private func openLocked(_ targetURL: URL) {
        self.url = targetURL
        self.cursorSamples = 0
        self.maxWrittenSamples = 0
        self.failed = false
        self.lastInputRate = 0
        resetResamplerLocked()
        try? FileManager.default.removeItem(at: targetURL)
        FileManager.default.createFile(atPath: targetURL.path, contents: nil)
        do {
            let fh = try FileHandle(forUpdating: targetURL)
            try fh.write(contentsOf: Self.makeWavHeader(dataBytes: 0, sampleRate: Int(targetSampleRate), channels: 1))
            self.handle = fh
        } catch {
            self.handle = nil
            self.failed = true
        }
    }

    private func closeLocked() {
        guard let fh = handle else { return }
        let dataBytes = UInt32(min(Int64(UInt32.max - 36), maxWrittenSamples * 2))
        do {
            try fh.truncate(atOffset: UInt64(44) + UInt64(dataBytes))
            try fh.seek(toOffset: 0)
            try fh.write(contentsOf: Self.makeWavHeader(dataBytes: dataBytes, sampleRate: Int(targetSampleRate), channels: 1))
            try fh.close()
        } catch {
            try? fh.close()
        }
        handle = nil
    }

    private func resetResamplerLocked() {
        prevSample = 0
        hasPrevSample = false
        fracPos = 0
    }

    private func writeZeroBytesLocked(fh: FileHandle, totalBytes: Int64) throws {
        var left = totalBytes
        let chunkLen = Int64(zeroChunk.count)
        while left > 0 {
            if left >= chunkLen {
                try fh.write(contentsOf: zeroChunk)
                left -= chunkLen
            } else {
                try fh.write(contentsOf: zeroChunk.prefix(Int(left)))
                left = 0
            }
        }
    }

    private static func floatToInt16(_ s: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, s))
        return Int16((clamped * 32767.0).rounded())
    }

    public static func makeWavHeader(dataBytes: UInt32, sampleRate: Int, channels: Int) -> Data {
        var data = Data(capacity: 44)
        let bitsPerSample: UInt16 = 16
        let blockAlign = UInt16(channels) * (bitsPerSample / 8)
        let byteRate = UInt32(sampleRate) * UInt32(blockAlign)
        let riffSize = dataBytes &+ 36

        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // RIFF
        appendU32(riffSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // WAVE
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // fmt 
        appendU32(16)
        appendU16(1) // PCM
        appendU16(UInt16(channels))
        appendU32(UInt32(sampleRate))
        appendU32(byteRate)
        appendU16(blockAlign)
        appendU16(bitsPerSample)
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // data
        appendU32(dataBytes)
        return data
    }
}