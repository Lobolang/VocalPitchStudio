package com.vocalpitchstudio.app.audio

import com.vocalpitchstudio.app.model.NoteBlock
import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

enum class VocalDynamicLevel { SOFT, MID, STRONG }

enum class VocalSlideKind { NONE, UP, DOWN, RUN }

data class BreathCue(
    val time: Double,
    val gapDuration: Double,
    val isDeepBreath: Boolean
) {
    val shortLabel: String get() = if (isDeepBreath) "深吸" else "气口"
}

data class NoteVocalCue(
    val dynamicLevel: VocalDynamicLevel,
    val isFalsetto: Boolean,
    val hasVibrato: Boolean,
    val slideKind: VocalSlideKind,
    val isPeakNote: Boolean,
    val isLongSoft: Boolean = false
) {
    val primaryBadge: String?
        get() = when {
            isFalsetto -> "☁️ 假声"
            isPeakNote -> "🔺 顶音"
            hasVibrato -> "〰️ 颤音"
            slideKind == VocalSlideKind.RUN -> "⚡ 转音"
            slideKind == VocalSlideKind.UP -> "↗️ 滑音"
            slideKind == VocalSlideKind.DOWN -> "↘️ 滑落"
            dynamicLevel == VocalDynamicLevel.STRONG -> "🔥 强推"
            dynamicLevel == VocalDynamicLevel.SOFT && isLongSoft -> "💧 柔唱"
            else -> null
        }
}

enum class LyricSegmentCue { NORMAL, FALSETTO, STRONG, SOFT, BREATH }

data class StyledLyricSegment(
    val text: String,
    val cue: LyricSegmentCue
)

data class VocalCueSheet(
    val breathPoints: List<BreathCue>,
    val noteCues: Map<String, NoteVocalCue>,
    val envelopeStepSec: Double,
    val envelope: FloatArray,
    val peakMidi: Double
) {
    fun envelopeValue(atTime: Double): Float {
        if (envelope.isEmpty() || envelopeStepSec <= 0.0) return 0f
        val idx = (atTime / envelopeStepSec).roundToInt()
        if (idx !in envelope.indices) return 0f
        return envelope[idx]
    }

    companion object {
        val EMPTY = VocalCueSheet(emptyList(), emptyMap(), 0.1, FloatArray(0), 0.0)

        fun noteKey(note: NoteBlock): String = "${note.startTime}-${note.endTime}-${note.midiPitch}"
    }
}

/**
 * 纯端侧离线原唱细节自动标注器（0 MB 新模型，兼容全部已导入歌曲）：
 * 自动从 AI 干声分析结果提取：换气点（气口）、强弱分级 & 10Hz 底部强弱波浪、高音假声、颤音、滑音/转音、全曲顶音。
 */
object VocalCueAnalyzer {

