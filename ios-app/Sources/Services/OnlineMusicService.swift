import Foundation

/// 在线搜歌结果条目（兼容 GD音乐台 API 与标准 Meting API）
public struct OnlineSongItem: Identifiable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let artist: String
    public let album: String
    public let urlId: String
    public let lyricId: String
    public let source: String
    public let directAudioURL: String?

    public init(
        id: String,
        name: String,
        artist: String,
        album: String,
        urlId: String,
        lyricId: String,
        source: String,
        directAudioURL: String? = nil
    ) {
        self.id = id
        self.name = name
        self.artist = artist
        self.album = album
        self.urlId = urlId
        self.lyricId = lyricId
        self.source = source
        self.directAudioURL = directAudioURL
    }
}

public enum OnlineMusicSource: String, CaseIterable, Identifiable, Sendable {
    case netease = "netease"
    case joox = "joox"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .netease: return "网易云"
        case .joox: return "JOOX华语"
        }
    }
}

public enum OnlineMusicError: LocalizedError {
    case invalidEndpoint
    case rateLimited
    case emptyAudioURL
    case httpError(Int)
    case downloadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "音源接口地址格式不正确，请在右上角「⚙ 音源」检查配置。"
        case .rateLimited: return "公共接口当前限流，请稍等几秒再试，或切换音源 / 粘贴直链。"
        case .emptyAudioURL: return "该歌曲暂无可下载的免费音频直链，可尝试切换另一音源（如 JOOX / 网易云）或其他版本。"
        case .httpError(let code): return "接口请求失败 (HTTP \(code))，可稍后重试或更换自定义音源。"
        case .downloadFailed(let msg): return "音频下载失败：\(msg)"
        }
    }
}

/// 在线搜歌、拉取 320kbps 音频与官方 LRC 歌词服务：
/// - 默认接入开源社区常用的 GD音乐台聚合接口（支持网易云 / JOOX 双源，带防抖限流保护）
/// - 自动兼容自定义 Meting API 与任意 MP3/FLAC/M4A 直链下载
public enum OnlineMusicService {
    public static let defaultApiBaseURL = "https://music-api.gdstudio.xyz/api.php"
    private static let apiURLKey = "vps_online_music_api_base_url"

    public static var apiBaseURL: String {
        get {
            let saved = UserDefaults.standard.string(forKey: apiURLKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (saved?.isEmpty == false) ? saved! : defaultApiBaseURL
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                UserDefaults.standard.removeObject(forKey: apiURLKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: apiURLKey)
            }
        }
    }

    public static func resetDefaultApiURL() {
        UserDefaults.standard.removeObject(forKey: apiURLKey)
    }

    private static var isMetingStyle: Bool {
        let lower = apiBaseURL.lowercased()
        return lower.contains("meting") && !lower.contains("gdstudio")
    }

    /// 搜索在线歌曲
    public static func searchSongs(
        keyword: String,
        source: OnlineMusicSource,
        count: Int = 15
    ) async throws -> [OnlineSongItem] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var comps = URLComponents(string: apiBaseURL)
        if isMetingStyle {
            comps?.queryItems = [
                URLQueryItem(name: "server", value: source.rawValue),
                URLQueryItem(name: "type", value: "search"),
                URLQueryItem(name: "id", value: trimmed),
            ]
        } else {
            comps?.queryItems = [
                URLQueryItem(name: "types", value: "search"),
                URLQueryItem(name: "source", value: source.rawValue),
                URLQueryItem(name: "name", value: trimmed),
                URLQueryItem(name: "count", value: "\(count)"),
                URLQueryItem(name: "pages", value: "1"),
            ]
        }
        guard let url = comps?.url else { throw OnlineMusicError.invalidEndpoint }

