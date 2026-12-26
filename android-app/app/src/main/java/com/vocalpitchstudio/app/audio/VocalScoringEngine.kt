package com.vocalpitchstudio.app.audio

import com.vocalpitchstudio.app.model.DimensionScores
import com.vocalpitchstudio.app.model.PhraseEvaluation
import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.PitchMath
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.TechniqueEvent
import com.vocalpitchstudio.app.model.VocalPhrase
import com.vocalpitchstudio.app.model.VocalReport
import java.util.UUID
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.round
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

data class ScoringConfig(
    val allowOctaveShift: Boolean = true,
    val keyTransposeSemitones: Double = 0.0,
    val maxLatencySearchMs: Double = 300.0,
    val transientIgnoreSec: Double = 0.08
)

/**
 * 魅 KTV 式多维唱功评分引擎（与 Python / iOS Swift 1:1 数学一致）。
 */
object VocalScoringEngine {

    fun centErrorToScore(absCents: Double): Double = when {
        absCents <= 20.0 -> 100.0
        absCents <= 45.0 -> 100.0 - (absCents - 20.0) * (4.0 / 25.0)
        absCents <= 90.0 -> 96.0 - (absCents - 45.0) * (16.0 / 45.0)
        absCents <= 150.0 -> 80.0 - (absCents - 90.0) * (25.0 / 60.0)
        absCents <= 220.0 -> 55.0 - (absCents - 150.0) * (35.0 / 70.0)
        absCents <= 270.0 -> 20.0 - (absCents - 220.0) * (15.0 / 50.0)
        else -> max(0.0, 5.0 - (absCents - 270.0) * 0.05)
    }

    fun scoreToGrade(total: Double): String = when {
        total >= 95.0 -> "SSS"
        total >= 90.0 -> "SS"
        total >= 85.0 -> "S"
        total >= 75.0 -> "A"
        total >= 65.0 -> "B"
        else -> "C"
    }

    fun phraseScoreToRating(score: Double, coverage: Double = 1.0): String = when {
        coverage < 0.16 -> "Miss"
        score >= 85.0 -> "Perfect"
        score >= 70.0 -> "Great"
        score >= 52.0 -> "Good"
        score >= 28.0 -> "OK"
        else -> "Miss"
    }

    /**
     * 全民K歌式实时单句结算：
     * - ±250ms 自动时间对齐（消除蓝牙/外放延迟和轻微抢拖拍导致的误判 Miss）
     * - 剔除起音/辅音最差 15% 瞬态帧 + 八度适配 + 音准/节奏/参与度综合判定
     */
    fun evaluateRealtimePhrase(
        phrase: VocalPhrase,
        userFrames: List<PitchFrame>,
        keyTranspose: Double = 0.0,
        allowOctaveShift: Boolean = true
    ): Pair<Double, String> {
        val searchStart = phrase.startTime - 0.30
        val searchEnd = phrase.endTime + 0.30
        val inRange = userFrames.filter { it.isVoiced && it.midi > 0 && it.time in searchStart..searchEnd }
        if (inRange.size < 3 || phrase.notes.isEmpty()) return 0.0 to "Miss"

        val totalNoteDur = max(0.20, phrase.notes.sumOf { max(0.05, it.endTime - it.startTime) })
        val shifts = doubleArrayOf(-0.25, -0.20, -0.15, -0.10, -0.05, 0.0, 0.05, 0.10, 0.15, 0.20, 0.25)

        var bestScore = 0.0
        var bestCoverage = 0.0

        for (dt in shifts) {
            val frameScores = ArrayList<Double>()
            val hitNotes = HashSet<Int>()
            for (fr in inRange) {
                val adjTime = fr.time - dt
                var matchedIdx = -1
                var bestDist = 0.11
                for (nIdx in phrase.notes.indices) {
                    val note = phrase.notes[nIdx]
                    if (adjTime in note.startTime..note.endTime) {
                        matchedIdx = nIdx
                        break
                    }
                    val edgeDist = if (adjTime < note.startTime) note.startTime - adjTime else adjTime - note.endTime
                    if (edgeDist < bestDist) {
                        bestDist = edgeDist
                        matchedIdx = nIdx
                    }
                }
                if (matchedIdx < 0) continue
                hitNotes.add(matchedIdx)
                val target = phrase.notes[matchedIdx].midiPitch + keyTranspose
                var diff = abs(fr.midi - target)
                if (allowOctaveShift) {
                    diff = min(diff, min(abs(fr.midi - 12 - target), abs(fr.midi + 12 - target)))
                }
                frameScores.add(centErrorToScore(diff * 100.0))
            }
            if (frameScores.isEmpty()) continue

            val sorted = frameScores.sortedDescending()
            val keepN = max(1, ceil(sorted.size * 0.85).toInt())
            val trimmedPitch = sorted.take(keepN).average()

            val expectedFrames = max(4.0, totalNoteDur / 0.012)
            val frameCov = min(1.0, frameScores.size / expectedFrames)
            val noteCov = hitNotes.size.toDouble() / phrase.notes.size
            val coverage = max(frameCov, noteCov * 0.85)

            val rhythmScore = max(58.0, 100.0 - abs(dt) * 145.0)
            val partScore = min(100.0, 55.0 + coverage * 45.0)
            val blended = 0.62 * trimmedPitch + 0.23 * rhythmScore + 0.15 * partScore
            val covFactor = if (coverage < 0.35) (coverage / 0.35).pow(0.65) else 1.0
            val cand = blended * covFactor
            if (cand > bestScore) {
                bestScore = cand
                bestCoverage = coverage
            }
        }

        val rounded = round1(bestScore)
        return rounded to phraseScoreToRating(rounded, bestCoverage)
    }

