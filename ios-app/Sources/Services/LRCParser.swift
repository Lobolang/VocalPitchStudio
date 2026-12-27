import AVFoundation
import CoreFoundation
import Foundation

/// 标准 .lrc 歌词解析器 + 全格式内嵌歌词自动提取器：
/// - 支持 .lrc UTF-8 / UTF-16 / GB18030(GBK) 编码、单行多时间标签、[offset:ms]
/// - 支持自动从 MP3 (ID3v2 USLT / SYLT / TXXX)、FLAC (Vorbis Comment LYRICS / UNSYNCEDLYRICS) 与 M4A (©lyr) 中解析内嵌歌词
public enum LRCParser {
    private static let timeTagPattern = #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#
    private static let metaTagPattern = #"^\[([a-zA-Z]+):(.*)\]$"#

    public static func parse(_ content: String) -> LRCLyrics {
        guard let timeRegex = try? NSRegularExpression(pattern: timeTagPattern),
              let metaRegex = try? NSRegularExpression(pattern: metaTagPattern) else {
            return LRCLyrics()
        }

        var metadata: [String: String] = [:]
        var rawLines: [LRCLine] = []

        content.enumerateLines { rawLine, _ in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }

            let nsRange = NSRange(line.startIndex..., in: line)
            let matches = timeRegex.matches(in: line, range: nsRange)

            if matches.isEmpty {
                if let m = metaRegex.firstMatch(in: line, range: nsRange),
                   let keyRange = Range(m.range(at: 1), in: line),
                   let valRange = Range(m.range(at: 2), in: line) {
                    let key = String(line[keyRange]).lowercased()
                    let val = String(line[valRange]).trimmingCharacters(in: .whitespaces)
                    metadata[key] = val
                }
                return
            }

            let text = timeRegex.stringByReplacingMatches(
                in: line,
                range: nsRange,
                withTemplate: ""
            ).trimmingCharacters(in: .whitespaces)

            for match in matches {
                guard let minRange = Range(match.range(at: 1), in: line),
                      let secRange = Range(match.range(at: 2), in: line),
                      let minutes = Double(line[minRange]),
                      let seconds = Double(line[secRange]) else {
                    continue
                }

                var frac = 0.0
                if match.range(at: 3).location != NSNotFound,
                   let fracRange = Range(match.range(at: 3), in: line) {
                    let fracStr = String(line[fracRange])
                    if let fracVal = Double(fracStr) {
                        switch fracStr.count {
                        case 1: frac = fracVal / 10.0
                        case 2: frac = fracVal / 100.0
                        default: frac = fracVal / 1000.0
                        }
                    }
                }

                let timestamp = minutes * 60.0 + seconds + frac
                rawLines.append(LRCLine(time: timestamp, text: text))
            }
        }

        let offsetMs = metadata["offset"].flatMap { Int(Double($0) ?? 0) } ?? 0
        let offsetSec = -Double(offsetMs) / 1000.0

        var adjusted = rawLines.map { item in
            LRCLine(time: max(0.0, item.time + offsetSec), text: item.text)
        }
        adjusted.sort { $0.time < $1.time }

        for i in 0..<max(0, adjusted.count - 1) {
            adjusted[i].endTime = adjusted[i + 1].time
        }

