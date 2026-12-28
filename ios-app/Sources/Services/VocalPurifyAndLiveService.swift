import Foundation
import Observation

// MARK: - 1. 外放录歌「AI 提纯干声 + 高精复盘」结果模型与服务

public struct PurifiedReviewResult: Codable, Sendable {
    public let reportId: String
    public let refinedReport: VocalReport
    public let bleedReductionDb: Double
    public let separationEngine: String
    public let pitchEngine: String
    public let createdAt: Date

    public init(
        reportId: String,
        refinedReport: VocalReport,
        bleedReductionDb: Double,
        separationEngine: String,
        pitchEngine: String,
        createdAt: Date = Date()
    ) {
        self.reportId = reportId
        self.refinedReport = refinedReport
        self.bleedReductionDb = bleedReductionDb
        self.separationEngine = separationEngine
        self.pitchEngine = pitchEngine
        self.createdAt = createdAt
    }
}

public enum VocalPurifyService {
    private static var reportsRootURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("Reports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func purifiedAudioURL(for reportId: String) -> URL {
        reportsRootURL.appendingPathComponent("\(reportId)_purified.m4a")
    }

    public static func purifiedResultURL(for reportId: String) -> URL {
        reportsRootURL.appendingPathComponent("\(reportId)_purified_report.json")
    }

    public static func loadCachedResult(for reportId: String) -> PurifiedReviewResult? {
        let url = purifiedResultURL(for: reportId)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(PurifiedReviewResult.self, from: data)
    }

    public static func existingPurifiedAudioURL(for reportId: String) -> URL? {
        let url = purifiedAudioURL(for: reportId)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public static func deleteArtifacts(for reportId: String) {
        try? FileManager.default.removeItem(at: purifiedAudioURL(for: reportId))
        try? FileManager.default.removeItem(at: purifiedResultURL(for: reportId))
    }

    /// 用本地 Kim_Vocal_2 提纯外放干声 + 可选 SwiftF0 神经 F0 重算高精 6 维唱功报告（非破坏式，绝不覆盖原始报告）
    public static func purifyAndReevaluate(
        originalReport: VocalReport,
        reference: ReferenceAnalysis,
        rawUserAudioURL: URL,
        aiModelURL: URL?,
        settings: AIExtensionSnapshot,
        onProgress: (@Sendable (SeparationProgress) -> Void)? = nil
    ) async throws -> PurifiedReviewResult {
        let sep = CoreMLSeparationService()
        let outVocalURL = purifiedAudioURL(for: originalReport.id)
        let tmpBleedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bleed_\(originalReport.id).m4a")
        defer { try? FileManager.default.removeItem(at: tmpBleedURL) }

        let stemResult = try await sep.separateAudioForExtension(
            sourceURL: rawUserAudioURL,
            vocalsOutURL: outVocalURL,
            accompanimentOutURL: tmpBleedURL,
            aiModelURL: aiModelURL,
            onProgress: { p in
                onProgress?(SeparationProgress(stage: p.stage, fraction: p.fraction * 0.72))
            }
        )

        onProgress?(SeparationProgress(stage: "正在提取提纯干声高精度音高曲线...", fraction: 0.78))
        let f0Hop = max(1, Int((stemResult.sampleRate * 0.01).rounded()))
        let (adaptiveRms, _) = CoreMLSeparationService.computeVocalLoudnessStats(
            mono: stemResult.monoVocal,
            sampleRate: stemResult.sampleRate,
            isAiSeparated: stemResult.separationMode == "ai_mdx"
        )
        let gateDb = max(-58.0, adaptiveRms - 4.0)

        let extractedFrames: [PitchFrame]
        let pitchEngineLabel: String
        if settings.enableNeuralF0 && settings.useNeuralF0ForReview,
           let neural = SwiftF0Engine.shared.extractTrack(
                monoSamples: stemResult.monoVocal,
                sampleRate: stemResult.sampleRate,
                hopSize: f0Hop,
                minFrequency: 72.0,
                maxFrequency: 1200.0,
                rmsDbThreshold: gateDb,
                confidenceThreshold: 0.48
           ) {
            extractedFrames = neural
            pitchEngineLabel = "SwiftF0 神经 F0"
        } else {
            let tracker = RealtimePitchTracker(
                frameSize: 2048,
                minFrequency: 75.0,
                maxFrequency: 1200.0,
                clarityThreshold: 0.44,
                rmsDbThreshold: gateDb
            )
            extractedFrames = tracker.extractTrack(
                monoSamples: stemResult.monoVocal,
                sampleRate: stemResult.sampleRate,
                hopSize: f0Hop
            )
            pitchEngineLabel = "SWIPE+MPM"
        }

        onProgress?(SeparationProgress(stage: "正在重算高精六维唱功报告...", fraction: 0.92))
        let config = ScoringConfig(
            allowOctaveShift: true,
            keyTransposeSemitones: 0.0
        )
        let refined = VocalScoringEngine.evaluatePerformance(
            reference: reference,
            userFrames: extractedFrames,
            config: config
        )

        let result = PurifiedReviewResult(
            reportId: originalReport.id,
            refinedReport: refined,
            bleedReductionDb: stemResult.bleedReductionDb,
            separationEngine: stemResult.separationMode == "ai_mdx" ? "Kim_Vocal_2 ANE" : "DSP 提纯",
            pitchEngine: pitchEngineLabel
        )

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(result).write(to: purifiedResultURL(for: originalReport.id), options: .atomic)
        onProgress?(SeparationProgress(stage: "✓ AI 提纯重算完成", fraction: 1.0))
        return result
    }
}

// MARK: - 2. 任意录音 / Live 视频「AI 拆音高 + 扒唱分析」存储与引擎

public struct LiveVocalProfile: Codable, Equatable, Hashable, Sendable {
    public let lowestNote: String
    public let highestNote: String
    public let spanSemitones: Double
    public let falsettoRatioPercent: Int
    public let vibratoCount: Int
    public let glissandoCount: Int
    public let dynamicRangeDb: Double
    public let separationEngine: String
    public let pitchEngine: String
}

public struct LiveAnalysisItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let sourceType: String // "video" | "audio"
    public let duration: Double
    public let createdAt: Date
    public let profile: LiveVocalProfile
}