    fun evaluatePerformance(
        reference: ReferenceAnalysis,
        userFrames: List<PitchFrame>,
        config: ScoringConfig = ScoringConfig()
    ): VocalReport {
        val hop = if (reference.hopSeconds > 0) reference.hopSeconds else 0.01
        val duration = max(reference.duration, 0.5)
        val numSteps = max(1, (duration / hop).toInt())
        val times = DoubleArray(numSteps) { it * hop }

        val refS = sampleTrack(reference.frames, times)
        val usrRaw = sampleTrack(userFrames, times)

        val refMidi = DoubleArray(numSteps) { i ->
            if (refS.voiced[i]) refS.midi[i] + config.keyTransposeSemitones else 0.0
        }

        val (lagFrames, lagMs) = estimateGlobalLatency(
            refS.voiced, refS.rmsDb, usrRaw.voiced, usrRaw.rmsDb, hop, config.maxLatencySearchMs
        )
        val usrAligned = if (lagFrames != 0) {
            val shifted = DoubleArray(numSteps) { times[it] + lagFrames * hop }
            sampleTrack(userFrames, shifted)
        } else {
            usrRaw
        }

        val octaveShift = detectOctaveShift(
            refMidi, refS.voiced, usrAligned.midi, usrAligned.voiced, config.allowOctaveShift
        )
        val usrMidiEval = DoubleArray(numSteps) { i ->
            if (usrAligned.voiced[i]) usrAligned.midi[i] - octaveShift else 0.0
        }

        val phrases = reference.phrases.ifEmpty {
            listOf(VocalPhrase(0, 0.0, duration, "", emptyList()))
        }

        val phraseEvals = phrases.map { ph ->
            evaluateSinglePhrase(
                ph, times, refMidi, refS.voiced, usrMidiEval, usrAligned.voiced, usrAligned.rmsDb, config.transientIgnoreSec
            )
        }

        var refVoicedCount = 0
        var bothCount = 0
        for (i in 0 until numSteps) {
            if (refS.voiced[i]) {
                refVoicedCount++
                if (usrAligned.voiced[i]) bothCount++
            }
        }
        val completenessRatio = bothCount.toDouble() / max(1, refVoicedCount)
        val completenessScore = round1(min(100.0, (completenessRatio / 0.85) * 100.0))

        val weights = phraseEvals.map { max(0.2, it.endTime - it.startTime) }
        val wSum = weights.sum()
        val pitchDim = phraseEvals.indices.sumOf { phraseEvals[it].pitchScore * weights[it] } / wSum
        val rhythmDim = phraseEvals.indices.sumOf { phraseEvals[it].rhythmScore * weights[it] } / wSum
        val breathDim = phraseEvals.indices.sumOf { phraseEvals[it].stabilityScore * weights[it] } / wSum

        val rEnv = ArrayList<Double>()
        val uEnv = ArrayList<Double>()
        for (i in 0 until numSteps) {
            if (refS.voiced[i] && usrAligned.voiced[i]) {
                rEnv.add(refS.rmsDb[i])
                uEnv.add(usrAligned.rmsDb[i])
            }
        }
        val expressionDim = if (rEnv.size >= 20) {
            val corrScore = if (stdDev(rEnv) > 0.5 && stdDev(uEnv) > 0.5) {
                ((pearson(rEnv, uEnv) + 0.2) * 100.0).coerceIn(0.0, 100.0)
            } else {
                70.0
            }
            val sortedU = uEnv.sorted()
            val p95 = sortedU[min(sortedU.lastIndex, (sortedU.size * 0.95).toInt())]
            val p10 = sortedU[(sortedU.size * 0.10).toInt()]
            val dynScore = (50.0 + ((p95 - p10) / 16.0) * 50.0).coerceIn(30.0, 100.0)
            0.60 * corrScore + 0.40 * dynScore
        } else {
            0.0
        }

        val (techEventsMut, vibCount, glissCount) = detectVibratoAndGlissando(
            times, usrAligned.midi, usrAligned.voiced, hop
        )
        val voicedUserMidis = (0 until numSteps)
            .mapNotNull { if (usrAligned.voiced[it] && usrAligned.midi[it] > 0) usrAligned.midi[it] else null }
            .sorted()

        var lowestNote: String? = null
        var highestNote: String? = null
        var span = 0.0
        if (voicedUserMidis.size >= 10) {
            val lowM = voicedUserMidis[(voicedUserMidis.size * 0.02).toInt()]
            val highM = voicedUserMidis[min(voicedUserMidis.lastIndex, (voicedUserMidis.size * 0.98).toInt())]
            lowestNote = PitchMath.midiToNoteName(lowM)
            highestNote = PitchMath.midiToNoteName(highM)
            span = highM - lowM
            techEventsMut.add(
                TechniqueEvent(
                    kind = "high_note",
                    startTime = 0.0,
                    endTime = duration,
                    detail = "有效音域 $lowestNote - $highestNote（跨度 ${String.format("%.1f", span)} 半音）",
                    value = round(highM * 100.0) / 100.0
                )
            )
        }

        val techDim = if (completenessRatio < 0.15) {
            0.0
        } else {
            min(100.0, 62.0 + min(18.0, vibCount * 4.5) + min(10.0, glissCount * 3.5) + min(10.0, max(0.0, (span - 8.0) * 1.25)))
        }

        val dims = DimensionScores(
            pitch = round1(pitchDim),
            rhythm = round1(rhythmDim),
            breathStability = round1(breathDim),
            expression = round1(expressionDim),
            techniques = round1(techDim),
            completeness = completenessScore
        )

        var weighted = 0.35 * dims.pitch + 0.20 * dims.rhythm + 0.15 * dims.breathStability +
            0.10 * dims.expression + 0.10 * dims.techniques + 0.10 * dims.completeness
        if (completenessRatio < 0.30) weighted = min(weighted, completenessRatio * 180.0)
        val total = round1(weighted.coerceIn(0.0, 100.0))

        val tags = ArrayList<String>()
        if (dims.pitch >= 92) tags.add("行走的CD") else if (dims.pitch >= 82) tags.add("音准稳健派")
        if (dims.rhythm >= 90) tags.add("人体节拍器")
        if (vibCount >= 2) tags.add("颤音大师")
        if (glissCount >= 2) tags.add("丝滑转音")
        if (dims.breathStability >= 88) tags.add("丹田稳如松")
        if (dims.expression >= 85) tags.add("情感爆发力")
        if (octaveShift != 0) tags.add("跨八度适配")
        if (tags.isEmpty()) tags.add("潜力新声")

        val advice = ArrayList<String>()
        val active = phraseEvals.filter { it.coverage > 0.3 }
        val avgBias = if (active.isEmpty()) 0.0 else active.map { it.signedCentBias }.average()
        val avgOnset = if (active.isEmpty()) 0.0 else active.map { it.onsetOffsetMs }.average()
        if (dims.pitch < 80) {
            when {
                avgBias < -20 -> advice.add("整体音高略偏低（约 ${abs(avgBias).toInt()} 音分），建议发声位置靠前、抬高软腭。")
                avgBias > 20 -> advice.add("整体音高略偏高（约 ${abs(avgBias).toInt()} 音分），高音区注意放松喉位。")
                else -> advice.add("部分乐句音准波动较大，建议放慢语速逐句校准。")
            }
        }
        if (dims.rhythm < 80) {
            if (avgOnset < -70) advice.add("进唱普遍偏快（抢拍），建议听清伴奏重拍再开口。")
            else if (avgOnset > 70) advice.add("进唱略有拖拍，可在换气点提前半拍准备。")
        }
        if (dims.breathStability < 78) advice.add("长音尾段略有晃动，建议用练声仪加强长音稳音练习。")
        if (advice.isEmpty()) advice.add("整体唱功非常出色！可尝试关闭跨八度容错或升调 +1~2 半音挑战更高难度。")

        return VocalReport(
            id = UUID.randomUUID().toString(),
            songId = reference.songId,
            title = reference.title,
            totalScore = total,
            grade = scoreToGrade(total),
            dimensions = dims,
            estimatedLatencyMs = round1(lagMs),
            octaveShiftSemitones = octaveShift,
            lowestNote = lowestNote,
            highestNote = highestNote,
            vibratoCount = vibCount,
            glissandoCount = glissCount,
            personaTags = tags,
            summaryAdvice = advice,
            techniques = techEventsMut,
            phrases = phraseEvals,
            userFrames = userFrames
        )
    }

