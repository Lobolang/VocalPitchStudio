import Foundation

/// 标准 .lrc 歌词解析器（支持单行多时间标签、[mm:ss.xx]/[mm:ss.xxx]、[offset:ms] 及元数据）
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
}
