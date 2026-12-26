import Foundation
import Observation

/// 本地离线曲库、LRC 歌词与历史唱功报告管理器（存储于 Documents/Songs/）
@MainActor
@Observable
public final class SongLibraryStore {
    public var songs: [SongPackage] = []
    public var reports: [VocalReport] = []
    public var isImporting: Bool = false
    public var importProgress: SeparationProgress = SeparationProgress(stage: "", fraction: 0)
    public var errorMessage: String?
    public let aiModelManager = AIModelManager()

    private let separationService = CoreMLSeparationService()
    private let fm = FileManager.default

    private var songsRootURL: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("Songs", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var reportsRootURL: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("Reports", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public init() {
        reloadAll()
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

    /// 仅存系统临时目录的当次复盘干声路径（退出报告页立即物理删除，不永久保存）
    public func temporaryReviewURL(takeId: String) -> URL {
        fm.temporaryDirectory.appendingPathComponent("vps_review_\(takeId).m4a")
    }

    public func deleteTemporaryReviewFile(at url: URL?) {
        guard let url else { return }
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
                    isAiSeparated: analysis.separationMode == "ai_mdx"
                )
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

            let (audioURL, ext) = try await OnlineMusicService.resolveAudioURL(for: item)
            importProgress = SeparationProgress(stage: "正在下载高清音频 (\(item.name))...", fraction: 0.12)

            let localCopy = destDir.appendingPathComponent("original.\(ext)")
            try await downloadRemoteAudio(from: audioURL, to: localCopy)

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
                isAiSeparated: analysis.separationMode == "ai_mdx"
            )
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

    public func loadAnalysis(for songId: String) -> ReferenceAnalysis? {
        let url = songDirectory(for: songId).appendingPathComponent("reference_analysis.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ReferenceAnalysis.self, from: data)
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
        try? fm.removeItem(at: songDirectory(for: song.id))
        loadSongs()
    }

    public func deleteReport(_ report: VocalReport) {
        let url = reportsRootURL.appendingPathComponent("\(report.id).json")
        try? fm.removeItem(at: url)
        loadReports()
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
                analysis.phrases = CoreMLSeparationService.filterPhrasesWithLyrics(
                    analysis.phrases, lrc: lrc, duration: analysis.duration, isAiSeparated: analysis.separationMode == "ai_mdx"
                )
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
            for f in files where f.pathExtension == "json" {
                try? fm.removeItem(at: f)
            }
        }
        loadReports()
    }

    /// 为已有歌曲一键联网匹配精准同步 LRC 歌词，并自动过滤前奏/间奏/尾奏
    @discardableResult
    public func searchOnlineLyrics(for song: SongPackage) async -> Bool {
        guard let lrc = await LRCParser.fetchOnlineLyrics(rawTitle: song.title, duration: song.duration),
              !lrc.lines.isEmpty else {
            return false
        }
        let serialized = LRCParser.serialize(lrc)
        try? serialized.write(to: lyricsURL(for: song.id), atomically: true, encoding: .utf8)
        if var analysis = loadAnalysis(for: song.id) {
            analysis.phrases = CoreMLSeparationService.filterPhrasesWithLyrics(
                analysis.phrases,
                lrc: lrc,
                duration: analysis.duration
            )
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