    fun analyze(reference: ReferenceAnalysis?): VocalCueSheet {
        val ref = reference ?: return VocalCueSheet.EMPTY
        val frames = ref.frames
        if (frames.isEmpty()) return VocalCueSheet.EMPTY
        val allNotes = ref.phrases.flatMap { it.notes }.sortedBy { it.startTime }
        if (allNotes.isEmpty()) return VocalCueSheet.EMPTY

        val voicedFrames = frames.filter { it.isVoiced && it.midi > 0.0 }
        if (voicedFrames.isEmpty()) return VocalCueSheet.EMPTY

        val sortedRms = voicedFrames.map { it.rmsDb }.sorted()
        val medianRms = percentile(sortedRms, 0.50)
        val strongRms = percentile(sortedRms, 0.82)
        val softRms = percentile(sortedRms, 0.25)

        val rawMidis = allNotes.map { it.midiPitch }.sorted()
        val songMedianMidi = percentile(rawMidis, 0.50)
        val cleanMidis = rawMidis.filter { it <= songMedianMidi + 17.0 }
        val effectiveMidis = if (cleanMidis.size >= 3) cleanMidis else rawMidis
        val highPitchThreshold = max(64.0, percentile(effectiveMidis, 0.78))
        val peakMidi = percentile(effectiveMidis, 0.96)
        val rmsSpread = max(4.0, strongRms - softRms)
        val falsettoRmsCeiling = min(medianRms - 1.8, strongRms - max(4.2, rmsSpread * 0.55))

        val claritySamples = voicedFrames.mapNotNull { if (it.articulationClarity > 0.01) it.articulationClarity else null }.sorted()
        val hasSpectralClarity = claritySamples.size >= 15
        val medianClarity = if (hasSpectralClarity) percentile(claritySamples, 0.50) else 0.0

        // 1. 10Hz 底部原唱强弱包络
        val stepSec = 0.1
        val dur = max(ref.duration, frames.last().time)
        val binCount = max(1, ceil(dur / stepSec).toInt() + 1)
        val binMaxDb = DoubleArray(binCount) { -90.0 }
        for (fr in frames) {
            if (!fr.isVoiced) continue
            val idx = (fr.time / stepSec).toInt()
            if (idx in 0 until binCount && fr.rmsDb > binMaxDb[idx]) {
                binMaxDb[idx] = fr.rmsDb
            }
        }
        val dbFloor = max(-56.0, softRms - 14.0)
        val dbCeil = max(dbFloor + 12.0, strongRms + 3.5)
        val envelope = FloatArray(binCount) { i ->
            val db = binMaxDb[i]
            if (db <= dbFloor) 0.04f
            else ((db - dbFloor) / (dbCeil - dbFloor)).toFloat().coerceIn(0.06f, 1.0f)
        }

        // 2. 换气点（气口）检测
        val breaths = ArrayList<BreathCue>()
        val firstNote = allNotes.first()
        if (firstNote.startTime >= 0.35) {
            breaths.add(BreathCue(firstNote.startTime - 0.22, 0.6, true))
        }
        for (i in 1 until allNotes.size) {
            val prev = allNotes[i - 1]
            val next = allNotes[i]
            val gap = next.startTime - prev.endTime
            if (gap !in 0.18..1.45) continue
            val midT = (prev.endTime + next.startTime) * 0.5
            val gapFrames = sliceFrames(frames, prev.endTime + 0.03, next.startTime - 0.03)
            val voicedCount = gapFrames.count { it.isVoiced }
            val mostlySilent = gapFrames.isEmpty() || voicedCount.toDouble() / gapFrames.size <= 0.35
            if (mostlySilent) {
                val lastB = breaths.lastOrNull()
                if (lastB != null && (midT - lastB.time) < 0.85) continue
                val markT = max(prev.endTime + 0.08, next.startTime - min(0.24, gap * 0.45))
                breaths.add(BreathCue(markT, gap, gap >= 0.55))
            }
        }

        // 3. 快速转音簇检测
        val runKeys = HashSet<String>()
        val cluster = ArrayList<NoteBlock>()
        fun flushCluster() {
            if (cluster.size >= 3) {
                var changes = 0
                for (k in 1 until cluster.size) {
                    if (abs(cluster[k].midiPitch - cluster[k - 1].midiPitch) >= 0.8) changes++
                }
                if (changes >= 2) {
                    runKeys.add(VocalCueSheet.noteKey(cluster[0]))
                }
            }
            cluster.clear()
        }
        for (note in allNotes) {
            if (note.endTime - note.startTime <= 0.30) {
                val last = cluster.lastOrNull()
                if (last != null && (note.startTime - last.endTime) <= 0.12) {
                    cluster.add(note)
                } else {
                    flushCluster()
                    cluster.add(note)
                }
            } else {
                flushCluster()
            }
        }
        flushCluster()

        // 4. 逐音符强弱/假声/颤音/滑音/顶音
        val cueMap = HashMap<String, NoteVocalCue>(allNotes.size)
        var peakTagged = 0
        for (note in allNotes) {
            val seg = sliceFrames(frames, note.startTime, note.endTime).filter { it.isVoiced && it.midi > 0.0 }
            val noteRms = if (seg.isEmpty()) medianRms else {
                val s = seg.map { it.rmsDb }.sorted()
                s[s.size / 2]
            }
            val dyn = when {
                noteRms >= max(medianRms + 2.0, strongRms - 0.8) -> VocalDynamicLevel.STRONG
                noteRms <= min(medianRms - 2.4, softRms + 0.8) -> VocalDynamicLevel.SOFT
                else -> VocalDynamicLevel.MID
            }
            val noteDur = note.endTime - note.startTime
            val noteClarity = if (hasSpectralClarity && seg.isNotEmpty()) {
                val cs = seg.mapNotNull { if (it.articulationClarity > 0.01) it.articulationClarity else null }.sorted()
                if (cs.isEmpty()) medianClarity else cs[cs.size / 2]
            } else 0.0
            val spectralSupportsFalsetto = !hasSpectralClarity ||
                noteClarity <= medianClarity * 0.98 ||
                noteRms <= softRms + 0.5
            val isFalsetto = noteDur >= 0.14 &&
                note.midiPitch >= highPitchThreshold &&
                note.midiPitch <= songMedianMidi + 17.0 &&
                noteRms <= falsettoRmsCeiling &&
                spectralSupportsFalsetto
            val hasVibrato = detectVibrato(seg, noteDur)
            val key = VocalCueSheet.noteKey(note)
            val slide = if (runKeys.contains(key)) VocalSlideKind.RUN else detectSlide(seg, note.midiPitch)
            var isPeak = false
            if (peakMidi > 0.0 && note.midiPitch >= peakMidi - 0.45 && note.midiPitch <= peakMidi + 1.5 && noteDur >= 0.18 && peakTagged < 4) {
                isPeak = true
                peakTagged++
            }
            cueMap[key] = NoteVocalCue(
                dynamicLevel = dyn,
                isFalsetto = isFalsetto,
                hasVibrato = hasVibrato,
                slideKind = slide,
                isPeakNote = isPeak,
                isLongSoft = (note.endTime - note.startTime) >= 0.22
            )
        }

        return VocalCueSheet(
            breathPoints = breaths,
            noteCues = cueMap,
            envelopeStepSec = stepSec,
            envelope = envelope,
            peakMidi = peakMidi
        )
    }

