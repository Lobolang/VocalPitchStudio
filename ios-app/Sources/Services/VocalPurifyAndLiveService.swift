import Foundation
import Observation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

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

        onProgress?(SeparationProgress(stage: "正在提取提纯干声高精度音高曲线...", fraction: 0.76))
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
                confidenceThreshold: 0.48,
                onProgress: { frac in
                    onProgress?(SeparationProgress(stage: "SwiftF0 神经音高提取 (\(Int(frac * 100))%)...", fraction: 0.76 + frac * 0.14))
                }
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
        let audioOffset = originalReport.userAudioOffsetSec ?? 0.0
        let alignedFrames: [PitchFrame] = abs(audioOffset) > 0.01
            ? extractedFrames.map { fr in
                PitchFrame(
                    time: fr.time + audioOffset,
                    frequency: fr.frequency,
                    midi: fr.midi,
                    confidence: fr.confidence,
                    rmsDb: fr.rmsDb,
                    isVoiced: fr.isVoiced,
                    articulationClarity: fr.articulationClarity
                )
            }
            : extractedFrames

        let config = ScoringConfig(
            allowOctaveShift: true,
            keyTransposeSemitones: 0.0
        )
        var refined = VocalScoringEngine.evaluatePerformance(
            reference: reference,
            userFrames: alignedFrames,
            config: config
        )
        refined.segmentStartTime = originalReport.segmentStartTime
        refined.segmentEndTime = originalReport.segmentEndTime
        refined.userAudioOffsetSec = originalReport.userAudioOffsetSec
        refined.recordedPlaybackRate = originalReport.recordedPlaybackRate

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

