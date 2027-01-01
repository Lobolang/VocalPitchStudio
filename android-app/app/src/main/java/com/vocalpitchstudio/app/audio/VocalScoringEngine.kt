package com.vocalpitchstudio.app.audio

import com.vocalpitchstudio.app.model.DiagnosisItem
import com.vocalpitchstudio.app.model.DimensionScores
import com.vocalpitchstudio.app.model.PerformanceDiagnostics
import com.vocalpitchstudio.app.model.PhraseEvaluation
import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.PitchMath
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.RegisterPitchStat
import com.vocalpitchstudio.app.model.TechniqueEvent
import com.vocalpitchstudio.app.model.VocalPhrase
import com.vocalpitchstudio.app.model.VocalReport
import java.util.UUID
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.log10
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
    val maxLatencySearchMs: Double = 350.0,
    val transientIgnoreSec: Double = 0.08
)

/**
 * 多维唱功评分引擎（与 Python / iOS Swift 1:1 数学一致）。
 */
object VocalScoringEngine {

    // v2.4.3 校准后的精准音准评分映射（保留 ±18¢ 自然微颤容差，50¢=83.6、100¢=52，杜绝跑调虚高）
    fun centErrorToScore(absCents: Double): Double = when {
        absCents <= 18.0 -> 100.0
        absCents <= 35.0 -> 100.0 - (absCents - 18.0) * (8.0 / 17.0)
        absCents <= 60.0 -> 92.0 - (absCents - 35.0) * (14.0 / 25.0)
        absCents <= 100.0 -> 78.0 - (absCents - 60.0) * (26.0 / 40.0)
        absCents <= 160.0 -> 52.0 - (absCents - 100.0) * (32.0 / 60.0)
        absCents <= 240.0 -> 20.0 - (absCents - 160.0) * (16.0 / 80.0)
        else -> max(0.0, 4.0 - (absCents - 240.0) * 0.04)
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
            refS.voiced, refS.rmsDb, refMidi, usrRaw.voiced, usrRaw.rmsDb, usrRaw.midi, hop, config.maxLatencySearchMs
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

        val phraseEvals = phrases.mapIndexed { pIdx, ph ->
            val prevEnd = if (pIdx > 0) phrases[pIdx - 1].endTime else 0.0
            val nextStart = if (pIdx + 1 < phrases.size) phrases[pIdx + 1].startTime else duration
            evaluateSinglePhrase(
                ph, prevEnd, nextStart, times, hop, refMidi, refS.voiced, refS.rmsDb,
                usrMidiEval, usrAligned.voiced, usrAligned.rmsDb, config.transientIgnoreSec, config.allowOctaveShift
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
        var userDynRange = 0.0
        var refDynRange = 0.0
        val expressionDim = if (rEnv.size >= 20) {
            val sortedU = uEnv.sorted()
            val p95 = sortedU[min(sortedU.lastIndex, (sortedU.size * 0.95).toInt())]
            val p10 = sortedU[(sortedU.size * 0.10).toInt()]
            userDynRange = p95 - p10
            val sortedR = rEnv.sorted()
            val rp95 = sortedR[min(sortedR.lastIndex, (sortedR.size * 0.95).toInt())]
            val rp10 = sortedR[(sortedR.size * 0.10).toInt()]
            refDynRange = rp95 - rp10

            val rStdAll = stdDev(rEnv)
            val uStdAll = stdDev(uEnv)
            when {
                rStdAll <= 0.5 -> if (uStdAll <= 0.5) 78.0 else 82.0
                uStdAll <= 0.5 -> 22.0
                else -> {
                    val smoothWin = min(25, max(5, rEnv.size / 12))
                    val rMacro = movingAverage(rEnv, smoothWin)
                    val uMacro = movingAverage(uEnv, smoothWin)
                    var bestCorr = if (stdDev(rMacro) > 0.35 && stdDev(uMacro) > 0.35) pearson(rMacro, uMacro) else -1.0

                    val phRefMeans = ArrayList<Double>()
                    val phUsrMeans = ArrayList<Double>()
                    val intraPhraseSpreads = ArrayList<Double>()
                    val centeredR = ArrayList<Double>()
                    val centeredU = ArrayList<Double>()
                    for (ph in phrases) {
                        val s = max(0, kotlin.math.floor(ph.startTime / hop).toInt())
                        val e = min(numSteps - 1, ceil(ph.endTime / hop).toInt())
                        val prVals = ArrayList<Double>()
                        val puVals = ArrayList<Double>()
                        for (i in s..e) {
                            if (refS.voiced[i] && usrAligned.voiced[i]) {
                                prVals.add(refS.rmsDb[i]); puVals.add(usrAligned.rmsDb[i])
                            }
                        }
                        if (prVals.size >= 10) {
                            val rm = prVals.average()
                            val um = puVals.average()
                            phRefMeans.add(rm)
                            phUsrMeans.add(um)
                            if (puVals.size >= 15) {
                                val su = puVals.sorted()
                                val uSpread = su[min(su.lastIndex, (su.size * 0.85).toInt())] - su[(su.size * 0.15).toInt()]
                                intraPhraseSpreads.add(uSpread)
                                for (k in prVals.indices) {
                                    centeredR.add(prVals[k] - rm)
                                    centeredU.add(puVals[k] - um)
                                }
                            }
                        }
                    }
                    if (phRefMeans.size >= 4 && stdDev(phRefMeans) > 0.4 && stdDev(phUsrMeans) > 0.4) {
                        bestCorr = max(bestCorr, max(pearson(phRefMeans, phUsrMeans), spearman(phRefMeans, phUsrMeans)))
                    }
                    if (centeredR.size >= 25) {
                        val cWin = min(15, max(5, centeredR.size / 12))
                        val crSmooth = movingAverage(centeredR, cWin)
                        val cuSmooth = movingAverage(centeredU, cWin)
                        if (stdDev(crSmooth) > 0.35 && stdDev(cuSmooth) > 0.35) {
                            bestCorr = max(bestCorr, pearson(crSmooth, cuSmooth))
                        }
                    }
                    if (bestCorr < -0.99) bestCorr = 0.0

                    val targetDynSpan = min(14.0, max(7.5, refDynRange * 0.85))
                    val rawDynScore = min(100.0, 35.0 + (userDynRange / targetDynSpan) * 65.0)
                    val dynSpanScore = if (userDynRange > refDynRange * 1.9 + 6.5) min(rawDynScore, 92.0) else rawDynScore

                    val avgIntraSpread = if (intraPhraseSpreads.isEmpty()) 0.0 else intraPhraseSpreads.average()
                    val interPhraseSpan = if (phUsrMeans.size >= 2) ((phUsrMeans.maxOrNull() ?: 0.0) - (phUsrMeans.minOrNull() ?: 0.0)) else 0.0
                    val phrasingActivity = max(avgIntraSpread, interPhraseSpan)
                    val phrasingScore = (35.0 + min(1.0, phrasingActivity / 6.0) * 65.0).coerceIn(25.0, 100.0)

                    val compressedWeight = ((10.5 - refDynRange) / 3.5).coerceIn(0.0, 1.0)
                    val corrFloor = 28.0 + compressedWeight * 22.0
                    val corrNorm = ((bestCorr + 0.30) / 0.98).coerceIn(0.0, 1.0)
                    val contourScore = corrFloor + corrNorm * (100.0 - corrFloor)

                    0.30 * dynSpanScore + 0.25 * phrasingScore + 0.45 * contourScore
                }
            }
        } else {
            0.0
        }

        val (techEventsMut, vibCount, glissCount) = detectVibratoAndGlissando(
            times, usrAligned.midi, usrAligned.voiced, usrAligned.conf, phrases, hop
        )

        val inPhraseMask = BooleanArray(numSteps)
        for (ph in phrases) {
            val s = max(0, kotlin.math.floor((ph.startTime - 0.25) / hop).toInt())
            val e = min(numSteps - 1, ceil((ph.endTime + 0.25) / hop).toInt())
            for (i in s..e) inPhraseMask[i] = true
        }
        val cleanVocalMidis = ArrayList<Double>()
        var runStart = -1
        for (i in 0..numSteps) {
            val valid = i < numSteps && inPhraseMask[i] && usrAligned.voiced[i] && usrAligned.midi[i] > 0.0
            if (valid) {
                if (runStart < 0) runStart = i
            } else if (runStart >= 0) {
                if (i - runStart >= 6) {
                    for (k in runStart until i) {
                        if (refS.voiced[k] && refMidi[k] > 0.0 && abs(usrMidiEval[k] - refMidi[k]) > 8.5) continue
                        cleanVocalMidis.add(usrAligned.midi[k])
                    }
                }
                runStart = -1
            }
        }
        val voicedUserMidis = if (cleanVocalMidis.size >= 10) {
            cleanVocalMidis.sorted()
        } else {
            (0 until numSteps)
                .mapNotNull { if (usrAligned.voiced[it] && usrAligned.midi[it] > 0) usrAligned.midi[it] else null }
                .sorted()
        }

        var lowestNote: String? = null
        var highestNote: String? = null
        var span = 0.0
        if (voicedUserMidis.size >= 10) {
            val lowM = voicedUserMidis[(voicedUserMidis.size * 0.03).toInt()]
            val highM = voicedUserMidis[min(voicedUserMidis.lastIndex, (voicedUserMidis.size * 0.97).toInt())]
            lowestNote = PitchMath.midiToNoteName(lowM)
            highestNote = PitchMath.midiToNoteName(highM)
            span = max(0.0, highM - lowM)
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

        val refVoicedMidis = (0 until numSteps)
            .mapNotNull { if (refS.voiced[it] && refMidi[it] > 0.0) refMidi[it] else null }
            .sorted()
        val refSpanSemitones = if (refVoicedMidis.size >= 10) {
            max(0.0, refVoicedMidis[min(refVoicedMidis.lastIndex, (refVoicedMidis.size * 0.97).toInt())] - refVoicedMidis[(refVoicedMidis.size * 0.03).toInt()])
        } else 12.0

        val techDim = if (completenessRatio < 0.15) {
            0.0
        } else {
            val rangeBaseline = min(8.0, max(5.0, refSpanSemitones * 0.65))
            min(100.0, 62.0 + min(18.0, vibCount * 4.5) + min(10.0, glissCount * 3.5) + min(10.0, max(0.0, (span - rangeBaseline) * 1.25)))
        }

        // 吐字 Articulation（字头起音清晰度 40% + 2–6kHz 对数校准咬字明亮度 35% + 短音/句尾防吞字率 25%）
        val artResult = evaluateArticulation(
            phrases, times, refS.rmsDb, refS.voiced, refS.clarity,
            usrAligned.rmsDb, usrAligned.voiced, usrAligned.clarity, usrAligned.conf, completenessRatio
        )

        val dims = DimensionScores(
            pitch = round1(pitchDim),
            rhythm = round1(rhythmDim),
            breathStability = round1(breathDim),
            expression = round1(expressionDim),
            techniques = round1(techDim),
            completeness = completenessScore,
            articulation = round1(artResult.score)
        )

        // 1000 分制综合总分：严格等于六维实得分直加（音准/300 + 节奏/200 + 感情/150 + 气息/150 + 吐字/100 + 技巧/100）
        var totalPts1000 = dims.totalPoints1000Raw.toDouble()
        if (completenessRatio < 0.30) totalPts1000 = min(totalPts1000, completenessRatio * 1800.0)
        val total = round1(totalPts1000.coerceIn(0.0, 1000.0) / 10.0)

        val tags = ArrayList<String>()
        if (dims.pitch >= 92) tags.add("行走的CD") else if (dims.pitch >= 82) tags.add("音准稳健派")
        if (dims.rhythm >= 90) tags.add("人体节拍器")
        if (dims.articulation >= 86) tags.add("咬字清晰")
        if (vibCount >= 2) tags.add("颤音大师")
        if (glissCount >= 2) tags.add("丝滑转音")
        if (dims.breathStability >= 88) tags.add("丹田稳如松")
        if (dims.expression >= 85) tags.add("情感爆发力")
        if (octaveShift != 0) tags.add("跨八度适配")
        if (tags.isEmpty()) tags.add("潜力新声")

        val diagnostics = buildPerformanceDiagnostics(
            phrases = phrases,
            phraseEvals = phraseEvals,
            times = times,
            refMidi = refMidi,
            refVoiced = refS.voiced,
            userMidi = usrMidiEval,
            userVoiced = usrAligned.voiced,
            dims = dims,
            userDynRange = userDynRange,
            refDynRange = refDynRange,
            vibratoCount = vibCount,
            glissandoCount = glissCount,
            spanSemitones = span,
            artResult = artResult,
            allowOctaveShift = config.allowOctaveShift
        )

        val advice = diagnostics.items.map { item ->
            if (!item.actionTip.isNullOrBlank()) "【${item.badge}】${item.body} 练法：${item.actionTip}"
            else "【${item.badge}】${item.body}"
        }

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
            userFrames = userFrames,
            diagnostics = diagnostics
        )
    }

    private data class ArticulationMetrics(
        val score: Double,
        val brightness: Double,
        val swallowedCount: Int,
        val swallowRatio: Double,
        val worstSwallowPhraseIndex: Int?,
        val summary: String
    )

    private fun evaluateArticulation(
        phrases: List<VocalPhrase>,
        times: DoubleArray,
        refDb: DoubleArray,
        refVoiced: BooleanArray,
        refClarity: DoubleArray,
        userDb: DoubleArray,
        userVoiced: BooleanArray,
        userClarity: DoubleArray,
        userConf: DoubleArray,
        completenessRatio: Double
    ): ArticulationMetrics {
        if (completenessRatio < 0.15 || times.isEmpty()) {
            return ArticulationMetrics(0.0, 0.0, 0, 0.0, null, "发声片段过少")
        }

        // 1. 字头起音与音节分离度（40%，兼容抒情连音唱法）
        val onsetContrasts = ArrayList<Double>()
        for (ph in phrases) {
            for (note in ph.notes) {
                val t0 = note.startTime
                var preMin = 0.0
                var hasPre = false
                var attackPeak = -90.0
                var hasAttack = false
                for (i in times.indices) {
                    val t = times[i]
                    if (t >= t0 - 0.07 && t < t0 + 0.01) {
                        if (!hasPre || userDb[i] < preMin) { preMin = userDb[i]; hasPre = true }
                    } else if (t >= t0 - 0.01 && t <= t0 + 0.14 && userVoiced[i]) {
                        if (!hasAttack || userDb[i] > attackPeak) { attackPeak = userDb[i]; hasAttack = true }
                    }
                }
                if (hasAttack) {
                    val contrast = if (hasPre) max(0.0, attackPeak - preMin) else 4.5
                    onsetContrasts.add(min(22.0, contrast))
                }
            }
        }
        val localMods = ArrayList<Double>()
        val refMods = ArrayList<Double>()
        if (times.size >= 7) {
            for (i in 2 until times.size - 2) {
                if (userVoiced[i] && refVoiced[i]) {
                    val uAvg = (userDb[i - 2] + userDb[i - 1] + userDb[i] + userDb[i + 1] + userDb[i + 2]) / 5.0
                    val rAvg = (refDb[i - 2] + refDb[i - 1] + refDb[i] + refDb[i + 1] + refDb[i + 2]) / 5.0
                    localMods.add(abs(userDb[i] - uAvg))
                    refMods.add(abs(refDb[i] - rAvg))
                }
            }
        }
        val onsetScore = when {
            onsetContrasts.isNotEmpty() -> (56.0 + (onsetContrasts.average() / 8.5) * 44.0).coerceIn(48.0, 100.0)
            localMods.isNotEmpty() -> {
                val uM = localMods.average()
                val rM = max(0.3, refMods.average())
                (58.0 + min(1.0, uM / rM) * 40.0).coerceIn(50.0, 98.0)
            }
            else -> 76.0
        }

        // 2. 2–6kHz 咬字频带明亮度（35%，v2.4.3 对数分贝标定 + 原唱相对标定，修复近麦男声被线性尺度误压到 9% 的问题）
        val spectralVals = times.indices
            .mapNotNull { if (userVoiced[it] && userClarity[it] > 0.001) userClarity[it] else null }
            .sorted()
        val clarityBandScore: Double
        val brightnessMetric: Double
        if (spectralVals.size >= 8) {
            val p75 = spectralVals[min(spectralVals.lastIndex, (spectralVals.size * 0.75).toInt())]
            val userBandDb = 20.0 * log10(max(1e-4, p75 / 1.85))
            val absBright = (((userBandDb + 38.0) / 26.0) * 100.0).coerceIn(5.0, 100.0)
            val refSpectral = times.indices
                .mapNotNull { if (refVoiced[it] && refClarity[it] > 0.001) refClarity[it] else null }
                .sorted()
            brightnessMetric = if (refSpectral.size >= 8) {
                val refP75 = refSpectral[min(refSpectral.lastIndex, (refSpectral.size * 0.75).toInt())]
                val refBandDb = 20.0 * log10(max(1e-4, refP75 / 1.85))
                val relBright = (75.0 + (userBandDb - refBandDb) * 2.4).coerceIn(20.0, 100.0)
                round1(0.55 * absBright + 0.45 * relBright)
            } else {
                round1(absBright)
            }
            clarityBandScore = (35.0 + brightnessMetric * 0.65).coerceIn(35.0, 100.0)
        } else {
            val confVals = times.indices.mapNotNull { if (userVoiced[it]) userConf[it] else null }
            val avgConf = if (confVals.isEmpty()) 0.75 else confVals.average()
            brightnessMetric = round1((avgConf * 92.0).coerceIn(0.0, 100.0))
            clarityBandScore = (55.0 + avgConf * 40.0).coerceIn(55.0, 96.0)
        }

        // 3. 快词短音与句尾防吞字率（25%）
        var targetCheckCount = 0
        var clearHitCount = 0
        var swallowedTotal = 0
        var worstSwallowPhrase: Int? = null
        var worstSwallowInPhrase = 0

        for (ph in phrases) {
            var phSwallowed = 0
            for (nIdx in ph.notes.indices) {
                val note = ph.notes[nIdx]
                val dur = note.endTime - note.startTime
                val isEnding = (nIdx == ph.notes.lastIndex) && dur >= 0.12
                val isShortSyllable = dur in 0.14..0.36
                if (!isShortSyllable && !isEnding) continue
                targetCheckCount++
                var totalFrames = 0
                var activeFrames = 0
                for (i in times.indices) {
                    if (times[i] in (note.startTime - 0.08)..(note.endTime + 0.08)) {
                        totalFrames++
                        if (userVoiced[i] || userDb[i] >= -44.0) activeFrames++
                    }
                }
                val cov = activeFrames.toDouble() / max(1, totalFrames)
                if (cov >= 0.32) {
                    clearHitCount++
                } else {
                    swallowedTotal++
                    phSwallowed++
                }
            }
            if (phSwallowed > worstSwallowInPhrase) {
                worstSwallowInPhrase = phSwallowed
                worstSwallowPhrase = ph.index
            }
        }
        val swallowRatio = if (targetCheckCount > 0) swallowedTotal.toDouble() / targetCheckCount else 0.0
        val antiSwallowScore = if (targetCheckCount > 0) {
            min(100.0, ((clearHitCount.toDouble() / targetCheckCount) / 0.85) * 100.0)
        } else {
            min(100.0, (completenessRatio / 0.85) * 100.0)
        }

        val totalArt = (0.40 * onsetScore + 0.35 * clarityBandScore + 0.25 * antiSwallowScore).coerceIn(0.0, 100.0)
        val summary = when {
            swallowedTotal >= 6 && swallowRatio >= 0.14 -> "检出 $swallowedTotal 处快词/句尾轻微吞字"
            brightnessMetric < 42.0 -> "2–6kHz 咬字明亮度偏暗，略闷在喉咙"
            totalArt >= 85.0 -> "字头干脆利落，咬字归韵清晰"
            else -> "吐字整体自然，连音处可再收紧字头"
        }
        return ArticulationMetrics(totalArt, brightnessMetric, swallowedTotal, swallowRatio, worstSwallowPhrase, summary)
    }

    private fun buildPerformanceDiagnostics(
        phrases: List<VocalPhrase>,
        phraseEvals: List<PhraseEvaluation>,
        times: DoubleArray,
        refMidi: DoubleArray,
        refVoiced: BooleanArray,
        userMidi: DoubleArray,
        userVoiced: BooleanArray,
        dims: DimensionScores,
        userDynRange: Double,
        refDynRange: Double,
        vibratoCount: Int,
        glissandoCount: Int,
        spanSemitones: Double,
        artResult: ArticulationMetrics,
        allowOctaveShift: Boolean
    ): PerformanceDiagnostics {
        // 1. 分音区实测音准统计（开启八度适配时折叠精确 ±12 半音八度帧，并用 p02/p98 展示真实音区上下界）
        val rawPaired = ArrayList<Triple<Double, Double, Double>>()
        for (i in times.indices) {
            if (refVoiced[i] && userVoiced[i] && refMidi[i] > 0 && userMidi[i] > 0) {
                val sc = octaveAwareDiffSemitones(userMidi[i] - refMidi[i], allowOctaveShift) * 100.0
                rawPaired.add(Triple(refMidi[i], sc, abs(sc)))
            }
        }
        val overallMedAbs = if (rawPaired.isEmpty()) 0.0 else rawPaired.map { it.third }.sorted()[rawPaired.size / 2]
        val paired = if (overallMedAbs < 220.0) rawPaired.filter { it.third <= 450.0 } else rawPaired

        val registers = ArrayList<RegisterPitchStat>()
        if (paired.size >= 12) {
            val sortedRef = paired.map { it.first }.sorted()
            val loM = sortedRef[(sortedRef.size * 0.05).toInt()]
            val hiM = sortedRef[min(sortedRef.lastIndex, (sortedRef.size * 0.95).toInt())]
            val range = max(3.0, hiM - loM)
            val cut1 = loM + range / 3.0
            val cut2 = loM + 2.0 * range / 3.0
            val buckets = listOf(
                Triple("低音区", loM, cut1),
                Triple("中音区", cut1, cut2),
                Triple("高音/换声区", cut2, hiM + 0.01)
            )
            buckets.forEachIndexed { idx, (label, bLo, bHi) ->
                val sub = paired.filter { if (idx == 2) (it.first >= bLo && it.first <= hiM + 2.5) else (it.first >= bLo && it.first < bHi) }
                if (sub.isNotEmpty()) {
                    val bias = trimmedMean(sub.map { it.second }, 0.12)
                    val absErr = trimmedMean(sub.map { it.third }, 0.12)
                    val sortedB = sub.map { it.first }.sorted()
                    val minN = PitchMath.midiToNoteName(sortedB[(sortedB.size * 0.02).toInt()])
                    val maxN = PitchMath.midiToNoteName(sortedB[min(sortedB.lastIndex, (sortedB.size * 0.98).toInt())])
                    val noteRange = if (minN == maxN) minN else "$minN–$maxN"
                    registers.add(RegisterPitchStat(label, noteRange, round1(bias), round1(absErr), sub.size))
                }
            }
        }

        // 2. 节奏分布统计（±85ms 内判准拍）
        val activePhrases = phraseEvals.filter { it.coverage >= 0.25 }
        var onBeat = 0; var early = 0; var late = 0
        for (p in activePhrases) {
            when {
                p.onsetOffsetMs < -85.0 -> early++
                p.onsetOffsetMs > 85.0 -> late++
                else -> onBeat++
            }
        }
        val worstRhythm = activePhrases.maxByOrNull { abs(it.onsetOffsetMs) }
        val worstRhythmDetail = if (worstRhythm != null && abs(worstRhythm.onsetOffsetMs) > 85.0) {
            val dir = if (worstRhythm.onsetOffsetMs < 0) "抢拍" else "拖拍"
            "第 ${worstRhythm.phraseIndex + 1} 句$dir ${String.format("%+.0fms", worstRhythm.onsetOffsetMs)}"
        } else {
            if (activePhrases.isEmpty()) "等待完整跟唱" else "各句进拍误差均在 ±85ms 内"
        }

        // 3. 长音尾段趋势检测（剔除倍频毛刺）
        val tailDrops = ArrayList<Double>()
        var worstTailPhrase: PhraseEvaluation? = null
        var worstTailDrop = 0.0
        for (ph in phrases) {
            val phDrops = ArrayList<Double>()
            for (note in ph.notes) {
                if (note.endTime - note.startTime < 0.35) continue
                val rawVals = times.indices
                    .filter { times[it] in (note.startTime + 0.04)..(note.endTime - 0.02) && userVoiced[it] && userMidi[it] > 0 }
                    .map { userMidi[it] }
                if (rawVals.size < 8) continue
                val noteMed = rawVals.sorted()[rawVals.size / 2]
                val vals = rawVals.filter { abs(it - noteMed) <= 3.5 }
                if (vals.size < 8) continue
                val headEnd = max(2, (vals.size * 0.45).toInt())
                val tailStart = min(vals.size - 2, (vals.size * 0.65).toInt())
                val headAvg = vals.subList(0, headEnd).average()
                val tailAvg = vals.subList(tailStart, vals.size).average()
                val deltaCents = (tailAvg - headAvg) * 100.0
                tailDrops.add(deltaCents)
                phDrops.add(deltaCents)
            }
            if (phDrops.isNotEmpty()) {
                val avgPh = phDrops.average()
                if (avgPh < worstTailDrop) {
                    worstTailDrop = avgPh
                    worstTailPhrase = phraseEvals.firstOrNull { it.phraseIndex == ph.index }
                }
            }
        }
        val avgTailDrop = if (tailDrops.isEmpty()) 0.0 else round1(tailDrops.average())
        val tailSummary = when {
            avgTailDrop < -18.0 -> worstTailPhrase?.let {
                "尾音平均下落 ${abs(avgTailDrop).toInt()}¢（第 ${it.phraseIndex + 1} 句最明显）"
            } ?: "长音尾段平均下落 ${abs(avgTailDrop).toInt()}¢，注意尾音撑住气息"
            avgTailDrop > 22.0 -> "长音尾段略向上顶高 +${avgTailDrop.toInt()}¢"
            tailDrops.isEmpty() -> "本曲以短音为主，气息连贯"
            else -> "长音尾段稳健（漂移仅 ${String.format("%+.0f¢", avgTailDrop)}）"
        }

        val meanAbsCent = if (activePhrases.isEmpty()) 0.0 else round1(activePhrases.map { it.meanCentError }.average())
        val meanOnset = if (activePhrases.isEmpty()) 0.0 else round1(activePhrases.map { it.onsetOffsetMs }.average())

        // 4. 构建专属诊断卡片
        val items = ArrayList<DiagnosisItem>()
        fun phraseLabel(p: PhraseEvaluation): String {
            val tr = p.lyric.trim()
            if (tr.isEmpty()) return "第 ${p.phraseIndex + 1} 句"
            return "第 ${p.phraseIndex + 1} 句「${if (tr.length > 16) tr.take(16) + "…" else tr}」"
        }
        fun shortLyricOnly(p: PhraseEvaluation): String {
            val tr = p.lyric.trim()
            if (tr.isEmpty()) return "第 ${p.phraseIndex + 1} 句"
            return "「${if (tr.length > 16) tr.take(16) + "…" else tr}」"
        }
        fun fmtJump(sec: Double, suffix: String): String {
            val s = sec.toInt().coerceAtLeast(0)
            return "${s / 60}:${String.format("%02d", s % 60)} $suffix"
        }

        val worstReg = registers.maxByOrNull { abs(it.signedCentBias) }
        if (worstReg != null && abs(worstReg.signedCentBias) >= 24.0) {
            val isFlat = worstReg.signedCentBias < 0
            val isHigh = worstReg.label.contains("高音")
            val jumpP = phraseEvals.filter { it.coverage >= 0.25 }.maxByOrNull { abs(it.signedCentBias) }
            val jt = jumpP?.startTime ?: 0.0
            val otherRegs = registers.filter { it.label != worstReg.label }
            val otherAvg = if (otherRegs.isEmpty()) 0 else otherRegs.map { abs(it.signedCentBias) }.average().toInt()
            val badge = if (isHigh) (if (isFlat) "高音换声区偏低" else "高音区偏高挤卡") else "${worstReg.label}${if (isFlat) "略偏低" else "略偏高"}"
            val body = "你在 ${worstReg.noteRange} ${worstReg.label}平均${if (isFlat) "偏低" else "偏高"} ${abs(worstReg.signedCentBias).toInt()}¢（其余音区仅偏 ${otherAvg}¢），${
                when {
                    isHigh && isFlat -> "换声区气息支撑不足导致音高没顶到位。"
                    isHigh -> "顶高音时喉位略微上抬导致偏紧。"
                    else -> "该音区音高落点还不够扎实。"
                }
            }"
            val tip = when {
                isHigh && isFlat -> "KTV 调音台可先降 -1 或 -2 半音找轻松高位置，再升回原调巩固。"
                isHigh -> "高音前先打开口腔与软腭，放松下巴避免硬挤。"
                else -> "点击右侧合听对比原唱，重点校准该音区起始音。"
            }
            items.add(DiagnosisItem(badge, if (abs(worstReg.signedCentBias) >= 38) "warn" else "amber", body, tip, jt, fmtJump(jt, "合听校准")))
        }

        val weak = phraseEvals.filter { it.coverage >= 0.20 && it.score < 86.0 }.minByOrNull { it.score }
        if (weak != null) {
            val summaryPart = when {
                weak.feedback.isNotBlank() && weak.feedback != "表现稳定" -> weak.feedback
                abs(weak.signedCentBias) >= 30 -> "实测音高${if (weak.signedCentBias < 0) "偏低" else "偏高"} ${abs(weak.signedCentBias).toInt()}¢"
                abs(weak.onsetOffsetMs) >= 110 -> "进唱${if (weak.onsetOffsetMs < 0) "抢拍" else "拖拍"} ${abs(weak.onsetOffsetMs).toInt()}ms"
                weak.stabilityScore < 72 -> "长音稳音仅 ${weak.stabilityScore.toInt()} 分，后半段气息发晃"
                else -> "综合音准波动约 ${weak.meanCentError.toInt()}¢"
            }
            items.add(
                DiagnosisItem(
                    badge = "最弱乐句定位 · 第 ${weak.phraseIndex + 1} 句",
                    severity = if (weak.score < 68) "warn" else "amber",
                    body = "${shortLyricOnly(weak)} 仅得 ${weak.score.roundToInt()} 分：$summaryPart。",
                    actionTip = "点右侧按钮切到「我+原唱合听」反复对照这句的落音。",
                    jumpTime = weak.startTime,
                    jumpLabel = fmtJump(weak.startTime, "合听这句")
                )
            )
        }

        if (worstRhythm != null && (early >= 3 || late >= 3 || abs(worstRhythm.onsetOffsetMs) >= 140)) {
            val domEarly = early >= late
            val cnt = if (domEarly) early else late
            items.add(
                DiagnosisItem(
                    badge = if (domEarly) "节奏偏快抢拍（$cnt 句）" else "进唱微拖拍（$cnt 句）",
                    severity = "amber",
                    body = "共 ${activePhrases.size} 句中准拍 $onBeat 句、抢拍 $early 句、拖拍 $late 句；${phraseLabel(worstRhythm)} 偏移最明显（${String.format("%+.0fms", worstRhythm.onsetOffsetMs)}）。",
                    actionTip = if (domEarly) "听清伴奏鼓点重拍再开口，开「我+原唱合听」对齐字头重叠瞬间。" else "前一句收尾提前半拍吸气，给下一句字头留出准备时间。",
                    jumpTime = worstRhythm.startTime,
                    jumpLabel = fmtJump(worstRhythm.startTime, "听进拍")
                )
            )
        }

        if (avgTailDrop < -18.0 && worstTailPhrase != null) {
            items.add(
                DiagnosisItem(
                    badge = "长音尾段泄气掉高",
                    severity = "warn",
                    body = "本场长音尾段平均下落 ${abs(avgTailDrop).toInt()}¢，${phraseLabel(worstTailPhrase)} 尾音掉高最明显。",
                    actionTip = "拖长音时保持小腹微绷，音收干净前不要提前松气。",
                    jumpTime = worstTailPhrase.startTime,
                    jumpLabel = fmtJump(worstTailPhrase.startTime, "听尾音")
                )
            )
        }

        if (dims.effectiveArticulation < 78.0 || (artResult.swallowedCount >= 6 && artResult.swallowRatio >= 0.14)) {
            val swPh = artResult.worstSwallowPhraseIndex?.let { idx -> phraseEvals.firstOrNull { it.phraseIndex == idx } }
            val jt = swPh?.startTime ?: activePhrases.firstOrNull()?.startTime ?: 0.0
            val body = if (artResult.swallowedCount >= 6 && artResult.swallowRatio >= 0.14 && swPh != null) {
                "全曲检出 ${artResult.swallowedCount} 处快词/句尾轻微吞字（${phraseLabel(swPh)} 最明显），咬字明亮度 ${artResult.brightness.toInt()}%。"
            } else {
                "2–6kHz 咬字明亮度 ${artResult.brightness.toInt()}%（${artResult.summary}），吐字得分 ${dims.effectiveArticulation.roundToInt()} 分。"
            }
            items.add(
                DiagnosisItem(
                    badge = if (artResult.swallowedCount >= 6 && artResult.swallowRatio >= 0.14) "快词/句尾轻微吞字" else "吐字明亮度待提升",
                    severity = "info",
                    body = body,
                    actionTip = "开口位置往前放，把快词字头按节奏念清再带旋律唱。",
                    jumpTime = jt,
                    jumpLabel = fmtJump(jt, "听吐字")
                )
            )
        } else if (activePhrases.isNotEmpty() && (dims.expression < 72.0 || (userDynRange > 0 && refDynRange > 4.0 && userDynRange < max(7.5, refDynRange * 0.58)))) {
            val midPh = activePhrases[activePhrases.size / 2]
            val exprBody = if (userDynRange < max(7.5, refDynRange * 0.58)) {
                "整曲音量动态跨度仅 ${String.format("%.1f", userDynRange)} dB（原唱为 ${String.format("%.1f", refDynRange)} dB），主歌与副歌强弱对比还不够拉开。"
            } else {
                "本场感情表现 ${dims.expression.roundToInt()} 分（强弱跨度 ${String.format("%.1f", userDynRange)} dB），强弱推进落点与原唱起伏略有错位。"
            }
            items.add(
                DiagnosisItem(
                    badge = "情感强弱层次可加强",
                    severity = "info",
                    body = exprBody,
                    actionTip = "主歌收气轻唱、句尾轻放、副歌首字加重气量形成反差，感情分能直接拉高。",
                    jumpTime = midPh.startTime,
                    jumpLabel = fmtJump(midPh.startTime, "对比原唱")
                )
            )
        }

        val best = phraseEvals.filter { it.coverage >= 0.25 }.maxByOrNull { it.score }
        if (best != null) {
            val techParts = ArrayList<String>()
            if (vibratoCount > 0) techParts.add("$vibratoCount 次自然颤音")
            if (glissandoCount > 0) techParts.add("$glissandoCount 次丝滑滑音")
            if (spanSemitones >= 10) techParts.add("音域跨度 ${String.format("%.1f", spanSemitones)} 半音")
            val techSuffix = if (techParts.isEmpty()) "气息与吐字衔接顺滑" else "全曲检出 ${techParts.joinToString(" + ")}"
            items.add(
                DiagnosisItem(
                    badge = "本场高光亮点",
                    severity = "good",
                    body = "${phraseLabel(best)} 拿到 ${best.score.roundToInt()} 分 ${best.rating}！$techSuffix。",
                    actionTip = null,
                    jumpTime = best.startTime,
                    jumpLabel = fmtJump(best.startTime, "听高光")
                )
            )
        }

        if (items.isEmpty()) {
            items.add(
                DiagnosisItem(
                    badge = "演唱完成度提示",
                    severity = "info",
                    body = "有效发声片段较少，建议开启「原唱引导」并调大原唱音量完整跟唱几句后再生成诊断。"
                )
            )
        }

        return PerformanceDiagnostics(
            registers = registers,
            onBeatCount = onBeat,
            earlyCount = early,
            lateCount = late,
            worstRhythmDetail = worstRhythmDetail,
            tailPitchDropCents = avgTailDrop,
            tailDropSummary = tailSummary,
            userDynamicRangeDb = round1(userDynRange),
            refDynamicRangeDb = round1(refDynRange),
            articulationBrightness = artResult.brightness,
            swallowedNoteCount = artResult.swallowedCount,
            articulationSummary = artResult.summary,
            meanAbsCentError = meanAbsCent,
            meanOnsetMs = meanOnset,
            items = items.take(5)
        )
    }

    private class SampledTrack(
        val midi: DoubleArray,
        val rmsDb: DoubleArray,
        val voiced: BooleanArray,
        val clarity: DoubleArray,
        val conf: DoubleArray
    )

    private fun sampleTrack(frames: List<PitchFrame>, times: DoubleArray): SampledTrack {
        val n = times.size
        val outM = DoubleArray(n)
        val outDb = DoubleArray(n) { -90.0 }
        val outV = BooleanArray(n)
        val outClarity = DoubleArray(n)
        val outConf = DoubleArray(n)
        if (frames.isEmpty()) return SampledTrack(outM, outDb, outV, outClarity, outConf)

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
                outClarity[i] = fr.articulationClarity
                outConf[i] = fr.confidence
                if (fr.isVoiced && fr.midi > 0) {
                    outV[i] = true
                    outM[i] = fr.midi
                }
            }
        }
        return SampledTrack(outM, outDb, outV, outClarity, outConf)
    }

    private fun estimateGlobalLatency(
        refV: BooleanArray, refDb: DoubleArray, refM: DoubleArray,
        usrV: BooleanArray, usrDb: DoubleArray, usrM: DoubleArray,
        hop: Double, maxLagMs: Double
    ): Pair<Int, Double> {
        val n = refV.size
        val maxLag = max(1, ((maxLagMs / 1000.0) / hop).roundToInt())
        val rEnv = DoubleArray(n) { if (refV[it]) ((refDb[it] + 60.0) / 60.0).coerceIn(0.0, 1.0) else 0.0 }
        val uEnv = DoubleArray(n) { if (usrV[it]) ((usrDb[it] + 60.0) / 60.0).coerceIn(0.0, 1.0) else 0.0 }

        var bestLag = 0
        var bestScore = Double.NEGATIVE_INFINITY
        for (lag in -maxLag..maxLag) {
            val sr = if (lag >= 0) 0 else -lag
            val su = if (lag >= 0) lag else 0
            val len = n - abs(lag)
            if (len < 10) continue
            var dot = 0.0; var na = 0.0; var nb = 0.0
            var pitchMatchSum = 0.0
            var refActive = 0
            for (k in 0 until len) {
                val ri = sr + k; val ui = su + k
                val a = rEnv[ri]; val b = uEnv[ui]
                dot += a * b; na += a * a; nb += b * b
                if (refV[ri] && refM[ri] > 0.0) {
                    refActive++
                    if (usrV[ui] && usrM[ui] > 0.0) {
                        val d = abs(usrM[ui] - refM[ri])
                        val octInv = min(d, min(abs(d - 12.0), abs(d + 12.0)))
                        pitchMatchSum += centErrorToScore(octInv * 100.0) / 100.0
                    }
                }
            }
            val envCorr = dot / (sqrt(na * nb) + 1e-9)
            val pitchCorr = if (refActive > 0) pitchMatchSum / refActive else 0.0
            val combined = 0.55 * envCorr + 0.45 * pitchCorr - abs(lag) * 0.0002
            if (combined > bestScore) { bestScore = combined; bestLag = lag }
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

    private fun octaveAwareDiffSemitones(rawDiff: Double, allowOctaveShift: Boolean): Double {
        if (!allowOctaveShift) return rawDiff
        if (abs(rawDiff - 12.0) <= 0.95) return rawDiff - 12.0
        if (abs(rawDiff + 12.0) <= 0.95) return rawDiff + 12.0
        return rawDiff
    }

    /** ±20ms（±2 帧）音节换音过渡容差：稳音段对跑调零放水，快换音瞬间避免微时差悬崖扣分 */
    private fun localTransitionDiffSemitones(
        index: Int,
        userMidiVal: Double,
        refM: DoubleArray,
        refV: BooleanArray,
        allowOctaveShift: Boolean
    ): Double {
        var bestDiff = octaveAwareDiffSemitones(userMidiVal - refM[index], allowOctaveShift)
        var bestAbs = abs(bestDiff)
        val lo = max(0, index - 2)
        val hi = min(refM.lastIndex, index + 2)
        for (k in lo..hi) {
            if (k != index && refV[k] && refM[k] > 0.0) {
                val cand = octaveAwareDiffSemitones(userMidiVal - refM[k], allowOctaveShift)
                val ca = abs(cand)
                if (ca < bestAbs) {
                    bestAbs = ca
                    bestDiff = cand
                }
            }
        }
        return bestDiff
    }

    private fun evaluateSinglePhrase(
        phrase: VocalPhrase,
        prevPhraseEnd: Double,
        nextPhraseStart: Double,
        times: DoubleArray,
        hopSeconds: Double,
        refM: DoubleArray,
        refV: BooleanArray,
        refDb: DoubleArray,
        usrM: DoubleArray,
        usrV: BooleanArray,
        usrDb: DoubleArray,
        transientIgnoreSec: Double,
        allowOctaveShift: Boolean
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
        val covGate = if (coverage >= 0.65) 1.0 else (max(0.0, coverage) / 0.65).pow(0.55)
        val nonTrans = both.filter { times[it] >= phrase.startTime + transientIgnoreSec }
        val evalIdx = if (nonTrans.size >= 3) nonTrans else both

        val pitchScore: Double
        val meanCent: Double
        val signedBias: Double
        if (evalIdx.isNotEmpty()) {
            val signed = evalIdx.map {
                localTransitionDiffSemitones(it, usrM[it], refM, refV, allowOctaveShift) * 100.0
            }
            val absC = signed.map { abs(it) }
            val sortedScores = absC.map { centErrorToScore(it) }.sortedDescending()
            val keepN = max(1, ceil(sortedScores.size * 0.94).toInt())
            pitchScore = sortedScores.take(keepN).average() * covGate

            val medAbs = absC.sorted()[absC.size / 2]
            val cleanSigned = if (medAbs < 250.0) signed.filter { abs(it) <= 550.0 } else signed
            val effSigned = if (cleanSigned.size >= 3) cleanSigned else signed
            meanCent = trimmedMean(effSigned.map { abs(it) }, 0.12)
            signedBias = trimmedMean(effSigned, 0.12)
        } else {
            pitchScore = 0.0; meanCent = 200.0; signedBias = 0.0
        }

        val onsetMs: Double
        val rhythmScore: Double
        if (coverage >= 0.15 && times.isNotEmpty()) {
            val n = times.size
            val winStart = max(prevPhraseEnd + 0.02, phrase.startTime - 0.25)
            val winEnd = min(nextPhraseStart - 0.02, phrase.endTime + 0.25)
            val winStartIdx = max(0, kotlin.math.floor(winStart / hopSeconds).toInt())
            val winEndIdx = min(n - 1, ceil(winEnd / hopSeconds).toInt())
            val phraseDur = phrase.endTime - phrase.startTime
            val maxLagSec = if (phraseDur < 0.90) {
                val minGap = min(max(0.0, phrase.startTime - prevPhraseEnd), max(0.0, nextPhraseStart - phrase.endTime))
                min(0.32, max(0.14, minGap * 0.65))
            } else {
                0.32
            }
            val maxPhraseLag = max(1, (maxLagSec / hopSeconds).roundToInt())

            var bestLag = 0
            var bestAlign = Double.NEGATIVE_INFINITY
            if (winStartIdx <= winEndIdx) {
                for (lag in -maxPhraseLag..maxPhraseLag) {
                    var score = -abs(lag) * 0.035
                    for (i in winStartIdx..winEndIdx) {
                        val j = i + lag
                        val uV = (j in 0 until n) && usrV[j]
                        val rV = refV[i]
                        score += when {
                            rV && uV -> {
                                val d = octaveAwareDiffSemitones(usrM[j] - refM[i], allowOctaveShift)
                                0.55 + 0.45 * (centErrorToScore(abs(d) * 100.0) / 100.0)
                            }
                            !rV && !uV -> 0.35
                            rV && !uV -> -0.25
                            else -> -0.10
                        }
                    }
                    if (score > bestAlign) {
                        bestAlign = score
                        bestLag = lag
                    }
                }
            }
            onsetMs = bestLag * hopSeconds * 1000.0
            val am = abs(onsetMs)
            val onsetPart = when {
                am <= 50.0 -> 100.0
                am <= 120.0 -> 100.0 - (am - 50.0) * (18.0 / 70.0)
                am <= 240.0 -> 82.0 - (am - 120.0) * (32.0 / 120.0)
                am <= 380.0 -> 50.0 - (am - 240.0) * (32.0 / 140.0)
                else -> max(0.0, 18.0 - (am - 380.0) * 0.08)
            }
            var rOn = 0; var uOn = 0; var bothOn = 0
            for (i in indices) {
                val j = i + bestLag
                val rv = refV[i]
                val uv = (j in 0 until n) && usrV[j]
                if (rv) rOn++
                if (uv) uOn++
                if (rv && uv) bothOn++
            }
            val f1 = (2.0 * bothOn) / max(1, rOn + uOn)
            val internalPart = min(100.0, (f1 / 0.86) * 100.0)
            rhythmScore = (0.70 * onsetPart + 0.30 * internalPart) * covGate
        } else {
            onsetMs = 0.0; rhythmScore = 0.0
        }

        val stabs = ArrayList<Double>()
        val vibCancelWin = max(7, (0.18 / hopSeconds).roundToInt())
        for (note in phrase.notes) {
            val noteDur = note.endTime - note.startTime
            if (noteDur < 0.30) continue
            val noteIdx = indices.filter {
                times[it] in (note.startTime + 0.05)..(note.endTime - 0.04) && usrV[it] && usrM[it] > 0.0
            }
            if (noteIdx.size < 6) continue
            val medU = noteIdx.map { usrM[it] }.sorted()[noteIdx.size / 2]
            val cleanIdx = noteIdx.filter { abs(usrM[it] - medU) <= 3.5 }
            if (cleanIdx.size < 6) continue

            val valsU = cleanIdx.map { usrM[it] }
            val absTrend = movingAverage(valsU, min(vibCancelWin, max(5, valsU.size / 2)))
            val absStd = stdDev(absTrend) * 100.0
            val absSpan = ((absTrend.maxOrNull() ?: 0.0) - (absTrend.minOrNull() ?: 0.0)) * 100.0
            val absDrift = max(absStd * 1.45, absSpan * 0.42)

            val pairedRes = cleanIdx.mapNotNull { idx ->
                if (refV[idx] && refM[idx] > 0.0) octaveAwareDiffSemitones(usrM[idx] - refM[idx], allowOctaveShift) else null
            }
            val effectiveDrift = if (pairedRes.size >= 6) {
                val relTrend = movingAverage(pairedRes, min(vibCancelWin, max(5, pairedRes.size / 2)))
                val relStd = stdDev(relTrend) * 100.0
                val relSpan = ((relTrend.maxOrNull() ?: 0.0) - (relTrend.minOrNull() ?: 0.0)) * 100.0
                min(absDrift, max(relStd * 1.45, relSpan * 0.42))
            } else {
                absDrift
            }
            val midScore = (100.0 - max(0.0, effectiveDrift - 14.0) * (100.0 / 66.0)).coerceIn(0.0, 100.0)

            val headEnd = max(2, (valsU.size * 0.45).toInt())
            val tailStart = min(valsU.size - 2, (valsU.size * 0.65).toInt())
            val uHeadAvg = valsU.subList(0, headEnd).average()
            val uTailAvg = valsU.subList(tailStart, valsU.size).average()
            val signedNetTail = if (pairedRes.size >= 6) {
                val pHeadEnd = max(2, (pairedRes.size * 0.45).toInt())
                val pTailStart = min(pairedRes.size - 2, (pairedRes.size * 0.65).toInt())
                (pairedRes.subList(pTailStart, pairedRes.size).average() - pairedRes.subList(0, pHeadEnd).average()) * 100.0
            } else {
                (uTailAvg - uHeadAvg) * 100.0
            }
            val weightedTail = if (signedNetTail < 0) abs(signedNetTail) * 1.15 else abs(signedNetTail)
            val tailSupportScore = (100.0 - max(0.0, weightedTail - 12.0) * 1.15).coerceIn(0.0, 100.0)

            val uNoteDbs = cleanIdx.map { usrDb[it] }
            val uDbStd = stdDev(uNoteDbs)
            val rNoteDbs = cleanIdx.mapNotNull { if (refV[it]) refDb[it] else null }
            val rDbStd = if (rNoteDbs.size >= 4) stdDev(rNoteDbs) else 2.0
            val excessDbStd = max(0.0, uDbStd - max(2.2, rDbStd * 1.15))
            var tailSustainFactor = 1.0
            if (noteDur >= 0.45) {
                val tailCutStart = note.startTime + noteDur * 0.70
                var tRef = 0; var tUsr = 0
                for (idx in indices) {
                    if (times[idx] in tailCutStart..(note.endTime - 0.02) && refV[idx]) {
                        tRef++
                        if (usrV[idx] || usrDb[idx] >= -44.0) tUsr++
                    }
                }
                if (tRef >= 4) {
                    val tCov = tUsr.toDouble() / tRef
                    tailSustainFactor = min(1.0, 0.45 + 0.55 * (tCov / 0.70))
                }
            }
            val ampScore = (100.0 - excessDbStd * 11.0).coerceIn(25.0, 100.0) * tailSustainFactor
            stabs.add(0.45 * midScore + 0.30 * tailSupportScore + 0.25 * ampScore)
        }
        val stabScore = when {
            stabs.isNotEmpty() -> stabs.average() * covGate
            coverage > 0.25 -> {
                val dbs = indices.filter { usrV[it] }.map { usrDb[it] }
                val s = if (dbs.size > 3) stdDev(dbs) else 12.0
                (100.0 - max(0.0, s - 4.0) * 5.0).coerceIn(40.0, 100.0) * covGate
            }
            else -> 0.0
        }

        val raw = 0.55 * pitchScore + 0.25 * rhythmScore + 0.20 * stabScore
        val covFactor = if (coverage < 0.60) min(1.0, (coverage / 0.60).pow(0.35)) else 1.0
        val finalScore = round1(raw * covFactor)

        val tips = ArrayList<String>()
        if (coverage < 0.25) {
            tips.add("漏唱较多")
        } else {
            when {
                meanCent <= 42 -> tips.add("音准精准")
                signedBias > 35 -> tips.add("音高偏高约 ${abs(signedBias).toInt()}¢")
                signedBias < -35 -> tips.add("音高偏低约 ${abs(signedBias).toInt()}¢")
                else -> tips.add("音高波动略大")
            }
            if (onsetMs < -115) tips.add("进唱抢拍 ${abs(onsetMs).toInt()}ms")
            else if (onsetMs > 115) tips.add("进唱拖拍 ${abs(onsetMs).toInt()}ms")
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
        times: DoubleArray, usrM: DoubleArray, usrV: BooleanArray, usrConf: DoubleArray,
        phrases: List<VocalPhrase>, hop: Double
    ): Triple<MutableList<TechniqueEvent>, Int, Int> {
        val events = ArrayList<TechniqueEvent>()
        var vibCount = 0
        var glissCount = 0
        val fps = 1.0 / hop
        val n = times.size

        val inPhrase = BooleanArray(n) { phrases.isEmpty() }
        for (ph in phrases) {
            val s = max(0, kotlin.math.floor((ph.startTime - 0.20) / hop).toInt())
            val e = min(n - 1, ceil((ph.endTime + 0.20) / hop).toInt())
            for (i in s..e) inPhrase[i] = true
        }

        val segs = ArrayList<Pair<Int, Int>>()
        var start = -1
        for (i in times.indices) {
            if (inPhrase[i] && usrV[i] && usrM[i] > 0) {
                if (start < 0) start = i
            } else if (start >= 0) {
                segs.add(start to i)
                start = -1
            }
        }
        if (start >= 0) segs.add(start to times.size)

        val minVib = max(24, (0.52 * fps).roundToInt())
        val minVibGap = max(40, (1.60 * fps).roundToInt())
        val glissN = max(8, (0.14 * fps).roundToInt())
        var lastGlobalVibEnd = -minVibGap - 1

        for ((s, e) in segs) {
            val len = e - s
            val seg = usrM.copyOfRange(s, e)
            val segConf = usrConf.copyOfRange(s, e)

            if (len >= glissN + 10) {
                val onsetConf = segConf.slice(0 until glissN).average()
                val delta = seg[glissN - 1] - seg[0]
                var mono = 0
                for (k in 1 until glissN) {
                    val d = seg[k] - seg[k - 1]
                    if ((delta > 0 && d >= -0.04) || (delta < 0 && d <= 0.04)) mono++
                }
                val ratio = mono.toDouble() / max(1, glissN - 1)
                val tailStd = stdDev(seg.slice(glissN until glissN + 10))
                if (onsetConf >= 0.74 && abs(delta) in 1.8..7.0 && ratio >= 0.85 && tailStd <= 0.24) {
                    glissCount++
                    val dir = if (delta > 0) "上滑音" else "下滑音"
                    events.add(TechniqueEvent("glissando", times[s], times[s + glissN], "$dir ${String.format("%.1f", abs(delta))} 半音", round1(abs(delta))))
                }
            }

            if (len >= minVib) {
                val win = min(len, (0.78 * fps).roundToInt())
                val step = max(1, (0.25 * fps).roundToInt())
                var off = 0
                while (off <= len - minVib) {
                    val wEnd = min(len, off + win)
                    val sub = seg.copyOfRange(off, wEnd)
                    if (sub.size >= minVib) {
                        val (res, slopePerFrame) = linearDetrendCentsWithSlope(sub)
                        val slopePerSec = abs(slopePerFrame) * fps
                        val maxAbsRes = res.maxOfOrNull { abs(it) } ?: 999.0
                        val amp = sqrt(2.0) * stdDev(res.toList())
                        if (slopePerSec <= 2.0 && maxAbsRes <= 140.0 && amp in 34.0..125.0) {
                            var crossings = 0
                            var lastSign = 0
                            for (c in res) {
                                if (abs(c) < 10.0) continue
                                val sign = if (c > 0) 1 else -1
                                if (lastSign != 0 && sign != lastSign) crossings++
                                lastSign = sign
                            }
                            val (pf, br) = dominantVibratoFreq(res, hop)
                            if (crossings >= 5 && pf in 4.6..7.4 && br >= 0.62) {
                                val absS = s + off
                                val absE = s + wEnd - 1
                                if (absS > lastGlobalVibEnd + minVibGap) {
                                    vibCount++
                                    lastGlobalVibEnd = absE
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

    private fun linearDetrendCentsWithSlope(values: DoubleArray): Pair<DoubleArray, Double> {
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
        return DoubleArray(values.size) { i -> (values[i] - (slope * i + intercept)) * 100.0 } to slope
    }

    private fun movingAverage(values: List<Double>, window: Int): List<Double> {
        if (values.size < window || window < 2) return values
        val out = ArrayList<Double>(values.size - window + 1)
        var sum = 0.0
        for (i in 0 until window) sum += values[i]
        out.add(sum / window)
        for (i in window until values.size) {
            sum += values[i] - values[i - window]
            out.add(sum / window)
        }
        return out
    }

    private fun trimmedMean(values: List<Double>, trimFraction: Double): Double {
        if (values.isEmpty()) return 0.0
        if (values.size < 5) return values.average()
        val sorted = values.sorted()
        val trim = min(sorted.size / 3, (sorted.size * trimFraction).toInt())
        return sorted.subList(trim, sorted.size - trim).average()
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

    private fun spearman(a: List<Double>, b: List<Double>): Double {
        val n = min(a.size, b.size)
        if (n <= 2) return 0.0
        fun ranks(vals: List<Double>): List<Double> {
            val indexed = (0 until n).map { it to vals[it] }.sortedBy { it.second }
            val out = DoubleArray(n)
            var i = 0
            while (i < n) {
                var j = i
                while (j + 1 < n && abs(indexed[j + 1].second - indexed[i].second) < 1e-9) j++
                val avgRank = 0.5 * (i + j) + 1.0
                for (k in i..j) out[indexed[k].first] = avgRank
                i = j + 1
            }
            return out.toList()
        }
        return pearson(ranks(a), ranks(b))
    }

    private fun round1(v: Double): Double = round(v * 10.0) / 10.0

    /** 应用内完整实测诊断日志（双端永久保留，供真机测试一键复制排查音准/倍频/次谐波/节奏/动态根因） */
    fun buildDebugDiagnosticLog(
        report: VocalReport,
        reference: ReferenceAnalysis?,
        appVersionLabel: String = "v2.4.0 Build 26"
    ): String {
        val lines = ArrayList<String>()
        lines.add("=== VocalPitchStudio Debug Log (Android $appVersionLabel) ===")
        lines.add("Song: ${report.title} | ID: ${report.songId}")
        if (reference != null) {
            lines.add("Ref: mode=${reference.separationMode} ver=v${reference.analysisVersion} dur=${String.format("%.1fs", reference.duration)} sr=${reference.sampleRate} phrases=${reference.phrases.size} frames=${reference.frames.size}")
        } else {
            lines.add("Ref: <not loaded>")
        }
        val d = report.dimensions
        lines.add("Score: ${report.totalScore1000}/1000 (${report.grade}) | P=${d.pitch.roundToInt()}(${(d.pitch * 3).roundToInt()}/300) R=${d.rhythm.roundToInt()}(${(d.rhythm * 2).roundToInt()}/200) E=${d.expression.roundToInt()}(${(d.expression * 1.5).roundToInt()}/150) B=${d.breathStability.roundToInt()}(${(d.breathStability * 1.5).roundToInt()}/150) A=${d.effectiveArticulation.roundToInt()}(${d.effectiveArticulation.roundToInt()}/100) T=${d.techniques.roundToInt()}(${d.techniques.roundToInt()}/100) Cov=${d.completeness.roundToInt()}%")
        lines.add("Meta: lag=${String.format("%.0fms", report.estimatedLatencyMs)} oct=${report.octaveShiftSemitones} range=${report.lowestNote ?: "--"}–${report.highestNote ?: "--"} vib=${report.vibratoCount} gliss=${report.glissandoCount} userFrames=${report.userFrames.size}")

        report.diagnostics?.let { diag ->
            val regStr = diag.registers.joinToString(" | ") { "${it.label}(${it.noteRange}):${String.format("%+.0f¢", it.signedCentBias)}/abs${it.meanAbsCents.toInt()}¢(n=${it.sampleCount})" }
            lines.add("Registers: $regStr")
            lines.add("Rhythm: on=${diag.onBeatCount} early=${diag.earlyCount} late=${diag.lateCount} meanOnset=${String.format("%+.0fms", diag.meanOnsetMs)} | ${diag.worstRhythmDetail}")
            lines.add("Dyn & Art: userDyn=${String.format("%.1fdB", diag.userDynamicRangeDb)} refDyn=${String.format("%.1fdB", diag.refDynamicRangeDb)} bright=${diag.articulationBrightness.toInt()}% swallow=${diag.swallowedNoteCount} tailDrop=${String.format("%+.0f¢", diag.tailPitchDropCents)}")
        }

        if (reference != null && report.userFrames.isNotEmpty()) {
            val hop = if (reference.hopSeconds > 0) reference.hopSeconds else 0.01
            val n = max(1, (max(reference.duration, 0.5) / hop).toInt())
            val times = DoubleArray(n) { it * hop }
            val lagSec = report.estimatedLatencyMs / 1000.0
            val refS = sampleTrack(reference.frames, times)
            val usrS = sampleTrack(report.userFrames, DoubleArray(n) { times[it] + lagSec })

            fun statsStr(arr: List<Double>): String {
                if (arr.isEmpty()) return "empty"
                val s = arr.sorted()
                fun q(p: Double): String {
                    val v = s[((s.size - 1) * p).toInt().coerceIn(0, s.lastIndex)]
                    return "${PitchMath.midiToNoteName(v)}(${String.format("%.1f", v)})"
                }
                return "min=${q(0.0)} p05=${q(0.05)} med=${q(0.50)} p95=${q(0.95)} max=${q(1.0)} n=${s.size}"
            }
            val rMidis = (0 until n).mapNotNull { if (refS.voiced[it]) refS.midi[it] else null }
            val uMidis = (0 until n).mapNotNull { if (usrS.voiced[it]) usrS.midi[it] else null }
            lines.add("RefMidi: ${statsStr(rMidis)}")
            lines.add("UsrMidi: ${statsStr(uMidis)}")

            var both = 0; var exact50 = 0; var octPlus = 0; var octMinus = 0; var oct24 = 0; var otherErr = 0
            for (i in 0 until n) {
                if (refS.voiced[i] && usrS.voiced[i]) {
                    both++
                    val diffC = (usrS.midi[i] - report.octaveShiftSemitones - refS.midi[i]) * 100.0
                    when {
                        abs(diffC) <= 50.0 -> exact50++
                        abs(diffC - 1200.0) <= 150.0 -> octPlus++
                        abs(diffC + 1200.0) <= 150.0 -> octMinus++
                        abs(abs(diffC) - 2400.0) <= 180.0 -> { oct24++; otherErr++ }
                        abs(diffC) > 150.0 -> otherErr++
                    }
                }
            }
            val b = max(1, both).toDouble()
            val refLowPct = rMidis.count { it < 48.0 } * 100.0 / max(1, rMidis.size)
            val usrLowPct = uMidis.count { it < 48.0 } * 100.0 / max(1, uMidis.size)
            val refHiPct = rMidis.count { it > 77.0 } * 100.0 / max(1, rMidis.size)
            val usrHiPct = uMidis.count { it > 77.0 } * 100.0 / max(1, uMidis.size)
            lines.add(String.format("RawDiff(n=%d): within50c=%.1f%% | +12oct=%.1f%% | -12oct=%.1f%% | ±24oct=%.1f%% | other>150c=%.1f%%", both, exact50 * 100.0 / b, octPlus * 100.0 / b, octMinus * 100.0 / b, oct24 * 100.0 / b, otherErr * 100.0 / b))
            lines.add(String.format("SubOct & High: ref<C3=%.1f%% usr<C3=%.1f%% | ref>F5=%.1f%% usr>F5=%.1f%%", refLowPct, usrLowPct, refHiPct, usrHiPct))

            lines.add("--- Lowest Phrases (up to 12) ---")
            report.phrases.sortedBy { it.score }.take(12).forEach { p ->
                val sIdx = max(0, kotlin.math.floor(p.startTime / hop).toInt())
                val eIdx = min(n - 1, ceil(p.endTime / hop).toInt())
                val pr = ArrayList<Double>(); val pu = ArrayList<Double>(); val pDiff = ArrayList<Double>()
                var pOctP = 0; var pOctM = 0; var pOth = 0
                for (i in sIdx..eIdx) {
                    if (refS.voiced[i]) pr.add(refS.midi[i])
                    if (usrS.voiced[i]) pu.add(usrS.midi[i])
                    if (refS.voiced[i] && usrS.voiced[i]) {
                        val dc = (usrS.midi[i] - report.octaveShiftSemitones - refS.midi[i]) * 100.0
                        pDiff.add(dc)
                        when {
                            abs(dc - 1200.0) <= 150.0 -> pOctP++
                            abs(dc + 1200.0) <= 150.0 -> pOctM++
                            abs(dc) > 150.0 -> pOth++
                        }
                    }
                }
                fun rng(a: List<Double>): String {
                    if (a.isEmpty()) return "--"
                    val s = a.sorted()
                    return "${PitchMath.midiToNoteName(s.first())}/${PitchMath.midiToNoteName(s[s.size / 2])}/${PitchMath.midiToNoteName(s.last())}"
                }
                val rawMedC = if (pDiff.isEmpty()) 0.0 else pDiff.sorted()[pDiff.size / 2]
                val dn = max(1, pDiff.size).toDouble()
                val lyr = if (p.lyric.isBlank()) "(无词)" else p.lyric.take(14)
                lines.add(String.format("#%d [%.1f-%.1fs] sc=%.0f(P%.0f R%.0f B%.0f cov%.0f%% lag%+.0fms) | ref=%s usr=%s | rawMed=%+.0f¢ +12:%.0f%% -12:%.0f%% oth:%.0f%% | %s", p.phraseIndex + 1, p.startTime, p.endTime, p.score, p.pitchScore, p.rhythmScore, p.stabilityScore, p.coverage * 100.0, p.onsetOffsetMs, rng(pr), rng(pu), rawMedC, pOctP * 100.0 / dn, pOctM * 100.0 / dn, pOth * 100.0 / dn, lyr))
            }
        }
        return lines.joinToString("\n")
    }

    // MARK: - v2.4.2 局部片段 / 扒唱 A–B 段切片与独立打分（绝不因未唱完其余部分而扣完整度分）

    data class SungRangeInfo(
        val startTime: Double,
        val endTime: Double,
        val firstPhraseNumber: Int,
        val lastPhraseNumber: Int,
        val sungPhraseCount: Int,
        val totalPhraseCount: Int
    )

    fun sliceReference(
        reference: ReferenceAnalysis,
        startTime: Double,
        endTime: Double,
        label: String = "A-B"
    ): ReferenceAnalysis {
        val s = min(startTime, endTime).coerceIn(0.0, reference.duration)
        val e = max(startTime, endTime).coerceIn(min(reference.duration, s + 0.5), reference.duration)

        val slicedPhrases = ArrayList<VocalPhrase>()
        for (ph in reference.phrases) {
            val overlap = min(e, ph.endTime) - max(s, ph.startTime)
            val dur = max(0.2, ph.endTime - ph.startTime)
            if (overlap < min(0.45, dur * 0.32)) continue

            val needTrimStart = s > ph.startTime + 0.45
            val needTrimEnd = e < ph.endTime - 0.45
            if (needTrimStart || needTrimEnd) {
                val ns = max(ph.startTime, s)
                val ne = min(ph.endTime, e)
                val trimmedNotes = ph.notes.mapNotNull { n ->
                    val ov = min(ne + 0.08, n.endTime) - max(ns - 0.08, n.startTime)
                    if (ov < 0.05) null
                    else com.vocalpitchstudio.app.model.NoteBlock(
                        startTime = max(ns, n.startTime),
                        endTime = min(ne, n.endTime),
                        midiPitch = n.midiPitch,
                        confidence = n.confidence
                    )
                }
                if (ne - ns >= 0.35) {
                    slicedPhrases.add(VocalPhrase(ph.index, ns, ne, ph.lyric, trimmedNotes))
                }
            } else {
                slicedPhrases.add(ph)
            }
        }

        if (slicedPhrases.isEmpty()) {
            val insideNotes = reference.phrases.flatMap { it.notes }.filter {
                min(e, it.endTime) - max(s, it.startTime) >= 0.05
            }
            slicedPhrases.add(VocalPhrase(0, s, e, "", insideNotes))
        }

        val segStart = min(s, slicedPhrases.first().startTime)
        val segEnd = max(e, slicedPhrases.last().endTime)
        val padStart = max(0.0, segStart - 0.35)
        val padEnd = min(reference.duration, segEnd + 0.35)
        val slicedFrames = reference.frames.filter { it.time in padStart..padEnd }

        fun fmt(sec: Double): String {
            val v = max(0, sec.roundToInt())
            return String.format("%02d:%02d", v / 60, v % 60)
        }
        val titleOut = if (label.isEmpty()) reference.title else "${reference.title} ($label ${fmt(s)}–${fmt(e)})"

        return reference.copy(
            title = titleOut,
            duration = min(reference.duration, segEnd + 0.4),
            frames = slicedFrames,
            phrases = slicedPhrases
        )
    }

    fun evaluateSegmentPerformance(
        reference: ReferenceAnalysis,
        userFrames: List<PitchFrame>,
        startTime: Double,
        endTime: Double,
        label: String = "A-B",
        config: ScoringConfig = ScoringConfig(),
        userAudioOffsetSec: Double = 0.0,
        recordedPlaybackRate: Double = 1.0
    ): Pair<VocalReport, ReferenceAnalysis> {
        val slicedRef = sliceReference(reference, startTime, endTime, label)
        val segStart = slicedRef.phrases.firstOrNull()?.startTime ?: startTime
        val segEnd = slicedRef.phrases.lastOrNull()?.endTime ?: endTime
        val filteredUser = userFrames.filter { it.time in (segStart - 0.50)..(segEnd + 0.50) }

        val rep = evaluatePerformance(slicedRef, filteredUser, config).copy(
            segmentStartTime = segStart,
            segmentEndTime = segEnd,
            userAudioOffsetSec = userAudioOffsetSec,
            recordedPlaybackRate = recordedPlaybackRate
        )
        return rep to slicedRef
    }

    fun detectSungRange(
        reference: ReferenceAnalysis,
        userFrames: List<PitchFrame>
    ): SungRangeInfo? {
        val phrases = reference.phrases
        if (phrases.isEmpty()) return null
        val voicedTimes = userFrames.mapNotNull { if (it.isVoiced && it.midi > 0) it.time else null }
        if (voicedTimes.size < 12) return null

        val activeIndices = ArrayList<Int>()
        for (idx in phrases.indices) {
            val ph = phrases[idx]
            val phDur = max(0.3, ph.endTime - ph.startTime)
            val hitCount = voicedTimes.count { it in (ph.startTime - 0.25)..(ph.endTime + 0.25) }
            if (hitCount >= max(6, ((phDur / 0.01) * 0.16).toInt())) {
                activeIndices.add(idx)
            }
        }
        if (activeIndices.isEmpty()) return null
        val firstIdx = activeIndices.first()
        val lastIdx = activeIndices.last()
        return SungRangeInfo(
            startTime = phrases[firstIdx].startTime,
            endTime = phrases[lastIdx].endTime,
            firstPhraseNumber = phrases[firstIdx].index + 1,
            lastPhraseNumber = phrases[lastIdx].index + 1,
            sungPhraseCount = activeIndices.size,
            totalPhraseCount = phrases.size
        )
    }
}
