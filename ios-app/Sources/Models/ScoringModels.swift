import Foundation

/// 6 维唱功能力得分 (0 - 100)：音准、节奏、感情、气息、吐字、技巧
/// （完整度保留用于顶部展示与防漏唱兜底，并向后兼容旧版报告反序列化）
public struct DimensionScores: Codable, Sendable, Hashable {
    public var pitch: Double            // 音准 (30%)
    public var rhythm: Double           // 节奏 (20%)
    public var breathStability: Double  // 气息 (15%)
    public var expression: Double       // 感情 (15%)
    public var articulation: Double     // 吐字 (10%)
    public var techniques: Double       // 技巧 (10%)
    public var completeness: Double     // 跟唱完整度（顶部展示 & 防漏唱系数）

    enum CodingKeys: String, CodingKey {
        case pitch
        case rhythm
        case breathStability = "breath_stability"
        case expression
        case articulation
        case techniques
        case completeness
    }

    public init(
        pitch: Double,
        rhythm: Double,
        breathStability: Double,
        expression: Double,
        articulation: Double? = nil,
        techniques: Double,
        completeness: Double
    ) {
        self.pitch = pitch
        self.rhythm = rhythm
        self.breathStability = breathStability
        self.expression = expression
        self.articulation = articulation ?? completeness
        self.techniques = techniques
        self.completeness = completeness
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pitch = try c.decode(Double.self, forKey: .pitch)
        self.rhythm = try c.decode(Double.self, forKey: .rhythm)
        self.breathStability = try c.decode(Double.self, forKey: .breathStability)
        self.expression = try c.decode(Double.self, forKey: .expression)
        self.techniques = try c.decode(Double.self, forKey: .techniques)
        self.completeness = try c.decode(Double.self, forKey: .completeness)
        self.articulation = try c.decodeIfPresent(Double.self, forKey: .articulation) ?? self.completeness
    }

    public var radarItems: [(label: String, score: Double)] {
        [
            ("音准", pitch),
            ("节奏", rhythm),
            ("感情", expression),
            ("气息", breathStability),
            ("吐字", articulation),
            ("技巧", techniques),
        ]
    }

    /// 1000 分制六维实得分与满分明细（300 + 200 + 150 + 150 + 100 + 100 = 1000）
    public var scoreBreakdown1000: [(label: String, points: Int, maxPoints: Int, score100: Double)] {
        [
            ("音准", Int((pitch * 3.0).rounded()), 300, pitch),
            ("节奏", Int((rhythm * 2.0).rounded()), 200, rhythm),
            ("感情", Int((expression * 1.5).rounded()), 150, expression),
            ("气息", Int((breathStability * 1.5).rounded()), 150, breathStability),
            ("吐字", Int(articulation.rounded()), 100, articulation),
            ("技巧", Int(techniques.rounded()), 100, techniques),
        ]
    }

    public var totalPoints1000Raw: Int {
        scoreBreakdown1000.reduce(0) { $0 + $1.points }
    }
}

/// 声乐技巧检出事件（颤音、滑音、音域最高音）
public struct TechniqueEvent: Codable, Identifiable, Sendable, Hashable {
    public var id: String { "\(kind)-\(startTime)-\(value)" }
    public var kind: String      // "vibrato" | "glissando" | "high_note"
    public var startTime: Double
    public var endTime: Double
    public var detail: String
    public var value: Double

    enum CodingKeys: String, CodingKey {
        case kind
        case startTime = "start_time"
        case endTime = "end_time"
        case detail
        case value
    }

    public init(kind: String, startTime: Double, endTime: Double, detail: String, value: Double) {
        self.kind = kind
        self.startTime = startTime
        self.endTime = endTime
        self.detail = detail
        self.value = value
    }
}

/// 单句评分与逐句诊断明细
public struct PhraseEvaluation: Codable, Identifiable, Sendable, Hashable {
    public var id: Int { phraseIndex }
    public var phraseIndex: Int
    public var startTime: Double
    public var endTime: Double
    public var lyric: String
    public var score: Double
    public var rating: String            // "Perfect" | "Great" | "Good" | "Miss"
    public var pitchScore: Double
    public var rhythmScore: Double
    public var stabilityScore: Double
    public var meanCentError: Double
    public var signedCentBias: Double    // >0 偏高, <0 偏低
    public var onsetOffsetMs: Double     // >0 拖拍, <0 抢拍
    public var coverage: Double
    public var feedback: String