        let data = try await fetchData(from: url, timeout: 12)
        return parseSearchJSON(data, defaultSource: source.rawValue)
    }

    /// 解析歌曲下载直链（优先 320kbps，自动降级 192 / 128）
    public static func resolveAudioURL(for item: OnlineSongItem) async throws -> (url: URL, ext: String) {
        if let direct = item.directAudioURL, let u = URL(string: direct), !direct.isEmpty {
            return (u, inferExtension(from: u))
        }

        if isMetingStyle {
            var comps = URLComponents(string: apiBaseURL)
            comps?.queryItems = [
                URLQueryItem(name: "server", value: item.source),
                URLQueryItem(name: "type", value: "url"),
                URLQueryItem(name: "id", value: item.urlId),
            ]
            guard let url = comps?.url else { throw OnlineMusicError.invalidEndpoint }
            return (url, "mp3")
        }

        for br in [320, 192, 128] {
            var comps = URLComponents(string: apiBaseURL)
            comps?.queryItems = [
                URLQueryItem(name: "types", value: "url"),
                URLQueryItem(name: "source", value: item.source),
                URLQueryItem(name: "id", value: item.urlId),
                URLQueryItem(name: "br", value: "\(br)"),
            ]
            guard let reqURL = comps?.url else { throw OnlineMusicError.invalidEndpoint }
            do {
                let data = try await fetchData(from: reqURL, timeout: 12)
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let urlStr = obj["url"] as? String,
                   !urlStr.isEmpty,
                   let audioURL = URL(string: urlStr) {
                    return (audioURL, inferExtension(from: audioURL))
                }
            } catch OnlineMusicError.rateLimited {
                throw OnlineMusicError.rateLimited
            } catch {
                continue
            }
        }
        throw OnlineMusicError.emptyAudioURL
    }

    /// 拉取歌曲对应的官方同步 LRC 歌词（失败不阻断下载）
    public static func fetchLyrics(for item: OnlineSongItem) async -> LRCLyrics? {
        var comps = URLComponents(string: apiBaseURL)
        if isMetingStyle {
            comps?.queryItems = [
                URLQueryItem(name: "server", value: item.source),
                URLQueryItem(name: "type", value: "lrc"),
                URLQueryItem(name: "id", value: item.lyricId),
            ]
        } else {
            comps?.queryItems = [
                URLQueryItem(name: "types", value: "lyric"),
                URLQueryItem(name: "source", value: item.source),
                URLQueryItem(name: "id", value: item.lyricId),
            ]
        }
        guard let url = comps?.url else { return nil }
        guard let data = try? await fetchData(from: url, timeout: 8) else { return nil }

        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let lrcText = (obj["lyric"] as? String) ?? (obj["lrc"] as? String),
           !lrcText.isEmpty {
            let parsed = LRCParser.parse(lrcText)
            return parsed.lines.isEmpty ? nil : parsed
        }
        if let rawStr = String(data: data, encoding: .utf8), rawStr.contains("[0") {
            let parsed = LRCParser.parse(rawStr)
            return parsed.lines.isEmpty ? nil : parsed
        }
        return nil
    }

    /// 通用解析搜索结果 JSON（支持 GDStudio 与 Meting 数组格式）
    public static func parseSearchJSON(_ data: Data, defaultSource: String) -> [OnlineSongItem] {
        guard let rawArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        var items: [OnlineSongItem] = []
        items.reserveCapacity(rawArray.count)

        for (idx, dict) in rawArray.enumerated() {
            let name = (dict["name"] as? String) ?? (dict["title"] as? String) ?? ""
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let artist: String
            if let arr = dict["artist"] as? [String] {
                artist = arr.joined(separator: " / ")
            } else if let str = dict["artist"] as? String {
                artist = str
            } else if let str = dict["author"] as? String {
                artist = str
            } else {
                artist = "未知歌手"
            }

            let album = (dict["album"] as? String) ?? ""
            let idVal = stringValue(dict["id"]) ?? "\(idx)"
            let urlId = stringValue(dict["url_id"]) ?? idVal
            let lyricId = stringValue(dict["lyric_id"]) ?? idVal
            let src = (dict["source"] as? String) ?? defaultSource
            let directURL = dict["url"] as? String

            items.append(OnlineSongItem(
                id: "\(src)-\(idVal)-\(idx)",
                name: name,
                artist: artist.isEmpty ? "未知歌手" : artist,
                album: album,
                urlId: urlId,
                lyricId: lyricId,
                source: src,
                directAudioURL: directURL
            ))
        }
        return items
    }

    private static func stringValue(_ any: Any?) -> String? {
        if let s = any as? String, !s.isEmpty { return s }
        if let n = any as? NSNumber { return n.stringValue }
        return nil
    }

    public static func inferExtension(from url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if ["mp3", "m4a", "flac", "wav", "aac", "ogg"].contains(ext) {
            return ext
        }
        return "mp3"
    }

    private static func fetchData(from url: URL, timeout: TimeInterval) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("VocalPitchStudio/1.8 (iOS)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse {
            if http.statusCode == 429 || http.statusCode == 503 {
                throw OnlineMusicError.rateLimited
            }
            if http.statusCode < 200 || http.statusCode >= 300 {
                if let body = String(data: data, encoding: .utf8), body.contains("1015") {
                    throw OnlineMusicError.rateLimited
                }
                throw OnlineMusicError.httpError(http.statusCode)
            }
        }
        if let body = String(data: data, encoding: .utf8), body.contains("error code: 1015") {
            throw OnlineMusicError.rateLimited
        }
        return data
    }
}
