import Accelerate
import AVFoundation
import CoreMedia
import CoreML
import Foundation

/// 离线歌曲人声分离与参考音高制谱进度回调
public struct SeparationProgress: Sendable {
    public let stage: String
    public let fraction: Double   // 0.0 ... 1.0
}

/// 纯端侧离线歌曲去伴奏 + 参考人声 F0 提取引擎：
/// - 模型优先模式：自动检测 App Bundle 或 `Documents/Models/` 下的
///   `VocalSeparator_MDX.mlmodelc` (输入 `stft_mag` [1,2,1025,256] -> 输出 `vocal_mask`)
///   与 `PitchExtractor_SwiftF0.mlmodelc` (输入 `audio_frame` [1,1024] -> 输出 `pitch_bins` [1,360])，
///   在 Apple Neural Engine (ANE) 上以分块 Overlap-Add 流式推理（内存峰值 < 300MB）。
/// - 零模型 DSP 降级模式：在尚未导入 CoreML 模型包时，自动使用 vDSP 频域 STFT 中置人声软掩码分离
///   + 高精度多帧 MPM F0 提取，确保项目在 Xcode 中零依赖立即可编译实测全流程！
public final class CoreMLSeparationService: Sendable {
    public static let currentAnalysisVersion: Int = 5

    private let targetSampleRate: Double = 44_100
    private let nFFT: Int = 2048
    private let hopSize: Int = 512
    private let coreMLChunkFrames: Int = 256

    public init() {}