    enum CodingKeys: String, CodingKey {
        case phraseIndex = "phrase_index"
        case startTime = "start_time"
        case endTime = "end_time"
        case lyric
        case score
        case rating
        case pitchScore = "pitch_score"
        case rhythmScore = "rhythm_score"
        case stabilityScore = "stability_score"
        case meanCentError = "mean_cent_error"
        case signedCentBias = "signed_cent_bias"
        case onsetOffsetMs = "onset_offset_ms"
        case coverage
        case feedback
    }

    public init(
        phraseIndex: Int,
        startTime: Double,
        endTime: Double,
        lyric: String,
        score: Double,
        rating: String,
        pitchScore: Double,
        rhythmScore: Double,
        stabilityScore: Double,
        meanCentError: Double,
        signedCentBias: Double,
        onsetOffsetMs: Double,
        coverage: Double,
        feedback: String
    ) {
        self.phraseIndex = phraseIndex
        self.startTime = startTime
        self.endTime = endTime
        self.lyric = lyric
        self.score = score
        self.rating = rating
        self.pitchScore = pitchScore
        self.rhythmScore = rhythmScore
        self.stabilityScore = stabilityScore
        self.meanCentError = meanCentError
        self.signedCentBias = signedCentBias
        self.onsetOffsetMs = onsetOffsetMs
        self.coverage = coverage
        self.feedback = feedback
    }
}

/// 分音区实测音准统计（低音区 / 中音区 / 高音换声区）
public struct RegisterPitchStat: Codable, Identifiable, Sendable, Hashable {
    public var id: String { label }
    public var label: String           // "低音区" | "中音区" | "高音/换声区"
    public var noteRange: String       // 例如 "F#4–A4"
    public var signedCentBias: Double  // >0 偏高, <0 偏低
    public var meanAbsCents: Double
    public var sampleCount: Int

    public init(label: String, noteRange: String, signedCentBias: Double, meanAbsCents: Double, sampleCount: Int) {
        self.label = label
        self.noteRange = noteRange
        self.signedCentBias = signedCentBias
        self.meanAbsCents = meanAbsCents
        self.sampleCount = sampleCount
    }
}

/// 单条逐曲实测数据驱动的声乐诊断卡片（支持一键跳回复盘对应秒数合听）
public struct DiagnosisItem: Codable, Identifiable, Sendable, Hashable {
    public var id: String { "\(badge)-\(Int((jumpTime ?? -1) * 10))" }
    public var badge: String
    public var severity: String        // "warn" | "amber" | "info" | "good"
    public var body: String
    public var actionTip: String?
    public var jumpTime: Double?
    public var jumpLabel: String?

    public init(
        badge: String,
        severity: String,
        body: String,
        actionTip: String? = nil,
        jumpTime: Double? = nil,
        jumpLabel: String? = nil
    ) {
        self.badge = badge
        self.severity = severity
        self.body = body
        self.actionTip = actionTip
        self.jumpTime = jumpTime
        self.jumpLabel = jumpLabel
    }
}

/// 逐曲实测数据驱动的综合声乐诊断摘要
public struct PerformanceDiagnostics: Codable, Sendable, Hashable {
    public var registers: [RegisterPitchStat]
    public var onBeatCount: Int
    public var earlyCount: Int
    public var lateCount: Int
    public var worstRhythmDetail: String
    public var tailPitchDropCents: Double       // 长音尾段平均下落音分（负值代表尾音掉高泄气）
    public var tailDropSummary: String
    public var userDynamicRangeDb: Double
    public var refDynamicRangeDb: Double
    public var articulationBrightness: Double   // 2–6kHz 咬字明亮度 (0–100)
    public var swallowedNoteCount: Int          // 快词/句尾吞字数
    public var articulationSummary: String
    public var meanAbsCentError: Double
    public var meanOnsetMs: Double
    public var items: [DiagnosisItem]

    public init(
        registers: [RegisterPitchStat] = [],
        onBeatCount: Int = 0,
        earlyCount: Int = 0,
        lateCount: Int = 0,
        worstRhythmDetail: String = "",
        tailPitchDropCents: Double = 0,
        tailDropSummary: String = "",
        userDynamicRangeDb: Double = 0,
        refDynamicRangeDb: Double = 0,
        articulationBrightness: Double = 0,
        swallowedNoteCount: Int = 0,
        articulationSummary: String = "",
        meanAbsCentError: Double = 0,
        meanOnsetMs: Double = 0,
        items: [DiagnosisItem] = []
    ) {
        self.registers = registers
        self.onBeatCount = onBeatCount
        self.earlyCount = earlyCount
        self.lateCount = lateCount
        self.worstRhythmDetail = worstRhythmDetail
        self.tailPitchDropCents = tailPitchDropCents
        self.tailDropSummary = tailDropSummary
        self.userDynamicRangeDb = userDynamicRangeDb
        self.refDynamicRangeDb = refDynamicRangeDb
        self.articulationBrightness = articulationBrightness
        self.swallowedNoteCount = swallowedNoteCount
        self.articulationSummary = articulationSummary
        self.meanAbsCentError = meanAbsCentError
        self.meanOnsetMs = meanOnsetMs
        self.items = items
    }
}

