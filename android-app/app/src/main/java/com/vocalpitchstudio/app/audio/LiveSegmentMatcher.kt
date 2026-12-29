package com.vocalpitchstudio.app.audio

import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.VocalPhrase
import com.vocalpitchstudio.app.model.VocalReport
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.round
import kotlin.math.roundToInt

/** Live 片段与曲库原曲的候选匹配段落 */
data class LiveSegmentCandidate(
    val id: String,
    val startPhraseIdx: Int,
    val endPhraseIdx: Int,
    val offsetSec: Double,
    val keyShiftSemitones: Int,
    val melodyScore: Double,
    val lyricScore: Double,
    val combinedScore: Double,
    val startTime: Double,
    val endTime: Double,
    val previewLyric: String,
    val matchReason: String
)

data class LiveSegmentMatchResult(
    val recognizedLyrics: String?,
    val candidates: List<LiveSegmentCandidate>,
    val isPartialClip: Boolean,
    val clipActiveDuration: Double
)

data class LiveSegmentEvaluationOutput(
    val report: VocalReport,
    val reference: ReferenceAnalysis,
    val userAudioOffsetSec: Double
)

/**
 * Live 视频 / 任意片段「歌词 + 旋律双重定位」与片段打分引擎（Android 与 iOS 1:1 数学一致）
 */
object LiveSegmentMatcher {
    private const val GRID_DT = 0.05 // 20Hz 粗网格

    private class PitchGrid(val midi: DoubleArray, val voiced: BooleanArray)

