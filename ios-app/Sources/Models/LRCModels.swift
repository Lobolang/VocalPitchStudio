import Foundation

/// 单行带时间戳的 LRC 歌词
public struct LRCLine: Codable, Identifiable, Sendable, Hashable {
    public var id: String { "\(time)-\(text)" }
    public var time: Double
    public var endTime: Double?
    public var text: String

    public init(time: Double, endTime: Double? = nil, text: String) {
        self.time = time
        self.endTime = endTime
        self.text = text
    }
}

/// 完整 LRC 歌词结构
public struct LRCLyrics: Codable, Sendable, Hashable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var offsetMs: Int
    public var lines: [LRCLine]

    public init(
        title: String? = nil,
        artist: String? = nil,
        album: String? = nil,
        offsetMs: Int = 0,
        lines: [LRCLine] = []
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.offsetMs = offsetMs
        self.lines = lines
    }

    /// 过滤作词/作曲/编曲等非演唱元信息行，仅保留真实可跟唱的歌词行
    public static func isMetadataLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        return lower.hasPrefix("作词") || lower.hasPrefix("作曲") || lower.hasPrefix("编曲")
            || lower.hasPrefix("制作") || lower.hasPrefix("词：") || lower.hasPrefix("曲：")
            || lower.hasPrefix("词:") || lower.hasPrefix("曲:") || lower.hasPrefix("混音")
            || lower.hasPrefix("和声") || lower.hasPrefix("录音") || lower.contains("纯音乐")
            || lower.contains("间奏") || lower == "music"
    }

    public var singingLines: [LRCLine] {
        let filtered = lines.filter { !Self.isMetadataLine($0.text) }
        if !filtered.isEmpty { return filtered }
        return lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// 二分查找当前时间点对应的歌词行索引
    public func activeLineIndex(at time: Double) -> Int? {
        guard !lines.isEmpty else { return nil }
        var lo = 0
        var hi = lines.count - 1
        var result: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= time {
                result = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return result
    }

    /// 获取落入某乐句时间段内的合并歌词（支持同一行歌词跨气口拆成多乐句时自动继承所属行歌词，绝不留空）
    public func lyrics(inStart startTime: Double, endTime: Double) -> String {
        let pool = singingLines
        let matched = pool.filter { line in
            line.time >= (startTime - 0.35) && line.time <= (endTime + 0.15)
        }
        if !matched.isEmpty {
            return matched.map(\.text).joined(separator: " / ")
        }
        let mid = 0.5 * (startTime + endTime)
        for i in 0..<pool.count {
            let line = pool[i]
            let nextStart = line.endTime ?? (i + 1 < pool.count ? pool[i + 1].time : (line.time + 9.0))
            if mid >= line.time - 0.25 && mid <= min(nextStart + 0.15, line.time + 10.0) {
                return line.text
            }
        }
        return ""
    }
}
