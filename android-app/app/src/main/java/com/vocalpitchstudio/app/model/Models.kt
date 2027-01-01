package com.vocalpitchstudio.app.model

import kotlin.math.log2
import kotlin.math.pow
import kotlin.math.roundToInt

object PitchMath {
    val noteNames = arrayOf("C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B")

    fun freqToMidi(freq: Double): Double {
        if (freq <= 0.0) return 0.0
        return 69.0 + 12.0 * log2(freq / 440.0)
    }

    fun midiToFreq(midi: Double): Double {
        if (midi <= 0.0) return 0.0
        return 440.0 * 2.0.pow((midi - 69.0) / 12.0)
    }

    fun midiToNoteName(midi: Double): String {
        if (midi <= 0.0) return "--"
        val rounded = midi.roundToInt()
        val octave = (rounded / 12) - 1
        val idx = ((rounded % 12) + 12) % 12
        return "${noteNames[idx]}$octave"
    }

    fun centsFromNearestSemitone(midi: Double): Double {
        if (midi <= 0.0) return 0.0
        return (midi - midi.roundToInt().toDouble()) * 100.0
    }
}

data class PitchFrame(
    val time: Double,
    val frequency: Double,
    val midi: Double,
    val confidence: Double,
    val rmsDb: Double,
    val isVoiced: Boolean,
    val articulationClarity: Double = 0.0
)

data class NoteBlock(
    val startTime: Double,
    val endTime: Double,
    val midiPitch: Double,
    val confidence: Double = 1.0
)

data class VocalPhrase(
    val index: Int,
    val startTime: Double,
    val endTime: Double,
    val lyric: String = "",
    val notes: List<NoteBlock> = emptyList()
)

data class ReferenceAnalysis(
    val songId: String,
    val title: String,
    val duration: Double,
    val sampleRate: Int,
    val hopSeconds: Double,
    val estimatedBpm: Double,
    val estimatedKey: String,
    val separationMode: String,
    val frames: List<PitchFrame>,
    val phrases: List<VocalPhrase>,
    val analysisVersion: Int = 1
)

data class SongPackage(
    val id: String,
    val title: String,
    val artist: String = "本地导入",
    val duration: Double,
    val estimatedBpm: Double,
    val estimatedKey: String,
    val separationMode: String,
    val hasLyrics: Boolean = false,
    val createdAtMs: Long = System.currentTimeMillis()
)

data class LRCLine(
    val time: Double,
    val text: String,
    val endTime: Double? = null
)

