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

    /// 获取落入某乐句时间段内的合并歌词
    public func lyrics(inStart startTime: Double, endTime: Double) -> String {
        let matched = lines.filter { line in
            !line.text.isEmpty && line.time >= (startTime - 0.35) && line.time <= (endTime + 0.15)
        }
        return matched.map(\.text).joined(separator: " / ")
    }
}