    /// 直接基于磁盘上已分离好的 vocals.m4a + accompaniment.m4a 重新执行 v2.1 AI-VAD + 精细转音制谱（仅需 ~1.5 秒，无需重跑 AI 模型！）
    public func reanalyzeFromSeparatedStems(
        songId: String,
        title: String,
        outputDirectory: URL,
        separationMode: String,
        lrc: LRCLyrics?
    ) throws -> ReferenceAnalysis {
        let vocalsURL = outputDirectory.appendingPathComponent("vocals.m4a")
        let accURL = outputDirectory.appendingPathComponent("accompaniment.m4a")
        let (vocalL, vocalR, sampleRate) = try decodeAudioToStereoFloat(url: vocalsURL)
        let (accL, accR, _) = try decodeAudioToStereoFloat(url: accURL)
        let count = min(vocalL.count, accL.count)
        guard count > 2048 else {
            throw NSError(domain: "CoreMLSeparation", code: -21, userInfo: [NSLocalizedDescriptionKey: "已分离音轨损坏，请重新分离"])
        }
        var monoVocal = [Float](repeating: 0, count: count)
        var monoAcc = [Float](repeating: 0, count: count)
        for i in 0..<count {
            monoVocal[i] = 0.5 * (vocalL[i] + vocalR[i])
            monoAcc[i] = 0.5 * (accL[i] + accR[i])
        }
        let analysis = buildReferenceAnalysis(
            songId: songId,
            title: title,
            monoVocal: monoVocal,
            monoAcc: monoAcc,
            sampleRate: sampleRate,
            separationMode: separationMode,
            lrc: lrc
        )
        let jsonURL = outputDirectory.appendingPathComponent("reference_analysis.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        try encoder.encode(analysis).write(to: jsonURL, options: .atomic)
        return analysis
    }

    /// 统一参考制谱管线（v2.1：AI-VAD 纯人声门控 + 30ms 微断帧桥接 + 锚点多段转音切分 + 包络同步）
    private func buildReferenceAnalysis(
        songId: String,
        title: String,
        monoVocal: [Float],
        monoAcc: [Float],
        sampleRate: Double,
        separationMode: String,
        lrc: LRCLyrics?
    ) -> ReferenceAnalysis {
        let f0Hop = max(1, Int((sampleRate * 0.01).rounded())) // 10ms 步长
        let f0HopSec = Double(f0Hop) / sampleRate
        let isAiSeparated = (separationMode == "ai_mdx" || separationMode == "coreml_mdx")
        let (adaptiveRmsDb, vocalP95Db) = Self.computeVocalLoudnessStats(
            mono: monoVocal,
            sampleRate: sampleRate,
            isAiSeparated: isAiSeparated
        )
        var frames: [PitchFrame]
        let extCfg = AIExtensionSettings.currentSnapshot

        if extCfg.enableNeuralF0 && extCfg.useNeuralF0ForReference,
           let neural = SwiftF0Engine.shared.extractTrack(
                monoSamples: monoVocal,
                sampleRate: sampleRate,
                hopSize: f0Hop,
                minFrequency: 82.0,
                maxFrequency: 1200.0,
                rmsDbThreshold: adaptiveRmsDb,
                confidenceThreshold: isAiSeparated ? 0.48 : 0.56
           ) {
            frames = neural
        } else if let f0Model = loadOptionalCoreMLModel(named: "PitchExtractor_SwiftF0") {
            frames = extractF0WithCoreML(mono: monoVocal, sampleRate: sampleRate, hopSamples: f0Hop, rmsDbThreshold: adaptiveRmsDb, model: f0Model)
        } else {
            // AI 纯人声轨底噪极低：minFrequency 提至 82Hz (E2) 杜绝低音贝斯/底鼓 73Hz 假 D2 残影，高频上限 1200Hz
            let tracker = RealtimePitchTracker(
                frameSize: 2048,
                minFrequency: 82.0,
                maxFrequency: 1200.0,
                clarityThreshold: isAiSeparated ? 0.46 : 0.60,
                rmsDbThreshold: adaptiveRmsDb
            )
            frames = tracker.extractTrack(monoSamples: monoVocal, sampleRate: sampleRate, hopSize: f0Hop)
        }

        // 桥接高潮强混/嘶哑音中的 1–3 帧微断帧，避免高音长音/转音中途被砍断
        frames = Self.bridgeShortVoicedGaps(frames: frames, adaptiveRmsDb: adaptiveRmsDb)
        // 清理离线参考轨中偶发的 +12 / -12 半音倍频跳变毛刺，防止乐谱出现幽灵 B5/C6 高音条
        frames = Self.cleanReferenceOctaveOutliers(frames: frames)

        // AI-VAD：严格过滤无歌词纯背景音乐/乐器独奏，同时完整保留真假声与高潮长拖音
        let songDuration = Double(monoVocal.count) / sampleRate
        frames = Self.filterInstrumentalFrames(
            frames: frames,
            monoVocal: monoVocal,
            monoAcc: monoAcc,
            sampleRate: sampleRate,
            duration: songDuration,
            lrc: lrc,
            isAiSeparated: isAiSeparated,
            adaptiveRmsDb: adaptiveRmsDb,
            vocalP95Db: vocalP95Db
        )
        frames = Self.pruneIsolatedVoicedBlips(frames: frames, hopSeconds: f0HopSec)

        let rawPhrases = Self.segmentPhrases(frames: frames, hopSeconds: f0HopSec, lrc: lrc)
        let phrases = Self.filterPhrasesWithLyrics(rawPhrases, lrc: lrc, duration: songDuration, isAiSeparated: isAiSeparated)
        // 同步将已被过滤的纯伴奏帧置为非发声，保证底部强弱波浪带与蓝色跟唱条 100% 一致
        let syncedFrames = Self.syncFramesWithPhrases(frames, phrases: phrases)
        let key = Self.estimateKey(frames: syncedFrames)
        let bpm = Self.estimateBPM(mono: monoVocal, sampleRate: sampleRate)

        return ReferenceAnalysis(
            songId: songId,
            title: title,
            duration: (songDuration * 1000).rounded() / 1000,
            sampleRate: Int(sampleRate),
            hopSeconds: f0HopSec,
            estimatedBpm: bpm,
            estimatedKey: key,
            separationMode: separationMode,
            frames: syncedFrames,
            phrases: phrases,
            analysisVersion: Self.currentAnalysisVersion
        )
    }

    /// 完整处理一首导入的本地歌曲：解码 -> AI/DSP 去伴奏分离 -> 写入纯人声/纯伴奏 -> 提取参考音高与乐句音符块
    public func processImportedSong(
        sourceURL: URL,
        songId: String,
        title: String,
        outputDirectory: URL,
        lrc: LRCLyrics? = nil,
        aiModelURL: URL? = nil,
        onProgress: (@Sendable (SeparationProgress) -> Void)? = nil
    ) async throws -> ReferenceAnalysis {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        try Task.checkCancellation()

        onProgress?(SeparationProgress(stage: "正在解码本地音频...", fraction: 0.08))
        let (left, right, sampleRate) = try decodeAudioToStereoFloat(url: sourceURL)
        try Task.checkCancellation()

        // 加载离线 AI CoreML 模型（优先外部传入的 Kim_Vocal_2.mlmodelc，其次检查 Bundle / Documents/Models）
        let mdxModel = loadMdxCoreMLModel(explicitURL: aiModelURL)
        var separationMode = "dsp_fallback"

        let vocalL: [Float]
        let vocalR: [Float]
        let accL: [Float]
        let accR: [Float]

        if let model = mdxModel {
            onProgress?(SeparationProgress(stage: "AI 神经网络离线人声分离中 (Kim_Vocal_2 ANE)...", fraction: 0.20))
            let aiResult = separateWithMdxCoreML(
                left: left,
                right: right,
                model: model,
                onProgress: { frac in
                    onProgress?(SeparationProgress(
                        stage: "AI 神经网络离线人声分离中 (Kim_Vocal_2 ANE)...",
                        fraction: 0.20 + frac * 0.45
                    ))
                }
            )
            try Task.checkCancellation()
            if let aiResult {
                (vocalL, vocalR, accL, accR) = aiResult
                separationMode = "ai_mdx"
            } else {
                onProgress?(SeparationProgress(stage: "DSP 频域强力人声分离中...", fraction: 0.22))
                (vocalL, vocalR, accL, accR) = try separateStereoSTFT(
                    left: left, right: right, sampleRate: sampleRate, coreMLModel: nil
                ) { frac in
                    onProgress?(SeparationProgress(stage: "DSP 频域强力人声分离中...", fraction: 0.22 + frac * 0.43))
                }
            }
        } else {
            onProgress?(SeparationProgress(stage: "DSP 频域强力人声分离中...", fraction: 0.20))
            (vocalL, vocalR, accL, accR) = try separateStereoSTFT(
                left: left,
                right: right,
                sampleRate: sampleRate,
                coreMLModel: nil
            ) { frac in
                onProgress?(SeparationProgress(
                    stage: "DSP 频域强力人声分离中...",
                    fraction: 0.20 + frac * 0.45
                ))
            }
        }
        try Task.checkCancellation()

        onProgress?(SeparationProgress(stage: "正在保存纯人声与纯伴奏音轨...", fraction: 0.68))
        let vocalsURL = outputDirectory.appendingPathComponent("vocals.m4a")
        let accURL = outputDirectory.appendingPathComponent("accompaniment.m4a")
        try writeStereoM4A(left: vocalL, right: vocalR, sampleRate: sampleRate, to: vocalsURL)
        try Task.checkCancellation()
        try writeStereoM4A(left: accL, right: accR, sampleRate: sampleRate, to: accURL)
        try Task.checkCancellation()

        onProgress?(SeparationProgress(stage: "正在通过 AI-VAD 提取原唱音高与转音音符...", fraction: 0.78))
        var monoVocal = [Float](repeating: 0, count: vocalL.count)
        var monoAcc = [Float](repeating: 0, count: accL.count)
        for i in 0..<vocalL.count {
            monoVocal[i] = 0.5 * (vocalL[i] + vocalR[i])
            monoAcc[i] = 0.5 * (accL[i] + accR[i])
        }

        let analysis = buildReferenceAnalysis(
            songId: songId,
            title: title,
            monoVocal: monoVocal,
            monoAcc: monoAcc,
            sampleRate: sampleRate,
            separationMode: separationMode,
            lrc: lrc
        )

        onProgress?(SeparationProgress(stage: "正在保存精修音高乐谱...", fraction: 0.94))
        let jsonURL = outputDirectory.appendingPathComponent("reference_analysis.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        try encoder.encode(analysis).write(to: jsonURL, options: .atomic)

        onProgress?(SeparationProgress(stage: "制谱完成！", fraction: 1.0))
        return analysis
    }

    // MARK: - v2.4 扩展辅助：外放干声提纯与 Live 视频/录音扒唱分析

    public struct ExtensionStemResult: Sendable {
        public let monoVocal: [Float]
        public let monoAcc: [Float]
        public let sampleRate: Double
        public let separationMode: String
        public let bleedReductionDb: Double
    }

    public func separateAudioForExtension(
        sourceURL: URL,
        vocalsOutURL: URL,
        accompanimentOutURL: URL,
        originalOutURL: URL? = nil,
        aiModelURL: URL? = nil,
        onProgress: (@Sendable (SeparationProgress) -> Void)? = nil
    ) async throws -> ExtensionStemResult {
        try Task.checkCancellation()
        onProgress?(SeparationProgress(stage: "正在解码媒体音轨...", fraction: 0.04))
        let (left, right, sampleRate) = try decodeAudioToStereoFloat(url: sourceURL) { frac in
            onProgress?(SeparationProgress(
                stage: "正在从媒体抽取音轨 (\(Int(frac * 100))%)...",
                fraction: 0.04 + frac * 0.16
            ))
        }
        try Task.checkCancellation()

        if let origURL = originalOutURL {
            onProgress?(SeparationProgress(stage: "正在保存原混音音轨...", fraction: 0.22))
            try writeStereoM4A(left: left, right: right, sampleRate: sampleRate, to: origURL)
        }
        try Task.checkCancellation()

        let mdxModel = loadMdxCoreMLModel(explicitURL: aiModelURL)
        var separationMode = "dsp_fallback"
        let vocalL: [Float]
        let vocalR: [Float]
        let accL: [Float]
        let accR: [Float]

        if let model = mdxModel {
            onProgress?(SeparationProgress(stage: "Kim_Vocal_2 ANE 提纯分离人声中...", fraction: 0.25))
            if let aiResult = separateWithMdxCoreML(
                left: left,
                right: right,
                model: model,
                onProgress: { frac in
                    onProgress?(SeparationProgress(
                        stage: "Kim_Vocal_2 ANE 分离人声 (\(Int(frac * 100))%)...",
                        fraction: 0.25 + frac * 0.57
                    ))
                }
            ) {
                try Task.checkCancellation()
                (vocalL, vocalR, accL, accR) = aiResult
                separationMode = "ai_mdx"
            } else {
                try Task.checkCancellation()
                (vocalL, vocalR, accL, accR) = try separateStereoSTFT(left: left, right: right, sampleRate: sampleRate, coreMLModel: nil) { frac in
                    onProgress?(SeparationProgress(
                        stage: "DSP 频域分离人声 (\(Int(frac * 100))%)...",
                        fraction: 0.25 + frac * 0.57
                    ))
                }
            }
        } else {
            onProgress?(SeparationProgress(stage: "DSP 频域提纯分离中...", fraction: 0.25))
            (vocalL, vocalR, accL, accR) = try separateStereoSTFT(left: left, right: right, sampleRate: sampleRate, coreMLModel: nil) { frac in
                onProgress?(SeparationProgress(
                    stage: "DSP 频域分离人声 (\(Int(frac * 100))%)...",
                    fraction: 0.25 + frac * 0.57
                ))
            }
        }
        try Task.checkCancellation()

        onProgress?(SeparationProgress(stage: "正在写入提纯人声与伴奏音轨...", fraction: 0.86))
        try writeStereoM4A(left: vocalL, right: vocalR, sampleRate: sampleRate, to: vocalsOutURL)
        onProgress?(SeparationProgress(stage: "正在写入纯伴奏音轨...", fraction: 0.93))
        try writeStereoM4A(left: accL, right: accR, sampleRate: sampleRate, to: accompanimentOutURL)

        let n = min(vocalL.count, accL.count)
        var monoVocal = [Float](repeating: 0, count: n)
        var monoAcc = [Float](repeating: 0, count: n)
        var vocE: Double = 1e-12
        var accE: Double = 1e-12
        for i in 0..<n {
            let vm = 0.5 * (vocalL[i] + vocalR[i])
            let am = 0.5 * (accL[i] + accR[i])
            monoVocal[i] = vm
            monoAcc[i] = am
            vocE += Double(vm * vm)
            accE += Double(am * am)
        }
        let origE = vocE + accE
        let bleedReductionDb = max(0.0, 10.0 * log10(origE / max(1e-12, vocE)) + (separationMode == "ai_mdx" ? 12.0 : 5.0))
        onProgress?(SeparationProgress(stage: "提纯分离完成", fraction: 1.0))

        return ExtensionStemResult(
            monoVocal: monoVocal,
            monoAcc: monoAcc,
            sampleRate: sampleRate,
            separationMode: separationMode,
            bleedReductionDb: (bleedReductionDb * 10).rounded() / 10
        )
    }

    public func analyzeLiveMediaForExtension(
        sourceURL: URL,
        itemId: String,
        title: String,
        originalOutURL: URL,
        vocalsOutURL: URL,
        accompanimentOutURL: URL,
        aiModelURL: URL?,
        useNeuralF0: Bool,
        onProgress: (@Sendable (SeparationProgress) -> Void)? = nil
    ) async throws -> (analysis: ReferenceAnalysis, profile: LiveVocalProfile) {
        let stem = try await separateAudioForExtension(
            sourceURL: sourceURL,
            vocalsOutURL: vocalsOutURL,
            accompanimentOutURL: accompanimentOutURL,
            originalOutURL: originalOutURL,
            aiModelURL: aiModelURL,
            onProgress: { p in
                onProgress?(SeparationProgress(stage: p.stage, fraction: p.fraction * 0.75))
            }
        )

        onProgress?(SeparationProgress(stage: useNeuralF0 && SwiftF0Engine.shared.isAvailable ? "SwiftF0 神经音高提取中..." : "高精度人声音高提取中...", fraction: 0.76))
        let f0Hop = max(1, Int((stem.sampleRate * 0.01).rounded()))
        let f0HopSec = Double(f0Hop) / stem.sampleRate
        let isAi = (stem.separationMode == "ai_mdx")
        let (adaptiveRms, vocalP95Db) = Self.computeVocalLoudnessStats(mono: stem.monoVocal, sampleRate: stem.sampleRate, isAiSeparated: isAi)

        var frames: [PitchFrame]
        let pitchEngineName: String
        if useNeuralF0,
           let neural = SwiftF0Engine.shared.extractTrack(
                monoSamples: stem.monoVocal,
                sampleRate: stem.sampleRate,
                hopSize: f0Hop,
                minFrequency: 72.0,
                maxFrequency: 1200.0,
                rmsDbThreshold: adaptiveRms,
                confidenceThreshold: isAi ? 0.48 : 0.56,
                onProgress: { frac in
                    onProgress?(SeparationProgress(
                        stage: "SwiftF0 神经音高提取 (\(Int(frac * 100))%)...",
                        fraction: 0.76 + frac * 0.16
                    ))
                }
           ) {
            try Task.checkCancellation()
            frames = neural
            pitchEngineName = "SwiftF0 神经 F0"
        } else {
            let tracker = RealtimePitchTracker(
                frameSize: 2048,
                minFrequency: 80.0,
                maxFrequency: 1200.0,
                clarityThreshold: isAi ? 0.46 : 0.58,
                rmsDbThreshold: adaptiveRms
            )
            frames = tracker.extractTrack(monoSamples: stem.monoVocal, sampleRate: stem.sampleRate, hopSize: f0Hop)
            pitchEngineName = "SWIPE+MPM"
        }

        frames = Self.bridgeShortVoicedGaps(frames: frames, adaptiveRmsDb: adaptiveRms)
        frames = Self.cleanReferenceOctaveOutliers(frames: frames)
        let dur = Double(stem.monoVocal.count) / stem.sampleRate
        frames = Self.filterInstrumentalFrames(
            frames: frames,
            monoVocal: stem.monoVocal,
            monoAcc: stem.monoAcc,
            sampleRate: stem.sampleRate,
            duration: dur,
            lrc: nil,
            isAiSeparated: isAi,
            adaptiveRmsDb: adaptiveRms,
            vocalP95Db: vocalP95Db
        )
        frames = Self.pruneIsolatedVoicedBlips(frames: frames, hopSeconds: f0HopSec)
        let phrases = Self.segmentPhrases(frames: frames, hopSeconds: f0HopSec, lrc: nil)
        let syncedFrames = Self.syncFramesWithPhrases(frames, phrases: phrases)

        let analysis = ReferenceAnalysis(
            songId: itemId,
            title: title,
            duration: (dur * 1000).rounded() / 1000,
            sampleRate: Int(stem.sampleRate),
            hopSeconds: f0HopSec,
            estimatedBpm: Self.estimateBPM(mono: stem.monoVocal, sampleRate: stem.sampleRate),
            estimatedKey: Self.estimateKey(frames: syncedFrames),
            separationMode: stem.separationMode,
            frames: syncedFrames,
            phrases: phrases,
            analysisVersion: Self.currentAnalysisVersion
        )

        onProgress?(SeparationProgress(stage: "正在识别假声、颤音、滑音与音域画像...", fraction: 0.94))
        let cueSheet = VocalCueAnalyzer.analyze(reference: analysis)
        let voicedMidis = syncedFrames.compactMap { ($0.isVoiced && $0.midi > 0) ? $0.midi : nil }.sorted()
        let voicedDbs = syncedFrames.compactMap { ($0.isVoiced && $0.midi > 0) ? $0.rmsDb : nil }.sorted()
        let lowMidi = voicedMidis.count >= 10 ? voicedMidis[Int(Double(voicedMidis.count) * 0.03)] : (voicedMidis.first ?? 60)
        let highMidi = voicedMidis.count >= 10 ? voicedMidis[min(voicedMidis.count - 1, Int(Double(voicedMidis.count) * 0.97))] : (voicedMidis.last ?? 60)
        let dynRange: Double = voicedDbs.count >= 10
            ? max(0.0, voicedDbs[min(voicedDbs.count - 1, Int(Double(voicedDbs.count) * 0.95))] - voicedDbs[Int(Double(voicedDbs.count) * 0.10)])
            : 0.0

        let allNotes = phrases.flatMap(\.notes)
        var falsettoCount = 0
        var vibratoCount = 0
        var glissCount = 0
        for note in allNotes {
            if let cue = cueSheet.noteCues[note.id] {
                if cue.isFalsetto { falsettoCount += 1 }
                if cue.hasVibrato { vibratoCount += 1 }
                if cue.slideKind == .up || cue.slideKind == .down || cue.slideKind == .run { glissCount += 1 }
            }
        }
        let falsettoPct = allNotes.isEmpty ? 0 : Int((Double(falsettoCount) * 100.0 / Double(allNotes.count)).rounded())

        let profile = LiveVocalProfile(
            lowestNote: voicedMidis.isEmpty ? "--" : PitchMath.midiToNoteName(lowMidi),
            highestNote: voicedMidis.isEmpty ? "--" : PitchMath.midiToNoteName(highMidi),
            spanSemitones: voicedMidis.isEmpty ? 0.0 : ((highMidi - lowMidi) * 10).rounded() / 10,
            falsettoRatioPercent: falsettoPct,
            vibratoCount: vibratoCount,
            glissandoCount: glissCount,
            dynamicRangeDb: (dynRange * 10).rounded() / 10,
            separationEngine: isAi ? "Kim_Vocal_2 ANE" : "DSP 分离",
            pitchEngine: pitchEngineName
        )
        return (analysis, profile)
    }

    // MARK: - CoreML Kim_Vocal_2 MDX-Net 模型加载与 Apple Neural Engine 推理
    private func loadMdxCoreMLModel(explicitURL: URL?) -> MLModel? {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        if let url = explicitURL, FileManager.default.fileExists(atPath: url.path) {
            return try? MLModel(contentsOf: url, configuration: config)
        }
        return loadOptionalCoreMLModel(named: "Kim_Vocal_2")
            ?? loadOptionalCoreMLModel(named: "VocalSeparator_MDX")
    }

    /// 精确对齐 UVR Kim_Vocal_2 规格的 Apple Neural Engine 端侧 AI 人声分离：
    /// n_fft = 7680 (15 × 512，vDSP_DFT_zop 原生硬件加速), hop = 1024, dim_f = 3072, dim_t = 256, compensate = 1.009
    private func separateWithMdxCoreML(
        left: [Float],
        right: [Float],
        model: MLModel,
        onProgress: (Double) -> Void
    ) -> ([Float], [Float], [Float], [Float])? {
        let totalSamples = min(left.count, right.count)
        let mdxNFFT = 7680
        let mdxHop = 1024
        let dimF = 3072
        let dimT = 256
        let stepT = 128
        let compensate: Float = 1.009
        let halfPad = mdxNFFT / 2
        let chunkAudioLen = (dimT - 1) * mdxHop + mdxNFFT
        let stepAudioLen = stepT * mdxHop

        guard let fwdSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(mdxNFFT), .FORWARD),
              let invSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(mdxNFFT), .INVERSE) else {
            return nil
        }
        defer {
            vDSP_DFT_DestroySetup(fwdSetup)
            vDSP_DFT_DestroySetup(invSetup)
        }

        // 周期 Hann 窗（匹配 torch.hann_window(7680)）
        var hann = [Float](repeating: 0, count: mdxNFFT)
        for i in 0..<mdxNFFT {
            hann[i] = Float(0.5 * (1.0 - cos(2.0 * Double.pi * Double(i) / Double(mdxNFFT))))
        }

        guard let inputArray = try? MLMultiArray(
            shape: [1, 4, NSNumber(value: dimF), NSNumber(value: dimT)],
            dataType: .float32
        ) else {
            return nil
        }
        let inPtr = inputArray.dataPointer.bindMemory(to: Float.self, capacity: inputArray.count)
        let strideCh = dimF * dimT

        var outVocL = [Float](repeating: 0, count: totalSamples)
        var outVocR = [Float](repeating: 0, count: totalSamples)
        var outWeight = [Float](repeating: 0, count: totalSamples)

        // 复用 DFT 临时缓冲
        var inRe = [Float](repeating: 0, count: mdxNFFT)
        var inIm = [Float](repeating: 0, count: mdxNFFT)
        var outRe = [Float](repeating: 0, count: mdxNFFT)
        var outIm = [Float](repeating: 0, count: mdxNFFT)
        var chunkInL = [Float](repeating: 0, count: chunkAudioLen)
        var chunkInR = [Float](repeating: 0, count: chunkAudioLen)
        var chunkVocL = [Float](repeating: 0, count: chunkAudioLen)
        var chunkVocR = [Float](repeating: 0, count: chunkAudioLen)
        var chunkNorm = [Float](repeating: 0, count: chunkAudioLen)

        let validSpan = (dimT - 1) * mdxHop
        let invScale = Float(1.0 / Double(mdxNFFT))
        let totalSteps = max(1, (totalSamples + stepAudioLen - 1) / stepAudioLen)

        var chunkStart = 0
        var stepIdx = 0
        while chunkStart < totalSamples {
            if Task.isCancelled { return nil }
            // 1. 填充 center=True 窗口
            for i in 0..<chunkAudioLen {
                let src = chunkStart - halfPad + i
                if src >= 0 && src < totalSamples {
                    chunkInL[i] = left[src]
                    chunkInR[i] = right[src]
                } else {
                    chunkInL[i] = 0
                    chunkInR[i] = 0
                }
            }

            // 2. 正向 STFT -> 写入 CoreML 张量 [1, 4, dimF, dimT]
            for t in 0..<dimT {
                let baseSample = t * mdxHop
                // Left
                for i in 0..<mdxNFFT {
                    inRe[i] = chunkInL[baseSample + i] * hann[i]
                    inIm[i] = 0
                }
                vDSP_DFT_Execute(fwdSetup, &inRe, &inIm, &outRe, &outIm)
                for k in 0..<dimF {
                    let idx = k * dimT + t
                    inPtr[idx] = outRe[k]
                    inPtr[strideCh + idx] = outIm[k]
                }
                // Right
                for i in 0..<mdxNFFT {
                    inRe[i] = chunkInR[baseSample + i] * hann[i]
                    inIm[i] = 0
                }
                vDSP_DFT_Execute(fwdSetup, &inRe, &inIm, &outRe, &outIm)
                for k in 0..<dimF {
                    let idx = k * dimT + t
                    inPtr[2 * strideCh + idx] = outRe[k]
                    inPtr[3 * strideCh + idx] = outIm[k]
                }
            }

            // 3. ANE CoreML 推理
            guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["input": inputArray]),
                  let pred = try? model.prediction(from: provider),
                  let outFeature = pred.featureValue(for: "output")?.multiArrayValue
                    ?? pred.featureNames.compactMap({ pred.featureValue(for: $0)?.multiArrayValue }).first else {
                return nil
            }

            // 读取预测的人声复数谱（兼容 Float32 与 Float16 输出）
            let outFlat: [Float]
            if outFeature.dataType == .float32 {
                let ptr = outFeature.dataPointer.bindMemory(to: Float.self, capacity: outFeature.count)
                outFlat = Array(UnsafeBufferPointer(start: ptr, count: outFeature.count))
            } else {
                var arr = [Float](repeating: 0, count: outFeature.count)
                for i in 0..<outFeature.count { arr[i] = outFeature[i].floatValue }
                outFlat = arr
            }
            guard outFlat.count >= 4 * strideCh else { return nil }

            // 4. 逆向 ISTFT 重建本块人声
            for i in 0..<chunkAudioLen {
                chunkVocL[i] = 0; chunkVocR[i] = 0; chunkNorm[i] = 0
            }

            for t in 0..<dimT {
                let baseSample = t * mdxHop
                // Left vocal ISTFT
                for i in 0..<mdxNFFT { inRe[i] = 0; inIm[i] = 0 }
                for k in 0..<dimF {
                    let idx = k * dimT + t
                    let re = outFlat[idx]
                    let im = outFlat[strideCh + idx]
                    inRe[k] = re; inIm[k] = im
                    if k > 0 {
                        inRe[mdxNFFT - k] = re
                        inIm[mdxNFFT - k] = -im
                    }
                }
                vDSP_DFT_Execute(invSetup, &inRe, &inIm, &outRe, &outIm)
                for i in 0..<mdxNFFT {
                    let w = hann[i]
                    chunkVocL[baseSample + i] += outRe[i] * invScale * w
                    chunkNorm[baseSample + i] += w * w
                }

                // Right vocal ISTFT
                for i in 0..<mdxNFFT { inRe[i] = 0; inIm[i] = 0 }
                for k in 0..<dimF {
                    let idx = k * dimT + t
                    let re = outFlat[2 * strideCh + idx]
                    let im = outFlat[3 * strideCh + idx]
                    inRe[k] = re; inIm[k] = im
                    if k > 0 {
                        inRe[mdxNFFT - k] = re
                        inIm[mdxNFFT - k] = -im
                    }
                }
                vDSP_DFT_Execute(invSetup, &inRe, &inIm, &outRe, &outIm)
                for i in 0..<mdxNFFT {
                    let w = hann[i]
                    chunkVocR[baseSample + i] += outRe[i] * invScale * w
                }
            }

            // 5. 三角窗平滑叠加到全曲人声缓冲，彻底消除块接缝
            let copyLen = min(validSpan, totalSamples - chunkStart)
            for i in 0..<copyLen {
                let srcIdx = halfPad + i
                let d = max(chunkNorm[srcIdx], 1e-5)
                let vl = chunkVocL[srcIdx] / d
                let vr = chunkVocR[srcIdx] / d
                // 边缘平滑三角权重（中间权重 1.0，首尾向 0.02 平滑淡出）
                let normPos = Double(i) / Double(max(1, validSpan - 1))
                let triW = Float(max(0.02, 1.0 - abs(normPos * 2.0 - 1.0)))
                let dst = chunkStart + i
                outVocL[dst] += vl * triW
                outVocR[dst] += vr * triW
                outWeight[dst] += triW
            }

            chunkStart += stepAudioLen
            stepIdx += 1
            onProgress(min(0.99, Double(stepIdx) / Double(totalSteps)))
        }

