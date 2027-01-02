import AVFoundation
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// 持久化未完成的在线下载 / 分离任务（存盘于 Documents/PendingDownloads/<id>/pending_job.json，退出 App 或暂停后完整保留，支持一键断点续传）
public struct PendingImportJob: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public var title: String
    public var artist: String
    public var source: String // "netease" | "kuwo" | "joox" | "direct"
    public var urlId: String
    public var lyricId: String
    public var directAudioURL: String?
    public var downloadedAudioFilename: String?
    public var downloadedBytes: Int64
    public var expectedBytes: Int64
    public var stage: String // "downloading" | "downloaded"
    public var updatedAt: Date

    public init(
        id: String,
        title: String,
        artist: String,
        source: String,
        urlId: String,
        lyricId: String,
        directAudioURL: String? = nil,
        downloadedAudioFilename: String? = nil,
        downloadedBytes: Int64 = 0,
        expectedBytes: Int64 = 0,
        stage: String = "downloading",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.source = source
        self.urlId = urlId
        self.lyricId = lyricId
        self.directAudioURL = directAudioURL
        self.downloadedAudioFilename = downloadedAudioFilename
        self.downloadedBytes = downloadedBytes
        self.expectedBytes = expectedBytes
        self.stage = stage
        self.updatedAt = updatedAt
    }

    public var isAudioReady: Bool {
        stage == "downloaded" && !(downloadedAudioFilename ?? "").isEmpty
    }

    public var statusSummary: String {
        if isAudioReady {
            return "音频已下载就绪 · 点继续直接 AI 分离"
        }
        if downloadedBytes > 0 {
            let dl = AIModelManager.formatMB(downloadedBytes)
            if expectedBytes > downloadedBytes {
                let tot = AIModelManager.formatMB(expectedBytes)
                let pct = Int(Double(downloadedBytes) / Double(expectedBytes) * 100.0)
                return "已缓存 \(dl) / \(tot) (\(pct)%) · 断点续传"
            }
            return "已缓存 \(dl) · 断点续传"
        }
        return "待继续下载"
    }

    public static func makeJobId(source: String, urlId: String) -> String {
        let safeSrc = source.filter { $0.isLetter || $0.isNumber || $0 == "_" }
        let safeId = urlId.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        if !safeId.isEmpty {
            return "online_\(safeSrc)_\(String(safeId.prefix(48)))"
        }
        return "online_\(safeSrc)_\(abs(urlId.hashValue))"
    }

    public static func makeDirectJobId(urlString: String) -> String {
        var h: UInt64 = 14695981039346656037
        for b in urlString.utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return String(format: "direct_%016llx", h)
    }
}

/// 本地离线曲库、LRC 歌词与历史唱功报告管理器（存储于 Documents/Songs/）
@MainActor
@Observable
public final class SongLibraryStore {
    public var songs: [SongPackage] = []
    public var reports: [VocalReport] = []
    public var pendingImports: [PendingImportJob] = []
    public var activeImportJobId: String? = nil
    public var importingTitle: String? = nil
    public var isPausingImport: Bool = false
    public var isImporting: Bool = false {
        didSet { updateImportScreenAwake() }
    }
    public var importProgress: SeparationProgress = SeparationProgress(stage: "", fraction: 0)
    public var refiningSongId: String? {
        didSet { updateImportScreenAwake() }
    }
    public var statusMessage: String?
    public var errorMessage: String?
    public var audioStoreVersion: Int = 0
    public let aiModelManager = AIModelManager()

    // v2.4.6 在线搜歌会话级持久状态（下拉关闭弹窗、切换 Tab 或返回后搜索结果绝不丢失！）
    public var onlineSearchKeyword: String = ""
    public var onlineSearchSource: OnlineMusicSource = .netease
    public var onlineSearchResults: [OnlineSongItem] = []
    public var onlineSearchPage: Int = 1
    public var onlineSearchHasMore: Bool = false
    public var onlineSearchError: String? = nil

    public func clearOnlineSearch() {
        onlineSearchResults = []
        onlineSearchPage = 1
        onlineSearchHasMore = false
        onlineSearchError = nil
    }

    private let separationService = CoreMLSeparationService()
    private let fm = FileManager.default
    private let songsRootURL: URL
    private let reportsRootURL: URL
    private let pendingDownloadsRootURL: URL

    @ObservationIgnored private var activeImportTask: Task<Void, Never>?
    @ObservationIgnored private var analysisCache: [String: (mtime: Date?, value: ReferenceAnalysis)] = [:]
    @ObservationIgnored private var analysisCacheOrder: [String] = []
    @ObservationIgnored private var reportAudioSizeCache: [String: String?] = [:]
    @ObservationIgnored private var cachedAudioMetaVersion: Int = -1

    public init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let sDir = docs.appendingPathComponent("Songs", isDirectory: true)
        let rDir = docs.appendingPathComponent("Reports", isDirectory: true)
        let pDir = docs.appendingPathComponent("PendingDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: sDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: rDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: pDir, withIntermediateDirectories: true)
        self.songsRootURL = sDir
        self.reportsRootURL = rDir
        self.pendingDownloadsRootURL = pDir
        reloadAll()
    }

    private func updateImportScreenAwake() {
        ScreenAwakeKeeper.setActive(isImporting || refiningSongId != nil, reason: "song_import")
    }

    public func songDirectory(for songId: String) -> URL {
        songsRootURL.appendingPathComponent(songId, isDirectory: true)
    }

    public func accompanimentURL(for songId: String) -> URL {
        songDirectory(for: songId).appendingPathComponent("accompaniment.m4a")
    }

    public func vocalsURL(for songId: String) -> URL {
        songDirectory(for: songId).appendingPathComponent("vocals.m4a")
    }

    public func lyricsURL(for songId: String) -> URL {
        songDirectory(for: songId).appendingPathComponent("lyrics.lrc")
    }

