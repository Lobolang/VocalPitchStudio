import Foundation

/// 音高工具函数（与 Python algo-lab 保持 1:1 数学一致）
public enum PitchMath {
    public static let noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    public static func freqToMidi(_ freq: Double) -> Double {
        guard freq > 0 else { return 0 }
        return 69.0 + 12.0 * log2(freq / 440.0)
    }

    public static func midiToFreq(_ midi: Double) -> Double {
        guard midi > 0 else { return 0 }
        return 440.0 * pow(2.0, (midi - 69.0) / 12.0)
    }

    public static func midiToNoteName(_ midi: Double) -> String {
        guard midi > 0 else { return "--" }
        let rounded = Int(midi.rounded())
        let octave = (rounded / 12) - 1
        let idx = ((rounded % 12) + 12) % 12
        return "\(noteNames[idx])\(octave)"
    }

    /// 返回距离最近半音的音分偏差 (-50 ... +50)
    public static func centsFromNearestSemitone(_ midi: Double) -> Double {
        guard midi > 0 else { return 0 }
        return (midi - midi.rounded()) * 100.0
    }
}

/// 单帧音高与能量数据（10ms 步长，含 2–6kHz 咬字明亮度特征，向后兼容旧版 JSON）
public struct PitchFrame: Codable, Sendable, Hashable {
    public var time: Double
    public var frequency: Double
    public var midi: Double
    public var confidence: Double
    public var rmsDb: Double
    public var isVoiced: Bool
    public var articulationClarity: Double

    enum CodingKeys: String, CodingKey {
        case time
        case frequency
        case midi
        case confidence
        case rmsDb = "rms_db"
        case isVoiced = "is_voiced"
        case articulationClarity = "articulation_clarity"
    }

    public init(
        time: Double,
        frequency: Double,
        midi: Double,
        confidence: Double,
        rmsDb: Double,
        isVoiced: Bool,
        articulationClarity: Double = 0.0
    ) {
        self.time = time
        self.frequency = frequency
        self.midi = midi
        self.confidence = confidence
        self.rmsDb = rmsDb
        self.isVoiced = isVoiced
        self.articulationClarity = articulationClarity
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.time = try c.decode(Double.self, forKey: .time)
        self.frequency = try c.decode(Double.self, forKey: .frequency)
        self.midi = try c.decode(Double.self, forKey: .midi)
        self.confidence = try c.decode(Double.self, forKey: .confidence)
        self.rmsDb = try c.decode(Double.self, forKey: .rmsDb)
        self.isVoiced = try c.decode(Bool.self, forKey: .isVoiced)
        self.articulationClarity = try c.decodeIfPresent(Double.self, forKey: .articulationClarity) ?? 0.0
    }
}

/// KTV 音高卷帘中的量化音符条块
public struct NoteBlock: Codable, Sendable, Identifiable, Hashable {
    public var id: String { "\(startTime)-\(endTime)-\(midiPitch)" }
    public var startTime: Double
    public var endTime: Double
    public var midiPitch: Double
    public var confidence: Double

    enum CodingKeys: String, CodingKey {
        case startTime = "start_time"
        case endTime = "end_time"
        case midiPitch = "midi_pitch"
        case confidence
    }

    public init(startTime: Double, endTime: Double, midiPitch: Double, confidence: Double = 1.0) {
        self.startTime = startTime
        self.endTime = endTime
        self.midiPitch = midiPitch
        self.confidence = confidence
    }
}

/// 乐句分段（可与 LRC 字幕绑定）
public struct VocalPhrase: Codable, Sendable, Identifiable, Hashable {
    public var id: Int { index }
    public var index: Int
    public var startTime: Double
    public var endTime: Double
    public var lyric: String
    public var notes: [NoteBlock]

    enum CodingKeys: String, CodingKey {
        case index
        case startTime = "start_time"
        case endTime = "end_time"
        case lyric
        case notes
    }

    public init(index: Int, startTime: Double, endTime: Double, lyric: String = "", notes: [NoteBlock] = []) {
        self.index = index
        self.startTime = startTime
        self.endTime = endTime
        self.lyric = lyric
        self.notes = notes
    }
}

/// 单首导入歌曲的离线分析产物（序列化为 reference_analysis.json）
public struct ReferenceAnalysis: Codable, Sendable {
    public var songId: String
    public var title: String
    public var duration: Double
    public var sampleRate: Int
    public var hopSeconds: Double
    public var estimatedBpm: Double
    public var estimatedKey: String
    public var separationMode: String   // "ai_mdx" | "coreml_mdx" | "dsp_fallback"
    public var frames: [PitchFrame]
    public var phrases: [VocalPhrase]
    public var analysisVersion: Int

    enum CodingKeys: String, CodingKey {
        case songId = "song_id"
        case title
        case duration
        case sampleRate = "sample_rate"
        case hopSeconds = "hop_seconds"
        case estimatedBpm = "estimated_bpm"
        case estimatedKey = "estimated_key"
        case separationMode = "separation_mode"
        case frames
        case phrases
        case analysisVersion = "analysis_version"
    }

    public init(
        songId: String,
        title: String,
        duration: Double,
        sampleRate: Int,
        hopSeconds: Double,
        estimatedBpm: Double,
        estimatedKey: String,
        separationMode: String,
        frames: [PitchFrame],
        phrases: [VocalPhrase],
        analysisVersion: Int = 2
    ) {
        self.songId = songId
        self.title = title
        self.duration = duration
        self.sampleRate = sampleRate
        self.hopSeconds = hopSeconds
        self.estimatedBpm = estimatedBpm
        self.estimatedKey = estimatedKey
        self.separationMode = separationMode
        self.frames = frames
        self.phrases = phrases
        self.analysisVersion = analysisVersion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.songId = try c.decode(String.self, forKey: .songId)
        self.title = try c.decode(String.self, forKey: .title)
        self.duration = try c.decode(Double.self, forKey: .duration)
        self.sampleRate = try c.decode(Int.self, forKey: .sampleRate)
        self.hopSeconds = try c.decode(Double.self, forKey: .hopSeconds)
        self.estimatedBpm = try c.decode(Double.self, forKey: .estimatedBpm)
        self.estimatedKey = try c.decode(String.self, forKey: .estimatedKey)
        self.separationMode = try c.decode(String.self, forKey: .separationMode)
        self.frames = try c.decode([PitchFrame].self, forKey: .frames)
        self.phrases = try c.decode([VocalPhrase].self, forKey: .phrases)
        self.analysisVersion = try c.decodeIfPresent(Int.self, forKey: .analysisVersion) ?? 1
    }
}

/// 本地持久化的一首歌完整元数据（对应 Documents/Songs/<id>/meta.json）
public struct SongPackage: Codable, Identifiable, Sendable, Hashable {
    public var id: String
    public var title: String
    public var artist: String
    public var duration: Double
    public var estimatedBpm: Double
    public var estimatedKey: String
    public var separationMode: String
    public var hasLyrics: Bool
    public var createdAt: Date

    public init(
        id: String,
        title: String,
        artist: String = "本地导入",
        duration: Double,
        estimatedBpm: Double,
        estimatedKey: String,
        separationMode: String,
        hasLyrics: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.duration = duration
        self.estimatedBpm = estimatedBpm
        self.estimatedKey = estimatedKey
        self.separationMode = separationMode
        self.hasLyrics = hasLyrics
        self.createdAt = createdAt
    }
}
