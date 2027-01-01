import Foundation

/// 在线搜歌结果条目（兼容国内网易云直连、Meting 多节点与 GD音乐台 API）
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
    case kuwo = "kuwo"
    case joox = "joox"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .netease: return "网易云"
        case .kuwo: return "酷我"
        case .joox: return "JOOX"
        }
    }
}

public enum OnlineMusicError: LocalizedError {
    case invalidEndpoint
    case rateLimited
    case emptyAudioURL
    case tlsBlocked(String)
    case httpError(Int)
    case downloadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "音源接口地址格式不正确，请在右上角「⚙ 音源/直链」检查配置。"
        case .rateLimited: return "公共接口当前限流，请稍等几秒再试，或切换音源 / 粘贴直链。"
        case .emptyAudioURL: return "该歌曲暂无免费完整音频直链（可能为版权VIP专享），建议换搜其他版本/Live版，或粘贴直链导入。"
        case .tlsBlocked(let tip): return tip
        case .httpError(let code): return "接口请求失败 (HTTP \(code))，可稍后重试或更换自定义音源。"
        case .downloadFailed(let msg): return "音频下载失败：\(msg)"
        }
    }
}

/// 在线搜歌、多节点高清音频下载与官方同步 LRC 歌词服务（v1.8.1 国内直连加固版）：
/// - 网易云模式默认直连国内官方 `music.163.com` 搜歌与拉歌词，彻底杜绝海外节点 TLS 报错；
/// - 音频下载自动按「国内 Meting (.cn 320kbps) → 国内备用 Meting → GD音乐台」多节点无缝容灾！
/// - 完整支持用户自定义 Meting / GDStudio 接口与任意音频直链导入。
public enum OnlineMusicService {
    public static let defaultApiBaseURL = "https://api.qijieya.cn/meting/"
    private static let fallbackMetingURL = "https://api.injahow.cn/meting/"
    private static let gdstudioApiURL = "https://music-api.gdstudio.xyz/api.php"
    private static let apiURLKey = "vps_online_music_api_base_url"

    public static var hasCustomApiURL: Bool {
        let saved = UserDefaults.standard.string(forKey: apiURLKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !saved.isEmpty && saved != defaultApiBaseURL && saved != gdstudioApiURL
    }

    public static var apiBaseURL: String {
        get {
            let saved = UserDefaults.standard.string(forKey: apiURLKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // 自动将旧版 v1.8.0 默认的海外 gdstudio 升级为国内直连默认节点
            if saved.isEmpty || saved == gdstudioApiURL {
                return defaultApiBaseURL
            }
            return saved
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == defaultApiBaseURL {
                UserDefaults.standard.removeObject(forKey: apiURLKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: apiURLKey)
            }
        }
    }

    public static func resetDefaultApiURL() {
        UserDefaults.standard.removeObject(forKey: apiURLKey)
    }

    private static func isMetingStyle(_ urlStr: String) -> Bool {
        let lower = urlStr.lowercased()
        return lower.contains("meting") && !lower.contains("gdstudio")
    }

    /// 搜索在线歌曲（网易云 / 酷我默认国内官方直连，支持每页 25 条翻页加载）
    public static func searchSongs(
        keyword: String,
        source: OnlineMusicSource,
        count: Int = 25,
        page: Int = 1
    ) async throws -> [OnlineSongItem] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let safePage = max(1, page)

        // 1. 网易云 / 酷我默认优先走国内官方直连搜索（无需代理、零 TLS 故障、响应极快）
        if source == .netease && !hasCustomApiURL {
            if let direct = try? await searchNeteaseDirect(keyword: trimmed, limit: count, page: safePage), !direct.isEmpty {
                return direct
            }
        }
        if source == .kuwo && !hasCustomApiURL {
            if let kuwo = try? await searchKuwoDirect(keyword: trimmed, limit: count, page: safePage), !kuwo.isEmpty {
                return kuwo
            }
        }

        // 2. 若用户配了自定义接口，按自定义接口格式搜索
        if hasCustomApiURL {
            let base = apiBaseURL
            var comps = URLComponents(string: base)
            if isMetingStyle(base) {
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
                    URLQueryItem(name: "pages", value: "\(safePage)"),
                ]
            }
            guard let url = comps?.url else { throw OnlineMusicError.invalidEndpoint }
            let data = try await fetchData(from: url, timeout: 12)
            return parseSearchJSON(data, defaultSource: source.rawValue)
        }

        // 3. JOOX 或兜底走 GDStudio 接口（若国内直连被墙触发 TLS 错误，给出清晰引导）
        var comps = URLComponents(string: gdstudioApiURL)
        comps?.queryItems = [
            URLQueryItem(name: "types", value: "search"),
            URLQueryItem(name: "source", value: source.rawValue),
            URLQueryItem(name: "name", value: trimmed),
            URLQueryItem(name: "count", value: "\(count)"),
            URLQueryItem(name: "pages", value: "\(safePage)"),
        ]
        guard let url = comps?.url else { throw OnlineMusicError.invalidEndpoint }
        do {
            let data = try await fetchData(from: url, timeout: 10)
            return parseSearchJSON(data, defaultSource: source.rawValue)
        } catch let err as URLError where isTLSError(err) {
            throw OnlineMusicError.tlsBlocked("当前网络直连海外 \(source.displayName) 受限，请切换左侧「网易云(国内直连)」即可直接搜歌！")
        }
    }