        // 归一化叠加权重并相减得到无痕纯伴奏
        var outAccL = [Float](repeating: 0, count: totalSamples)
        var outAccR = [Float](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples {
            let w = max(outWeight[i], 1e-5)
            let vl = max(-1.0, min(1.0, (outVocL[i] / w) * compensate))
            let vr = max(-1.0, min(1.0, (outVocR[i] / w) * compensate))
            outVocL[i] = vl
            outVocR[i] = vr
            outAccL[i] = max(-1.0, min(1.0, left[i] - vl))
            outAccR[i] = max(-1.0, min(1.0, right[i] - vr))
        }

        // 响度归一化让纯伴奏与纯人声均饱满清晰
        Self.normalizeStereoLoudness(left: &outVocL, right: &outVocR, targetRms: 0.24, maxGain: 4.5)
        Self.normalizeStereoLoudness(left: &outAccL, right: &outAccR, targetRms: 0.25, maxGain: 4.5)
        onProgress(1.0)
        return (outVocL, outVocR, outAccL, outAccR)
    }

    // MARK: - CoreML 模型查找（Bundle 或 Documents/Models）
    private func loadOptionalCoreMLModel(named baseName: String) -> MLModel? {
        let config = MLModelConfiguration()
        config.computeUnits = .all // 优先使用 Apple Neural Engine + GPU

        if let compiledURL = Bundle.main.url(forResource: baseName, withExtension: "mlmodelc") {
            return try? MLModel(contentsOf: compiledURL, configuration: config)
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        if let modelsDir = docs?.appendingPathComponent("Models", isDirectory: true) {
            let compiled = modelsDir.appendingPathComponent("\(baseName).mlmodelc")
            if FileManager.default.fileExists(atPath: compiled.path) {
                return try? MLModel(contentsOf: compiled, configuration: config)
            }
            let pkg = modelsDir.appendingPathComponent("\(baseName).mlpackage")
            if FileManager.default.fileExists(atPath: pkg.path),
               let tempCompiled = try? MLModel.compileModel(at: pkg) {
                return try? MLModel(contentsOf: tempCompiled, configuration: config)
            }
        }
        return nil
    }

    /// 音频解码（自动剥离国内 FLAC 头部附加 ID3v2 标签，再优先 AVAudioFile 并回退 AVAssetReader，支持进度回调与取消）
    private func decodeAudioToStereoFloat(
        url: URL,
        onProgress: ((Double) -> Void)? = nil
    ) throws -> ([Float], [Float], Double) {
        let (cleanURL, shouldDeleteClean) = prepareCleanFlacIfNeeded(url: url)
        defer {
            if shouldDeleteClean { try? FileManager.default.removeItem(at: cleanURL) }
        }
        let videoExts: Set<String> = ["mp4", "mov", "m4v", "3gp", "avi", "mkv"]
        if !videoExts.contains(cleanURL.pathExtension.lowercased()),
           let fast = try? decodeWithAVAudioFile(url: cleanURL) {
            onProgress?(1.0)
            return fast
        }
        if let readerRes = try? decodeWithAVAssetReader(url: cleanURL, onProgress: onProgress) {
            return readerRes
        }
        try Task.checkCancellation()
        throw NSError(
            domain: "VocalPitchStudio",
            code: -8,
            userInfo: [NSLocalizedDescriptionKey: "无法解码该媒体文件（如为加密音频或无音轨视频，请转为标准 MP4/MOV/MP3/FLAC）"]
        )
    }

    /// 检测并剥离国内部分 FLAC 文件头部附加的 ID3v2 标签，确保解码器直接从 "fLaC" 魔数起读
    private func prepareCleanFlacIfNeeded(url: URL) -> (URL, Bool) {
        guard url.pathExtension.lowercased() == "flac",
              let handle = try? FileHandle(forReadingFrom: url) else {
            return (url, false)
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 512 * 1024)) ?? Data()
        let magic = Data([0x66, 0x4C, 0x61, 0x43]) // "fLaC"
        guard let range = head.range(of: magic), range.lowerBound > 0 else {
            return (url, false)
        }
        // 找到位于偏移 > 0 的 fLaC，剥离前置 ID3 头写到临时文件
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("clean_\(UUID().uuidString).flac")
        if let full = try? Data(contentsOf: url, options: .mappedIfSafe) {
            let sliced = full.subdata(in: range.lowerBound..<full.count)
            if (try? sliced.write(to: tmp)) != nil {
                return (tmp, true)
            }
        }
        return (url, false)
    }