    fun matchClipSync(
        clipAnalysis: ReferenceAnalysis,
        songReference: ReferenceAnalysis,
        recognizedLyrics: String? = null
    ): LiveSegmentMatchResult {
        val phrases = songReference.phrases
        val clipGrid = buildGrid(clipAnalysis.frames, max(clipAnalysis.duration, 0.5))
        val songGrid = buildGrid(songReference.frames, max(songReference.duration, 0.5))

        val activeRange = activeVoicedRange(clipGrid)
        if (activeRange == null) {
            val fallbackEnd = max(0, phrases.size - 1)
            val cand = makeCandidate(
                phrases = phrases,
                startIdx = 0,
                endIdx = fallbackEnd,
                offsetSec = 0.0,
                keyShift = 0,
                melodyScore = 0.0,
                explicitLyric = 0.0,
                recognizedLyrics = recognizedLyrics,
                useLyricFusion = false,
                songDur = songReference.duration
            )
            return LiveSegmentMatchResult(
                recognizedLyrics = recognizedLyrics,
                candidates = if (phrases.isEmpty()) emptyList() else listOf(cand),
                isPartialClip = clipAnalysis.duration < songReference.duration * 0.80,
                clipActiveDuration = clipAnalysis.duration
            )
        }

        val clipActiveStart = activeRange.first * GRID_DT
        val clipActiveEnd = (activeRange.last + 1) * GRID_DT
        val clipActiveDur = max(0.5, clipActiveEnd - clipActiveStart)
        val isPartial = clipAnalysis.duration < songReference.duration * 0.82 && phrases.size >= 3

        val rawPeaks = searchMelodyPeaks(
            clipGrid = clipGrid,
            clipRange = activeRange,
            songGrid = songGrid,
            minOffsetSec = -min(2.0, clipActiveStart),
            maxOffsetSec = max(0.0, songReference.duration - clipActiveStart - max(1.0, clipActiveDur * 0.35)),
            maxPeaks = 5
        ).toMutableList()

        val normRec = normalizeLyricText(recognizedLyrics.orEmpty())
        if (normRec.length >= 3 && phrases.any { normalizeLyricText(it.lyric).isNotEmpty() }) {
            val lyricWindows = searchLyricPhraseWindows(normRec, phrases, clipActiveDur, maxResults = 3)
            for (lw in lyricWindows) {
                if (lw.third < 28.0) continue
                val expectedOffset = phrases[lw.first].startTime - clipActiveStart
                val localPeaks = searchMelodyPeaks(
                    clipGrid = clipGrid,
                    clipRange = activeRange,
                    songGrid = songGrid,
                    minOffsetSec = max(-clipActiveStart, expectedOffset - 5.0),
                    maxOffsetSec = min(songReference.duration, expectedOffset + 5.0),
                    maxPeaks = 1
                )
                val bestLocal = localPeaks.firstOrNull()
                if (bestLocal != null) {
                    if (rawPeaks.none { abs(it.first - bestLocal.first) < 4.5 }) {
                        rawPeaks.add(bestLocal)
                    }
                } else {
                    rawPeaks.add(Triple(expectedOffset, 0, 25.0))
                }
            }
        }

        data class RawCand(
            val sIdx: Int,
            val eIdx: Int,
            val offsetSec: Double,
            val keyShift: Int,
            val melodyScore: Double,
            val lyricScore: Double
        )
        val rawCands = ArrayList<RawCand>()
        for (peak in rawPeaks) {
            val (fineOffset, fineKeyShift, fineMelody) = refineOffsetFine(
                clipFrames = clipAnalysis.frames,
                songFrames = songReference.frames,
                coarseOffset = peak.first,
                coarseKeyShift = peak.second,
                fallbackScore = peak.third
            )
            val winStart = clipActiveStart + fineOffset
            val winEnd = clipActiveEnd + fineOffset
            val (pStart, pEnd) = mapWindowToPhraseIndices(phrases, winStart, winEnd)
            val sIdx = if (phrases.isEmpty()) 0 else pStart.coerceIn(0, phrases.lastIndex)
            val eIdx = if (phrases.isEmpty()) 0 else pEnd.coerceIn(sIdx, phrases.lastIndex)
            val lyricSc = if (normRec.isNotEmpty() && phrases.isNotEmpty()) {
                val rangeLyric = phrases.subList(sIdx, eIdx + 1).joinToString("") { it.lyric }
                computeLyricSimilarity(normRec, rangeLyric)
            } else 0.0

            if (rawCands.none { it.sIdx == sIdx && it.eIdx == eIdx && abs(it.offsetSec - fineOffset) < 3.0 }) {
                rawCands.add(RawCand(sIdx, eIdx, fineOffset, fineKeyShift, fineMelody, lyricSc))
            }
        }

        val hasUsableLyricMatch = normRec.isNotEmpty() && rawCands.any { it.lyricScore >= 25.0 }
        val candidates = rawCands.map { rc ->
            makeCandidate(
                phrases = phrases,
                startIdx = rc.sIdx,
                endIdx = rc.eIdx,
                offsetSec = rc.offsetSec,
                keyShift = rc.keyShift,
                melodyScore = rc.melodyScore,
                explicitLyric = rc.lyricScore,
                recognizedLyrics = normRec.ifEmpty { null },
                useLyricFusion = hasUsableLyricMatch,
                songDur = songReference.duration
            )
        }.toMutableList()

        candidates.sortWith { a, b ->
            if (abs(a.combinedScore - b.combinedScore) > 0.05) b.combinedScore.compareTo(a.combinedScore)
            else b.lyricScore.compareTo(a.lyricScore)
        }
        if (candidates.isEmpty() && phrases.isNotEmpty()) {
            val (_, pEnd) = mapWindowToPhraseIndices(phrases, 0.0, clipAnalysis.duration)
            candidates.add(
                makeCandidate(
                    phrases = phrases,
                    startIdx = 0,
                    endIdx = pEnd,
                    offsetSec = 0.0,
                    keyShift = 0,
                    melodyScore = 0.0,
                    explicitLyric = 0.0,
                    recognizedLyrics = null,
                    useLyricFusion = false,
                    songDur = songReference.duration
                )
            )
        }

        return LiveSegmentMatchResult(
            recognizedLyrics = recognizedLyrics,
            candidates = candidates.take(5),
            isPartialClip = isPartial,
            clipActiveDuration = clipActiveDur
        )
    }