        return LRCLyrics(
            title: metadata["ti"],
            artist: metadata["ar"],
            album: metadata["al"],
            offsetMs: offsetMs,
            lines: adjusted
        )
    }

    public static func load(from url: URL) throws -> LRCLyrics {
        let data = try Data(contentsOf: url)
        let text = decodeSmartText(data)
        return parse(text)
    }

    /// 智能解码中文文本（UTF-8 -> UTF-16 -> GB18030/GBK -> ISO-Latin-1）
    private static func decodeSmartText(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        if let s = String(data: data, encoding: gbEncoding) { return s }
        return String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    /// 自动从导入的 MP3 / FLAC / M4A 音频元数据中解析内嵌歌词（同步 LRC、SYLT 或纯文本）
    public static func extractEmbeddedLyrics(
        from audioURL: URL,
        phrases: [VocalPhrase] = [],
        duration: Double = 0
    ) async -> LRCLyrics? {
        var rawText: String?
        var syltLines: [LRCLine]?

        // 1. 优先用全格式二进制标签解析器（覆盖 MP3 ID3v2 USLT/SYLT/TXXX 与 FLAC Vorbis Comment，兼容 GBK/UTF-8/UTF-16）
        if let fileData = try? Data(contentsOf: audioURL, options: .mappedIfSafe) {
            if let flacText = extractFlacVorbisLyrics(data: fileData) {
                rawText = flacText
            } else if let (id3Text, id3Sylt) = extractId3v2Lyrics(data: fileData) {
                rawText = id3Text
                syltLines = id3Sylt
            }
        }

        // 2. 补充尝试 iOS AVAsset 元数据（主要覆盖 M4A ©lyr 及标准 MP3）
        if rawText == nil && syltLines == nil {
            let asset = AVURLAsset(url: audioURL)
            if let direct = try? await asset.load(.lyrics),
               !direct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rawText = direct
            }
            if rawText == nil, let items = try? await asset.load(.metadata) {
                for item in items {
                    let idStr = (item.identifier?.rawValue ?? "").lowercased()
                    let keyStr = (item.key as? String ?? "").lowercased()
                    if idStr.contains("lyric") || idStr.contains("uslt") || idStr.contains("sylt")
                        || keyStr.contains("lyric") || keyStr.contains("uslt") || keyStr.contains("lyr") {
                        if let val = try? await item.load(.stringValue),
                           !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            rawText = val
                            break
                        }
                    }
                }
            }
        }

        // 优先使用 SYLT 毫秒级同步歌词
        if let synced = syltLines, !synced.isEmpty {
            var sorted = synced.sorted { $0.time < $1.time }
            for i in 0..<max(0, sorted.count - 1) {
                sorted[i].endTime = sorted[i + 1].time
            }
            return LRCLyrics(lines: sorted)
        }

        guard let text = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }

        // 若内嵌歌词自带 [mm:ss] 时间标签，直接走标准 LRC 解析
        let parsed = parse(text)
        if !parsed.lines.isEmpty {
            return parsed
        }

        // 否则按纯文本行，自动分布对齐到已检测出的乐句时间轴（或整曲均匀分布）
        let plainLines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !plainLines.isEmpty else { return nil }

        var synced: [LRCLine] = []
        if !phrases.isEmpty {
            for (idx, line) in plainLines.enumerated() {
                let pIdx = min(phrases.count - 1, Int(Double(idx) * Double(phrases.count) / Double(plainLines.count)))
                synced.append(LRCLine(time: phrases[pIdx].startTime, endTime: phrases[pIdx].endTime, text: line))
            }
        } else {
            let safeDur = max(duration, Double(plainLines.count) * 3.0)
            let step = safeDur / Double(plainLines.count)
            for (idx, line) in plainLines.enumerated() {
                let t = Double(idx) * step
                synced.append(LRCLine(time: t, endTime: t + step, text: line))
            }
        }
        return LRCLyrics(lines: synced)
    }

    // MARK: - FLAC Vorbis Comment (Block Type 4) 解析器
    private static func extractFlacVorbisLyrics(data: Data) -> String? {
        let bytes = [UInt8](data.prefix(min(data.count, 4 * 1024 * 1024)))
        guard bytes.count >= 8,
              bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 else { // "fLaC"
            return nil
        }
        var pos = 4
        while pos + 4 <= bytes.count {
            let header = bytes[pos]
            let isLast = (header & 0x80) != 0
            let blockType = header & 0x7F
            let blockLen = (Int(bytes[pos + 1]) << 16) | (Int(bytes[pos + 2]) << 8) | Int(bytes[pos + 3])
            pos += 4
            guard pos + blockLen <= bytes.count else { break }

            if blockType == 4 { // VORBIS_COMMENT
                var c = pos
                guard c + 4 <= pos + blockLen else { break }
                let vendorLen = readUInt32LE(bytes, at: c)
                c += 4 + vendorLen
                guard c + 4 <= pos + blockLen else { break }
                let commentCount = readUInt32LE(bytes, at: c)
                c += 4

                var fallbackLyrics: String?
                for _ in 0..<min(commentCount, 512) {
                    guard c + 4 <= pos + blockLen else { break }
                    let entryLen = readUInt32LE(bytes, at: c)
                    c += 4
                    guard entryLen > 0, c + entryLen <= pos + blockLen else { break }
                    let slice = Data(bytes[c..<(c + entryLen)])
                    c += entryLen
                    let entry = decodeSmartText(slice)
                    if let eq = entry.firstIndex(of: "=") {
                        let key = entry[..<eq].uppercased()
                        let val = String(entry[entry.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !val.isEmpty {
                            if key == "LYRICS" || key == "SYNCEDLYRICS" || key == "UNSYNCEDLYRICS" || key == "LRC" {
                                if val.contains("[") && val.contains(":") { return val }
                                fallbackLyrics = fallbackLyrics ?? val
                            }
                        }
                    }
                }
                if let fb = fallbackLyrics { return fb }
            }
            pos += blockLen
            if isLast { break }
        }
        return nil
    }

    // MARK: - MP3 ID3v2 (v2.3 / v2.4) USLT / SYLT / TXXX 解析器
    private static func extractId3v2Lyrics(data: Data) -> (String?, [LRCLine]?)? {
        guard data.count >= 10 else { return nil }
        let header = [UInt8](data.prefix(10))
        guard header[0] == 0x49, header[1] == 0x44, header[2] == 0x33 else { return nil } // "ID3"

        let majorVer = Int(header[3])
        let flags = header[5]
        let tagSize = ((Int(header[6]) & 0x7F) << 21)
            | ((Int(header[7]) & 0x7F) << 14)
            | ((Int(header[8]) & 0x7F) << 7)
            | (Int(header[9]) & 0x7F)
        guard tagSize > 0, tagSize <= 16 * 1024 * 1024, 10 + tagSize <= data.count else { return nil }

        let bytes = [UInt8](data[10..<(10 + tagSize)])
        var pos = 0

        // 跳过可选 Extended Header
        if (flags & 0x40) != 0, pos + 4 <= bytes.count {
            let extSize = majorVer >= 4 ? readSyncSafe32(bytes, at: pos) : readUInt32BE(bytes, at: pos)
            pos += (majorVer >= 4) ? extSize : (extSize + 4)
        }

        var foundText: String?
        var foundSylt: [LRCLine]?

        while pos + 10 <= bytes.count {
            let idBytes = bytes[pos..<(pos + 4)]
            if idBytes.allSatisfy({ $0 == 0 }) { break }
            let id = String(bytes: idBytes, encoding: .isoLatin1) ?? ""
            let frameSize = majorVer >= 4 ? readSyncSafe32(bytes, at: pos + 4) : readUInt32BE(bytes, at: pos + 4)
            pos += 10
            guard frameSize > 0, pos + frameSize <= bytes.count else { break }

            if id == "USLT" && frameSize > 5 {
                let enc = bytes[pos]
                let contentStart = pos + 4 // enc(1) + lang(3)
                let contentEnd = pos + frameSize
                let textStart = skipNullTerminatedString(bytes, from: contentStart, end: contentEnd, encodingByte: enc)
                if textStart < contentEnd {
                    let text = decodeId3String(bytes, start: textStart, end: contentEnd, encodingByte: enc)
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if text.contains("[") && text.contains(":") { return (text, nil) }
                        foundText = foundText ?? text
                    }
                }
            } else if id == "TXXX" && frameSize > 3 {
                let enc = bytes[pos]
                let descStart = pos + 1
                let contentEnd = pos + frameSize
                let valStart = skipNullTerminatedString(bytes, from: descStart, end: contentEnd, encodingByte: enc)
                let descEnd = max(descStart, valStart - ((enc == 1 || enc == 2) ? 2 : 1))
                let desc = decodeId3String(bytes, start: descStart, end: descEnd, encodingByte: enc).uppercased()
                if (desc.contains("LYRIC") || desc.contains("LRC")) && valStart < contentEnd {
                    let val = decodeId3String(bytes, start: valStart, end: contentEnd, encodingByte: enc)
                    if !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if val.contains("[") && val.contains(":") { return (val, nil) }
                        foundText = foundText ?? val
                    }
                }
            } else if id == "SYLT" && frameSize > 8 {
                let enc = bytes[pos]
                let timeFormat = bytes[pos + 4] // 2 = milliseconds
                let contentEnd = pos + frameSize
                var cur = skipNullTerminatedString(bytes, from: pos + 6, end: contentEnd, encodingByte: enc)
                if timeFormat == 2 {
                    var lines: [LRCLine] = []
                    while cur < contentEnd {
                        let nextStart = skipNullTerminatedString(bytes, from: cur, end: contentEnd, encodingByte: enc)
                        let strEnd = max(cur, nextStart - ((enc == 1 || enc == 2) ? 2 : 1))
                        guard nextStart + 4 <= contentEnd else { break }
                        let lineText = decodeId3String(bytes, start: cur, end: strEnd, encodingByte: enc)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let ms = readUInt32BE(bytes, at: nextStart)
                        if !lineText.isEmpty {
                            lines.append(LRCLine(time: Double(ms) / 1000.0, text: lineText))
                        }
                        cur = nextStart + 4
                    }
                    if !lines.isEmpty { foundSylt = lines }
                }
            }
            pos += frameSize
        }

        if foundText == nil && foundSylt == nil { return nil }
        return (foundText, foundSylt)
    }

    private static func skipNullTerminatedString(_ bytes: [UInt8], from start: Int, end: Int, encodingByte: UInt8) -> Int {
        var idx = start
        if encodingByte == 1 || encodingByte == 2 {
            while idx + 1 < end && !(bytes[idx] == 0 && bytes[idx + 1] == 0) {
                idx += 2
            }
            return min(end, idx + 2)
        } else {
            while idx < end && bytes[idx] != 0 {
                idx += 1
            }
            return min(end, idx + 1)
        }
    }

    private static func decodeId3String(_ bytes: [UInt8], start: Int, end: Int, encodingByte: UInt8) -> String {
        guard start < end else { return "" }
        let data = Data(bytes[start..<end])
        switch encodingByte {
        case 1:
            return String(data: data, encoding: .utf16) ?? decodeSmartText(data)
        case 2:
            return String(data: data, encoding: .utf16BigEndian) ?? decodeSmartText(data)
        case 3:
            return String(data: data, encoding: .utf8) ?? decodeSmartText(data)
        default:
            // 国内 MP3 工具常将 UTF-8 或 GBK/GB18030 标记为 enc=0 (ISO-8859-1)
            return decodeSmartText(data)
        }
    }

    private static func readUInt32LE(_ b: [UInt8], at i: Int) -> Int {
        Int(b[i]) | (Int(b[i + 1]) << 8) | (Int(b[i + 2]) << 16) | (Int(b[i + 3]) << 24)
    }

    private static func readUInt32BE(_ b: [UInt8], at i: Int) -> Int {
        (Int(b[i]) << 24) | (Int(b[i + 1]) << 16) | (Int(b[i + 2]) << 8) | Int(b[i + 3])
    }

    private static func readSyncSafe32(_ b: [UInt8], at i: Int) -> Int {
        ((Int(b[i]) & 0x7F) << 21) | ((Int(b[i + 1]) & 0x7F) << 14) | ((Int(b[i + 2]) & 0x7F) << 7) | (Int(b[i + 3]) & 0x7F)
    }

    /// 将 LRCLyrics 序列化为标准 .lrc 文本
    public static func serialize(_ lyrics: LRCLyrics) -> String {
        var out: [String] = []
        if let ti = lyrics.title, !ti.isEmpty { out.append("[ti:\(ti)]") }
        if let ar = lyrics.artist, !ar.isEmpty { out.append("[ar:\(ar)]") }
        if let al = lyrics.album, !al.isEmpty { out.append("[al:\(al)]") }
        for line in lyrics.lines {
            let totalSec = max(0.0, line.time)
            let mins = Int(totalSec) / 60
            let secs = totalSec - Double(mins * 60)
            out.append(String(format: "[%02d:%05.2f]%@", mins, secs, line.text))
        }
        return out.joined(separator: "\n")
    }

    // MARK: - 在线免费精准同步歌词匹配（LRCLIB，无需 Key，自动清洗歌名并按歌曲时长优选）
    private struct LRCLibItem: Decodable {
        let trackName: String?
        let artistName: String?
        let duration: Double?
        let syncedLyrics: String?
        let plainLyrics: String?
    }

    public static func cleanQueryFromFilename(_ rawTitle: String) -> (fullQuery: String, trackOnly: String) {
        var s = rawTitle
        // 去掉常见括号后缀，如 (无损) / [FLAC] / (Live)
        if let regex = try? NSRegularExpression(pattern: #"[\(\[（【][^)\]）】]*[\)\]）】]"#) {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        // 将 +-+ / _ / — 等分隔符替换为标准分隔
        let normalized = s
            .replacingOccurrences(of: "+-+", with: " - ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "—", with: " - ")
            .replacingOccurrences(of: "–", with: " - ")
        let parts = normalized.components(separatedBy: " - ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let full = parts.joined(separator: " ")
        let track = parts.count >= 2 ? parts.last! : full
        return (full, track)
    }

    public static func fetchOnlineLyrics(rawTitle: String, duration: Double) async -> LRCLyrics? {
        let (fullQuery, trackOnly) = cleanQueryFromFilename(rawTitle)
        guard !fullQuery.isEmpty else { return nil }

        let queries = (trackOnly != fullQuery && !trackOnly.isEmpty) ? [fullQuery, trackOnly] : [fullQuery]
        for q in queries {
            guard let encoded = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://lrclib.net/api/search?q=\(encoded)") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 8.0
            req.setValue("VocalAssistant/1.4", forHTTPHeaderField: "User-Agent")

            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let items = try? JSONDecoder().decode([LRCLibItem].self, from: data),
                  !items.isEmpty else { continue }

            // 优先选择带精准时间戳 syncedLyrics 且时长最接近的条目
            let syncedCandidates = items.filter { !($0.syncedLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if let best = syncedCandidates.min(by: { a, b in
                let da = abs((a.duration ?? duration) - duration)
                let db = abs((b.duration ?? duration) - duration)
                return da < db
            }), let synced = best.syncedLyrics {
                var parsed = parse(synced)
                if !parsed.lines.isEmpty {
                    if parsed.artist == nil || parsed.artist!.isEmpty { parsed.artist = best.artistName }
                    if parsed.title == nil || parsed.title!.isEmpty { parsed.title = best.trackName }
                    return parsed
                }
            }
        }
        return nil
    }

    /// 根据同步歌词计算「实际有人声演唱的时段窗口」（自动剔除前奏、中间长间奏、尾奏纯背景音乐！）
    public static func vocalActiveWindows(for lrc: LRCLyrics?, duration: Double) -> [(start: Double, end: Double)] {
        guard let lrc else { return [] }
        let nonEmpty = lrc.lines.filter { ln in
            let t = ln.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return false }
            let lower = t.lowercased()
            // 过滤常见的作词/作曲/编曲/间奏元信息行
            if lower.hasPrefix("作词") || lower.hasPrefix("作曲") || lower.hasPrefix("编曲")
                || lower.hasPrefix("制作") || lower.hasPrefix("词：") || lower.hasPrefix("曲：")
                || lower.hasPrefix("词:") || lower.hasPrefix("曲:") || lower.contains("纯音乐")
                || lower.contains("间奏") || lower == "music" {
                return false
            }
            return true
        }
        guard !nonEmpty.isEmpty else { return [] }

        var rawWindows: [(start: Double, end: Double)] = []
        for i in 0..<nonEmpty.count {
            let cur = nonEmpty[i]
            let charCount = cur.text.filter { !$0.isWhitespace }.count
            // 收紧纯伴奏间奏溢出，真正超出歌词行的高潮长拖音/假声哼唱由 AI-VAD 人声能量自动放行！
            let estMaxSingDur = max(3.6, min(11.0, Double(charCount) * 0.55 + 2.8))
            let nextTime = (i + 1 < nonEmpty.count) ? nonEmpty[i + 1].time : duration
            let wStart = max(0.0, cur.time - 0.50)
            let wEnd = min(duration, min(nextTime + 0.35, cur.time + estMaxSingDur))
            if wEnd > wStart {
                rawWindows.append((wStart, wEnd))
            }
        }

        // 仅合并极近邻窗口，保留真实间奏间隙以便 AI-VAD 剔除无歌词纯伴奏
        var merged: [(start: Double, end: Double)] = []
        for w in rawWindows {
            if let last = merged.last, w.start <= last.end + 0.55 {
                merged[merged.count - 1].end = max(last.end, w.end)
            } else {
                merged.append(w)
            }
        }
        return merged
    }
}