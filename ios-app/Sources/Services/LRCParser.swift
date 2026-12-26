import AVFoundation
import Foundation

/// 标准 .lrc 歌词解析器 + MP3/M4A 内嵌歌词自动提取器：
/// - 支持单行多时间标签、[mm:ss.xx]/[mm:ss.xxx]、[offset:ms] 及元数据
/// - 支持自动解析 MP3 (ID3 USLT/SYLT) 与 M4A (©lyr) 内嵌歌词；无时间戳纯文本歌词自动按检测到的乐句对齐分布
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
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(decoding: data, as: UTF8.self)
        return parse(text)
    }

    /// 自动从导入的 MP3 / M4A / FLAC 音频元数据中解析内嵌歌词（支持带时间戳 LRC 或纯文本歌词）
    public static func extractEmbeddedLyrics(
        from audioURL: URL,
        phrases: [VocalPhrase],
        duration: Double
    ) async -> LRCLyrics? {
        let asset = AVURLAsset(url: audioURL)
        var rawText: String?

        // 1. 尝试直接读取 AVAsset.lyrics（iOS 官方快捷属性，覆盖多数 MP3 USLT 与 M4A ©lyr）
        if let direct = try? await asset.load(.lyrics),
           !direct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawText = direct
        }

        // 2. 回退遍历所有 metadata 项（涵盖 ID3 USLT / SYLT / iTunes ©lyr / Vorbis LYRICS）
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

        guard let text = rawText else { return nil }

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
                let startT = phrases[pIdx].startTime
                let endT = phrases[pIdx].endTime
                synced.append(LRCLine(time: startT, endTime: endT, text: line))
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

    /// 将 LRCLyrics 序列化为标准 .lrc 文本，用于持久化保存自动解析出的 MP3 内嵌歌词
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
}