    fun alignClipToPhraseRange(
        clipAnalysis: ReferenceAnalysis,
        songReference: ReferenceAnalysis,
        startPhraseIdx: Int,
        endPhraseIdx: Int
    ): LiveSegmentCandidate {
        val phrases = songReference.phrases
        if (phrases.isEmpty()) {
            return LiveSegmentCandidate("manual_0_0", 0, 0, 0.0, 0, 0.0, 0.0, 0.0, 0.0, songReference.duration, "", "手动指定段落")
        }
        val sIdx = startPhraseIdx.coerceIn(0, phrases.lastIndex)
        val eIdx = endPhraseIdx.coerceIn(sIdx, phrases.lastIndex)

        val clipGrid = buildGrid(clipAnalysis.frames, max(clipAnalysis.duration, 0.5))
        val songGrid = buildGrid(songReference.frames, max(songReference.duration, 0.5))
        val activeRange = activeVoicedRange(clipGrid)
        val clipActiveStart = activeRange?.let { it.first * GRID_DT } ?: 0.0
        val anchorOffset = phrases[sIdx].startTime - clipActiveStart

        var bestOffset = anchorOffset
        var bestKey = 0
        var bestMelody = 0.0
        if (activeRange != null) {
            val local = searchMelodyPeaks(
                clipGrid = clipGrid,
                clipRange = activeRange,
                songGrid = songGrid,
                minOffsetSec = anchorOffset - 3.5,
                maxOffsetSec = anchorOffset + 3.5,
                maxPeaks = 1
            ).firstOrNull()
            if (local != null) {
                val refined = refineOffsetFine(clipAnalysis.frames, songReference.frames, local.first, local.second, local.third)
                bestOffset = refined.first
                bestKey = refined.second
                bestMelody = refined.third
            }
        }

        return LiveSegmentCandidate(
            id = "manual_${sIdx}_${eIdx}_${(bestOffset * 10).roundToInt()}",
            startPhraseIdx = sIdx,
            endPhraseIdx = eIdx,
            offsetSec = bestOffset,
            keyShiftSemitones = bestKey,
            melodyScore = bestMelody,
            lyricScore = 0.0,
            combinedScore = bestMelody,
            startTime = phrases[sIdx].startTime,
            endTime = phrases[eIdx].endTime,
            previewLyric = buildPreviewLyric(phrases, sIdx, eIdx),
            matchReason = "已按所选歌词段落精对齐"
        )
    }

    fun searchPhrasesByKeyword(
        query: String,
        phrases: List<VocalPhrase>
    ): List<Pair<Int, Double>> {
        val normQ = normalizeLyricText(query)
        if (normQ.isEmpty()) return emptyList()
        val hits = ArrayList<Pair<Int, Double>>()
        for (idx in phrases.indices) {
            val normL = normalizeLyricText(phrases[idx].lyric)
            if (normL.isEmpty()) continue
            var sim = computeLyricSimilarity(normQ, normL)
            if (idx + 1 < phrases.size) {
                val twoLine = normL + normalizeLyricText(phrases[idx + 1].lyric)
                sim = max(sim, computeLyricSimilarity(normQ, twoLine) * 0.96)
            }
            if (normL.contains(normQ)) sim = max(sim, 95.0)
            if (sim >= 22.0) hits.add(idx to sim)
        }
        hits.sortByDescending { it.second }
        return hits.take(8)
    }

    fun estimateEndPhraseIdx(
        phrases: List<VocalPhrase>,
        startPhraseIdx: Int,
        clipActiveDuration: Double
    ): Int {
        if (phrases.isEmpty()) return 0
        val sIdx = startPhraseIdx.coerceIn(0, phrases.lastIndex)
        val targetEnd = phrases[sIdx].startTime + max(2.0, clipActiveDuration) + 1.2
        var bestEnd = sIdx
        for (idx in sIdx..phrases.lastIndex) {
            if (phrases[idx].startTime <= targetEnd) bestEnd = idx else break
        }
        return bestEnd
    }