    private fun detectVibrato(seg: List<PitchFrame>, duration: Double): Boolean {
        if (duration < 0.42 || seg.size < 16) return false
        val sub = seg.subList(seg.size / 5, seg.size)
        if (sub.size < 12) return false
        val meanMidi = sub.map { it.midi }.average()
        val devCents = sub.map { (it.midi - meanMidi) * 100.0 }
        val maxAbs = devCents.maxOf { abs(it) }
        if (maxAbs < 18.0 || maxAbs > 145.0) return false

        var crossings = 0
        var lastSign = 0
        for (c in devCents) {
            if (abs(c) < 8.0) continue
            val sign = if (c > 0) 1 else -1
            if (lastSign != 0 && sign != lastSign) crossings++
            lastSign = sign
        }
        val span = max(0.2, sub.last().time - sub.first().time)
        val estHz = crossings / (2.0 * span)
        return crossings >= 4 && estHz in 4.0..8.2
    }

    private fun detectSlide(seg: List<PitchFrame>, centerMidi: Double): VocalSlideKind {
        if (seg.size < 6) return VocalSlideKind.NONE
        val headCount = min(4, seg.size / 3)
        if (headCount >= 2) {
            val startM = seg[0].midi
            val settledM = seg[headCount].midi
            if ((settledM - startM) >= 1.25 && abs(settledM - centerMidi) <= 1.0) {
                return VocalSlideKind.UP
            }
        }
        val tailStart = max(0, seg.size - 4)
        val preTailM = seg[tailStart].midi
        val endM = seg.last().midi
        if ((preTailM - endM) >= 1.35 && abs(preTailM - centerMidi) <= 1.0) {
            return VocalSlideKind.DOWN
        }
        return VocalSlideKind.NONE
    }

    private fun sliceFrames(frames: List<PitchFrame>, startT: Double, endT: Double): List<PitchFrame> {
        if (frames.isEmpty() || endT < startT) return emptyList()
        var lo = 0
        var hi = frames.size
        while (lo < hi) {
            val mid = (lo + hi) ushr 1
            if (frames[mid].time < startT) lo = mid + 1 else hi = mid
        }
        val s = lo
        lo = s
        hi = frames.size
        while (lo < hi) {
            val mid = (lo + hi) ushr 1
            if (frames[mid].time <= endT) lo = mid + 1 else hi = mid
        }
        return if (s < hi) frames.subList(s, hi) else emptyList()
    }