data class LRCLyrics(
    val title: String? = null,
    val artist: String? = null,
    val album: String? = null,
    val offsetMs: Int = 0,
    val lines: List<LRCLine> = emptyList()
) {
    companion object {
        fun isMetadataLine(text: String): Boolean {
            val trimmed = text.trim()
            if (trimmed.isEmpty()) return true
            val low = trimmed.lowercase()
            return low.startsWith("作词") || low.startsWith("作曲") || low.startsWith("编曲") ||
                low.startsWith("制作") || low.startsWith("词：") || low.startsWith("曲：") ||
                low.startsWith("词:") || low.startsWith("曲:") || low.startsWith("混音") ||
                low.startsWith("和声") || low.startsWith("录音") || low.contains("纯音乐") ||
                low.contains("间奏") || low == "music"
        }
    }

    fun singingLines(): List<LRCLine> {
        val filtered = lines.filter { !isMetadataLine(it.text) }
        return if (filtered.isNotEmpty()) filtered else lines.filter { it.text.isNotBlank() }
    }

    fun activeLineIndex(atTime: Double): Int? {
        if (lines.isEmpty()) return null
        var lo = 0
        var hi = lines.lastIndex
        var ans: Int? = null
        while (lo <= hi) {
            val mid = (lo + hi) / 2
            if (lines[mid].time <= atTime) {
                ans = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return ans
    }

    fun lyricsInSpan(startTime: Double, endTime: Double): String {
        val pool = singingLines()
        val matched = pool.filter { it.time >= startTime - 0.35 && it.time <= endTime + 0.15 }
        if (matched.isNotEmpty()) {
            return matched.joinToString(" / ") { it.text }
        }
        val mid = 0.5 * (startTime + endTime)
        for (i in pool.indices) {
            val line = pool[i]
            val nextStart = line.endTime ?: pool.getOrNull(i + 1)?.time ?: (line.time + 9.0)
            if (mid >= line.time - 0.25 && mid <= kotlin.math.min(nextStart + 0.15, line.time + 10.0)) {
                return line.text
            }
        }
        return ""
    }
}

data class DimensionScores(
    val pitch: Double,
    val rhythm: Double,
    val breathStability: Double,
    val expression: Double,
    val techniques: Double,
    val completeness: Double,
    val articulation: Double = 0.0
) {
    val effectiveArticulation: Double
        get() = if (articulation <= 0.0 && completeness > 0.0 && pitch > 0.0) completeness else articulation

    fun radarItems(): List<Pair<String, Double>> = listOf(
        "音准" to pitch,
        "节奏" to rhythm,
        "感情" to expression,
        "气息" to breathStability,
        "吐字" to effectiveArticulation,
        "技巧" to techniques
    )

    /** 1000 分制六维实得分与满分明细（300 + 200 + 150 + 150 + 100 + 100 = 1000） */
    fun scoreBreakdown1000(): List<ScoreDimItem> = listOf(
        ScoreDimItem("音准", (pitch * 3.0).roundToInt(), 300, pitch),
        ScoreDimItem("节奏", (rhythm * 2.0).roundToInt(), 200, rhythm),
        ScoreDimItem("感情", (expression * 1.5).roundToInt(), 150, expression),
        ScoreDimItem("气息", (breathStability * 1.5).roundToInt(), 150, breathStability),
        ScoreDimItem("吐字", effectiveArticulation.roundToInt(), 100, effectiveArticulation),
        ScoreDimItem("技巧", techniques.roundToInt(), 100, techniques)
    )

    val totalPoints1000Raw: Int
        get() = scoreBreakdown1000().sumOf { it.points }
}

data class ScoreDimItem(
    val label: String,
    val points: Int,
    val maxPoints: Int,
    val score100: Double
)

data class TechniqueEvent(
    val kind: String,
    val startTime: Double,
    val endTime: Double,
    val detail: String,
    val value: Double
)

data class PhraseEvaluation(
    val phraseIndex: Int,
    val startTime: Double,
    val endTime: Double,
    val lyric: String,
    val score: Double,
    val rating: String,
    val pitchScore: Double,
    val rhythmScore: Double,
    val stabilityScore: Double,
    val meanCentError: Double,
    val signedCentBias: Double,
    val onsetOffsetMs: Double,
    val coverage: Double,
    val feedback: String
)

data class RegisterPitchStat(
    val label: String,
    val noteRange: String,
    val signedCentBias: Double,
    val meanAbsCents: Double,
    val sampleCount: Int
)

data class DiagnosisItem(
    val badge: String,
    val severity: String, // "warn" | "amber" | "info" | "good"
    val body: String,
    val actionTip: String? = null,
    val jumpTime: Double? = null,
    val jumpLabel: String? = null
)

data class PerformanceDiagnostics(
    val registers: List<RegisterPitchStat> = emptyList(),
    val onBeatCount: Int = 0,
    val earlyCount: Int = 0,
    val lateCount: Int = 0,
    val worstRhythmDetail: String = "",
    val tailPitchDropCents: Double = 0.0,
    val tailDropSummary: String = "",
    val userDynamicRangeDb: Double = 0.0,
    val refDynamicRangeDb: Double = 0.0,
    val articulationBrightness: Double = 0.0,
    val swallowedNoteCount: Int = 0,
    val articulationSummary: String = "",
    val meanAbsCentError: Double = 0.0,
    val meanOnsetMs: Double = 0.0,
    val items: List<DiagnosisItem> = emptyList()
)

data class VocalReport(
    val id: String,
    val songId: String,
    val title: String,
    val recordedAtMs: Long = System.currentTimeMillis(),
    val totalScore: Double,
    val grade: String,
    val dimensions: DimensionScores,
    val estimatedLatencyMs: Double,
    val octaveShiftSemitones: Int,
    val lowestNote: String?,
    val highestNote: String?,
    val vibratoCount: Int,
    val glissandoCount: Int,
    val personaTags: List<String>,
    val summaryAdvice: List<String>,
    val techniques: List<TechniqueEvent>,
    val phrases: List<PhraseEvaluation>,
    val userFrames: List<PitchFrame> = emptyList(),
    val diagnostics: PerformanceDiagnostics? = null,
    val segmentStartTime: Double? = null,
    val segmentEndTime: Double? = null,
    val userAudioOffsetSec: Double? = null,
    val recordedPlaybackRate: Double? = null
) {
    val isSegmentReport: Boolean
        get() = segmentStartTime != null && segmentEndTime != null

    /** 1000 分制综合总分（0–1000，与六维实得分相加完全一致） */
    val totalScore1000: Int
        get() = (totalScore * 10.0).roundToInt()
}

data class SeparationProgress(
    val stage: String,
    val fraction: Float
)