    fun evaluateSegment(
        clipAnalysis: ReferenceAnalysis,
        songReference: ReferenceAnalysis,
        candidate: LiveSegmentCandidate?,
        segmentOnlyMode: Boolean,
        applyDetectedKeyShift: Boolean = false
    ): LiveSegmentEvaluationOutput {
        val phrases = songReference.phrases
        val offsetSec = candidate?.offsetSec ?: 0.0
        val transpose = if (applyDetectedKeyShift && candidate != null) {
            val ks = candidate.keyShiftSemitones
            if (ks == 0 || abs(ks) == 12) 0.0 else ks.toDouble()
        } else 0.0

        val shiftedUserFrames = clipAnalysis.frames.mapNotNull { fr ->
            val nt = fr.time + offsetSec
            if (nt < 0.0) null else fr.copy(time = nt)
        }

        val targetRef = if (segmentOnlyMode && candidate != null && phrases.isNotEmpty()) {
            val sIdx = candidate.startPhraseIdx.coerceIn(0, phrases.lastIndex)
            val eIdx = candidate.endPhraseIdx.coerceIn(sIdx, phrases.lastIndex)
            val selectedPhrases = phrases.subList(sIdx, eIdx + 1)
            val segStart = selectedPhrases.first().startTime
            val segEnd = selectedPhrases.last().endTime
            val padStart = max(0.0, segStart - 1.0)
            val padEnd = min(songReference.duration, segEnd + 0.8)
            val slicedFrames = songReference.frames.filter { it.time in padStart..padEnd }
            val rangeTag = "${AIVocalCoachService.formatClock(segStart)}–${AIVocalCoachService.formatClock(segEnd)}"

            songReference.copy(
                title = "${songReference.title} (片段 $rangeTag)",
                duration = max(padEnd, segEnd + 0.4),
                frames = slicedFrames,
                phrases = selectedPhrases
            )
        } else {
            songReference
        }

        val report = VocalScoringEngine.evaluatePerformance(
            reference = targetRef,
            userFrames = shiftedUserFrames,
            config = ScoringConfig(allowOctaveShift = true, keyTransposeSemitones = transpose)
        )
        return LiveSegmentEvaluationOutput(report, targetRef, offsetSec)
    }

    fun normalizeLyricText(raw: String): String {
        val sb = StringBuilder(raw.length)
        for (ch in raw) {
            val code = ch.code
            when {
                code in 0x4E00..0x9FFF || code in 0x3400..0x4DBF -> sb.append(ch)
                code in '0'.code..'9'.code || code in 'a'.code..'z'.code -> sb.append(ch)
                code in 'A'.code..'Z'.code -> sb.append((code + 32).toChar())
            }
        }
        return sb.toString()
    }

    fun computeLyricSimilarity(query: String, target: String): Double {
        val q = normalizeLyricText(query)
        val t = normalizeLyricText(target)
        if (q.isEmpty() || t.isEmpty()) return 0.0

        val tCounts = HashMap<Char, Int>()
        for (ch in t) tCounts[ch] = (tCounts[ch] ?: 0) + 1
        var uniHit = 0
        for (ch in q) {
            val c = tCounts[ch] ?: 0
            if (c > 0) {
                uniHit++
                tCounts[ch] = c - 1
            }
        }
        val uniRecall = uniHit.toDouble() / min(q.length, t.length).toDouble()
        val uniDice = (2.0 * uniHit) / (q.length + t.length).toDouble()

        val biScore = if (q.length >= 2 && t.length >= 2) {
            val tBi = HashMap<String, Int>()
            for (i in 0 until t.length - 1) {
                val k = t.substring(i, i + 2)
                tBi[k] = (tBi[k] ?: 0) + 1
            }
            var biHit = 0
            for (i in 0 until q.length - 1) {
                val k = q.substring(i, i + 2)
                val c = tBi[k] ?: 0
                if (c > 0) {
                    biHit++
                    tBi[k] = c - 1
                }
            }
            val minBi = max(1, min(q.length - 1, t.length - 1))
            val biRec = biHit.toDouble() / minBi.toDouble()
            val biDice = (2.0 * biHit) / (q.length + t.length - 2).toDouble()
            0.65 * biRec + 0.35 * biDice
        } else uniRecall

        var maxRun = 0
        var prev = IntArray(t.length + 1)
        var cur = IntArray(t.length + 1)
        for (i in 1..q.length) {
            for (j in 1..t.length) {
                if (q[i - 1] == t[j - 1]) {
                    val v = prev[j - 1] + 1
                    cur[j] = v
                    if (v > maxRun) maxRun = v
                } else {
                    cur[j] = 0
                }
            }
            val tmp = prev; prev = cur; cur = tmp
        }
        val lcsBonus = if (maxRun >= 3) min(22.0, (maxRun - 2) * 5.5) else 0.0
        val base = (0.35 * (0.65 * uniRecall + 0.35 * uniDice) + 0.65 * biScore) * 100.0
        return min(100.0, base + lcsBonus)
    }

    private fun buildGrid(frames: List<PitchFrame>, duration: Double): PitchGrid {
        val n = max(1, ceil(duration / GRID_DT).toInt())
        val midi = DoubleArray(n)
        val voiced = BooleanArray(n)
        val counts = IntArray(n)
        for (fr in frames) {
            if (!fr.isVoiced || fr.midi <= 0 || fr.time < 0) continue
            val idx = (fr.time / GRID_DT).toInt()
            if (idx in 0 until n) {
                midi[idx] += fr.midi
                counts[idx]++
            }
        }
        for (i in 0 until n) {
            if (counts[i] > 0) {
                midi[i] /= counts[i].toDouble()
                voiced[i] = true
            }
        }
        return PitchGrid(midi, voiced)
    }