    /** 将该句歌词窗口内的 假声/强推/柔唱音符与句中气口 按时间比例映射到具体字词上 */
    fun buildStyledLyricSegments(
        text: String,
        lineStart: Double,
        lineEnd: Double,
        notes: List<NoteBlock>,
        cueSheet: VocalCueSheet
    ): List<StyledLyricSegment> {
        val n = text.length
        if (n == 0) return emptyList()
        val lineNotes = notes.filter { it.endTime > lineStart - 0.20 && it.startTime < lineEnd }
        val maxReasonableDur = max(3.5, n * 0.65 + 2.2)
        val effStart = if (lineNotes.isNotEmpty()) min(lineStart, lineNotes.first().startTime) else lineStart
        val effEnd = if (lineNotes.isNotEmpty()) {
            min(lineEnd, max(lineNotes.first().endTime + 0.25, lineNotes.last().endTime))
        } else {
            min(lineEnd, lineStart + maxReasonableDur)
        }
        val span = max(0.35, effEnd - effStart)

        val charCues = Array(n) { LyricSegmentCue.NORMAL }
        for (note in lineNotes) {
            val cue = cueSheet.noteCues[VocalCueSheet.noteKey(note)] ?: continue
            val mapped = when {
                cue.isFalsetto -> LyricSegmentCue.FALSETTO
                cue.dynamicLevel == VocalDynamicLevel.STRONG -> LyricSegmentCue.STRONG
                cue.dynamicLevel == VocalDynamicLevel.SOFT && cue.isLongSoft -> LyricSegmentCue.SOFT
                else -> continue
            }
            val f0 = ((note.startTime - effStart) / span).coerceIn(0.0, 1.0)
            val f1 = ((note.endTime - effStart) / span).coerceIn(f0, 1.0)
            val i0 = kotlin.math.floor(f0 * n).toInt().coerceIn(0, n - 1)
            val i1 = (ceil(f1 * n).toInt() - 1).coerceIn(i0, n - 1)
            for (idx in i0..i1) {
                if (mapped == LyricSegmentCue.FALSETTO ||
                    (mapped == LyricSegmentCue.STRONG && charCues[idx] != LyricSegmentCue.FALSETTO) ||
                    (mapped == LyricSegmentCue.SOFT && charCues[idx] == LyricSegmentCue.NORMAL)
                ) {
                    charCues[idx] = mapped
                }
            }
        }

        val breathIndices = HashSet<Int>()
        for (b in cueSheet.breathPoints) {
            if (b.time <= effStart + 0.35 || b.time >= effEnd - 0.35) continue
            val frac = (b.time - effStart) / span
            var idx = (frac * n).roundToInt().coerceIn(1, n - 1)
            for (off in intArrayOf(-1, 0, 1, -2, 2)) {
                val c = idx + off
                if (c in 1 until n && (text[c] == ' ' || text[c] == '，' || text[c] == ',')) {
                    idx = c
                    break
                }
            }
            breathIndices.add(idx)
        }

        val out = ArrayList<StyledLyricSegment>()
        val sb = StringBuilder()
        var curCue = charCues[0]
        for (i in 0 until n) {
            if (breathIndices.contains(i)) {
                if (sb.isNotEmpty()) {
                    out.add(StyledLyricSegment(sb.toString(), curCue))
                    sb.clear()
                }
                out.add(StyledLyricSegment(" 💨 ", LyricSegmentCue.BREATH))
                if (text[i] == ' ') continue
                curCue = charCues[i]
            }
            if (charCues[i] != curCue && sb.isNotEmpty()) {
                out.add(StyledLyricSegment(sb.toString(), curCue))
                sb.clear()
                curCue = charCues[i]
            }
            sb.append(text[i])
        }
        if (sb.isNotEmpty()) {
            out.add(StyledLyricSegment(sb.toString(), curCue))
        }
        return out
    }

    private fun percentile(sorted: List<Double>, p: Double): Double {
        if (sorted.isEmpty()) return 0.0
        val idx = ((sorted.size - 1) * p).roundToInt().coerceIn(0, sorted.lastIndex)
        return sorted[idx]
    }
}