    /// 报告专属持久化干声路径（Documents/Reports/<reportId>.m4a，兼容 .wav 兜底，支持历史复盘回放与 AI 音色生成）
    public func reportAudioURL(for reportId: String) -> URL {
        reportsRootURL.appendingPathComponent("\(reportId).m4a")
    }

    private func reportAudioFallbackWavURL(for reportId: String) -> URL {
        reportsRootURL.appendingPathComponent("\(reportId).wav")
    }

    public func existingReportAudioURL(for reportId: String) -> URL? {
        guard hasReportAudio(for: reportId) else { return nil }
        let m4a = reportAudioURL(for: reportId)
        if fm.fileExists(atPath: m4a.path) { return m4a }
        let wav = reportAudioFallbackWavURL(for: reportId)
        if fm.fileExists(atPath: wav.path) { return wav }
        return nil
    }

    public func hasReportAudio(for reportId: String) -> Bool {
        reportAudioSizeLabel(for: reportId) != nil
    }

    /// 内存缓存的报告干声大小查询（按 audioStoreVersion 自动失效，避免滚动历史列表时逐行做磁盘 stat 系统调用）
    public func reportAudioSizeLabel(for reportId: String) -> String? {
        if cachedAudioMetaVersion != audioStoreVersion {
            reportAudioSizeCache.removeAll(keepingCapacity: true)
            cachedAudioMetaVersion = audioStoreVersion
        }
        if let hit = reportAudioSizeCache[reportId] {
            return hit
        }
        let m4a = reportAudioURL(for: reportId)
        let wav = reportAudioFallbackWavURL(for: reportId)
        let url = fm.fileExists(atPath: m4a.path) ? m4a : wav
        let label: String?
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let bytes = (attrs[.size] as? NSNumber)?.int64Value, bytes > 44 {
            let mb = Double(bytes) / 1_048_576.0
            label = mb >= 0.1 ? String(format: "%.1fMB", mb) : "\(max(1, bytes / 1024))KB"
        } else {
            label = nil
        }
        reportAudioSizeCache[reportId] = label
        return label
    }

    /// 将本次跟唱录制完成的干声持久化保存到对应唱功报告（临时 WAV 自动硬件 AAC 压成轻量 .m4a，静音段极省空间且保持精确时间轴）
    @discardableResult
    public func saveReportAudio(from tempURL: URL?, for reportId: String) -> URL? {
        guard let src = tempURL, fm.fileExists(atPath: src.path) else { return nil }
        let dst = reportAudioURL(for: reportId)
        let fallbackWav = reportAudioFallbackWavURL(for: reportId)
        if src.standardizedFileURL == dst.standardizedFileURL { return dst }
        try? fm.removeItem(at: dst)
        try? fm.removeItem(at: fallbackWav)

        if src.pathExtension.lowercased() == "wav" {
            do {
                try Self.transcodeWavToM4A(sourceURL: src, destinationURL: dst)
                try? fm.removeItem(at: src)
                audioStoreVersion += 1
                return dst
            } catch {
                // AAC 转码异常时回退直接保留 WAV，绝不丢失用户干声
                do {
                    try fm.moveItem(at: src, to: fallbackWav)
                    audioStoreVersion += 1
                    return fallbackWav
                } catch {
                    do {
                        try fm.copyItem(at: src, to: fallbackWav)
                        try? fm.removeItem(at: src)
                        audioStoreVersion += 1
                        return fallbackWav
                    } catch {
                        return nil
                    }
                }
            }
        }

        do {
            try fm.moveItem(at: src, to: dst)
            audioStoreVersion += 1
            return dst
        } catch {
            do {
                try fm.copyItem(at: src, to: dst)
                try? fm.removeItem(at: src)
                audioStoreVersion += 1
                return dst
            } catch {
                return nil
            }
        }
    }