    private fun activeVoicedRange(grid: PitchGrid): IntRange? {
        val first = grid.voiced.indexOfFirst { it }
        val last = grid.voiced.indexOfLast { it }
        return if (first >= 0 && last >= first) first..last else null
    }

    private fun searchMelodyPeaks(
        clipGrid: PitchGrid,
        clipRange: IntRange,
        songGrid: PitchGrid,
        minOffsetSec: Double,
        maxOffsetSec: Double,
        maxPeaks: Int
    ): List<Triple<Double, Int, Double>> {
        val clipS = clipRange.first
        val clipE = clipRange.last
        val len = clipE - clipS + 1
        val nSong = songGrid.midi.size
        if (len < 6 || nSong < 6) return emptyList()

        var clipVoicedCount = 0
        for (i in clipS..clipE) if (clipGrid.voiced[i]) clipVoicedCount++
        if (clipVoicedCount < 6) return emptyList()

        val minSongStart = floor((minOffsetSec + clipS * GRID_DT) / GRID_DT).toInt()
        val maxSongStart = ceil((maxOffsetSec + clipS * GRID_DT) / GRID_DT).toInt()
        val step = 4
        val scored = ArrayList<Triple<Double, Int, Double>>()
        val diffs = ArrayList<Double>(clipVoicedCount)

        var songStart = minSongStart
        while (songStart <= maxSongStart) {
            diffs.clear()
            var bothV = 0
            var songV = 0
            var deltaHits = 0.0
            var deltaTotal = 0

            for (k in 0 until len) {
                val cIdx = clipS + k
                val sIdx = songStart + k
                if (sIdx !in 0 until nSong) continue
                val sv = songGrid.voiced[sIdx]
                val cv = clipGrid.voiced[cIdx]
                if (sv) songV++
                if (sv && cv) {
                    bothV++
                    diffs.add(clipGrid.midi[cIdx] - songGrid.midi[sIdx])
                    if (k >= 2 && clipGrid.voiced[cIdx - 2] && sIdx >= 2 && songGrid.voiced[sIdx - 2]) {
                        val cd = clipGrid.midi[cIdx] - clipGrid.midi[cIdx - 2]
                        val sd = songGrid.midi[sIdx] - songGrid.midi[sIdx - 2]
                        deltaHits += max(0.0, 1.0 - abs(cd - sd) / 2.2)
                        deltaTotal++
                    }
                }
            }

            if (bothV >= max(6, clipVoicedCount / 4)) {
                diffs.sort()
                val med = diffs[diffs.size / 2]
                val medInt = med.roundToInt().coerceIn(-12, 12)
                val shiftCandidates = ArrayList<Int>(4).apply {
                    add(0); add(12); add(-12)
                    if (!contains(medInt)) add(medInt)
                }
                var bestS = 0
                var bestPitchObj = -1.0
                for (s in shiftCandidates) {
                    val sd = s.toDouble()
                    var sumSim = 0.0
                    for (d in diffs) {
                        val ad = abs(d - sd)
                        sumSim += when {
                            ad <= 0.55 -> 1.0
                            ad <= 1.10 -> 0.72
                            ad <= 1.90 -> 0.30
                            else -> 0.0
                        }
                    }
                    val pitchSim = sumSim / diffs.size.toDouble()
                    val prior = when {
                        s == 0 -> 0.04
                        abs(s) == 12 -> 0.02
                        else -> 0.0
                    }
                    if (pitchSim + prior > bestPitchObj) {
                        bestPitchObj = pitchSim + prior
                        bestS = s
                    }
                }
                val priorSub = when {
                    bestS == 0 -> 0.04
                    abs(bestS) == 12 -> 0.02
                    else -> 0.0
                }
                val pitchScore = (bestPitchObj - priorSub).coerceIn(0.0, 1.0)
                val deltaScore = if (deltaTotal >= 4) deltaHits / deltaTotal.toDouble() else pitchScore
                val voicedF1 = (2.0 * bothV) / max(1, clipVoicedCount + songV).toDouble()
                val combined = (0.60 * pitchScore + 0.22 * deltaScore + 0.18 * voicedF1) * 100.0
                val offsetSec = (songStart - clipS) * GRID_DT
                scored.add(Triple(offsetSec, bestS, combined))
            }
            songStart += step
        }

        scored.sortByDescending { it.third }
        val minGapSec = max(6.0, len * GRID_DT * 0.45)
        val picked = ArrayList<Triple<Double, Int, Double>>()
        for (c in scored) {
            if (picked.all { abs(it.first - c.first) >= minGapSec }) {
                picked.add(c)
                if (picked.size >= maxPeaks) break
            }
        }
        return picked
    }