    private class SampledTrack(val midi: DoubleArray, val rmsDb: DoubleArray, val voiced: BooleanArray)

    private fun sampleTrack(frames: List<PitchFrame>, times: DoubleArray): SampledTrack {
        val n = times.size
        val outM = DoubleArray(n)
        val outDb = DoubleArray(n) { -90.0 }
        val outV = BooleanArray(n)
        if (frames.isEmpty()) return SampledTrack(outM, outDb, outV)

        val sorted = frames.sortedBy { it.time }
        var cursor = 0
        for (i in 0 until n) {
            val t = times[i]
            while (cursor + 1 < sorted.size && sorted[cursor + 1].time <= t) cursor++
            var best = cursor
            if (cursor + 1 < sorted.size && abs(sorted[cursor + 1].time - t) < abs(sorted[cursor].time - t)) {
                best = cursor + 1
            }
            val fr = sorted[best]
            if (abs(fr.time - t) <= 0.04) {
                outDb[i] = fr.rmsDb
                if (fr.isVoiced && fr.midi > 0) {
                    outV[i] = true
                    outM[i] = fr.midi
                }
            }
        }
        return SampledTrack(outM, outDb, outV)
    }

    private fun estimateGlobalLatency(
        refV: BooleanArray, refDb: DoubleArray,
        usrV: BooleanArray, usrDb: DoubleArray,
        hop: Double, maxLagMs: Double
    ): Pair<Int, Double> {
        val n = refV.size
        val maxLag = max(1, ((maxLagMs / 1000.0) / hop).roundToInt())
        val rEnv = DoubleArray(n) { if (refV[it]) ((refDb[it] + 60.0) / 60.0).coerceIn(0.0, 1.0) else 0.0 }
        val uEnv = DoubleArray(n) { if (usrV[it]) ((usrDb[it] + 60.0) / 60.0).coerceIn(0.0, 1.0) else 0.0 }

        var bestLag = 0
        var bestCorr = -1.0
        for (lag in -maxLag..maxLag) {
            val sr = if (lag >= 0) 0 else -lag
            val su = if (lag >= 0) lag else 0
            val len = n - abs(lag)
            if (len < 10) continue
            var dot = 0.0; var na = 0.0; var nb = 0.0
            for (k in 0 until len) {
                val a = rEnv[sr + k]; val b = uEnv[su + k]
                dot += a * b; na += a * a; nb += b * b
            }
            val corr = dot / (sqrt(na * nb) + 1e-9)
            if (corr > bestCorr) { bestCorr = corr; bestLag = lag }
        }
        return bestLag to (bestLag * hop * 1000.0)
    }

