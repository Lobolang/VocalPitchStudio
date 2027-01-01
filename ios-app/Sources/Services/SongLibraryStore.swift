import Foundation
import Observation

/// 本地离线曲库、LRC 歌词与历史唱功报告管理器（存储于 Documents/Songs/）
@MainActor
@Observable
public final class SongLibraryStore {
    public var songs: [SongPackage] = []
    public var reports: [VocalReport] = []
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

    private let separationService = CoreMLSeparationService()
    private let fm = FileManager.default
    private let songsRootURL: URL
    private let reportsRootURL: URL

    @ObservationIgnored private var analysisCache: [String: (mtime: Date?, value: ReferenceAnalysis)] = [:]
    @ObservationIgnored private var analysisCacheOrder: [String] = []
    @ObservationIgnored private var reportAudioSizeCache: [String: String?] = [:]
    @ObservationIgnored private var cachedAudioMetaVersion: Int = -1

    public init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let sDir = docs.appendingPathComponent("Songs", isDirectory: true)
        let rDir = docs.appendingPathComponent("Reports", isDirectory: true)
        try? FileManager.default.createDirectory(at: sDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: rDir, withIntermediateDirectories: true)
        self.songsRootURL = sDir
        self.reportsRootURL = rDir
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

    /// 报告专属持久化干声路径（Documents/Reports/<reportId>.m4a，支持历史复盘回放与 AI 音色生成，且可随时单独删除或随报告一并删除）
    public func reportAudioURL(for reportId: String) -> URL {
        reportsRootURL.appendingPathComponent("\(reportId).m4a")
    }

    public func existingReportAudioURL(for reportId: String) -> URL? {
        guard hasReportAudio(for: reportId) else { return nil }
        return reportAudioURL(for: reportId)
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
        let url = reportAudioURL(for: reportId)
        let label: String?
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let bytes = (attrs[.size] as? NSNumber)?.int64Value, bytes > 0 {
            let mb = Double(bytes) / 1_048_576.0
            label = mb >= 0.1 ? String(format: "%.1fMB", mb) : "\(max(1, bytes / 1024))KB"
        } else {
            label = nil
        }
        reportAudioSizeCache[reportId] = label
        return label
    }

    /// 将本次跟唱录制完成的干声持久化保存到对应唱功报告，便于日后在历史报告中回放与 AI 生成
    @discardableResult
    public func saveReportAudio(from tempURL: URL?, for reportId: String) -> URL? {
        guard let src = tempURL, fm.fileExists(atPath: src.path) else { return nil }
        let dst = reportAudioURL(for: reportId)
        if src.standardizedFileURL == dst.standardizedFileURL { return dst }
        try? fm.removeItem(at: dst)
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

    /// 仅删除某条报告对应的干声录音（保留评分、雷达图与音高曲线）
    public func deleteReportAudio(for reportId: String) {
        let url = reportAudioURL(for: reportId)
        try? fm.removeItem(at: url)
        VocalPurifyService.deleteArtifacts(for: reportId)
        audioStoreVersion += 1
    }

    /// 跟唱过程中写入系统临时目录的未结算录音路径（未完成打分直接退出时清理）
    public func temporaryReviewURL(takeId: String) -> URL {
        fm.temporaryDirectory.appendingPathComponent("vps_review_\(takeId).m4a")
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

        isImporting = false
    }

    /// 在线搜歌一键下载音频 + 拉取官方 LRC 歌词 + 自动执行免费离线 AI 人声分离入库
    public func importOnlineSong(_ item: OnlineSongItem) async {
        guard !isImporting else { return }
        isImporting = true
        errorMessage = nil
        importProgress = SeparationProgress(stage: "正在解析音频下载链接...", fraction: 0.04)

        let songId = UUID().uuidString
        let destDir = songDirectory(for: songId)
        let displayTitle = item.artist.isEmpty || item.artist == "未知歌手"
            ? item.name
            : "\(item.artist) - \(item.name)"

        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

            importProgress = SeparationProgress(stage: "正在高速下载高清音频 (\(item.name))...", fraction: 0.10)
            let localCopy = try await OnlineMusicService.downloadBestAudio(for: item, in: destDir)

            importProgress = SeparationProgress(stage: "正在获取官方同步歌词...", fraction: 0.24)
            let fetchedLrc = await OnlineMusicService.fetchLyrics(for: item)

            try await runSeparationPipeline(
                localCopy: localCopy,
                songId: songId,
                title: displayTitle,
                defaultArtist: item.artist,
                destDir: destDir,
                preFetchedLrc: fetchedLrc
            )
        } catch {
            try? fm.removeItem(at: destDir)
            errorMessage = "在线导入失败：\(error.localizedDescription)"
        }

        isImporting = false
    }

    /// 通过粘贴任意音频直链 URL（mp3 / flac / m4a / wav）一键下载并自动分离入库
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
        importProgress = SeparationProgress(stage: "正在下载音频直链...", fraction: 0.08)

        let songId = UUID().uuidString
        let destDir = songDirectory(for: songId)
        let inferredTitle = customTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? "在线音频")
            : customTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let ext = OnlineMusicService.inferExtension(from: url)
            let localCopy = destDir.appendingPathComponent("original.\(ext)")
            try await downloadRemoteAudio(from: url, to: localCopy)

            try await runSeparationPipeline(
                localCopy: localCopy,
                songId: songId,
                title: inferredTitle.isEmpty ? "在线音频" : inferredTitle,
                defaultArtist: "在线直链",
                destDir: destDir,
                preFetchedLrc: nil
            )
        } catch {
            try? fm.removeItem(at: destDir)
            errorMessage = "直链导入失败：\(error.localizedDescription)"
        }

        isImporting = false
    }

    private func downloadRemoteAudio(from url: URL, to destination: URL) async throws {
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.setValue("VocalPitchStudio/1.8 (iOS)", forHTTPHeaderField: "User-Agent")
        let (tmpURL, resp) = try await URLSession.shared.download(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode < 200 || http.statusCode >= 300 {
            throw OnlineMusicError.httpError(http.statusCode)
        }
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: tmpURL, to: destination)
        let attrs = try fm.attributesOfItem(atPath: destination.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if size < 16_384 {
            throw OnlineMusicError.downloadFailed("返回文件过小或并非有效音频，请切换音源重试")
        }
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
        var analysis = try await Task.detached(priority: .userInitiated) { [weak self] in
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
                    owner?.importProgress = SeparationProgress(
                        stage: prog.stage,
                        fraction: 0.25 + prog.fraction * 0.72
                    )
                }
            }
        }.value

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