    private fun refineOffsetFine(
        clipFrames: List<PitchFrame>,
        songFrames: List<PitchFrame>,
        coarseOffset: Double,
        coarseKeyShift: Int,
        fallbackScore: Double
    ): Triple<Double, Int, Double> {
        val clipVoiced = clipFrames.filter { it.isVoiced && it.midi > 0 }
        if (clipVoiced.size < 8 || songFrames.isEmpty()) return Triple(coarseOffset, coarseKeyShift, fallbackScore)

        val stepSample = max(1, clipVoiced.size / 260)
        val sampledClip = ArrayList<PitchFrame>(min(260, clipVoiced.size))
        var idx = 0
        while (idx < clipVoiced.size) {
            sampledClip.add(clipVoiced[idx])
            idx += stepSample
        }

        val sortedSong = songFrames.sortedBy { it.time }
        fun lookupSong(t: Double): PitchFrame? {
            var lo = 0
            var hi = sortedSong.lastIndex
            while (lo < hi) {
                val mid = (lo + hi) ushr 1
                if (sortedSong[mid].time < t) lo = mid + 1 else hi = mid
            }
            val cand = sortedSong[lo]
            if (abs(cand.time - t) <= 0.035 && cand.isVoiced && cand.midi > 0) return cand
            if (lo > 0) {
                val prev = sortedSong[lo - 1]
                if (abs(prev.time - t) <= 0.035 && prev.isVoiced && prev.midi > 0) return prev
            }
            return null
        }

        var bestOffset = coarseOffset
        var bestScore = -1.0
        val shiftD = coarseKeyShift.toDouble()

        for (stepIdx in -22..22) {
            val candOff = coarseOffset + stepIdx * 0.02
            var sum = 0.0
            var hits = 0
            for (fr in sampledClip) {
                val sf = lookupSong(fr.time + candOff) ?: continue
                hits++
                val err = abs((fr.midi - shiftD) - sf.midi)
                sum += when {
                    err <= 0.45 -> 1.0
                    err <= 0.95 -> 0.75
                    err <= 1.75 -> 0.30
                    else -> 0.0
                }
            }
            if (hits < 4) continue
            val cov = hits.toDouble() / sampledClip.size.toDouble()
            val pitchSim = sum / hits.toDouble()
            val sc = (0.72 * pitchSim + 0.28 * cov) * 100.0
            if (sc > bestScore) {
                bestScore = sc
                bestOffset = candOff
            }
        }
        val finalMelody = if (bestScore > 0) max(fallbackScore * 0.85, min(99.0, bestScore)) else fallbackScore
        return Triple(round(bestOffset * 100.0) / 100.0, coarseKeyShift, round(finalMelody * 10.0) / 10.0)
    }

    private fun searchLyricPhraseWindows(
        query: String,
        phrases: List<VocalPhrase>,
        targetDuration: Double,
        maxResults: Int
    ): List<Triple<Int, Int, Double>> {
        if (phrases.isEmpty() || query.isEmpty()) return emptyList()
        val minDur = max(2.5, targetDuration * 0.55)
        val maxDur = max(6.0, targetDuration * 1.45 + 3.0)
        val results = ArrayList<Triple<Int, Int, Double>>()
        for (s in phrases.indices) {
            val sb = StringBuilder()
            var bestE = s
            var bestS = 0.0
            for (e in s until phrases.size) {
                val dur = phrases[e].endTime - phrases[s].startTime
                if (dur > maxDur && e > s) break
                sb.append(normalizeLyricText(phrases[e].lyric))
                if (dur >= minDur || e == phrases.lastIndex || sb.length >= query.length) {
                    val sim = computeLyricSimilarity(query, sb.toString())
                    if (sim > bestS) {
                        bestS = sim
                        bestE = e
                    }
                }
            }
            if (bestS >= 22.0) results.add(Triple(s, bestE, bestS))
        }
        results.sortByDescending { it.third }
        val picked = ArrayList<Triple<Int, Int, Double>>()
        for (r in results) {
            if (picked.all { abs(it.first - r.first) >= 3 }) {
                picked.add(r)
                if (picked.size >= maxResults) break
            }
        }
        return picked
    }