    private fun detectOctaveShift(
        refM: DoubleArray, refV: BooleanArray,
        usrM: DoubleArray, usrV: BooleanArray,
        allow: Boolean
    ): Int {
        if (!allow) return 0
        val pairs = ArrayList<Pair<Double, Double>>()
        for (i in refM.indices) {
            if (refV[i] && usrV[i] && refM[i] > 0 && usrM[i] > 0) pairs.add(refM[i] to usrM[i])
        }
        if (pairs.size < 15) return 0
        var bestShift = 0
        var bestErr = Double.POSITIVE_INFINITY
        for (shift in intArrayOf(0, -12, 12)) {
            val errs = pairs.map { abs((it.second - shift) - it.first) }.sorted()
            val med = errs[errs.size / 2]
            val pen = if (shift == 0) 0.0 else 0.35
            if (med + pen < bestErr) { bestErr = med + pen; bestShift = shift }
        }
        return bestShift
    }

    private fun evaluateSinglePhrase(
        phrase: VocalPhrase,
        times: DoubleArray,
        refM: DoubleArray,
        refV: BooleanArray,
        usrM: DoubleArray,
        usrV: BooleanArray,
        usrDb: DoubleArray,
        transientIgnoreSec: Double
    ): PhraseEvaluation {
        val indices = times.indices.filter { times[it] in phrase.startTime..phrase.endTime }
        val refCount = indices.count { refV[it] }
        if (refCount == 0) {
            return PhraseEvaluation(
                phrase.index, phrase.startTime, phrase.endTime, phrase.lyric,
                0.0, "Miss", 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, "本句无有效参考音高"
            )
        }
        val both = indices.filter { refV[it] && usrV[it] }
        val userAny = indices.count { usrV[it] }
        val rawOverlapCov = both.size.toDouble() / refCount
        val softVoicedCov = min(1.0, userAny.toDouble() / refCount)
        val coverage = max(rawOverlapCov, softVoicedCov * 0.78)
        val nonTrans = both.filter { times[it] >= phrase.startTime + transientIgnoreSec }
        val evalIdx = if (nonTrans.size >= 3) nonTrans else both

        val pitchScore: Double
        val meanCent: Double
        val signedBias: Double
        if (evalIdx.isNotEmpty()) {
            val signed = evalIdx.map { (usrM[it] - refM[it]) * 100.0 }
            val absC = signed.map { abs(it) }
            val sortedScores = absC.map { centErrorToScore(it) }.sortedDescending()
            val keepN = max(1, ceil(sortedScores.size * 0.88).toInt())
            pitchScore = sortedScores.take(keepN).average()
            meanCent = absC.average()
            signedBias = signed.average()
        } else {
            pitchScore = 0.0; meanCent = 200.0; signedBias = 0.0
        }

        val refOnset = times[indices.firstOrNull { refV[it] } ?: indices.first()]
        val uOnsetIdx = times.indices.firstOrNull {
            times[it] >= phrase.startTime - 0.35 && times[it] <= phrase.endTime + 0.2 && usrV[it]
        }
        val onsetMs: Double
        val rhythmScore: Double
        if (uOnsetIdx != null) {
            onsetMs = (times[uOnsetIdx] - refOnset) * 1000.0
            val am = abs(onsetMs)
            rhythmScore = when {
                am <= 60.0 -> 100.0
                am <= 220.0 -> 100.0 - (am - 60.0) * (65.0 / 160.0)
                else -> max(0.0, 35.0 - (am - 220.0) * 0.15)
            }
        } else {
            onsetMs = 0.0; rhythmScore = 0.0
        }

        val stabs = ArrayList<Double>()
        for (note in phrase.notes) {
            if (note.endTime - note.startTime < 0.30) continue
            val vals = indices
                .filter { times[it] >= note.startTime + 0.05 && times[it] <= note.endTime - 0.04 && usrV[it] }
                .map { usrM[it] }
            if (vals.size < 6) continue
            val drift = if (vals.size >= 7) {
                val trend = (2 until vals.size - 2).map { k ->
                    (vals[k - 2] + vals[k - 1] + vals[k] + vals[k + 1] + vals[k + 2]) / 5.0
                }
                stdDev(trend) * 100.0
            } else {
                stdDev(vals) * 100.0
            }
            stabs.add((100.0 - max(0.0, drift - 18.0) * (100.0 / 72.0)).coerceIn(0.0, 100.0))
        }
        val stabScore = when {
            stabs.isNotEmpty() -> stabs.average()
            coverage > 0.25 -> {
                val dbs = indices.filter { usrV[it] }.map { usrDb[it] }
                val s = if (dbs.size > 3) stdDev(dbs) else 12.0
                (100.0 - max(0.0, s - 4.0) * 5.0).coerceIn(40.0, 95.0)
            }
            else -> 0.0
        }

        val raw = 0.55 * pitchScore + 0.25 * rhythmScore + 0.20 * stabScore
        val covFactor = if (coverage < 0.48) min(1.0, (coverage / 0.48).pow(0.72)) else 1.0
        val finalScore = round1(raw * covFactor)

        val tips = ArrayList<String>()
        if (coverage < 0.25) {
            tips.add("漏唱较多")
        } else {
            when {
                meanCent <= 42 -> tips.add("音准精准")
                signedBias > 35 -> tips.add("音高偏高约 ${abs(signedBias).toInt()} 音分")
                signedBias < -35 -> tips.add("音高偏低约 ${abs(signedBias).toInt()} 音分")
                else -> tips.add("音高波动略大")
            }
            if (onsetMs < -95) tips.add("进唱抢拍 ${abs(onsetMs).toInt()}ms")
            else if (onsetMs > 95) tips.add("进唱拖拍 ${abs(onsetMs).toInt()}ms")
            if (stabScore < 68) tips.add("长音气息略晃")
        }

        return PhraseEvaluation(
            phrase.index, phrase.startTime, phrase.endTime, phrase.lyric,
            finalScore, phraseScoreToRating(finalScore, coverage),
            round1(pitchScore), round1(rhythmScore), round1(stabScore),
            round1(meanCent), round1(signedBias), round1(onsetMs),
            round(coverage * 1000.0) / 1000.0,
            if (tips.isEmpty()) "表现稳定" else tips.joinToString("，")
        )
    }