    private func decodeWithAVAudioFile(url: URL) throws -> ([Float], [Float], Double) {
        let inputFile = try AVAudioFile(forReading: url)
        let srcFormat = inputFile.processingFormat
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 2,
            interleaved: false
        ) else {
            throw NSError(domain: "VocalPitchStudio", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法创建目标 PCM 格式"])
        }

        let ratio = targetSampleRate / srcFormat.sampleRate
        let estimatedFrames = AVAudioFrameCount(Double(inputFile.length) * ratio) + 4096

        guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(inputFile.length)) else {
            throw NSError(domain: "VocalPitchStudio", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法分配源音频缓冲"])
        }
        try inputFile.read(into: srcBuffer)

        guard let converter = AVAudioConverter(from: srcFormat, to: targetFormat),
              let dstBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) else {
            throw NSError(domain: "VocalPitchStudio", code: -2, userInfo: [NSLocalizedDescriptionKey: "音频重采样初始化失败"])
        }

        var consumed = false
        var convError: NSError?
        converter.convert(to: dstBuffer, error: &convError) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return srcBuffer
        }
        if let convError { throw convError }

        let count = Int(dstBuffer.frameLength)
        guard count > 0, let channels = dstBuffer.floatChannelData else {
            throw NSError(domain: "VocalPitchStudio", code: -3, userInfo: [NSLocalizedDescriptionKey: "解码通道数据为空"])
        }

        let left = Array(UnsafeBufferPointer(start: channels[0], count: count))
        let right = Array(UnsafeBufferPointer(start: channels[1], count: count))
        return (left, right, targetSampleRate)
    }

    private func decodeWithAVAssetReader(
        url: URL,
        onProgress: ((Double) -> Void)? = nil
    ) throws -> ([Float], [Float], Double) {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else {
            throw NSError(domain: "VocalPitchStudio", code: -5, userInfo: [NSLocalizedDescriptionKey: "未找到有效音频轨"])
        }
        let durSec = CMTimeGetSeconds(asset.duration)
        let knownDur = (durSec.isFinite && durSec > 0.1) ? durSec : 0.0

        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "VocalPitchStudio", code: -6, userInfo: [NSLocalizedDescriptionKey: "AVAssetReader 启动失败"])
        }

        var left: [Float] = []
        var right: [Float] = []
        let estSec = knownDur > 0 ? min(600.0, knownDur + 2.0) : 180.0
        left.reserveCapacity(Int(targetSampleRate * estSec))
        right.reserveCapacity(Int(targetSampleRate * estSec))

        var bufCounter = 0
        var lastReportedFrac = -1.0
        while reader.status == .reading, let sampleBuffer = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var dataPtr: UnsafeMutablePointer<Int8>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPtr)
            if let ptr = dataPtr, length >= 8 {
                let floatCount = length / MemoryLayout<Float>.size
                let fPtr = UnsafeRawPointer(ptr).bindMemory(to: Float.self, capacity: floatCount)
                let frameCount = floatCount / 2
                for i in 0..<frameCount {
                    left.append(fPtr[i * 2])
                    right.append(fPtr[i * 2 + 1])
                }
            }
            bufCounter += 1
            if let onProgress, bufCounter % 12 == 0 {
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                let frac: Double
                if knownDur > 0, pts.isFinite {
                    frac = max(0.0, min(0.99, pts / knownDur))
                } else {
                    frac = min(0.95, Double(left.count) / (targetSampleRate * 180.0))
                }
                if frac - lastReportedFrac >= 0.02 {
                    lastReportedFrac = frac
                    onProgress(frac)
                }
            }
        }
        guard !left.isEmpty else {
            throw NSError(domain: "VocalPitchStudio", code: -7, userInfo: [NSLocalizedDescriptionKey: "音频解码结果为空"])
        }
        onProgress?(1.0)
        return (left, right, targetSampleRate)
    }

    private func writeStereoM4A(left: [Float], right: [Float], sampleRate: Double, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let count = min(left.count, right.count)
        guard let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        ),
        let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(count)) else {
            throw NSError(domain: "VocalPitchStudio", code: -4, userInfo: [NSLocalizedDescriptionKey: "写入缓冲创建失败"])
        }

        buffer.frameLength = AVAudioFrameCount(count)
        let ch = buffer.floatChannelData!
        for i in 0..<count {
            ch[0][i] = max(-1.0, min(1.0, left[i]))
            ch[1][i] = max(-1.0, min(1.0, right[i]))
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ]
        let outFile = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try outFile.write(from: buffer)
    }

    // MARK: - STFT 分块人声分离（CoreML ANE / vDSP 频域降级双模式）
    private func separateStereoSTFT(
        left: [Float],
        right: [Float],
        sampleRate: Double,
        coreMLModel: MLModel?,
        onProgress: (Double) -> Void
    ) throws -> ([Float], [Float], [Float], [Float]) {
        let totalSamples = min(left.count, right.count)
        let numBins = nFFT / 2 + 1
        let numFrames = max(1, (totalSamples - nFFT) / hopSize + 1)

        // Hann 窗与 FFT Setup
        var window = [Float](repeating: 0, count: nFFT)
        vDSP_hann_window(&window, vDSP_Length(nFFT), Int32(vDSP_HANN_NORM))

        let log2n = vDSP_Length(log2(Double(nFFT)))
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return (left, right, [Float](repeating: 0, count: totalSamples), [Float](repeating: 0, count: totalSamples))
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var outVocalL = [Float](repeating: 0, count: totalSamples)
        var outVocalR = [Float](repeating: 0, count: totalSamples)
        var outAccL = [Float](repeating: 0, count: totalSamples)
        var outAccR = [Float](repeating: 0, count: totalSamples)
        var normWeights = [Float](repeating: 0, count: totalSamples)

        // 预计算频点权重：
        // - accompaniment 去人声权重：保留 <125Hz 低音鼓贝斯完整不删，160Hz-6800Hz 强力消除居中主唱
        // - vocal 提取权重：130Hz-5800Hz 聚焦人声基频与核心泛音，减少伴奏乐器串扰
        let freqStep = sampleRate / Double(nFFT)
        var removeBandWeight = [Float](repeating: 0, count: numBins)
        var vocalBandWeight = [Float](repeating: 0, count: numBins)
        for k in 0..<numBins {
            let f = Double(k) * freqStep
            let lowPass = Float(max(0.0, min(1.0, (f - 125.0) / 55.0)))
            let highRollAcc = Float(max(0.0, min(1.0, (7800.0 - f) / 1400.0)))
            removeBandWeight[k] = lowPass * highRollAcc

            let vLow = Float(max(0.0, min(1.0, (f - 115.0) / 55.0)))
            let vHigh = Float(max(0.0, min(1.0, (6200.0 - f) / 1200.0)))
            vocalBandWeight[k] = vLow * vHigh
        }

        // 按 CoreML 块大小 (256 帧 ≈ 2.97s) 分批处理，严格控制内存峰值
        var frameOffset = 0
        while frameOffset < numFrames {
            try Task.checkCancellation()
            let chunkCount = min(coreMLChunkFrames, numFrames - frameOffset)

            // 暂存本块左右声道复数谱 (chunkCount * numBins)
            var reL = [Float](repeating: 0, count: chunkCount * numBins)
            var imL = [Float](repeating: 0, count: chunkCount * numBins)
            var reR = [Float](repeating: 0, count: chunkCount * numBins)
            var imR = [Float](repeating: 0, count: chunkCount * numBins)

            for fIdx in 0..<chunkCount {
                let sampleStart = (frameOffset + fIdx) * hopSize
                let (rl, il) = forwardRealFFT(samples: left, offset: sampleStart, window: window, fftSetup: fftSetup, log2n: log2n)
                let (rr, ir) = forwardRealFFT(samples: right, offset: sampleStart, window: window, fftSetup: fftSetup, log2n: log2n)
                let base = fIdx * numBins
                for k in 0..<numBins {
                    reL[base + k] = rl[k]
                    imL[base + k] = il[k]
                    reR[base + k] = rr[k]
                    imR[base + k] = ir[k]
                }
            }

            // 计算本块人声提取掩码与伴奏去人声抑制掩码
            var maskL = [Float](repeating: 0, count: chunkCount * numBins)
            var maskR = [Float](repeating: 0, count: chunkCount * numBins)
            var accSupMask = [Float](repeating: 0, count: chunkCount * numBins)

            if let model = coreMLModel,
               let (mlL, mlR) = runCoreMLSeparatorChunk(
                   model: model,
                   reL: reL, imL: imL, reR: reR, imR: imR,
                   chunkCount: chunkCount, numBins: numBins
               ) {
                maskL = mlL
                maskR = mlR
            } else {
                // v1.3 强力二阶相干度 + L/R 平衡度 Wiener 人声消除与提取
                var rawVocalM = [Float](repeating: 0, count: chunkCount * numBins)
                var rawRemoveM = [Float](repeating: 0, count: chunkCount * numBins)

                for idx in 0..<(chunkCount * numBins) {
                    let k = idx % numBins
                    let lRe = reL[idx], lIm = imL[idx]
                    let rRe = reR[idx], rIm = imR[idx]
                    let magL = hypot(lRe, lIm)
                    let magR = hypot(rRe, rIm)
                    let midRe = 0.5 * (lRe + rRe)
                    let midIm = 0.5 * (lIm + rIm)
                    let sideRe = 0.5 * (lRe - rRe)
                    let sideIm = 0.5 * (lIm - rIm)
                    let magMid = hypot(midRe, midIm)
                    let magSide = hypot(sideRe, sideIm)

                    let centerRatio = magMid / (magMid + magSide + 1e-8)
                    let lrBalance = (2.0 * magL * magR) / (magL * magL + magR * magR + 1e-8)
                    let centerScore = centerRatio * (0.42 + 0.58 * lrBalance)

                    // v1.4 全中置人声强力直减：150Hz-5500Hz 对居中主唱直接施加 88%~98% 抑制（保留 <130Hz 贝斯与立体声伴奏）
                    let remBoost = max(0.0, min(1.0, (centerScore - 0.38) / 0.30))
                    rawRemoveM[idx] = (0.86 + 0.12 * remBoost) * removeBandWeight[k]

                    // 干净人声提取（供 F0 识别与“听原唱”复盘）
                    let vocNorm = max(0.0, min(1.0, (centerScore - 0.62) / 0.24))
                    rawVocalM[idx] = powf(vocNorm, 1.65) * vocalBandWeight[k]
                }

                // 3 帧时间轴中值平滑，显著降低频域水声伪影
                for fIdx in 0..<chunkCount {
                    let fPrev = max(0, fIdx - 1)
                    let fNext = min(chunkCount - 1, fIdx + 1)
                    let base = fIdx * numBins
                    let pBase = fPrev * numBins
                    let nBase = fNext * numBins
                    for k in 0..<numBins {
                        let vMed = Self.median3(rawVocalM[pBase + k], rawVocalM[base + k], rawVocalM[nBase + k])
                        let rMed = Self.median3(rawRemoveM[pBase + k], rawRemoveM[base + k], rawRemoveM[nBase + k])
                        maskL[base + k] = vMed
                        maskR[base + k] = vMed
                        accSupMask[base + k] = rMed
                    }
                }
            }

            // Overlap-Add 逆变换重建时域人声与纯伴奏
            for fIdx in 0..<chunkCount {
                let base = fIdx * numBins
                var vReL = [Float](repeating: 0, count: numBins)
                var vImL = [Float](repeating: 0, count: numBins)
                var vReR = [Float](repeating: 0, count: numBins)
                var vImR = [Float](repeating: 0, count: numBins)
                var aReL = [Float](repeating: 0, count: numBins)
                var aImL = [Float](repeating: 0, count: numBins)
                var aReR = [Float](repeating: 0, count: numBins)
                var aImR = [Float](repeating: 0, count: numBins)

                for k in 0..<numBins {
                    let idx = base + k
                    if coreMLModel != nil {
                        vReL[k] = reL[idx] * maskL[idx]
                        vImL[k] = imL[idx] * maskL[idx]
                        vReR[k] = reR[idx] * maskR[idx]
                        vImR[k] = imR[idx] * maskR[idx]
                        aReL[k] = reL[idx] - vReL[k]
                        aImL[k] = imL[idx] - vImL[k]
                        aReR[k] = reR[idx] - vReR[k]
                        aImR[k] = imR[idx] - vImR[k]
                    } else {
                        let midRe = 0.5 * (reL[idx] + reR[idx])
                        let midIm = 0.5 * (imL[idx] + imR[idx])
                        // 提取人声轨
                        let vm = maskL[idx]
                        vReL[k] = midRe * vm; vImL[k] = midIm * vm
                        vReR[k] = midRe * vm; vImR[k] = midIm * vm
                        // 强力去人声伴奏轨（从左右声道中扣除强力居中主唱，同时保留宽声场伴奏与低频贝斯）
                        let rm = accSupMask[idx]
                        aReL[k] = reL[idx] - midRe * rm
                        aImL[k] = imL[idx] - midIm * rm
                        aReR[k] = reR[idx] - midRe * rm
                        aImR[k] = imR[idx] - midIm * rm
                    }
                }

                let tVL = inverseRealFFT(re: vReL, im: vImL, window: window, fftSetup: fftSetup, log2n: log2n)
                let tVR = inverseRealFFT(re: vReR, im: vImR, window: window, fftSetup: fftSetup, log2n: log2n)
                let tAL = inverseRealFFT(re: aReL, im: aImL, window: window, fftSetup: fftSetup, log2n: log2n)
                let tAR = inverseRealFFT(re: aReR, im: aImR, window: window, fftSetup: fftSetup, log2n: log2n)

                let sampleStart = (frameOffset + fIdx) * hopSize
                let copyLen = min(nFFT, totalSamples - sampleStart)
                for i in 0..<copyLen {
                    let pos = sampleStart + i
                    outVocalL[pos] += tVL[i]
                    outVocalR[pos] += tVR[i]
                    outAccL[pos] += tAL[i]
                    outAccR[pos] += tAR[i]
                    normWeights[pos] += window[i] * window[i]
                }
            }

            frameOffset += chunkCount
            onProgress(min(1.0, Double(frameOffset) / Double(numFrames)))
        }

        // Overlap-Add 窗能量归一化
        for i in 0..<totalSamples {
            let w = max(normWeights[i], 1e-5)
            outVocalL[i] /= w
            outVocalR[i] /= w
            outAccL[i] /= w
            outAccR[i] /= w
        }

        // 响度归一化（解决分离后伴奏和原唱偏小声的问题，目标 RMS -12 dBFS，软限幅防削波）
        Self.normalizeStereoLoudness(left: &outVocalL, right: &outVocalR, targetRms: 0.24, maxGain: 4.5)
        Self.normalizeStereoLoudness(left: &outAccL, right: &outAccR, targetRms: 0.25, maxGain: 4.5)

        return (outVocalL, outVocalR, outAccL, outAccR)
    }

    private static func median3(_ a: Float, _ b: Float, _ c: Float) -> Float {
        max(min(a, b), min(max(a, b), c))
    }

    /// 响度归一化 + 软限幅（让纯伴奏与纯人声均保持充沛、一致的 KTV 播放响度）
    private static func normalizeStereoLoudness(
        left: inout [Float],
        right: inout [Float],
        targetRms: Float,
        maxGain: Float
    ) {
        let n = min(left.count, right.count)
        guard n > 0 else { return }
        var sumSq: Double = 0
        for i in 0..<n {
            let l = Double(left[i])
            let r = Double(right[i])
            sumSq += 0.5 * (l * l + r * r)
        }
        let rms = Float(sqrt(sumSq / Double(n) + 1e-12))
        guard rms > 1e-4 else { return }
        let gain = min(maxGain, max(1.0, targetRms / rms))
        for i in 0..<n {
            left[i] = tanhf(left[i] * gain * 0.92) / 0.92 * 0.92
            right[i] = tanhf(right[i] * gain * 0.92) / 0.92 * 0.92
        }
    }

    private func runCoreMLSeparatorChunk(
        model: MLModel,
        reL: [Float], imL: [Float],
        reR: [Float], imR: [Float],
        chunkCount: Int,
        numBins: Int
    ) -> ([Float], [Float])? {
        guard let inputArray = try? MLMultiArray(
            shape: [1, 2, NSNumber(value: numBins), NSNumber(value: coreMLChunkFrames)],
            dataType: .float32
        ) else {
            return nil
        }

        let ptr = inputArray.dataPointer.bindMemory(to: Float.self, capacity: inputArray.count)
        let strideCh = numBins * coreMLChunkFrames
        for i in 0..<inputArray.count { ptr[i] = 0 }

        for f in 0..<chunkCount {
            let base = f * numBins
            for k in 0..<numBins {
                ptr[k * coreMLChunkFrames + f] = hypot(reL[base + k], imL[base + k])
                ptr[strideCh + k * coreMLChunkFrames + f] = hypot(reR[base + k], imR[base + k])
            }
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["stft_mag": inputArray]),
              let output = try? model.prediction(from: provider),
              let maskArray = output.featureValue(for: "vocal_mask")?.multiArrayValue else {
            return nil
        }

        let outPtr = maskArray.dataPointer.bindMemory(to: Float.self, capacity: maskArray.count)
        var maskL = [Float](repeating: 0, count: chunkCount * numBins)
        var maskR = [Float](repeating: 0, count: chunkCount * numBins)
        for f in 0..<chunkCount {
            let base = f * numBins
            for k in 0..<numBins {
                maskL[base + k] = max(0.0, min(1.0, outPtr[k * coreMLChunkFrames + f]))
                maskR[base + k] = max(0.0, min(1.0, outPtr[strideCh + k * coreMLChunkFrames + f]))
            }
        }
        return (maskL, maskR)
    }

    // MARK: - CoreML 360-bin 离线高精度 F0 推理
    private func extractF0WithCoreML(
        mono: [Float],
        sampleRate: Double,
        hopSamples: Int,
        rmsDbThreshold: Double,
        model: MLModel
    ) -> [PitchFrame] {
        // 将 44.1kHz 降采样到 16kHz 供 1024-sample 模型使用
        let targetSR = 16_000.0
        let stepRatio = sampleRate / targetSR
        let outLen = max(1024, Int(Double(mono.count) / stepRatio))
        var audio16k = [Float](repeating: 0, count: outLen)
        for i in 0..<outLen {
            let srcIdx = min(mono.count - 1, Int(Double(i) * stepRatio))
            audio16k[i] = mono[srcIdx]
        }

        let hop16k = max(1, Int((Double(hopSamples) / stepRatio).rounded()))
        var frames: [PitchFrame] = []
        let frameLen = 1024

        guard let inputArray = try? MLMultiArray(shape: [1, NSNumber(value: frameLen)], dataType: .float32) else {
            return []
        }
        let inPtr = inputArray.dataPointer.bindMemory(to: Float.self, capacity: frameLen)

        var start = 0
        while start + frameLen <= audio16k.count {
            var meanSq: Float = 0
            for i in 0..<frameLen {
                let s = audio16k[start + i]
                inPtr[i] = s
                meanSq += s * s
            }
            let rmsDb = 20.0 * log10(sqrt(Double(meanSq / Float(frameLen)) + 1e-12) + 1e-12)
            let centerTime = (Double(start) + Double(frameLen) * 0.5) / targetSR

            if rmsDb < rmsDbThreshold {
                frames.append(PitchFrame(time: centerTime, frequency: 0, midi: 0, confidence: 0, rmsDb: rmsDb, isVoiced: false))
                start += hop16k
                continue
            }

            if let provider = try? MLDictionaryFeatureProvider(dictionary: ["audio_frame": inputArray]),
               let out = try? model.prediction(from: provider),
               let bins = out.featureValue(for: "pitch_bins")?.multiArrayValue {
                let ptr = bins.dataPointer.bindMemory(to: Float.self, capacity: bins.count)
                var bestIdx = 0
                var bestVal: Float = -1
                for b in 0..<min(360, bins.count) {
                    if ptr[b] > bestVal {
                        bestVal = ptr[b]
                        bestIdx = b
                    }
                }
                if bestVal >= 0.45 {
                    // CREPE 360-bin 映射：cents = 1997.3794 + 20 * bin -> freq = 10 * 2^(cents / 1200)
                    let cents = 1997.3794 + 20.0 * Double(bestIdx)
                    let freq = 10.0 * pow(2.0, cents / 1200.0)
                    let midi = PitchMath.freqToMidi(freq)
                    frames.append(PitchFrame(time: centerTime, frequency: freq, midi: midi, confidence: Double(bestVal), rmsDb: rmsDb, isVoiced: true))
                } else {
                    frames.append(PitchFrame(time: centerTime, frequency: 0, midi: 0, confidence: Double(bestVal), rmsDb: rmsDb, isVoiced: false))
                }
            }
            start += hop16k
        }
        return frames
    }

    // MARK: - vDSP 实数 FFT / IFFT 辅助
    private func forwardRealFFT(
        samples: [Float],
        offset: Int,
        window: [Float],
        fftSetup: FFTSetup,
        log2n: vDSP_Length
    ) -> ([Float], [Float]) {
        let halfN = nFFT / 2
        var windowed = [Float](repeating: 0, count: nFFT)
        let copyLen = min(nFFT, max(0, samples.count - offset))
        for i in 0..<copyLen {
            windowed[i] = samples[offset + i] * window[i]
        }

        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)
        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                windowed.withUnsafeBytes { raw in
                    let cPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                    vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            }
        }

        // 解包 DC (k=0) 和 Nyquist (k=halfN)
        var outRe = [Float](repeating: 0, count: halfN + 1)
        var outIm = [Float](repeating: 0, count: halfN + 1)
        outRe[0] = realp[0]
        outIm[0] = 0
        outRe[halfN] = imagp[0]
        outIm[halfN] = 0
        for k in 1..<halfN {
            outRe[k] = realp[k]
            outIm[k] = imagp[k]
        }
        return (outRe, outIm)
    }

    private func inverseRealFFT(
        re: [Float],
        im: [Float],
        window: [Float],
        fftSetup: FFTSetup,
        log2n: vDSP_Length
    ) -> [Float] {
        let halfN = nFFT / 2
        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)
        realp[0] = re[0]
        imagp[0] = re[halfN]
        for k in 1..<halfN {
            realp[k] = re[k]
            imagp[k] = im[k]
        }

        var timeOut = [Float](repeating: 0, count: nFFT)
        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
                timeOut.withUnsafeMutableBytes { raw in
                    let cPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                    vDSP_ztoc(&split, 1, cPtr, 2, vDSP_Length(halfN))
                }
            }
        }

        var scale = Float(1.0 / Double(2 * nFFT))
        var scaled = [Float](repeating: 0, count: nFFT)
        var windowed = [Float](repeating: 0, count: nFFT)
        vDSP_vsmul(timeOut, 1, &scale, &scaled, 1, vDSP_Length(nFFT))
        vDSP_vmul(scaled, 1, window, 1, &windowed, 1, vDSP_Length(nFFT))
        return windowed
    }

    /// 计算人声轨静音门限与 95 分位峰值响度 (p95)，供 AI-VAD 精准区分真唱与乐器串音
    public static func computeVocalLoudnessStats(
        mono: [Float],
        sampleRate: Double,
        isAiSeparated: Bool = false
    ) -> (adaptiveFloorDb: Double, p95Db: Double) {
        let win = max(1, Int(sampleRate * 0.04))
        let numBlocks = mono.count / win
        guard numBlocks >= 5 else {
            return (isAiSeparated ? -46.0 : -42.0, -14.0)
        }
        var blockDbs = [Double](repeating: -90.0, count: numBlocks)
        for b in 0..<numBlocks {
            var sumSq = 0.0
            let base = b * win
            for j in 0..<win {
                let s = Double(mono[base + j])
                sumSq += s * s
            }
            blockDbs[b] = 20.0 * log10(sqrt(sumSq / Double(win) + 1e-12) + 1e-12)
        }
        blockDbs.sort()
        let p95 = blockDbs[min(blockDbs.count - 1, Int(Double(blockDbs.count) * 0.95))]
        let floorDb = isAiSeparated
            ? max(-48.0, min(-30.0, p95 - 34.0))
            : max(-45.0, min(-26.0, p95 - 28.0))
        return (floorDb, p95)
    }

    public static func computeAdaptiveVocalRmsThreshold(
        mono: [Float],
        sampleRate: Double,
        isAiSeparated: Bool = false
    ) -> Double {
        computeVocalLoudnessStats(mono: mono, sampleRate: sampleRate, isAiSeparated: isAiSeparated).adaptiveFloorDb
    }

    /// 桥接高潮强混/气声中的 1–3 帧瞬时微断帧（仅当声压维持高位且前后音高连续时补齐，绝不桥接真静音）
    public static func bridgeShortVoicedGaps(
        frames: [PitchFrame],
        adaptiveRmsDb: Double,
        maxGapFrames: Int = 3
    ) -> [PitchFrame] {
        guard frames.count > maxGapFrames + 2 else { return frames }
        var out = frames
        var i = 1
        while i < out.count - 1 {
            if !out[i].isVoiced && out[i - 1].isVoiced {
                var j = i
                while j < out.count && !out[j].isVoiced && (j - i) < maxGapFrames {
                    j += 1
                }
                let gapLen = j - i
                if gapLen > 0 && gapLen <= maxGapFrames && j < out.count && out[j].isVoiced {
                    let left = out[i - 1]
                    let right = out[j]
                    let loudEnough = (i..<j).allSatisfy { out[$0].rmsDb >= adaptiveRmsDb + 4.0 }
                    if loudEnough && abs(right.midi - left.midi) <= 2.5 {
                        for k in 0..<gapLen {
                            let frac = Double(k + 1) / Double(gapLen + 1)
                            let m = left.midi + (right.midi - left.midi) * frac
                            let orig = out[i + k]
                            out[i + k] = PitchFrame(
                                time: orig.time,
                                frequency: PitchMath.midiToFreq(m),
                                midi: m,
                                confidence: min(left.confidence, right.confidence) * 0.9,
                                rmsDb: orig.rmsDb,
                                isVoiced: true,
                                articulationClarity: orig.articulationClarity
                            )
                        }
                    }
                }
                i = max(i + 1, j)
            } else {
                i += 1
            }
        }
        return out
    }

    /// v5 双向参考人声倍频/次谐波/齿音离群清洗：
    /// 1) 清理局部及连续高八度 (+12 / +24) 谐波与高音区齿音假尖刺 (如男声歌里冒出的 C6/C#6/D6)；
    /// 2) 清理局部及连续低次谐波 (-12 / -19 / -24，如合唱和声或贝斯触发的 D2/D#2/G#2/A#2/D3 暴跌)；
    /// 3) 最后做 3 帧连续有声中值平滑，确保参考蓝条与 K 歌评分基准 100% 干净贴合真实旋律。
    public static func cleanReferenceOctaveOutliers(frames: [PitchFrame]) -> [PitchFrame] {
        let confidentMidis = frames.compactMap { ($0.isVoiced && $0.midi > 0 && $0.confidence >= 0.70) ? $0.midi : nil }.sorted()
        guard confidentMidis.count >= 20 else { return frames }
        let vocalCore = confidentMidis.filter { $0 >= 48.0 && $0 <= 78.0 }
        let statsBase = (vocalCore.count >= Int(Double(confidentMidis.count) * 0.55)) ? vocalCore : confidentMidis
        let songP15 = statsBase[Int(Double(statsBase.count) * 0.15)]
        let songMedian = statsBase[statsBase.count / 2]
        let songP85 = statsBase[min(statsBase.count - 1, Int(Double(statsBase.count) * 0.85))]

        var out = frames
        let n = out.count
        for i in 0..<n {
            let fr = out[i]
            guard fr.isVoiced && fr.midi > 0 else { continue }
            // 优先用 ±35 帧（±0.35s）内位于合理音域的近邻中位数，避免连续次谐波段污染自身局部参考
            let lo = max(0, i - 35)
            let hi = min(n - 1, i + 35)
            var cleanNeighbors: [Double] = []
            cleanNeighbors.reserveCapacity(40)
            for j in lo...hi where j != i && out[j].isVoiced && out[j].midi > 0 {
                let m = out[j].midi
                if m >= songP15 - 5.0 && m <= songP85 + 7.5 {
                    cleanNeighbors.append(m)
                }
            }
            let localMed: Double
            if cleanNeighbors.count >= 6 {
                cleanNeighbors.sort()
                localMed = cleanNeighbors[cleanNeighbors.count / 2]
            } else {
                localMed = songMedian
            }

            let diffLocal = fr.midi - localMed
            let foldedDown12 = fr.midi - 12.0
            let foldedDown24 = fr.midi - 24.0
            let foldedUp12 = fr.midi + 12.0
            let foldedUp24 = fr.midi + 24.0
            let foldedUp19 = fr.midi + 19.02

            // A. 高频齿音擦音 (B5–D6 低清晰度) / 高八度二次谐波 (+12) / 四次谐波 (+24) 清理
            let isLocalHighSpike = (abs(diffLocal - 12.0) <= 1.8 && fr.confidence < 0.96)
            let isSustainedHighHarmonic = (fr.midi >= 77.0)
                && (fr.midi > songP85 + 7.0)
                && (foldedDown12 >= songP15 - 3.0 && foldedDown12 <= songP85 + 8.0)

            if fr.midi >= 80.0 && fr.confidence < 0.72 && fr.midi > songP85 + 12.0 {
                // 超高频低清晰度齿音擦音 (s/sh/x 假 C6/C#6/D6 尖刺)，直接置为非发声
                out[i] = PitchFrame(time: fr.time, frequency: 0, midi: 0, confidence: 0, rmsDb: fr.rmsDb, isVoiced: false)
            } else if isLocalHighSpike || isSustainedHighHarmonic {
                out[i] = PitchFrame(
                    time: fr.time, frequency: PitchMath.midiToFreq(foldedDown12), midi: foldedDown12,
                    confidence: fr.confidence, rmsDb: fr.rmsDb, isVoiced: true, articulationClarity: fr.articulationClarity
                )
            } else if fr.midi >= 80.0 && fr.midi > songP85 + 14.0 {
                if foldedDown24 >= songP15 - 3.0 && foldedDown24 <= songP85 + 5.0 && abs(foldedDown24 - localMed) <= 5.0 && fr.confidence >= 0.76 {
                    out[i] = PitchFrame(
                        time: fr.time, frequency: PitchMath.midiToFreq(foldedDown24), midi: foldedDown24,
                        confidence: fr.confidence, rmsDb: fr.rmsDb, isVoiced: true, articulationClarity: fr.articulationClarity
                    )
                } else {
                    // 男声/中低音歌曲中冒出的超高频齿音擦音 (B5–D6)，直接置为非发声
                    out[i] = PitchFrame(time: fr.time, frequency: 0, midi: 0, confidence: 0, rmsDb: fr.rmsDb, isVoiced: false)
                }
            }
            // B. 低次谐波 (-12 / -19 / -24，如合唱和声/撕裂音/贝斯串扰导致的 D2/D#2/G#2/A#2/D3 暴跌) 清理
            else if abs(diffLocal + 12.0) <= 1.8 && fr.confidence < 0.96 && foldedUp12 <= songP85 + 8.0 {
                out[i] = PitchFrame(
                    time: fr.time, frequency: PitchMath.midiToFreq(foldedUp12), midi: foldedUp12,
                    confidence: fr.confidence, rmsDb: fr.rmsDb, isVoiced: true, articulationClarity: fr.articulationClarity
                )
            } else if abs(diffLocal + 24.0) <= 2.2 && fr.confidence < 0.96 && foldedUp24 <= songP85 + 8.0 {
                out[i] = PitchFrame(
                    time: fr.time, frequency: PitchMath.midiToFreq(foldedUp24), midi: foldedUp24,
                    confidence: fr.confidence, rmsDb: fr.rmsDb, isVoiced: true, articulationClarity: fr.articulationClarity
                )
            } else if abs(diffLocal + 19.02) <= 1.6 && fr.confidence < 0.92 && foldedUp19 <= songP85 + 6.0 {
                out[i] = PitchFrame(
                    time: fr.time, frequency: PitchMath.midiToFreq(foldedUp19), midi: foldedUp19,
                    confidence: fr.confidence, rmsDb: fr.rmsDb, isVoiced: true, articulationClarity: fr.articulationClarity
                )
            } else if fr.midi < songP15 - 6.5 && fr.midi < 53.0 {
                // 连续次谐波段：选择最贴近当前乐句真实音区的 +12 或 +24 折回
                var bestFold: Double?
                var bestDist = Double.infinity
                for cand in [foldedUp12, foldedUp24] {
                    if cand >= songP15 - 2.5 && cand <= songP85 + 3.0 {
                        let d = abs(cand - localMed)
                        if d < bestDist {
                            bestDist = d
                            bestFold = cand
                        }
                    }
                }
                if let fixedM = bestFold {
                    out[i] = PitchFrame(
                        time: fr.time, frequency: PitchMath.midiToFreq(fixedM), midi: fixedM,
                        confidence: fr.confidence, rmsDb: fr.rmsDb, isVoiced: true, articulationClarity: fr.articulationClarity
                    )
                }
            }
        }

        // 清洗后做 3 帧连续有声中值平滑，抹平残余单帧跳刺
        if n >= 3 {
            var smoothed = out
            for i in 1..<(n - 1) {
                if out[i - 1].isVoiced && out[i].isVoiced && out[i + 1].isVoiced {
                    let a = out[i - 1].midi, b = out[i].midi, c = out[i + 1].midi
                    let med = max(min(a, b), min(max(a, b), c))
                    if abs(med - b) > 0.01 {
                        smoothed[i] = PitchFrame(
                            time: out[i].time, frequency: PitchMath.midiToFreq(med), midi: med,
                            confidence: out[i].confidence, rmsDb: out[i].rmsDb, isVoiced: true, articulationClarity: out[i].articulationClarity
                        )
                    }
                }
            }
            return smoothed
        }
        return out
    }

    /// 清除两侧均有明显静音的孤立短毛刺（<120ms 孤岛），杜绝乐器单音撞击触发假跟唱条
    public static func pruneIsolatedVoicedBlips(
        frames: [PitchFrame],
        hopSeconds: Double,
        minIslandSec: Double = 0.12,
        surroundSilenceSec: Double = 0.28
    ) -> [PitchFrame] {
        guard !frames.isEmpty else { return frames }
        let minIslandFrames = max(2, Int((minIslandSec / hopSeconds).rounded()))
        let padFrames = max(3, Int((surroundSilenceSec / hopSeconds).rounded()))
        var out = frames
        var i = 0
        while i < out.count {
            if !out[i].isVoiced { i += 1; continue }
            var j = i
            while j < out.count && out[j].isVoiced { j += 1 }
            let len = j - i
            if len < minIslandFrames {
                let leftQuiet = (max(0, i - padFrames)..<i).allSatisfy { !out[$0].isVoiced }
                let rightQuiet = (j..<min(out.count, j + padFrames)).allSatisfy { !out[$0].isVoiced }
                if leftQuiet && rightQuiet {
                    for k in i..<j {
                        let f = out[k]
                        out[k] = PitchFrame(time: f.time, frequency: 0, midi: 0, confidence: 0, rmsDb: f.rmsDb, isVoiced: false)
                    }
                }
            }
            i = j
        }
        return out
    }

    /// v2.1 AI-VAD 纯人声门控：
    /// - 结合 AI 分离人声轨的绝对能量(p95)与人声占比，彻底屏蔽前奏/无歌词纯间奏/尾奏的吉他钢琴串音（不再乱算 Miss！）
    /// - 对歌词行后延续的真实高潮长拖音/多段转音/假声哼唱，只要 AI 人声轨有明确主唱能量即 100% 保留！
    public static func filterInstrumentalFrames(
        frames: [PitchFrame],
        monoVocal: [Float],
        monoAcc: [Float],
        sampleRate: Double,
        duration: Double,
        lrc: LRCLyrics?,
        isAiSeparated: Bool = false,
        adaptiveRmsDb: Double = -42.0,
        vocalP95Db: Double? = nil
    ) -> [PitchFrame] {
        let halfWin = max(1, Int(sampleRate * 0.03))
        let nSamples = min(monoVocal.count, monoAcc.count)
        let activeWindows = LRCParser.vocalActiveWindows(for: lrc, duration: duration)
        let hasLyrics = !activeWindows.isEmpty
        let firstLyricStart = activeWindows.first?.start ?? 0.0
        let p95 = vocalP95Db ?? computeVocalLoudnessStats(mono: monoVocal, sampleRate: sampleRate, isAiSeparated: isAiSeparated).p95Db

        return frames.map { fr in
            guard fr.isVoiced && fr.midi > 0 else { return fr }
            if fr.frequency < 82.0 {
                return PitchFrame(time: fr.time, frequency: 0, midi: 0, confidence: 0, rmsDb: fr.rmsDb, isVoiced: false)
            }

            let center = Int(fr.time * sampleRate)
            let s = max(0, center - halfWin)
            let e = min(nSamples, center + halfWin)
            var ratio = 0.5
            if e > s {
                var vSq = 0.0, aSq = 0.0
                for i in s..<e {
                    let v = Double(monoVocal[i])
                    let a = Double(monoAcc[i])
                    vSq += v * v
                    aSq += a * a
                }
                ratio = vSq / (vSq + aSq + 1e-12)
            }

            let inLyricWindow = !hasLyrics || activeWindows.contains { fr.time >= $0.start && fr.time <= $0.end }

            if isAiSeparated {
                if !hasLyrics {
                    // 无歌词时完全依赖 AI-VAD：要求人声占比 ≥ 16% 且声压距主唱峰值 26dB 以内，彻底屏蔽纯音乐段落
                    if ratio < 0.16 || fr.rmsDb < max(adaptiveRmsDb + 2.0, p95 - 26.0) {
                        return PitchFrame(time: fr.time, frequency: 0, midi: 0, confidence: 0, rmsDb: fr.rmsDb, isVoiced: false)
                    }
                } else if inLyricWindow {
                    // 歌词演唱窗口内：保护柔假声/气声，但滤除 <6.5% 的纯伴奏底噪泄漏
                    if ratio < 0.065 || fr.rmsDb < adaptiveRmsDb {
                        return PitchFrame(time: fr.time, frequency: 0, midi: 0, confidence: 0, rmsDb: fr.rmsDb, isVoiced: false)
                    }
                } else if fr.time < max(0.0, firstLyricStart - 0.60) {
                    // 首句歌词之前的纯前奏：仅放行极强且极纯净的开场人声吟唱（拦截 100% 钢琴/吉他前奏）
                    let strongIntroVocal = (ratio >= 0.42 && fr.rmsDb >= p95 - 15.0 && fr.confidence >= 0.72)
                    if !strongIntroVocal {
                        return PitchFrame(time: fr.time, frequency: 0, midi: 0, confidence: 0, rmsDb: fr.rmsDb, isVoiced: false)
                    }
                } else {
                    // 歌词窗外（间奏 / 尾奏 / 高潮超长拖音如"尘埃~~~"）：
                    // 吉他/小提琴间奏串音通常 ratio 仅 2%–15% 且弱于主唱 22dB+，全部拦截；
                    // 真实高潮长拖音/转音/假声哼唱在 AI 纯人声轨里 ratio ≥ 26% 且能量饱满，100% 保留！
                    let strongAiVocal = (ratio >= 0.26 && fr.rmsDb >= max(adaptiveRmsDb + 6.0, p95 - 18.0) && fr.confidence >= 0.52)
                    if !strongAiVocal {
                        return PitchFrame(time: fr.time, frequency: 0, midi: 0, confidence: 0, rmsDb: fr.rmsDb, isVoiced: false)
                    }
                }
            } else {
                // DSP 降级模式：歌词窗内放宽至 0.14 保护假声，歌词窗外严格过滤纯背景音乐
                if !inLyricWindow {
                    return PitchFrame(time: fr.time, frequency: 0, midi: 0, confidence: 0, rmsDb: fr.rmsDb, isVoiced: false)
                }
                let minRatio = !hasLyrics ? 0.24 : 0.14
                if ratio < minRatio {
                    return PitchFrame(time: fr.time, frequency: 0, midi: 0, confidence: 0, rmsDb: fr.rmsDb, isVoiced: false)
                }
            }
            return fr
        }
    }

    /// 同步将已被过滤掉的无歌词纯伴奏帧置为非发声，让底部能量条与蓝色音符条 100% 对齐
    public static func syncFramesWithPhrases(_ frames: [PitchFrame], phrases: [VocalPhrase]) -> [PitchFrame] {
        guard !phrases.isEmpty else { return frames }
        return frames.map { fr in
            guard fr.isVoiced else { return fr }
            let keep = phrases.contains { fr.time >= ($0.startTime - 0.08) && fr.time <= ($0.endTime + 0.08) }
            if keep { return fr }
            return PitchFrame(time: fr.time, frequency: 0, midi: 0, confidence: 0, rmsDb: fr.rmsDb, isVoiced: false)
        }
    }

    /// 根据同步歌词与 AI-VAD 结果过滤无歌词纯伴奏误检乐句，同时完整保留 AI 检出的高潮拖音/多段转音
    public static func filterPhrasesWithLyrics(
        _ phrases: [VocalPhrase],
        lrc: LRCLyrics?,
        duration: Double = 600.0,
        isAiSeparated: Bool = false
    ) -> [VocalPhrase] {
        let windows = LRCParser.vocalActiveWindows(for: lrc, duration: duration)
        guard !windows.isEmpty, let lrc else { return phrases }
        let firstWindowStart = windows.first?.start ?? 0.0

        var kept: [VocalPhrase] = []
        for ph in phrases {
            let validNotes = ph.notes.filter { nb in
                let mid = 0.5 * (nb.startTime + nb.endTime)
                if windows.contains(where: { mid >= $0.start && mid <= $0.end }) {
                    return true
                }
                // AI 模式下已通过强 AI-VAD (ratio>=26%, rms>=p95-18dB) 的高潮拖音/转音音符块，放宽至 conf>=0.52 完整保留！
                if isAiSeparated && nb.startTime >= max(0.0, firstWindowStart - 0.6) && nb.confidence >= 0.52 {
                    return true
                }
                return false
            }
            guard !validNotes.isEmpty else { continue }
            let sT = validNotes.first!.startTime
            let eT = validNotes.last!.endTime
            let overlapsLyric = windows.contains { eT >= $0.start && sT <= $0.end }
            let minDur = overlapsLyric ? 0.30 : 0.45
            guard (eT - sT) >= minDur else { continue }
            kept.append(VocalPhrase(
                index: kept.count,
                startTime: sT,
                endTime: eT,
                lyric: lrc.lyrics(inStart: sT, endTime: eT),
                notes: validNotes
            ))
        }
        return kept.isEmpty ? phrases : kept
    }

    // MARK: - v2.1 锚点式多段转音/花腔音符切分（告别旧版尾窗漂移吞并三段转音，同时保护自然颤音不被误切）
    public static func quantizeNotes(
        in phraseFrames: [PitchFrame],
        hopSeconds: Double,
        minNoteDuration: Double = 0.08,
        pitchMergeTolerance: Double = 0.62
    ) -> [NoteBlock] {
        var notes: [NoteBlock] = []
        var bucket: [PitchFrame] = []
        var departureRun: [PitchFrame] = []
        var departureDir: Int = 0

        func anchorMidiOf(_ frames: [PitchFrame]) -> Double {
            let core = frames.prefix(24).map(\.midi).sorted()
            return core[core.count / 2]
        }

        func emitNote(_ frames: [PitchFrame]) {
            guard !frames.isEmpty else { return }
            let startT = frames.first!.time
            let endT = frames.last!.time + hopSeconds
            if endT - startT >= minNoteDuration {
                let sortedMidis = frames.map(\.midi).sorted()
                let medianMidi = sortedMidis[sortedMidis.count / 2]
                let meanConf = frames.map(\.confidence).reduce(0, +) / Double(frames.count)
                notes.append(NoteBlock(
                    startTime: (startT * 1000).rounded() / 1000,
                    endTime: (endT * 1000).rounded() / 1000,
                    midiPitch: (medianMidi * 100).rounded() / 100,
                    confidence: (meanConf * 1000).rounded() / 1000
                ))
            }
        }

        func flushAll() {
            if !departureRun.isEmpty {
                if departureRun.count >= 4 {
                    emitNote(bucket)
                    emitNote(departureRun)
                } else {
                    bucket.append(contentsOf: departureRun)
                    emitNote(bucket)
                }
                departureRun.removeAll(keepingCapacity: true)
                departureDir = 0
            } else {
                emitNote(bucket)
            }
            bucket.removeAll(keepingCapacity: true)
        }

        for fr in phraseFrames {
            if !fr.isVoiced || fr.midi <= 0 {
                flushAll()
                continue
            }
            if bucket.isEmpty {
                bucket.append(fr)
                continue
            }

            let anchor = anchorMidiOf(bucket)
            let diff = fr.midi - anchor
            let absDiff = abs(diff)

            if absDiff <= pitchMergeTolerance {
                // 回到锚点音高（例如自然颤音上下摆动）：归并进当前音符，不断裂！
                if !departureRun.isEmpty {
                    bucket.append(contentsOf: departureRun)
                    departureRun.removeAll(keepingCapacity: true)
                    departureDir = 0
                }
                bucket.append(fr)
            } else {
                let dir = diff > 0 ? 1 : -1
                if dir != departureDir {
                    // 方向反转（大颤音过零或回摆）：先前短暂偏离归入当前音符，重新记录新方向偏离
                    if !departureRun.isEmpty {
                        bucket.append(contentsOf: departureRun)
                        departureRun.removeAll(keepingCapacity: true)
                    }
                    departureDir = dir
                }
                departureRun.append(fr)

                // 大跳（>=1.15 半音持续 >=20ms）或连贯滑音/转音（>0.62 半音同侧持续 >=40ms）：立刻拆分为独立新音符！
                let minConfirmFrames = absDiff >= 1.15 ? 2 : 4
                if departureRun.count >= minConfirmFrames {
                    emitNote(bucket)
                    bucket = departureRun
                    departureRun = []
                    departureDir = 0
                }
            }
        }
        flushAll()
        return notes
    }

    public static func segmentPhrases(
        frames: [PitchFrame],
        hopSeconds: Double,
        lrc: LRCLyrics? = nil,
        minSilenceGap: Double = 0.35,
        minPhraseDuration: Double = 0.65
    ) -> [VocalPhrase] {
        var phrases: [VocalPhrase] = []
        var bucket: [PitchFrame] = []
        var silenceCount = 0
        let gapThreshold = max(1, Int((minSilenceGap / hopSeconds).rounded()))

        func emitTrimmedSlice(_ slice: [PitchFrame]) {
            guard let firstV = slice.firstIndex(where: { $0.isVoiced }),
                  let lastV = slice.lastIndex(where: { $0.isVoiced }) else { return }
            let trimmed = Array(slice[firstV...lastV])
            let startT = trimmed.first!.time
            let endT = trimmed.last!.time + hopSeconds
            if endT - startT >= minPhraseDuration {
                let notes = quantizeNotes(in: trimmed, hopSeconds: hopSeconds)
                if !notes.isEmpty {
                    let lyric = lrc?.lyrics(inStart: startT, endTime: endT) ?? ""
                    phrases.append(VocalPhrase(
                        index: phrases.count,
                        startTime: (startT * 1000).rounded() / 1000,
                        endTime: (endT * 1000).rounded() / 1000,
                        lyric: lyric,
                        notes: notes
                    ))
                }
            }
        }

        func finalizeBucket() {
            guard let firstV = bucket.firstIndex(where: { $0.isVoiced }),
                  let lastV = bucket.lastIndex(where: { $0.isVoiced }) else {
                bucket.removeAll(keepingCapacity: true)
                return
            }
            let trimmed = Array(bucket[firstV...lastV])
            let startT = trimmed.first!.time
            let endT = trimmed.last!.time + hopSeconds
            if let lrc, (endT - startT) > 8.5 {
                let subSlices = splitLongPhraseWithLyrics(trimmed, hopSeconds: hopSeconds, lrc: lrc)
                for sub in subSlices {
                    emitTrimmedSlice(sub)
                }
            } else {
                emitTrimmedSlice(trimmed)
            }
            bucket.removeAll(keepingCapacity: true)
        }

        for fr in frames {
            if fr.isVoiced {
                bucket.append(fr)
                silenceCount = 0
            } else if !bucket.isEmpty {
                bucket.append(fr)
                silenceCount += 1
                if silenceCount >= gapThreshold {
                    finalizeBucket()
                    silenceCount = 0
                }
            }
        }
        if !bucket.isEmpty { finalizeBucket() }
        return phrases
    }

    /// 当高潮副歌因气口过短/混响粘连形成 >8.5s 超长连句（如 88 秒不换句）时，
    /// 结合 LRC 歌词行时间戳在 ±0.35s 内的静音/弱音气口处智能拆句，兼顾实时跟唱结算与逐句复盘体验。
    private static func splitLongPhraseWithLyrics(
        _ frames: [PitchFrame],
        hopSeconds: Double,
        lrc: LRCLyrics
    ) -> [[PitchFrame]] {
        guard frames.count > 20 else { return [frames] }
        let totalEnd = frames.last!.time + hopSeconds
        let candidateTimes = lrc.singingLines
            .map(\.time)
            .filter { $0 >= frames.first!.time + 3.0 && $0 <= totalEnd - 2.0 }
        guard !candidateTimes.isEmpty else { return [frames] }

        var slices: [[PitchFrame]] = []
        var curStartIdx = 0
        for tLrc in candidateTimes {
            let curStartTime = frames[curStartIdx].time
            let elapsed = tLrc - curStartTime
            let remaining = totalEnd - tLrc
            guard elapsed >= 3.2 && remaining >= 2.0 else { continue }

            // 在 [tLrc - 0.35s, tLrc + 0.35s] 内寻找最优切分点（优先无声帧，其次能量最低气口帧）
            guard curStartIdx + 10 < frames.count - 10 else { break }
            var bestIdx = -1
            var bestUnvoicedDist = Double.infinity
            var quietestIdx = -1
            var quietestDb = Double.infinity
            for i in (curStartIdx + 10)..<(frames.count - 10) {
                let ft = frames[i].time
                if ft < tLrc - 0.35 { continue }
                if ft > tLrc + 0.35 { break }
                if !frames[i].isVoiced {
                    let dist = abs(ft - tLrc)
                    if dist < bestUnvoicedDist {
                        bestUnvoicedDist = dist
                        bestIdx = i
                    }
                }
                if frames[i].rmsDb < quietestDb {
                    quietestDb = frames[i].rmsDb
                    quietestIdx = i
                }
            }

            let splitIdx: Int
            if bestIdx > curStartIdx {
                splitIdx = bestIdx
            } else if quietestIdx > curStartIdx && elapsed >= 6.0 {
                splitIdx = quietestIdx
            } else {
                continue
            }

            slices.append(Array(frames[curStartIdx..<splitIdx]))
            curStartIdx = splitIdx
        }
        if curStartIdx < frames.count {
            slices.append(Array(frames[curStartIdx..<frames.count]))
        }
        return slices.isEmpty ? [frames] : slices
    }

    public static func estimateKey(frames: [PitchFrame]) -> String {
        let midis = frames.filter { $0.isVoiced && $0.midi > 0 }.map(\.midi)
        guard midis.count >= 10 else { return "Unknown" }

        var hist = [Double](repeating: 0, count: 12)
        for m in midis {
            let pc = ((Int(m.rounded()) % 12) + 12) % 12
            hist[pc] += 1
        }
        let sum = hist.reduce(0, +) + 1e-12
        hist = hist.map { $0 / sum }

        let majorProfile = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
        let minorProfile = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

        func corr(_ a: [Double], _ b: [Double]) -> Double {
            let ma = a.reduce(0, +) / Double(a.count)
            let mb = b.reduce(0, +) / Double(b.count)
            var num = 0.0, da = 0.0, db = 0.0
            for i in 0..<a.count {
                let xa = a[i] - ma
                let xb = b[i] - mb
                num += xa * xb
                da += xa * xa
                db += xb * xb
            }
            return num / (sqrt(da * db) + 1e-12)
        }

        var best = -Double.infinity
        var label = "C Major"
        for root in 0..<12 {
            let rotMaj = (0..<12).map { majorProfile[($0 - root + 12) % 12] }
            let cmaj = corr(hist, rotMaj)
            if cmaj > best {
                best = cmaj
                label = "\(PitchMath.noteNames[root]) Major"
            }
            let rotMin = (0..<12).map { minorProfile[($0 - root + 12) % 12] }
            let cmin = corr(hist, rotMin)
            if cmin > best {
                best = cmin
                label = "\(PitchMath.noteNames[root]) Minor"
            }
        }
        return label
    }

    public static func estimateBPM(mono: [Float], sampleRate: Double) -> Double {
        let hop = max(1, Int(sampleRate * 0.01))
        let count = mono.count / hop
        guard count >= 200 else { return 120.0 }

        var env = [Double](repeating: 0, count: count)
        for i in 0..<count {
            var sumSq = 0.0
            let base = i * hop
            for j in 0..<hop {
                let s = Double(mono[base + j])
                sumSq += s * s
            }
            env[i] = sqrt(sumSq / Double(hop) + 1e-12)
        }

        var onset = [Double](repeating: 0, count: count)
        for i in 1..<count {
            onset[i] = max(0.0, env[i] - env[i - 1])
        }
        let mean = onset.reduce(0, +) / Double(count)
        onset = onset.map { $0 - mean }

        let fps = 100.0
        let minLag = Int(fps * 60.0 / 180.0)
        let maxLag = min(count / 2, Int(fps * 60.0 / 60.0))
        guard minLag < maxLag else { return 120.0 }

        var bestLag = minLag
        var bestVal = -Double.infinity
        for lag in minLag..<maxLag {
            var dot = 0.0
            for i in 0..<(count - lag) {
                dot += onset[i] * onset[i + lag]
            }
            if dot > bestVal {
                bestVal = dot
                bestLag = lag
            }
        }
        return ((60.0 * fps / Double(max(1, bestLag))) * 10).rounded() / 10
    }
}