    private fun mapWindowToPhraseIndices(
        phrases: List<VocalPhrase>,
        startTime: Double,
        endTime: Double
    ): Pair<Int, Int> {
        if (phrases.isEmpty()) return 0 to 0
        val matched = ArrayList<Int>()
        for (idx in phrases.indices) {
            val p = phrases[idx]
            val overlap = min(endTime, p.endTime) - max(startTime, p.startTime)
            val pDur = max(0.2, p.endTime - p.startTime)
            if (overlap >= min(0.55, pDur * 0.35)) matched.add(idx)
        }
        if (matched.isNotEmpty()) return matched.first() to matched.last()
        val mid = 0.5 * (startTime + endTime)
        val nearest = phrases.indices.minByOrNull { abs(0.5 * (phrases[it].startTime + phrases[it].endTime) - mid) } ?: 0
        return nearest to nearest
    }

    private fun buildPreviewLyric(phrases: List<VocalPhrase>, startIdx: Int, endIdx: Int): String {
        if (phrases.isEmpty()) return ""
        val s = startIdx.coerceIn(0, phrases.lastIndex)
        val e = endIdx.coerceIn(s, phrases.lastIndex)
        val nonEmpty = phrases.subList(s, e + 1).map { it.lyric.trim() }.filter { it.isNotEmpty() }
        return if (nonEmpty.isEmpty()) "第 ${phrases[s].index + 1}–${phrases[e].index + 1} 乐句"
        else nonEmpty.take(2).joinToString(" / ")
    }

    private fun makeCandidate(
        phrases: List<VocalPhrase>,
        startIdx: Int,
        endIdx: Int,
        offsetSec: Double,
        keyShift: Int,
        melodyScore: Double,
        explicitLyric: Double?,
        recognizedLyrics: String?,
        useLyricFusion: Boolean,
        songDur: Double
    ): LiveSegmentCandidate {
        val sIdx = if (phrases.isEmpty()) 0 else startIdx.coerceIn(0, phrases.lastIndex)
        val eIdx = if (phrases.isEmpty()) 0 else endIdx.coerceIn(sIdx, phrases.lastIndex)
        val startT = if (phrases.isEmpty()) 0.0 else phrases[sIdx].startTime
        val endT = if (phrases.isEmpty()) songDur else phrases[eIdx].endTime
        val preview = buildPreviewLyric(phrases, sIdx, eIdx)

        val lyricSc = when {
            explicitLyric != null -> explicitLyric
            !recognizedLyrics.isNullOrEmpty() && phrases.isNotEmpty() -> {
                val rangeLyric = phrases.subList(sIdx, eIdx + 1).joinToString("") { it.lyric }
                computeLyricSimilarity(recognizedLyrics, rangeLyric)
            }
            else -> 0.0
        }

        val combined: Double
        val reason: String
        if (useLyricFusion) {
            combined = min(99.0, 0.55 * melodyScore + 0.45 * lyricSc)
            reason = when {
                lyricSc >= 25.0 && melodyScore >= 25.0 -> "歌词 + 旋律双重定位"
                lyricSc >= 38.0 -> "歌词匹配定位"
                else -> "旋律轮廓定位"
            }
        } else {
            combined = melodyScore
            reason = "旋律轮廓定位"
        }

        return LiveSegmentCandidate(
            id = "cand_${sIdx}_${eIdx}_${(offsetSec * 10).roundToInt()}",
            startPhraseIdx = sIdx,
            endPhraseIdx = eIdx,
            offsetSec = offsetSec,
            keyShiftSemitones = keyShift,
            melodyScore = round(melodyScore * 10.0) / 10.0,
            lyricScore = round(lyricSc * 10.0) / 10.0,
            combinedScore = round(combined * 10.0) / 10.0,
            startTime = startT,
            endTime = endT,
            previewLyric = preview,
            matchReason = reason
        )
    }
}