    private fun detectVibratoAndGlissando(
        times: DoubleArray, usrM: DoubleArray, usrV: BooleanArray, hop: Double
    ): Triple<MutableList<TechniqueEvent>, Int, Int> {
        val events = ArrayList<TechniqueEvent>()
        var vibCount = 0
        var glissCount = 0
        val fps = 1.0 / hop

        val segs = ArrayList<Pair<Int, Int>>()
        var start = -1
        for (i in times.indices) {
            if (usrV[i] && usrM[i] > 0) {
                if (start < 0) start = i
            } else if (start >= 0) {
                segs.add(start to i)
                start = -1
            }
        }
        if (start >= 0) segs.add(start to times.size)

        val minVib = max(12, (0.35 * fps).roundToInt())
        val glissN = max(6, (0.15 * fps).roundToInt())

        for ((s, e) in segs) {
            val len = e - s
            val seg = usrM.copyOfRange(s, e)

            if (len >= glissN + 8) {
                val delta = seg[glissN - 1] - seg[0]
                var mono = 0
                for (k in 1 until glissN) {
                    val d = seg[k] - seg[k - 1]
                    if ((delta > 0 && d >= -0.05) || (delta < 0 && d <= 0.05)) mono++
                }
                val ratio = mono.toDouble() / max(1, glissN - 1)
                val tailStd = stdDev(seg.slice(glissN until glissN + 8))
                if (abs(delta) in 1.4..7.0 && ratio >= 0.78 && tailStd <= 0.35) {
                    glissCount++
                    val dir = if (delta > 0) "上滑音" else "下滑音"
                    events.add(TechniqueEvent("glissando", times[s], times[s + glissN], "$dir ${String.format("%.1f", abs(delta))} 半音", round1(abs(delta))))
                }
            }

            if (len >= minVib) {
                val win = min(len, (0.75 * fps).roundToInt())
                val step = max(1, (0.25 * fps).roundToInt())
                var lastEnd = -1
                var off = 0
                while (off <= len - minVib) {
                    val wEnd = min(len, off + win)
                    val sub = seg.copyOfRange(off, wEnd)
                    if (sub.size >= minVib) {
                        val res = linearDetrendCents(sub)
                        val amp = sqrt(2.0) * stdDev(res.toList())
                        if (amp in 22.0..130.0) {
                            val (pf, br) = dominantVibratoFreq(res, hop)
                            if (pf in 4.4..7.6 && br >= 0.45) {
                                val absS = s + off
                                val absE = s + wEnd - 1
                                if (absS > lastEnd) {
                                    vibCount++
                                    lastEnd = absE
                                    events.add(TechniqueEvent("vibrato", times[absS], times[absE], "自然颤音 ${String.format("%.1f", pf)}Hz · 幅度 ±${amp.toInt()} 音分", round1(pf)))
                                }
                            }
                        }
                    }
                    off += step
                }
            }
        }
        return Triple(events, vibCount, glissCount)
    }

