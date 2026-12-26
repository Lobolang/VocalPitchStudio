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

            // 先预解析 MP3 / FLAC / M4A 内嵌同步歌词，用于在制谱阶段直接过滤纯前奏/间奏背景音乐
            let preEmbedded = await LRCParser.extractEmbeddedLyrics(from: localCopy)

            // 后台线程执行高耗时 STFT/CoreML 人声分离与参考 F0 提取
            let service = separationService
            var analysis = try await Task.detached(priority: .userInitiated) { [weak self] in
                let owner = self
                return try await service.processImportedSong(
                    sourceURL: localCopy,
                    songId: songId,
                    title: title,
                    outputDirectory: destDir,
                    lrc: preEmbedded
                ) { prog in
                    Task { @MainActor in
                        owner?.importProgress = prog
                    }
                }
            }.value

            // 若内嵌歌词为纯文本，按切分出的乐句二次对齐；若自带时间戳则直接过滤纯前奏/间奏
            var hasEmbeddedLyrics = false
            var artistName = "本地导入"
            let finalEmbedded: LRCLyrics?
            if let pre = preEmbedded, !pre.lines.isEmpty {
                finalEmbedded = pre
            } else {
                finalEmbedded = await LRCParser.extractEmbeddedLyrics(
                    from: localCopy,
                    phrases: analysis.phrases,
                    duration: analysis.duration
                )
            }

            if let embedded = finalEmbedded, !embedded.lines.isEmpty {
                hasEmbeddedLyrics = true
                if let ar = embedded.artist, !ar.isEmpty { artistName = ar }
                let serialized = LRCParser.serialize(embedded)
                try? serialized.write(to: lyricsURL(for: songId), atomically: true, encoding: .utf8)
                analysis.phrases = CoreMLSeparationService.filterPhrasesWithLyrics(analysis.phrases, lrc: embedded)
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

            // 更新 reference_analysis.json 中的乐句歌词字段并顺手剔除纯前奏/间奏
            if var analysis = loadAnalysis(for: song.id) {
                analysis.phrases = CoreMLSeparationService.filterPhrasesWithLyrics(analysis.phrases, lrc: lrc)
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

    public func deleteAllReports() {
        if let files = try? fm.contentsOfDirectory(at: reportsRootURL, includingPropertiesForKeys: nil) {
            for f in files where f.pathExtension == "json" {
                try? fm.removeItem(at: f)
            }
        }
        loadReports()
    }
}