/// 支持从系统相册直接选择视频文件（MP4 / MOV）的零拷贝优先 Transferable
private struct PickedLiveVideoFile: Transferable, Sendable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { video in
            SentTransferredFile(video.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked_live_\(UUID().uuidString).\(ext)")
            try? FileManager.default.removeItem(at: dst)
            do {
                // APFS 同卷优先硬链接，几百 MB 大视频瞬间完成、零额外磁盘拷贝
                try FileManager.default.linkItem(at: received.file, to: dst)
            } catch {
                try FileManager.default.copyItem(at: received.file, to: dst)
            }
            return PickedLiveVideoFile(url: dst)
        }
    }
}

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
    public var analyzingTitle: String? = nil
    public var progress: SeparationProgress = SeparationProgress(stage: "", fraction: 0)
    public var errorMessage: String?

    private let fm = FileManager.default
    private let separationService = CoreMLSeparationService()
    private var activeTask: Task<Void, Never>?
    private var activeLoadProgress: Progress?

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

    /// 取消当前正在进行的视频加载/AI 扒唱解析
    public func cancelCurrentAnalysis() {
        activeLoadProgress?.cancel()
        activeLoadProgress = nil
        activeTask?.cancel()
        activeTask = nil
        isAnalyzing = false
        analyzingTitle = nil
        progress = SeparationProgress(stage: "", fraction: 0)
        errorMessage = "已取消解析"
    }

    /// 从系统相册选择视频并立即展示实时导出+解析进度条（彻底解决大视频点完后看似卡死无进度条问题）
    public func importAndAnalyzePhotoVideo(
        item photoItem: PhotosPickerItem,
        aiModelURL: URL?,
        onCompleted: @escaping @MainActor (LiveAnalysisItem) -> Void
    ) {
        guard !isAnalyzing else { return }
        isAnalyzing = true
        analyzingTitle = "相册现场视频"
        errorMessage = nil
        progress = SeparationProgress(stage: "正在从相册加载视频（大视频可能需要几秒）...", fraction: 0.02)

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.activeLoadProgress = nil
                self.activeTask = nil
            }
            do {
                let pickedURL = try await self.loadPhotoVideoWithProgress(photoItem)
                defer { try? FileManager.default.removeItem(at: pickedURL) }
                try Task.checkCancellation()

                let stamp = Self.shortTimeTitle()
                if let created = await self.runAnalysisPipeline(
                    sourceURL: pickedURL,
                    suggestedTitle: "相册现场视频 \(stamp)",
                    isVideo: true,
                    needsSecurityScope: false,
                    progressOffset: 0.16,
                    aiModelURL: aiModelURL
                ) {
                    onCompleted(created)
                }
            } catch is CancellationError {
                self.analyzingTitle = nil
                self.isAnalyzing = false
            } catch {
                self.analyzingTitle = nil
                self.isAnalyzing = false
                self.errorMessage = "无法读取所选相册视频（\(error.localizedDescription)），请重试或从「文件」导入"
            }
        }
    }

    /// 从「文件」App 导入音视频并立即展示进度条（后台直读，绝不在主线程拷贝大视频）
    public func importAndAnalyzeFileURL(
        _ url: URL,
        aiModelURL: URL?,
        onCompleted: @escaping @MainActor (LiveAnalysisItem) -> Void
    ) {
        guard !isAnalyzing else { return }
        let ext = url.pathExtension.lowercased()
        let isVid = ["mp4", "mov", "m4v", "3gp", "avi", "mkv"].contains(ext)
        isAnalyzing = true
        analyzingTitle = url.deletingPathExtension().lastPathComponent
        errorMessage = nil
        progress = SeparationProgress(stage: isVid ? "正在准备读取视频文件..." : "正在准备读取音频文件...", fraction: 0.03)

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.activeTask = nil }
            if let created = await self.runAnalysisPipeline(
                sourceURL: url,
                suggestedTitle: nil,
                isVideo: isVid,
                needsSecurityScope: true,
                progressOffset: 0.04,
                aiModelURL: aiModelURL
            ) {
                onCompleted(created)
            }
        }
    }

    /// 使用 PhotosPickerItem 带 Progress 回调的重载，实时刷新大视频导出/iCloud 下载百分比
    private func loadPhotoVideoWithProgress(_ item: PhotosPickerItem) async throws -> URL {
        final class ResumeGuard: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            func tryClaim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if resumed { return false }
                resumed = true
                return true
            }
        }
        let guardBox = ResumeGuard()

        return try await withCheckedThrowingContinuation { continuation in
            let loadProg = item.loadTransferable(type: PickedLiveVideoFile.self) { result in
                guard guardBox.tryClaim() else { return }
                switch result {
                case .success(let picked?):
                    continuation.resume(returning: picked.url)
                case .success(nil):
                    continuation.resume(throwing: NSError(domain: "LiveImport", code: -1, userInfo: [NSLocalizedDescriptionKey: "未能导出所选视频文件"]))
                case .failure(let err):
                    continuation.resume(throwing: err)
                }
            }
            self.activeLoadProgress = loadProg

            // 每 120ms 轮询系统相册导出进度，实时驱动进度条 2% -> 16%
            Task { @MainActor [weak self] in
                var pulse = 0
                while !loadProg.isFinished && !loadProg.isCancelled {
                    guard let self, self.isAnalyzing else { break }
                    let f = max(0.0, min(1.0, loadProg.fractionCompleted))
                    if f > 0.005 {
                        self.progress = SeparationProgress(
                            stage: "正在从相册导出视频 (\(Int(f * 100))%)...",
                            fraction: 0.02 + f * 0.14
                        )
                    } else {
                        pulse += 1
                        let softFrac = min(0.10, 0.02 + Double(pulse % 18) * 0.004)
                        self.progress = SeparationProgress(
                            stage: "正在从相册加载视频（大文件/iCloud 可能需要片刻）...",
                            fraction: softFrac
                        )
                    }
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
            }
        }
    }

    /// 兼容旧调用签名
    public func analyzeMedia(
        from sourceURL: URL,
        suggestedTitle: String? = nil,
        isVideo: Bool,
        aiModelURL: URL?
    ) async -> LiveAnalysisItem? {
        guard !isAnalyzing else { return nil }
        isAnalyzing = true
        errorMessage = nil
        progress = SeparationProgress(stage: isVideo ? "正在从视频抽取音轨..." : "正在读取音频文件...", fraction: 0.04)
        return await runAnalysisPipeline(
            sourceURL: sourceURL,
            suggestedTitle: suggestedTitle,
            isVideo: isVideo,
            needsSecurityScope: true,
            progressOffset: 0.04,
            aiModelURL: aiModelURL
        )
    }

    private func runAnalysisPipeline(
        sourceURL: URL,
        suggestedTitle: String?,
        isVideo: Bool,
        needsSecurityScope: Bool,
        progressOffset: Double,
        aiModelURL: URL?
    ) async -> LiveAnalysisItem? {
        defer {
            analyzingTitle = nil
            isAnalyzing = false
        }

        let id = UUID().uuidString
        let dir = itemDir(for: id)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let rawName = suggestedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawName?.isEmpty == false ? rawName! : sourceURL.deletingPathExtension().lastPathComponent)
        analyzingTitle = title

        let settings = AIExtensionSettings.currentSnapshot
        let service = separationService
        let origOut = originalURL(for: id)
        let vocOut = vocalsURL(for: id)
        let accOut = accompanimentURL(for: id)
        let anaOut = analysisURL(for: id)
        let span = max(0.2, 1.0 - progressOffset)

        do {
            let (analysis, profile) = try await Task.detached(priority: .userInitiated) { () throws -> (ReferenceAnalysis, LiveVocalProfile) in
                let scoped = needsSecurityScope ? sourceURL.startAccessingSecurityScopedResource() : false
                defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
                try Task.checkCancellation()

                // 大视频直接流式抽取音轨，避免先复制几百 MB 到临时目录；仅当无法直读时才后台拷贝
                let readableURL: URL
                var tempCopyURL: URL? = nil
                if FileManager.default.isReadableFile(atPath: sourceURL.path) {
                    readableURL = sourceURL
                } else {
                    await MainActor.run {
                        LiveAnalysisStore.shared.progress = SeparationProgress(stage: "正在缓存远程/云端媒体文件...", fraction: progressOffset)
                    }
                    let ext = sourceURL.pathExtension.isEmpty ? (isVideo ? "mp4" : "m4a") : sourceURL.pathExtension
                    let staging = FileManager.default.temporaryDirectory.appendingPathComponent("live_in_\(id).\(ext)")
                    try? FileManager.default.removeItem(at: staging)
                    try FileManager.default.copyItem(at: sourceURL, to: staging)
                    readableURL = staging
                    tempCopyURL = staging
                }
                defer {
                    if let tc = tempCopyURL { try? FileManager.default.removeItem(at: tc) }
                }

                let result = try await service.analyzeLiveMediaForExtension(
                    sourceURL: readableURL,
                    itemId: id,
                    title: title,
                    originalOutURL: origOut,
                    vocalsOutURL: vocOut,
                    accompanimentOutURL: accOut,
                    aiModelURL: aiModelURL,
                    useNeuralF0: settings.enableNeuralF0,
                    onProgress: { p in
                        let mapped = min(0.99, progressOffset + p.fraction * span)
                        Task { @MainActor in
                            LiveAnalysisStore.shared.progress = SeparationProgress(stage: p.stage, fraction: mapped)
                        }
                    }
                )
                try Task.checkCancellation()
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
        } catch is CancellationError {
            try? fm.removeItem(at: dir)
            return nil
        } catch {
            try? fm.removeItem(at: dir)
            errorMessage = "扒唱分析失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 将已剥离的 Live / KTV 外录人声与曲库原曲对齐并生成完整六维唱功报告（全曲模式）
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

    private static func shortTimeTitle() -> String {
        let f = DateFormatter()
        f.dateFormat = "MMdd-HHmm"
        return f.string(from: Date())
    }
}