    private fun linearDetrendCents(values: DoubleArray): DoubleArray {
        val n = values.size.toDouble()
        val mx = (n - 1.0) * 0.5
        val my = values.average()
        var num = 0.0; var den = 0.0
        for (i in values.indices) {
            val dx = i - mx
            num += dx * (values[i] - my)
            den += dx * dx
        }
        val slope = if (den > 1e-12) num / den else 0.0
        val intercept = my - slope * mx
        return DoubleArray(values.size) { i -> (values[i] - (slope * i + intercept)) * 100.0 }
    }

    private fun dominantVibratoFreq(sig: DoubleArray, hop: Double): Pair<Double, Double> {
        val m = sig.size
        val wSig = DoubleArray(m) { i ->
            val w = 0.5 * (1.0 - cos(2.0 * PI * i / max(1, m - 1)))
            sig[i] * w
        }
        var totalP = 1e-9; var bandP = 0.0; var bestF = 0.0; var bestM = -1.0
        var f = 1.0
        while (f <= 14.0) {
            var re = 0.0; var im = 0.0
            val omega = 2.0 * PI * f * hop
            for (i in 0 until m) {
                val a = omega * i
                re += wSig[i] * cos(a)
                im -= wSig[i] * sin(a)
            }
            val p = re * re + im * im
            totalP += p
            if (f in 4.2..7.8) {
                bandP += p
                if (p > bestM) { bestM = p; bestF = f }
            }
            f += 0.25
        }
        return bestF to (bandP / totalP)
    }

    private fun stdDev(values: List<Double>): Double {
        if (values.size <= 1) return 0.0
        val mean = values.average()
        return sqrt(values.sumOf { (it - mean) * (it - mean) } / values.size)
    }

    private fun pearson(a: List<Double>, b: List<Double>): Double {
        val n = min(a.size, b.size)
        if (n <= 1) return 0.0
        val ma = a.take(n).average(); val mb = b.take(n).average()
        var num = 0.0; var da = 0.0; var db = 0.0
        for (i in 0 until n) {
            val xa = a[i] - ma; val xb = b[i] - mb
            num += xa * xb; da += xa * xa; db += xb * xb
        }
        return num / (sqrt(da * db) + 1e-12)
    }

    private fun round1(v: Double): Double = round(v * 10.0) / 10.0
}
