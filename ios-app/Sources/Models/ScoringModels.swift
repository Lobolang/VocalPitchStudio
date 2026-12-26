import Foundation

/// 魅KTV式 6 维能力得分 (0 - 100)
public struct DimensionScores: Codable, Sendable, Hashable {
    public var pitch: Double            // 音准 (35%)
    public var rhythm: Double           // 节奏 (20%)
    public var breathStability: Double  // 气息与稳音 (15%)
    public var expression: Double       // 表现力与情感 (10%)
    public var techniques: Double       // 声乐技巧 (10%)
    public var completeness: Double     // 完整度 (10%)

    enum CodingKeys: String, CodingKey {
        case pitch
        case rhythm
        case breathStability = "breath_stability"
        case expression
        case techniques
        case completeness
    }

    public init(
        pitch: Double,
        rhythm: Double,
        breathStability: Double,
        expression: Double,
        techniques: Double,
        completeness: Double
    ) {
        self.pitch = pitch
        self.rhythm = rhythm
        self.breathStability = breathStability
        self.expression = expression
        self.techniques = techniques
        self.completeness = completeness
    }

    public var radarItems: [(label: String, score: Double)] {
        [
            ("音准", pitch),
            ("节奏", rhythm),
            ("气息稳音", breathStability),
            ("表现力", expression),
            ("声乐技巧", techniques),
            ("完整度", completeness),
        ]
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
        userRecordingFilename: String? = nil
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
    }
}