@MainActor
@Observable
public final class LiveAnalysisStore {
    public static let shared = LiveAnalysisStore()

    public var items: [LiveAnalysisItem] = []
    public var isAnalyzing: Bool = false {
        didSet { ScreenAwakeKeeper.setActive(isAnalyzing, reason: "live_analysis") }
    }
    public var progress: SeparationProgress = SeparationProgress(stage: "", fraction: 0)
    public var errorMessage: String?

    private let fm = FileManager.default
    private let separationService = CoreMLSeparationService()

    private var rootDir: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("LiveAnalyses", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var indexURL: URL {
        rootDir.appendingPathComponent("index.json")
    }

    private init() {
        reload()
    }

    public func itemDir(for id: String) -> URL {
        rootDir.appendingPathComponent(id, isDirectory: true)
    }

    public func originalURL(for id: String) -> URL { itemDir(for: id).appendingPathComponent("original.m4a") }
    public func vocalsURL(for id: String) -> URL { itemDir(for: id).appendingPathComponent("vocals.m4a") }
    public func accompanimentURL(for id: String) -> URL { itemDir(for: id).appendingPathComponent("accompaniment.m4a") }
    public func analysisURL(for id: String) -> URL { itemDir(for: id).appendingPathComponent("analysis.json") }

    public func reload() {
        guard let data = try? Data(contentsOf: indexURL) else {
            items = []
            return
        }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        items = (try? dec.decode([LiveAnalysisItem].self, from: data)) ?? []
    }

    private func persistIndex() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(items) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    public func loadAnalysis(for id: String) -> ReferenceAnalysis? {
        guard let data = try? Data(contentsOf: analysisURL(for: id)) else { return nil }
        return try? JSONDecoder().decode(ReferenceAnalysis.self, from: data)
    }

    public func deleteItem(_ item: LiveAnalysisItem) {
        try? fm.removeItem(at: itemDir(for: item.id))
        items.removeAll { $0.id == item.id }
        persistIndex()
    }

    /// 导入任意 Live 视频或录音文件：抽音 -> Kim_Vocal_2 分离 -> SwiftF0 神经拆音高 + 唱法扒唱画像
    public func analyzeMedia(
        from sourceURL: URL,
        suggestedTitle: String? = nil,
        isVideo: Bool,
        aiModelURL: URL?
    ) async -> LiveAnalysisItem? {
        guard !isAnalyzing else { return nil }
        isAnalyzing = true
        errorMessage = nil
        progress = SeparationProgress(stage: isVideo ? "正在从视频抽取音轨..." : "正在读取音频文件...", fraction: 0.05)
        defer { isAnalyzing = false }

        let id = UUID().uuidString
        let dir = itemDir(for: id)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let rawName = suggestedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawName?.isEmpty == false ? rawName! : sourceURL.deletingPathExtension().lastPathComponent)
        let needsAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if needsAccess { sourceURL.stopAccessingSecurityScopedResource() } }