    public nonisolated static func transcodeWavToM4A(sourceURL: URL, destinationURL: URL) throws {
        let inFile = try AVAudioFile(forReading: sourceURL)
        guard inFile.length > 0 else {
            throw NSError(domain: "SongLibraryStore", code: -10, userInfo: [NSLocalizedDescriptionKey: "录音为空"])
        }
        let inFormat = inFile.processingFormat
        let sr = inFormat.sampleRate > 8000 ? inFormat.sampleRate : 44_100.0
        let ch = max(1, min(2, Int(inFormat.channelCount)))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sr,
            AVNumberOfChannelsKey: ch,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        let outFile = try AVAudioFile(
            forWriting: destinationURL,
            settings: settings,
            commonFormat: inFormat.commonFormat,
            interleaved: inFormat.isInterleaved
        )
        let chunkSize: AVAudioFrameCount = 32_768
        guard let buf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: chunkSize) else {
            throw NSError(domain: "SongLibraryStore", code: -11, userInfo: [NSLocalizedDescriptionKey: "无法分配音频转码缓冲"])
        }
        while inFile.framePosition < inFile.length {
            let rem = AVAudioFrameCount(min(AVAudioFramePosition(chunkSize), inFile.length - inFile.framePosition))
            buf.frameLength = 0
            try inFile.read(into: buf, frameCount: rem)
            if buf.frameLength == 0 { break }
            try outFile.write(from: buf)
        }
    }

    /// 仅删除某条报告对应的干声录音（保留评分、雷达图与音高曲线）
    public func deleteReportAudio(for reportId: String) {
        try? fm.removeItem(at: reportAudioURL(for: reportId))
        try? fm.removeItem(at: reportAudioFallbackWavURL(for: reportId))
        VocalPurifyService.deleteArtifacts(for: reportId)
        audioStoreVersion += 1
    }

    /// 跟唱过程中写入系统临时目录的未结算录音路径（PCM WAV 支持快进补静音/回退截断，结算时转存轻量 .m4a）
    public func temporaryReviewURL(takeId: String) -> URL {
        fm.temporaryDirectory.appendingPathComponent("vps_review_\(takeId).wav")
    }

    public func deleteTemporaryReviewFile(at url: URL?) {
        guard let url else { return }
        // 绝不误删已持久化保存在 Documents/Reports/ 的报告干声
        if url.standardizedFileURL.path.hasPrefix(reportsRootURL.standardizedFileURL.path) {
            return
        }
        try? fm.removeItem(at: url)
    }

    public func reloadAll() {
        loadSongs()
        loadReports()
        loadPendingImports()
    }

    public func pendingDirectory(for jobId: String) -> URL {
        pendingDownloadsRootURL.appendingPathComponent(jobId, isDirectory: true)
    }

    public func loadPendingImports() {
        guard let dirs = try? fm.contentsOfDirectory(at: pendingDownloadsRootURL, includingPropertiesForKeys: nil) else {
            pendingImports = []
            return
        }
        let decoder = JSONDecoder()
        var loaded: [PendingImportJob] = []
        for dir in dirs {
            let metaURL = dir.appendingPathComponent("pending_job.json")
            guard let data = try? Data(contentsOf: metaURL),
                  var job = try? decoder.decode(PendingImportJob.self, from: data) else { continue }
            // 同步磁盘上真实已缓存字节数（防止杀进程前最后几百 KB 未写入 json）
            if let audioName = job.downloadedAudioFilename,
               fm.fileExists(atPath: dir.appendingPathComponent(audioName).path) {
                let sz = (try? fm.attributesOfItem(atPath: dir.appendingPathComponent(audioName).path)[.size] as? NSNumber)?.int64Value ?? job.downloadedBytes
                job.downloadedBytes = max(job.downloadedBytes, sz)
                job.stage = "downloaded"
            } else if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                var maxPart: Int64 = 0
                for f in files where f.pathExtension == "part" {
                    let sz = (try? fm.attributesOfItem(atPath: f.path)[.size] as? NSNumber)?.int64Value ?? 0
                    if sz > maxPart { maxPart = sz }
                }
                if maxPart > 0 {
                    job.downloadedBytes = max(job.downloadedBytes, maxPart)
                }
            }
            loaded.append(job)
        }
        pendingImports = loaded.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func savePendingJob(_ job: PendingImportJob) {
        let dir = pendingDirectory(for: job.id)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let metaURL = dir.appendingPathComponent("pending_job.json")
        if let data = try? JSONEncoder().encode(job) {
            try? data.write(to: metaURL, options: .atomic)
        }
        if let idx = pendingImports.firstIndex(where: { $0.id == job.id }) {
            pendingImports[idx] = job
        } else {
            pendingImports.insert(job, at: 0)
        }
    }

    public func discardPendingImport(_ job: PendingImportJob) {
        if activeImportJobId == job.id {
            activeImportTask?.cancel()
        }
        try? fm.removeItem(at: pendingDirectory(for: job.id))
        pendingImports.removeAll { $0.id == job.id }
    }

    public func pauseCurrentImport() {
        guard isImporting else { return }
        isPausingImport = true
        importProgress = SeparationProgress(stage: "正在暂停并保留断点数据...", fraction: importProgress.fraction)
        activeImportTask?.cancel()
    }

    /// 兼容任务取消传播的后台高耗时执行器（父 Task 取消时立刻转发取消到 detached 工作线程）
    private func runCancellableDetached<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let worker = Task.detached(priority: priority, operation: operation)
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// 在应用级 Task 中启动在线歌曲下载与分离（关闭搜歌弹窗、切换页面均不中断，支持断点续传）
    public func startImportOnlineSong(_ item: OnlineSongItem) {
        guard !isImporting else {
            statusMessage = "当前有歌曲正在下载/分离，请等待完成或先点「暂停保留」"
            return
        }
        isPausingImport = false
        activeImportTask?.cancel()
        activeImportTask = Task { [weak self] in
            await self?.importOnlineSong(item)
        }
    }

    public func startImportDirectURL(_ urlString: String, customTitle: String = "") {
        guard !isImporting else {
            statusMessage = "当前有歌曲正在下载/分离，请等待完成或先点「暂停保留」"
            return
        }
        isPausingImport = false
        activeImportTask?.cancel()
        activeImportTask = Task { [weak self] in
            await self?.importFromDirectURL(urlString, customTitle: customTitle)
        }
    }

    public func resumePendingImport(_ job: PendingImportJob) {
        guard !isImporting else {
            statusMessage = "当前有歌曲正在下载/分离，请先等待完成"
            return
        }
        if job.source == "direct", let u = job.directAudioURL {
            startImportDirectURL(u, customTitle: job.title)
        } else {
            let item = OnlineSongItem(
                id: job.id,
                name: job.title,
                artist: job.artist,
                album: "",
                urlId: job.urlId,
                lyricId: job.lyricId,
                source: job.source,
                directAudioURL: job.directAudioURL
            )
            startImportOnlineSong(item)
        }
    }

    private func loadSongs() {
        guard let dirs = try? fm.contentsOfDirectory(at: songsRootURL, includingPropertiesForKeys: nil) else {
            songs = []
            return
        }
        var loaded: [SongPackage] = []
        let decoder = JSONDecoder()
        for dir in dirs {
            let metaURL = dir.appendingPathComponent("meta.json")
            if let data = try? Data(contentsOf: metaURL),
               let pkg = try? decoder.decode(SongPackage.self, from: data) {
                loaded.append(pkg)
            }
        }
        songs = loaded.sorted { $0.createdAt > $1.createdAt }
    }

    private func loadReports() {
        guard let files = try? fm.contentsOfDirectory(at: reportsRootURL, includingPropertiesForKeys: nil) else {
            reports = []
            return
        }
        let decoder = JSONDecoder()
        var loaded: [VocalReport] = []
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let rep = try? decoder.decode(VocalReport.self, from: data) {
                loaded.append(rep)
            }
        }
        reports = loaded.sorted { $0.recordedAt > $1.recordedAt }
    }

    /// 导入一首本地音频（从文件/iCloud 选择器回调），离线去伴奏并提取参考音高轨
    public func importSong(from securityScopedURL: URL) async {
        let accessed = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { securityScopedURL.stopAccessingSecurityScopedResource() }
        }

        isImporting = true
        errorMessage = nil
        importProgress = SeparationProgress(stage: "正在准备音频文件...", fraction: 0.02)

        let songId = UUID().uuidString
        let destDir = songDirectory(for: songId)
        let title = securityScopedURL.deletingPathExtension().lastPathComponent
        importingTitle = title

        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let localCopy = destDir.appendingPathComponent("original.\(securityScopedURL.pathExtension.isEmpty ? "m4a" : securityScopedURL.pathExtension)")
            try fm.copyItem(at: securityScopedURL, to: localCopy)

            // 1. 优先读文件内嵌歌词，若无则自动联网匹配免费精准同步歌词 (LRCLIB)
            let preEmbedded = await LRCParser.extractEmbeddedLyrics(from: localCopy)

            // 后台线程执行高耗时 AI CoreML / STFT 人声分离与参考 F0 提取
            let service = separationService
            let activeAiURL = aiModelManager.activeModelURL()
            var analysis = try await Task.detached(priority: .userInitiated) { [weak self] in
                let owner = self
                return try await service.processImportedSong(
                    sourceURL: localCopy,
                    songId: songId,
                    title: title,
                    outputDirectory: destDir,
                    lrc: preEmbedded,
                    aiModelURL: activeAiURL
                ) { prog in
                    Task { @MainActor in
                        owner?.importProgress = prog
                    }
                }
            }.value

            var hasEmbeddedLyrics = false
            var artistName = "本地导入"
            var finalEmbedded: LRCLyrics?
            if let pre = preEmbedded, !pre.lines.isEmpty {
                finalEmbedded = pre
            } else if let plainEmbedded = await LRCParser.extractEmbeddedLyrics(
                from: localCopy,
                phrases: analysis.phrases,
                duration: analysis.duration
            ), !plainEmbedded.lines.isEmpty {
                finalEmbedded = plainEmbedded
            } else {
                importProgress = SeparationProgress(stage: "正在联网自动匹配精准同步歌词...", fraction: 0.96)
                finalEmbedded = await LRCParser.fetchOnlineLyrics(rawTitle: title, duration: analysis.duration)
            }

            if let embedded = finalEmbedded, !embedded.lines.isEmpty {
                hasEmbeddedLyrics = true
                if let ar = embedded.artist, !ar.isEmpty { artistName = ar }
                let serialized = LRCParser.serialize(embedded)
                try? serialized.write(to: lyricsURL(for: songId), atomically: true, encoding: .utf8)
                analysis.phrases = CoreMLSeparationService.filterPhrasesWithLyrics(
                    analysis.phrases,
                    lrc: embedded,
                    duration: analysis.duration,
                    isAiSeparated: analysis.separationMode == "ai_mdx" || analysis.separationMode == "coreml_mdx"
                )
                analysis.frames = CoreMLSeparationService.syncFramesWithPhrases(analysis.frames, phrases: analysis.phrases)
                let jsonURL = destDir.appendingPathComponent("reference_analysis.json")
                try? JSONEncoder().encode(analysis).write(to: jsonURL, options: .atomic)
            }

            let pkg = SongPackage(
                id: songId,
                title: title,
                artist: artistName,
                duration: analysis.duration,
                estimatedBpm: analysis.estimatedBpm,
                estimatedKey: analysis.estimatedKey,
                separationMode: analysis.separationMode,
                hasLyrics: hasEmbeddedLyrics
            )
            let metaURL = destDir.appendingPathComponent("meta.json")
            try JSONEncoder().encode(pkg).write(to: metaURL, options: .atomic)
            loadSongs()
        } catch {
            try? fm.removeItem(at: destDir)
            errorMessage = "歌曲导入失败：\(error.localizedDescription)"
        }

        importingTitle = nil
        isImporting = false
    }

    /// 在线搜歌一键下载音频 + 拉取官方 LRC 歌词 + 自动执行免费离线 AI 人声分离入库（支持 HTTP Range 断点续传与中途退出恢复）
    public func importOnlineSong(_ item: OnlineSongItem) async {
        guard !isImporting else { return }
        isImporting = true
        errorMessage = nil

        #if canImport(UIKit)
        var bgTaskId: UIBackgroundTaskIdentifier = .invalid
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "OnlineSongImport") {
            if bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskId)
                bgTaskId = .invalid
            }
        }
        defer {
            if bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskId)
                bgTaskId = .invalid
            }
        }
        #endif

        let jobId = PendingImportJob.makeJobId(source: item.source, urlId: item.urlId)
        activeImportJobId = jobId
        let pendingDir = pendingDirectory(for: jobId)
        let displayTitle = item.artist.isEmpty || item.artist == "未知歌手"
            ? item.name
            : "\(item.artist) - \(item.name)"
        importingTitle = displayTitle

        var job = pendingImports.first(where: { $0.id == jobId }) ?? PendingImportJob(
            id: jobId,
            title: item.name,
            artist: item.artist,
            source: item.source,
            urlId: item.urlId,
            lyricId: item.lyricId,
            directAudioURL: item.directAudioURL
        )
        job.updatedAt = Date()
        savePendingJob(job)

        let songId = UUID().uuidString
        let destDir = songDirectory(for: songId)

        do {
            try fm.createDirectory(at: pendingDir, withIntermediateDirectories: true)

            // 1. 若之前已经把完整音频下载到 PendingDownloads 中，则跳过重新下载，直接进入 AI 分离！
            let cachedAudioURL: URL
            if let existingAudioName = job.downloadedAudioFilename,
               fm.fileExists(atPath: pendingDir.appendingPathComponent(existingAudioName).path) {
                cachedAudioURL = pendingDir.appendingPathComponent(existingAudioName)
                importProgress = SeparationProgress(stage: "已命中断点缓存音频，直接开始离线分离...", fraction: 0.24)
            } else {
                let startHint = job.downloadedBytes > 0
                    ? "正在从 \(AIModelManager.formatMB(job.downloadedBytes)) 处断点续传 (\(item.name))..."
                    : "正在下载高清音频 (\(item.name))..."
                importProgress = SeparationProgress(stage: startHint, fraction: 0.06)

                let downloaded = try await OnlineMusicService.downloadBestAudio(for: item, in: pendingDir) { [weak self] dlBytes, totBytes in
                    let frac = (totBytes ?? 0) > 0
                        ? min(0.22, 0.06 + Double(dlBytes) / Double(totBytes!) * 0.16)
                        : min(0.20, 0.06 + Double(dlBytes) / 8_000_000.0 * 0.14)
                    let msg: String
                    if let t = totBytes, t > 0 {
                        msg = "正在下载 \(item.name) (\(AIModelManager.formatMB(dlBytes)) / \(AIModelManager.formatMB(t)))..."
                    } else {
                        msg = "正在下载 \(item.name) (\(AIModelManager.formatMB(dlBytes)))..."
                    }
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.importProgress = SeparationProgress(stage: msg, fraction: frac)
                        if var cur = self.pendingImports.first(where: { $0.id == jobId }),
                           dlBytes - cur.downloadedBytes >= 262_144 {
                            cur.downloadedBytes = dlBytes
                            if let t = totBytes, t > 0 { cur.expectedBytes = t }
                            cur.updatedAt = Date()
                            self.savePendingJob(cur)
                        }
                    }
                }
                cachedAudioURL = downloaded
                let finalSz = (try? fm.attributesOfItem(atPath: downloaded.path)[.size] as? NSNumber)?.int64Value ?? 0
                job.downloadedAudioFilename = downloaded.lastPathComponent
                job.downloadedBytes = finalSz
                job.expectedBytes = max(job.expectedBytes, finalSz)
                job.stage = "downloaded"
                job.updatedAt = Date()
                savePendingJob(job)
            }

            try Task.checkCancellation()

            // 2. 拉取并缓存歌词到 PendingDir，避免下次继续时重复联网
            let pendingLrcURL = pendingDir.appendingPathComponent("lyrics.lrc")
            let fetchedLrc: LRCLyrics?
            if fm.fileExists(atPath: pendingLrcURL.path), let localLrc = try? LRCParser.load(from: pendingLrcURL) {
                fetchedLrc = localLrc
            } else {
                importProgress = SeparationProgress(stage: "正在获取官方同步歌词...", fraction: 0.24)
                let remote = await OnlineMusicService.fetchLyrics(for: item)
                if let remote, !remote.lines.isEmpty {
                    try? LRCParser.serialize(remote).write(to: pendingLrcURL, atomically: true, encoding: .utf8)
                }
                fetchedLrc = remote
            }

            try Task.checkCancellation()

            // 3. 复制已下载音频进入最终歌曲目录并执行离线 AI 分离（成功入库后才删除 PendingDir！）
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let localCopy = destDir.appendingPathComponent(cachedAudioURL.lastPathComponent)
            try? fm.removeItem(at: localCopy)
            try fm.copyItem(at: cachedAudioURL, to: localCopy)

            try await runSeparationPipeline(
                localCopy: localCopy,
                songId: songId,
                title: displayTitle,
                defaultArtist: item.artist,
                destDir: destDir,
                preFetchedLrc: fetchedLrc
            )

            // 全部完成入库：清理断点缓存
            try? fm.removeItem(at: pendingDir)
            pendingImports.removeAll { $0.id == jobId }
            statusMessage = "✓ 已完成「\(displayTitle)」下载与离线分离"
        } catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled || Task.isCancelled {
            try? fm.removeItem(at: destDir)
            loadPendingImports()
            statusMessage = "已暂停「\(item.name)」，已下载数据已完整保留，随时点「继续」恢复"
        } catch {
            try? fm.removeItem(at: destDir)
            loadPendingImports()
            if let cur = pendingImports.first(where: { $0.id == jobId }), cur.downloadedBytes > 0 || cur.isAudioReady {
                errorMessage = "导入中断（已保留断点数据，可点下方「继续」恢复）：\(error.localizedDescription)"
            } else {
                errorMessage = "在线导入失败：\(error.localizedDescription)"
            }
        }

        isPausingImport = false
        activeImportJobId = nil
        activeImportTask = nil
        importingTitle = nil
        isImporting = false
    }

    /// 通过粘贴任意音频直链 URL（mp3 / flac / m4a / wav）一键下载并自动分离入库（支持 HTTP Range 断点续传）
    public func importFromDirectURL(_ urlString: String, customTitle: String = "") async {
        guard !isImporting else { return }
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            errorMessage = "请输入有效的 http / https 音频直链地址"
            return
        }

        isImporting = true
        errorMessage = nil

        #if canImport(UIKit)
        var bgTaskId: UIBackgroundTaskIdentifier = .invalid
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "DirectURLImport") {
            if bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskId)
                bgTaskId = .invalid
            }
        }
        defer {
            if bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskId)
                bgTaskId = .invalid
            }
        }
        #endif

        let inferredTitle = customTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? "在线音频")
            : customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = inferredTitle.isEmpty ? "在线音频" : inferredTitle
        importingTitle = finalTitle

        let jobId = PendingImportJob.makeDirectJobId(urlString: trimmed)
        activeImportJobId = jobId
        let pendingDir = pendingDirectory(for: jobId)
        var job = pendingImports.first(where: { $0.id == jobId }) ?? PendingImportJob(
            id: jobId,
            title: finalTitle,
            artist: "在线直链",
            source: "direct",
            urlId: trimmed,
            lyricId: "",
            directAudioURL: trimmed
        )
        job.updatedAt = Date()
        savePendingJob(job)

        let songId = UUID().uuidString
        let destDir = songDirectory(for: songId)

        do {
            try fm.createDirectory(at: pendingDir, withIntermediateDirectories: true)
            let ext = OnlineMusicService.inferExtension(from: url)
            let cachedAudioURL: URL
            if let existingName = job.downloadedAudioFilename,
               fm.fileExists(atPath: pendingDir.appendingPathComponent(existingName).path) {
                cachedAudioURL = pendingDir.appendingPathComponent(existingName)
                importProgress = SeparationProgress(stage: "已命中断点缓存音频，直接开始离线分离...", fraction: 0.24)
            } else {
                let targetFile = pendingDir.appendingPathComponent("original.\(ext)")
                let partFile = pendingDir.appendingPathComponent("original.\(ext).part")
                importProgress = SeparationProgress(stage: "正在下载音频直链...", fraction: 0.08)
                let (sz, ok) = try await OnlineMusicService.downloadSingleFileResumable(
                    from: url,
                    to: targetFile,
                    partURL: partFile
                ) { [weak self] dlBytes, totBytes in
                    let frac = (totBytes ?? 0) > 0
                        ? min(0.22, 0.06 + Double(dlBytes) / Double(totBytes!) * 0.16)
                        : min(0.20, 0.06 + Double(dlBytes) / 8_000_000.0 * 0.14)
                    let msg = "正在下载直链 (\(AIModelManager.formatMB(dlBytes)))..."
                    Task { @MainActor [weak self] in
                        self?.importProgress = SeparationProgress(stage: msg, fraction: frac)
                    }
                }
                guard ok && sz >= 16_384 else {
                    throw OnlineMusicError.downloadFailed("返回文件过小或并非有效音频，请切换音源重试")
                }
                cachedAudioURL = targetFile
                job.downloadedAudioFilename = targetFile.lastPathComponent
                job.downloadedBytes = sz
                job.expectedBytes = max(job.expectedBytes, sz)
                job.stage = "downloaded"
                job.updatedAt = Date()
                savePendingJob(job)
            }

            try Task.checkCancellation()
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let localCopy = destDir.appendingPathComponent(cachedAudioURL.lastPathComponent)
            try? fm.removeItem(at: localCopy)
            try fm.copyItem(at: cachedAudioURL, to: localCopy)

            try await runSeparationPipeline(
                localCopy: localCopy,
                songId: songId,
                title: finalTitle,
                defaultArtist: "在线直链",
                destDir: destDir,
                preFetchedLrc: nil
            )

            try? fm.removeItem(at: pendingDir)
            pendingImports.removeAll { $0.id == jobId }
            statusMessage = "✓ 已完成「\(finalTitle)」下载与离线分离"
        } catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled || Task.isCancelled {
            try? fm.removeItem(at: destDir)
            loadPendingImports()
            statusMessage = "已暂停「\(finalTitle)」，已下载数据已完整保留，随时点「继续」恢复"
        } catch {
            try? fm.removeItem(at: destDir)
            loadPendingImports()
            errorMessage = "直链导入失败（已保留断点缓存）：\(error.localizedDescription)"
        }

        isPausingImport = false
        activeImportJobId = nil
        activeImportTask = nil
        importingTitle = nil
        isImporting = false
    }

    private func runSeparationPipeline(
        localCopy: URL,
        songId: String,
        title: String,
        defaultArtist: String,
        destDir: URL,
        preFetchedLrc: LRCLyrics?
    ) async throws {
        let embedded = await LRCParser.extractEmbeddedLyrics(from: localCopy)
        let initialLrc = (preFetchedLrc?.lines.isEmpty == false) ? preFetchedLrc : embedded

        let service = separationService
        let activeAiURL = aiModelManager.activeModelURL()
        var analysis = try await runCancellableDetached(priority: .userInitiated) { [weak self] in
            let owner = self
            return try await service.processImportedSong(
                sourceURL: localCopy,
                songId: songId,
                title: title,
                outputDirectory: destDir,
                lrc: initialLrc,
                aiModelURL: activeAiURL
            ) { prog in
                Task { @MainActor in
                    guard let owner, !owner.isPausingImport else { return }
                    owner.importProgress = SeparationProgress(
                        stage: prog.stage,
                        fraction: 0.25 + prog.fraction * 0.72
                    )
                }
            }
        }
        try Task.checkCancellation()

        var finalLrc = initialLrc
        if finalLrc == nil || finalLrc?.lines.isEmpty == true {
            importProgress = SeparationProgress(stage: "正在联网匹配精准同步歌词...", fraction: 0.97)
            finalLrc = await LRCParser.fetchOnlineLyrics(rawTitle: title, duration: analysis.duration)
        }

        var hasLyrics = false
        var artistName = defaultArtist.isEmpty ? "在线导入" : defaultArtist
        if let lrc = finalLrc, !lrc.lines.isEmpty {
            hasLyrics = true
            if let ar = lrc.artist, !ar.isEmpty, artistName == "在线导入" { artistName = ar }
            let serialized = LRCParser.serialize(lrc)
            try? serialized.write(to: lyricsURL(for: songId), atomically: true, encoding: .utf8)
            analysis.phrases = CoreMLSeparationService.filterPhrasesWithLyrics(
                analysis.phrases,
                lrc: lrc,
                duration: analysis.duration,
                isAiSeparated: analysis.separationMode == "ai_mdx" || analysis.separationMode == "coreml_mdx"
            )
            analysis.frames = CoreMLSeparationService.syncFramesWithPhrases(analysis.frames, phrases: analysis.phrases)
            let jsonURL = destDir.appendingPathComponent("reference_analysis.json")
            try? JSONEncoder().encode(analysis).write(to: jsonURL, options: .atomic)
        }

        let pkg = SongPackage(
            id: songId,
            title: title,
            artist: artistName,
            duration: analysis.duration,
            estimatedBpm: analysis.estimatedBpm,
            estimatedKey: analysis.estimatedKey,
            separationMode: analysis.separationMode,
            hasLyrics: hasLyrics
        )
        let metaURL = destDir.appendingPathComponent("meta.json")
        try JSONEncoder().encode(pkg).write(to: metaURL, options: .atomic)
        loadSongs()
    }

    /// 为指定歌曲绑定或替换 `.lrc` 歌词文件，并同步更新乐句歌词字幕
    public func attachLRC(from securityScopedURL: URL, to song: SongPackage) {
        let accessed = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { securityScopedURL.stopAccessingSecurityScopedResource() }
        }
        do {
            let lrc = try LRCParser.load(from: securityScopedURL)
            let dest = lyricsURL(for: song.id)
            try? fm.removeItem(at: dest)
            try fm.copyItem(at: securityScopedURL, to: dest)

            // 更新 reference_analysis.json 中的乐句歌词字段并顺手剔除纯前奏/间奏/尾奏
            if var analysis = loadAnalysis(for: song.id) {
                analysis.phrases = CoreMLSeparationService.filterPhrasesWithLyrics(
                    analysis.phrases,
                    lrc: lrc,
                    duration: analysis.duration,
                    isAiSeparated: analysis.separationMode == "ai_mdx"
                )
                let jsonURL = songDirectory(for: song.id).appendingPathComponent("reference_analysis.json")
                try JSONEncoder().encode(analysis).write(to: jsonURL, options: .atomic)
            }

            var updated = song
            updated.hasLyrics = true
            if let ar = lrc.artist, !ar.isEmpty { updated.artist = ar }
            let metaURL = songDirectory(for: song.id).appendingPathComponent("meta.json")
            try JSONEncoder().encode(updated).write(to: metaURL, options: .atomic)
            loadSongs()
        } catch {
            errorMessage = "导入 LRC 歌词失败：\(error.localizedDescription)"
        }
    }

    /// O(1) 纯内存缓存命中查询（零磁盘 I/O，用于秒开已加载歌曲的复盘页）
    public func cachedAnalysis(for songId: String) -> ReferenceAnalysis? {
        analysisCache[songId]?.value
    }

    private func storeCachedAnalysis(_ analysis: ReferenceAnalysis, for songId: String, mtime: Date?) {
        analysisCache[songId] = (mtime: mtime, value: analysis)
        analysisCacheOrder.removeAll { $0 == songId }
        analysisCacheOrder.append(songId)
        while analysisCacheOrder.count > 6 {
            let oldest = analysisCacheOrder.removeFirst()
            analysisCache.removeValue(forKey: oldest)
        }
    }

    public func loadAnalysis(for songId: String) -> ReferenceAnalysis? {
        let url = songDirectory(for: songId).appendingPathComponent("reference_analysis.json")
        let mtime = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let entry = analysisCache[songId], entry.mtime == mtime {
            return entry.value
        }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ReferenceAnalysis.self, from: data) else {
            return nil
        }
        storeCachedAnalysis(decoded, for: songId, mtime: mtime)
        return decoded
    }

    /// 后台线程解码大体积 reference_analysis.json（4–6MB），彻底避免点击进入复盘页或滑动列表时阻塞主线程掉帧
    public func loadAnalysisAsync(for songId: String) async -> ReferenceAnalysis? {
        let url = songDirectory(for: songId).appendingPathComponent("reference_analysis.json")
        let mtime = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let entry = analysisCache[songId], entry.mtime == mtime {
            return entry.value
        }
        let decoded: ReferenceAnalysis? = await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(ReferenceAnalysis.self, from: data)
        }.value
        if let decoded {
            storeCachedAnalysis(decoded, for: songId, mtime: mtime)
        }
        return decoded
    }

    public func loadLyrics(for songId: String) -> LRCLyrics? {
        let url = lyricsURL(for: songId)
        guard fm.fileExists(atPath: url.path) else { return nil }
        return try? LRCParser.load(from: url)
    }

    public func saveReport(_ report: VocalReport) {
        let url = reportsRootURL.appendingPathComponent("\(report.id).json")
        if let data = try? JSONEncoder().encode(report) {
            try? data.write(to: url, options: .atomic)
            loadReports()
        }
    }

    public func deleteSong(_ song: SongPackage) {
        analysisCache.removeValue(forKey: song.id)
        analysisCacheOrder.removeAll { $0 == song.id }
        try? fm.removeItem(at: songDirectory(for: song.id))
        loadSongs()
    }

    public func deleteReport(_ report: VocalReport) {
        let url = reportsRootURL.appendingPathComponent("\(report.id).json")
        try? fm.removeItem(at: url)
        try? fm.removeItem(at: reportAudioURL(for: report.id))
        VocalPurifyService.deleteArtifacts(for: report.id)
        audioStoreVersion += 1
        loadReports()
    }

    /// 直接基于已分离好的 vocals.m4a + accompaniment.m4a 快速精修制谱（约 1.5 秒：升级 AI-VAD 去伴奏 Miss + 三段转音精细切分 + 去倍频毛刺）
    @discardableResult
    public func reanalyzeSongFromSeparatedStems(_ song: SongPackage, showUserFeedback: Bool = false) async -> ReferenceAnalysis? {
        let destDir = songDirectory(for: song.id)
        let vocURL = vocalsURL(for: song.id)
        let accURL = accompanimentURL(for: song.id)
        guard fm.fileExists(atPath: vocURL.path), fm.fileExists(atPath: accURL.path) else {
            if showUserFeedback {
                errorMessage = "未找到「\(song.title)」的分离音轨，请先点击「AI重分离」或重新导入。"
            }
            return loadAnalysis(for: song.id)
        }
        if showUserFeedback {
            refiningSongId = song.id
            errorMessage = nil
            statusMessage = "正在精修制谱「\(song.title)」…"
        }
        defer {
            if showUserFeedback && refiningSongId == song.id {
                refiningSongId = nil
            }
        }
        let existingLrc = loadLyrics(for: song.id)
        let service = separationService
        let songId = song.id
        let title = song.title
        let mode = song.separationMode
        do {
            let updatedAnalysis = try await Task.detached(priority: .userInitiated) {
                try service.reanalyzeFromSeparatedStems(
                    songId: songId,
                    title: title,
                    outputDirectory: destDir,
                    separationMode: mode,
                    lrc: existingLrc
                )
            }.value
            var updatedPkg = song
            updatedPkg.estimatedKey = updatedAnalysis.estimatedKey
            updatedPkg.estimatedBpm = updatedAnalysis.estimatedBpm
            let metaURL = destDir.appendingPathComponent("meta.json")
            try? JSONEncoder().encode(updatedPkg).write(to: metaURL, options: .atomic)
            loadSongs()
            if showUserFeedback {
                let noteCount = updatedAnalysis.phrases.reduce(0) { $0 + $1.notes.count }
                statusMessage = "✓ 「\(song.title)」精修完成：共 \(updatedAnalysis.phrases.count) 句 · \(noteCount) 个音符（\(updatedAnalysis.estimatedKey)）"
            }
            return updatedAnalysis
        } catch {
            if showUserFeedback {
                statusMessage = nil
                errorMessage = "精修制谱失败：\(error.localizedDescription)"
            }
            return nil
        }
    }

    /// 为曲库中已有歌曲一键使用本地免费 AI 模型重新分离人声与纯伴奏
    public func reseparateWithAi(_ song: SongPackage) async {
        guard let activeAiURL = aiModelManager.activeModelURL() else {
            errorMessage = "请先点击顶部按钮免费下载离线 AI 人声分离模型"
            return
        }
        let destDir = songDirectory(for: song.id)
        guard let files = try? fm.contentsOfDirectory(at: destDir, includingPropertiesForKeys: nil),
              let original = files.first(where: { $0.lastPathComponent.hasPrefix("original.") }) else {
            errorMessage = "未找到原音频文件，请重新导入该歌曲"
            return
        }

        isImporting = true
        importingTitle = song.title
        errorMessage = nil
        importProgress = SeparationProgress(stage: "准备 AI 神经网络重分离...", fraction: 0.05)

        do {
            let existingLrc = loadLyrics(for: song.id)
            let service = separationService
            var analysis = try await Task.detached(priority: .userInitiated) { [weak self] in
                let owner = self
                return try await service.processImportedSong(
                    sourceURL: original,
                    songId: song.id,
                    title: song.title,
                    outputDirectory: destDir,
                    lrc: existingLrc,
                    aiModelURL: activeAiURL
                ) { prog in
                    Task { @MainActor in
                        owner?.importProgress = prog
                    }
                }
            }.value

            if let lrc = existingLrc, !lrc.lines.isEmpty {
                let isAi = (analysis.separationMode == "ai_mdx" || analysis.separationMode == "coreml_mdx")
                analysis.phrases = CoreMLSeparationService.filterPhrasesWithLyrics(
                    analysis.phrases, lrc: lrc, duration: analysis.duration, isAiSeparated: isAi
                )
                analysis.frames = CoreMLSeparationService.syncFramesWithPhrases(analysis.frames, phrases: analysis.phrases)
                let jsonURL = destDir.appendingPathComponent("reference_analysis.json")
                try? JSONEncoder().encode(analysis).write(to: jsonURL, options: .atomic)
            }

            var updated = song
            updated.separationMode = analysis.separationMode
            updated.estimatedKey = analysis.estimatedKey
            updated.estimatedBpm = analysis.estimatedBpm
            let metaURL = destDir.appendingPathComponent("meta.json")
            try JSONEncoder().encode(updated).write(to: metaURL, options: .atomic)
            loadSongs()
        } catch {
            errorMessage = "AI 重分离失败：\(error.localizedDescription)"
        }
        importingTitle = nil
        isImporting = false
    }

    public func deleteAllReports() {
        if let files = try? fm.contentsOfDirectory(at: reportsRootURL, includingPropertiesForKeys: nil) {
            for f in files where f.pathExtension == "json" || f.pathExtension == "m4a" || f.pathExtension == "wav" {
                try? fm.removeItem(at: f)
            }
        }
        audioStoreVersion += 1
        loadReports()
    }

    /// 为已有歌曲一键联网匹配精准同步 LRC 歌词，并基于已分离音轨重跑 AI-VAD + 多段转音精修制谱
    @discardableResult
    public func searchOnlineLyrics(for song: SongPackage) async -> Bool {
        guard let lrc = await LRCParser.fetchOnlineLyrics(rawTitle: song.title, duration: song.duration),
              !lrc.lines.isEmpty else {
            return false
        }
        let serialized = LRCParser.serialize(lrc)
        try? serialized.write(to: lyricsURL(for: song.id), atomically: true, encoding: .utf8)
        if await reanalyzeSongFromSeparatedStems(song) == nil, var analysis = loadAnalysis(for: song.id) {
            let isAi = (analysis.separationMode == "ai_mdx" || analysis.separationMode == "coreml_mdx")
            analysis.phrases = CoreMLSeparationService.filterPhrasesWithLyrics(
                analysis.phrases,
                lrc: lrc,
                duration: analysis.duration,
                isAiSeparated: isAi
            )
            analysis.frames = CoreMLSeparationService.syncFramesWithPhrases(analysis.frames, phrases: analysis.phrases)
            let jsonURL = songDirectory(for: song.id).appendingPathComponent("reference_analysis.json")
            try? JSONEncoder().encode(analysis).write(to: jsonURL, options: .atomic)
        }
        var updated = song
        updated.hasLyrics = true
        if let ar = lrc.artist, !ar.isEmpty { updated.artist = ar }
        let metaURL = songDirectory(for: song.id).appendingPathComponent("meta.json")
        try? JSONEncoder().encode(updated).write(to: metaURL, options: .atomic)
        loadSongs()
        return true
    }
}