    /// 网易云官方国内直连搜歌（music.163.com，支持 offset 翻页）
    private static func searchNeteaseDirect(keyword: String, limit: Int, page: Int = 1) async throws -> [OnlineSongItem] {
        let offset = max(0, (page - 1) * limit)
        var comps = URLComponents(string: "https://music.163.com/api/cloudsearch/pc")
        comps?.queryItems = [
            URLQueryItem(name: "s", value: keyword),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "offset", value: "\(offset)"),
        ]
        guard let url = comps?.url else { return [] }
        let data = try await fetchData(from: url, timeout: 10)
        return parseNeteaseCloudSearchJSON(data)
    }

    /// 解析网易云官方 cloudsearch/pc 返回 JSON
    public static func parseNeteaseCloudSearchJSON(_ data: Data) -> [OnlineSongItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]] else {
            return []
        }
        var items: [OnlineSongItem] = []
        items.reserveCapacity(songs.count)
        for (idx, s) in songs.enumerated() {
            guard let name = s["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            let idStr = stringValue(s["id"]) ?? "\(idx)"
            var artists: [String] = []
            if let ar = s["ar"] as? [[String: Any]] {
                artists = ar.compactMap { $0["name"] as? String }
            } else if let ar = s["artists"] as? [[String: Any]] {
                artists = ar.compactMap { $0["name"] as? String }
            }
            let artistStr = artists.isEmpty ? "未知歌手" : artists.joined(separator: " / ")
            let album = ((s["al"] as? [String: Any])?["name"] as? String)
                ?? ((s["album"] as? [String: Any])?["name"] as? String)
                ?? ""

            items.append(OnlineSongItem(
                id: "netease-\(idStr)-\(idx)",
                name: name,
                artist: artistStr,
                album: album,
                urlId: idStr,
                lyricId: idStr,
                source: "netease",
                directAudioURL: nil
            ))
        }
        return items
    }

    /// 酷我官方国内直连搜歌（https://search.kuwo.cn，支持 pn 翻页，自动过滤 <60s 彩铃）
    private static func searchKuwoDirect(keyword: String, limit: Int, page: Int = 1) async throws -> [OnlineSongItem] {
        let pn = max(0, page - 1)
        var comps = URLComponents(string: "https://search.kuwo.cn/r.s")
        comps?.queryItems = [
            URLQueryItem(name: "all", value: keyword),
            URLQueryItem(name: "ft", value: "music"),
            URLQueryItem(name: "rformat", value: "json"),
            URLQueryItem(name: "encoding", value: "utf8"),
            URLQueryItem(name: "rn", value: "\(max(limit + 6, 30))"),
            URLQueryItem(name: "pn", value: "\(pn)"),
        ]
        guard let url = comps?.url else { return [] }
        let data = try await fetchData(from: url, timeout: 10)
        guard let raw = String(data: data, encoding: .utf8) else { return [] }
        return Array(parseKuwoSearchText(raw).prefix(limit))
    }

    /// 解析酷我单引号 JSON 搜索响应，并自动过滤彩铃短片段与解码 HTML 实体
    public static func parseKuwoSearchText(_ text: String) -> [OnlineSongItem] {
        guard let absRange = text.range(of: "'abslist':[") ?? text.range(of: "\"abslist\":[") else {
            return []
        }
        let body = text[absRange.upperBound...]
        var items: [OnlineSongItem] = []
        var depth = 0
        var inSingleQuote = false
        var objStart: String.Index?

        var idx = body.startIndex
        while idx < body.endIndex {
            let ch = body[idx]
            if ch == "'" && (idx == body.startIndex || body[body.index(before: idx)] != "\\") {
                inSingleQuote.toggle()
            } else if !inSingleQuote {
                if ch == "{" {
                    if depth == 0 { objStart = idx }
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0, let s = objStart {
                        let block = String(body[s...idx])
                        if let item = parseKuwoItemBlock(block, index: items.count) {
                            items.append(item)
                        }
                        objStart = nil
                    }
                } else if ch == "]" && depth == 0 {
                    break
                }
            }
            idx = body.index(after: idx)
        }
        return items
    }

    private static func parseKuwoItemBlock(_ block: String, index: Int) -> OnlineSongItem? {
        func extractField(_ key: String) -> String {
            let token = "'\(key)':'"
            guard let r = block.range(of: token) else { return "" }
            var cur = r.upperBound
            var out = ""
            while cur < block.endIndex {
                let c = block[cur]
                if c == "'" { break }
                out.append(c)
                cur = block.index(after: cur)
            }
            return decodeHtmlEntities(out).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let name = extractField("NAME")
        guard !name.isEmpty else { return nil }
        var rid = extractField("DC_TARGETID")
        if rid.isEmpty {
            rid = extractField("MUSICRID").replacingOccurrences(of: "MUSIC_", with: "")
        }
        guard !rid.isEmpty else { return nil }

        // 自动过滤掉 <60 秒的铃声/短片段
        if let dur = Int(extractField("DURATION")), dur > 0 && dur < 60 {
            return nil
        }

        let artist = extractField("ARTIST").isEmpty ? "未知歌手" : extractField("ARTIST")
        let album = extractField("ALBUM")
        return OnlineSongItem(
            id: "kuwo-\(rid)-\(index)",
            name: name,
            artist: artist,
            album: album,
            urlId: rid,
            lyricId: rid,
            source: "kuwo",
            directAudioURL: nil
        )
    }

    private static func decodeHtmlEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
    }

    /// 酷我官方多档音质直链解析（320kbps 优先 → 128kbps HTTPS 兜底）
    private static func resolveKuwoAudioURLs(rid: String) async -> [(url: URL, ext: String)] {
        var out: [(url: URL, ext: String)] = []
        for br in ["320kmp3", "128kmp3"] {
            var comps = URLComponents(string: "https://mobi.kuwo.cn/mobi.s")
            comps?.queryItems = [
                URLQueryItem(name: "f", value: "web"),
                URLQueryItem(name: "source", value: "kwplayercar_ar_6.0.0.9_B_jiakong_vh.apk"),
                URLQueryItem(name: "from", value: "pc"),
                URLQueryItem(name: "type", value: "convert_url_with_sign"),
                URLQueryItem(name: "br", value: br),
                URLQueryItem(name: "rid", value: rid),
            ]
            if let reqURL = comps?.url,
               let data = try? await fetchData(from: reqURL, timeout: 8),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let d = root["data"] as? [String: Any],
               let urlStr = d["url"] as? String,
               let audioURL = URL(string: urlStr) {
                let dur = (d["duration"] as? NSNumber)?.intValue ?? 120
                if dur >= 45 {
                    out.append((audioURL, inferExtension(from: audioURL)))
                }
            }
        }
        // 备用 antiserver HTTPS 音频直链
        if let antiURL = URL(string: "http://antiserver.kuwo.cn/anti.s?type=convert_url&rid=MUSIC_\(rid)&format=mp3&response=url"),
           let data = try? await fetchData(from: antiURL, timeout: 8),
           let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("http"),
           let audioURL = URL(string: raw) {
            out.append((audioURL, inferExtension(from: audioURL)))
        }
        return out
    }

    /// 解析酷我官方 OpenAPI 同步歌词 JSON
    public static func parseKuwoLyricJSON(_ data: Data) -> LRCLyrics? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = root["data"] as? [String: Any],
              let list = d["lrclist"] as? [[String: Any]] else {
            return nil
        }
        var lines: [LRCLine] = []
        lines.reserveCapacity(list.count)
        for item in list {
            guard let tStr = stringValue(item["time"]), let t = Double(tStr),
                  let lyric = item["lineLyric"] as? String else { continue }
            let clean = decodeHtmlEntities(lyric).trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                lines.append(LRCLine(time: t, text: clean))
            }
        }
        guard !lines.isEmpty else { return nil }
        lines.sort { $0.time < $1.time }
        return LRCLyrics(lines: lines)
    }

    /// 生成多节点容灾音频候选直链（国内 .cn 320kbps 节点优先，自动顺延兜底）
    public static func candidateAudioURLs(for item: OnlineSongItem) async -> [(url: URL, ext: String)] {
        var candidates: [(url: URL, ext: String)] = []

        if let direct = item.directAudioURL, let u = URL(string: direct), !direct.isEmpty {
            candidates.append((u, inferExtension(from: u)))
        }

        // 1. 用户自定义 Meting / 接口优先
        if hasCustomApiURL {
            let base = apiBaseURL
            if isMetingStyle(base) {
                var comps = URLComponents(string: base)
                comps?.queryItems = [
                    URLQueryItem(name: "server", value: item.source),
                    URLQueryItem(name: "type", value: "url"),
                    URLQueryItem(name: "id", value: item.urlId),
                ]
                if let u = comps?.url { candidates.append((u, "mp3")) }
            } else if let resolved = await resolveGDStudioStyleURL(apiBase: base, item: item) {
                candidates.append(resolved)
            }
        }

        // 2. 网易云 / 酷我：国内直连高音质节点（免翻墙！）
        if item.source == "netease" {
            for metingBase in [defaultApiBaseURL, fallbackMetingURL] {
                var comps = URLComponents(string: metingBase)
                comps?.queryItems = [
                    URLQueryItem(name: "server", value: "netease"),
                    URLQueryItem(name: "type", value: "url"),
                    URLQueryItem(name: "id", value: item.urlId),
                ]
                if let u = comps?.url { candidates.append((u, "mp3")) }
            }
        } else if item.source == "kuwo" {
            let kuwoURLs = await resolveKuwoAudioURLs(rid: item.urlId)
            candidates.append(contentsOf: kuwoURLs)
        }

        // 3. GD音乐台（海外/代理环境下可用，作为 JOOX 主节点或兜底）
        if (item.source != "netease" && item.source != "kuwo") || candidates.isEmpty {
            if let gd = await resolveGDStudioStyleURL(apiBase: gdstudioApiURL, item: item) {
                candidates.append(gd)
            }
        }
        return candidates
    }

    /// 依次尝试多节点下载有效音频文件（支持 HTTP Range 断点续传与实时字节进度；取消/中断时绝不删 `.part` 缓存！）
    public static func downloadBestAudio(
        for item: OnlineSongItem,
        in directory: URL,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> URL {
        let candidates = await candidateAudioURLs(for: item)
        var lastError: Error = OnlineMusicError.emptyAudioURL
        var fallbackSmallFile: URL?
        var fallbackSmallSize: Int64 = 0

        for (idx, cand) in candidates.enumerated() {
            try Task.checkCancellation()
            let partURL = directory.appendingPathComponent("cand_\(idx).\(cand.ext).part")
            let tmpDest = directory.appendingPathComponent("cand_\(idx).\(cand.ext)")
            do {
                let (size, isAudio) = try await downloadSingleFileResumable(
                    from: cand.url,
                    to: tmpDest,
                    partURL: partURL,
                    onProgress: onProgress
                )
                if isAudio && size >= 450_000 {
                    // 完整高质量音频（> 450KB），直接采用！
                    let finalURL = directory.appendingPathComponent("original.\(cand.ext)")
                    try? FileManager.default.removeItem(at: finalURL)
                    try FileManager.default.moveItem(at: tmpDest, to: finalURL)
                    if let old = fallbackSmallFile { try? FileManager.default.removeItem(at: old) }
                    return finalURL
                } else if isAudio && size >= 80_000 && size > fallbackSmallSize {
                    // 记录较小的可用片段作为最后兜底，继续尝试下一节点看能否拿到完整版
                    if let old = fallbackSmallFile { try? FileManager.default.removeItem(at: old) }
                    fallbackSmallFile = tmpDest
                    fallbackSmallSize = size
                } else {
                    try? FileManager.default.removeItem(at: tmpDest)
                    try? FileManager.default.removeItem(at: partURL)
                }
            } catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled || Task.isCancelled {
                // 取消/暂停时完整保留 partURL 以便断点续传！
                throw CancellationError()
            } catch {
                // 若已经下载了一定有效音频字节（>64KB）却因网络断开失败，保留 partURL 供续传，不再盲删！
                let partialSz = (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                if partialSz < 65_536 {
                    try? FileManager.default.removeItem(at: partURL)
                }
                try? FileManager.default.removeItem(at: tmpDest)
                lastError = error
            }
        }

        try Task.checkCancellation()

        // 网易云若国内节点都未命中完整版，再尝试一次 GDStudio 作为最后兜底
        if fallbackSmallFile == nil && item.source == "netease" {
            if let gd = await resolveGDStudioStyleURL(apiBase: gdstudioApiURL, item: item) {
                let partURL = directory.appendingPathComponent("cand_gd.\(gd.ext).part")
                let tmpDest = directory.appendingPathComponent("cand_gd.\(gd.ext)")
                if let (size, isAudio) = try? await downloadSingleFileResumable(from: gd.url, to: tmpDest, partURL: partURL, onProgress: onProgress),
                   isAudio && size >= 80_000 {
                    let finalURL = directory.appendingPathComponent("original.\(gd.ext)")
                    try? FileManager.default.removeItem(at: finalURL)
                    try FileManager.default.moveItem(at: tmpDest, to: finalURL)
                    return finalURL
                }
                try? FileManager.default.removeItem(at: tmpDest)
            }
        }

        if let small = fallbackSmallFile {
            let finalURL = directory.appendingPathComponent("original.\(small.pathExtension)")
            try? FileManager.default.removeItem(at: finalURL)
            try FileManager.default.moveItem(at: small, to: finalURL)
            return finalURL
        }

        if let urlErr = lastError as? URLError, isTLSError(urlErr) {
            throw OnlineMusicError.tlsBlocked("当前网络无法安全连接该音源节点，建议换搜其他版本或点「⚙ 音源/直链」粘贴直链。")
        }
        throw OnlineMusicError.emptyAudioURL
    }

    /// 支持 HTTP Range 断点续传与 32KB 流式落盘的通用下载器（断网/暂停/杀进程后已下字节完整保留）
    public static func downloadSingleFileResumable(
        from url: URL,
        to destination: URL,
        partURL: URL,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> (Int64, Bool) {
        let fm = FileManager.default
        var existing: Int64 = (try? fm.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value ?? 0

        var req = URLRequest(url: url, timeoutInterval: 45)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        if existing > 0 {
            req.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range")
        }

        let (asyncBytes, resp) = try await URLSession.shared.bytes(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw OnlineMusicError.downloadFailed("网络响应异常")
        }

        let alreadyDone = (http.statusCode == 416 && existing >= 16_384)
        if !alreadyDone {
            if http.statusCode != 200 && http.statusCode != 206 {
                throw OnlineMusicError.httpError(http.statusCode)
            }
            let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if ct.contains("text/html") || ct.contains("application/json") {
                try? fm.removeItem(at: partURL)
                return (0, false)
            }

            var totalExpected: Int64? = resp.expectedContentLength > 0 ? resp.expectedContentLength : nil
            var downloaded: Int64 = 0
            if http.statusCode == 206 {
                if let cr = http.value(forHTTPHeaderField: "Content-Range"),
                   let slash = cr.lastIndex(of: "/"),
                   let parsedTotal = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)),
                   parsedTotal > 0 {
                    totalExpected = parsedTotal
                } else if let rem = totalExpected {
                    totalExpected = existing + rem
                }
                downloaded = existing
            } else {
                existing = 0
                downloaded = 0
                fm.createFile(atPath: partURL.path, contents: nil)
            }

            if !fm.fileExists(atPath: partURL.path) {
                fm.createFile(atPath: partURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partURL)
            defer { try? handle.close() }
            if http.statusCode == 206 && downloaded > 0 {
                try handle.seekToEnd()
            } else {
                try handle.truncate(atOffset: 0)
            }
            onProgress?(downloaded, totalExpected)

            var buffer = Data()
            buffer.reserveCapacity(32_768)
            for try await byte in asyncBytes {
                try Task.checkCancellation()
                buffer.append(byte)
                if buffer.count >= 32_768 {
                    try handle.write(contentsOf: buffer)
                    downloaded += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    onProgress?(downloaded, totalExpected)
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
                downloaded += Int64(buffer.count)
                onProgress?(downloaded, totalExpected)
            }
            try handle.close()
        }

        let attrs = try fm.attributesOfItem(atPath: partURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if size < 16_384 {
            try? fm.removeItem(at: partURL)
            return (size, false)
        }

        // 检查文件头不是 HTML/JSON 文本页
        if let fh = try? FileHandle(forReadingFrom: partURL) {
            let head = fh.readData(ofLength: 32)
            try? fh.close()
            if let s = String(data: head, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               s.hasPrefix("<html") || s.hasPrefix("<!doctype") || s.hasPrefix("{") {
                try? fm.removeItem(at: partURL)
                return (0, false)
            }
        }

        try? fm.removeItem(at: destination)
        try fm.moveItem(at: partURL, to: destination)
        return (size, true)
    }

    private static func resolveGDStudioStyleURL(apiBase: String, item: OnlineSongItem) async -> (url: URL, ext: String)? {
        for br in [320, 192, 128] {
            var comps = URLComponents(string: apiBase)
            comps?.queryItems = [
                URLQueryItem(name: "types", value: "url"),
                URLQueryItem(name: "source", value: item.source),
                URLQueryItem(name: "id", value: item.urlId),
                URLQueryItem(name: "br", value: "\(br)"),
            ]
            guard let reqURL = comps?.url else { continue }
            if let data = try? await fetchData(from: reqURL, timeout: 8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let urlStr = obj["url"] as? String,
               !urlStr.isEmpty,
               let audioURL = URL(string: urlStr) {
                return (audioURL, inferExtension(from: audioURL))
            }
        }
        return nil
    }

    /// 拉取歌曲对应的官方同步 LRC 歌词（网易云 / 酷我均直连国内官方 HTTPS 接口）
    public static func fetchLyrics(for item: OnlineSongItem) async -> LRCLyrics? {
        if item.source == "kuwo" {
            if let url = URL(string: "https://kuwo.cn/openapi/v1/www/lyric/getlyric?musicId=\(item.lyricId)"),
               let data = try? await fetchData(from: url, timeout: 8),
               let parsed = parseKuwoLyricJSON(data) {
                return parsed
            }
        }
        if item.source == "netease" {
            var comps = URLComponents(string: "https://music.163.com/api/song/lyric")
            comps?.queryItems = [
                URLQueryItem(name: "id", value: item.lyricId),
                URLQueryItem(name: "lv", value: "1"),
                URLQueryItem(name: "tv", value: "-1"),
            ]
            if let url = comps?.url,
               let data = try? await fetchData(from: url, timeout: 8),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let lrcObj = root["lrc"] as? [String: Any],
               let lrcText = lrcObj["lyric"] as? String,
               !lrcText.isEmpty {
                let parsed = LRCParser.parse(lrcText)
                if !parsed.lines.isEmpty { return parsed }
            }
        }

        // 兜底尝试 Meting / GDStudio 歌词
        var comps = URLComponents(string: hasCustomApiURL ? apiBaseURL : gdstudioApiURL)
        if isMetingStyle(comps?.string ?? "") {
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
        guard let url = comps?.url, let data = try? await fetchData(from: url, timeout: 8) else { return nil }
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

    private static func isTLSError(_ err: URLError) -> Bool {
        switch err.code {
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .cannotConnectToHost, .timedOut:
            return true
        default:
            return false
        }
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
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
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