        let ext = sourceURL.pathExtension.isEmpty ? (isVideo ? "mp4" : "m4a") : sourceURL.pathExtension
        let staging = fm.temporaryDirectory.appendingPathComponent("live_in_\(id).\(ext)")
        try? fm.removeItem(at: staging)
        do {
            try fm.copyItem(at: sourceURL, to: staging)
        } catch {
            errorMessage = "读取媒体文件失败：\(error.localizedDescription)"
            try? fm.removeItem(at: dir)
            return nil
        }
        defer { try? fm.removeItem(at: staging) }

        let settings = AIExtensionSettings.currentSnapshot
        let service = separationService
        let origOut = originalURL(for: id)
        let vocOut = vocalsURL(for: id)
        let accOut = accompanimentURL(for: id)
        let anaOut = analysisURL(for: id)

        do {
            let (analysis, profile) = try await Task.detached(priority: .userInitiated) { () throws -> (ReferenceAnalysis, LiveVocalProfile) in
                let result = try await service.analyzeLiveMediaForExtension(
                    sourceURL: staging,
                    itemId: id,
                    title: title,
                    originalOutURL: origOut,
                    vocalsOutURL: vocOut,
                    accompanimentOutURL: accOut,
                    aiModelURL: aiModelURL,
                    useNeuralF0: settings.enableNeuralF0,
                    onProgress: { p in
                        Task { @MainActor in
                            LiveAnalysisStore.shared.progress = p
                        }
                    }
                )
                let enc = JSONEncoder()
                try enc.encode(result.analysis).write(to: anaOut, options: .atomic)
                return result
            }.value

            let item = LiveAnalysisItem(
                id: id,
                title: title,
                sourceType: isVideo ? "video" : "audio",
                duration: analysis.duration,
                createdAt: Date(),
                profile: profile
            )
            items.insert(item, at: 0)
            persistIndex()
            progress = SeparationProgress(stage: "✓ 扒唱分析完成", fraction: 1.0)
            return item
        } catch {
            try? fm.removeItem(at: dir)
            errorMessage = "扒唱分析失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 将已剥离的 Live / KTV 外录人声与曲库原曲对齐并生成完整六维唱功报告
    public func scoreAgainstSong(
        item: LiveAnalysisItem,
        reference: ReferenceAnalysis
    ) -> VocalReport? {
        guard let liveRef = loadAnalysis(for: item.id) else { return nil }
        return VocalScoringEngine.evaluatePerformance(
            reference: reference,
            userFrames: liveRef.frames,
            config: ScoringConfig(allowOctaveShift: true, keyTransposeSemitones: 0.0)
        )
    }
}