/// 终局完整多维唱功诊断报告
public struct VocalReport: Codable, Identifiable, Sendable, Hashable {
    public var id: String
    public var songId: String
    public var title: String
    public var recordedAt: Date
    public var totalScore: Double
    public var grade: String              // SSS / SS / S / A / B / C
    public var dimensions: DimensionScores
    public var estimatedLatencyMs: Double
    public var octaveShiftSemitones: Int
    public var lowestNote: String?
    public var highestNote: String?
    public var vibratoCount: Int
    public var glissandoCount: Int
    public var personaTags: [String]
    public var summaryAdvice: [String]
    public var techniques: [TechniqueEvent]
    public var phrases: [PhraseEvaluation]
    public var highlights: [PhraseEvaluation]
    public var weakSpots: [PhraseEvaluation]
    public var userFrames: [PitchFrame]
    public var userRecordingFilename: String?
    public var diagnostics: PerformanceDiagnostics?
    public var segmentStartTime: Double?
    public var segmentEndTime: Double?
    public var userAudioOffsetSec: Double?
    public var recordedPlaybackRate: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case songId = "song_id"
        case title
        case recordedAt = "recorded_at"
        case totalScore = "total_score"
        case grade
        case dimensions
        case estimatedLatencyMs = "estimated_latency_ms"
        case octaveShiftSemitones = "octave_shift_semitones"
        case lowestNote = "lowest_note"
        case highestNote = "highest_note"
        case vibratoCount = "vibrato_count"
        case glissandoCount = "glissando_count"
        case personaTags = "persona_tags"
        case summaryAdvice = "summary_advice"
        case techniques
        case phrases
        case highlights
        case weakSpots = "weak_spots"
        case userFrames = "user_frames"
        case userRecordingFilename = "user_recording_filename"
        case diagnostics
        case segmentStartTime = "segment_start_time"
        case segmentEndTime = "segment_end_time"
        case userAudioOffsetSec = "user_audio_offset_sec"
        case recordedPlaybackRate = "recorded_playback_rate"
    }

    public init(
        id: String = UUID().uuidString,
        songId: String,
        title: String,
        recordedAt: Date = Date(),
        totalScore: Double,
        grade: String,
        dimensions: DimensionScores,
        estimatedLatencyMs: Double,
        octaveShiftSemitones: Int,
        lowestNote: String?,
        highestNote: String?,
        vibratoCount: Int,
        glissandoCount: Int,
        personaTags: [String],
        summaryAdvice: [String],
        techniques: [TechniqueEvent],
        phrases: [PhraseEvaluation],
        highlights: [PhraseEvaluation],
        weakSpots: [PhraseEvaluation],
        userFrames: [PitchFrame] = [],
        userRecordingFilename: String? = nil,
        diagnostics: PerformanceDiagnostics? = nil,
        segmentStartTime: Double? = nil,
        segmentEndTime: Double? = nil,
        userAudioOffsetSec: Double? = nil,
        recordedPlaybackRate: Double? = nil
    ) {
        self.id = id
        self.songId = songId
        self.title = title
        self.recordedAt = recordedAt
        self.totalScore = totalScore
        self.grade = grade
        self.dimensions = dimensions
        self.estimatedLatencyMs = estimatedLatencyMs
        self.octaveShiftSemitones = octaveShiftSemitones
        self.lowestNote = lowestNote
        self.highestNote = highestNote
        self.vibratoCount = vibratoCount
        self.glissandoCount = glissandoCount
        self.personaTags = personaTags
        self.summaryAdvice = summaryAdvice
        self.techniques = techniques
        self.phrases = phrases
        self.highlights = highlights
        self.weakSpots = weakSpots
        self.userFrames = userFrames
        self.userRecordingFilename = userRecordingFilename
        self.diagnostics = diagnostics
        self.segmentStartTime = segmentStartTime
        self.segmentEndTime = segmentEndTime
        self.userAudioOffsetSec = userAudioOffsetSec
        self.recordedPlaybackRate = recordedPlaybackRate
    }

    /// 是否为片段 / 扒唱 A–B 局部评分报告
    public var isSegmentReport: Bool {
        segmentStartTime != nil && segmentEndTime != nil
    }

    /// 1000 分制综合总分（0–1000，与六维加权实得分完全对齐）
    public var totalScore1000: Int {
        Int((totalScore * 10.0).rounded())
    }
}
