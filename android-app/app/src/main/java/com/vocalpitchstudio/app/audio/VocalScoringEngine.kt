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
        var userDynRange = 0.0
        var refDynRange = 0.0
        val expressionDim = if (rEnv.size >= 20) {
            val corrScore = if (stdDev(rEnv) > 0.5 && stdDev(uEnv) > 0.5) {
                ((pearson(rEnv, uEnv) + 0.2) * 100.0).coerceIn(0.0, 100.0)
            } else {
                70.0
            }
            val sortedU = uEnv.sorted()
            val p95 = sortedU[min(sortedU.lastIndex, (sortedU.size * 0.95).toInt())]
            val p10 = sortedU[(sortedU.size * 0.10).toInt()]
            userDynRange = p95 - p10
            val sortedR = rEnv.sorted()
            val rp95 = sortedR[min(sortedR.lastIndex, (sortedR.size * 0.95).toInt())]
            val rp10 = sortedR[(sortedR.size * 0.10).toInt()]
            refDynRange = rp95 - rp10
            val dynScore = (50.0 + (userDynRange / 16.0) * 50.0).coerceIn(30.0, 100.0)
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

        // 吐字 Articulation（字头起音清晰度 40% + 2–6kHz 咬字明亮度 35% + 短音/句尾防吞字率 25%）
        val artResult = evaluateArticulation(
            phrases, times, refS.rmsDb, refS.voiced,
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

        // 魅K同款六维加权：音准30% + 节奏20% + 气息15% + 感情15% + 吐字10% + 技巧10%
        var weighted = 0.30 * dims.pitch + 0.20 * dims.rhythm + 0.15 * dims.breathStability +
            0.15 * dims.expression + 0.10 * dims.articulation + 0.10 * dims.techniques
        if (completenessRatio < 0.30) weighted = min(weighted, completenessRatio * 180.0)
        val total = round1(weighted.coerceIn(0.0, 100.0))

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
            artResult = artResult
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
        val worstSwallowPhraseIndex: Int?,
        val summary: String
    )

    private fun evaluateArticulation(
        phrases: List<VocalPhrase>,
        times: DoubleArray,
        refDb: DoubleArray,
        refVoiced: BooleanArray,
        userDb: DoubleArray,
        userVoiced: BooleanArray,
        userClarity: DoubleArray,
        userConf: DoubleArray,
        completenessRatio: Double
    ): ArticulationMetrics {
        if (completenessRatio < 0.15 || times.isEmpty()) {
            return ArticulationMetrics(0.0, 0.0, 0, null, "发声片段过少")
        }

        // 1. 字头起音与音节分离度（40%）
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
                    val contrast = if (hasPre) max(0.0, attackPeak - preMin) else 4.0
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
            onsetContrasts.isNotEmpty() -> (52.0 + (onsetContrasts.average() / 10.5) * 48.0).coerceIn(45.0, 100.0)
            localMods.isNotEmpty() -> {
                val uM = localMods.average()
                val rM = max(0.3, refMods.average())
                (58.0 + min(1.0, uM / rM) * 40.0).coerceIn(50.0, 98.0)
            }
            else -> 76.0
        }

        // 2. 2–6kHz 咬字频带明亮度（35%）
        val spectralVals = times.indices
            .mapNotNull { if (userVoiced[it] && userClarity[it] > 0.001) userClarity[it] else null }
            .sorted()
        val clarityBandScore: Double
        val brightnessMetric: Double
        if (spectralVals.size >= 8) {
            val p75 = spectralVals[min(spectralVals.lastIndex, (spectralVals.size * 0.75).toInt())]
            brightnessMetric = round1((p75 * 115.0).coerceIn(0.0, 100.0))
            clarityBandScore = (44.0 + (p75 / 0.62) * 56.0).coerceIn(40.0, 100.0)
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
                if (dur > 0.36 && nIdx != ph.notes.lastIndex) continue
                targetCheckCount++
                var totalFrames = 0
                var voicedFrames = 0
                for (i in times.indices) {
                    if (times[i] in (note.startTime - 0.04)..(note.endTime + 0.04)) {
                        totalFrames++
                        if (userVoiced[i]) voicedFrames++
                    }
                }
                val cov = voicedFrames.toDouble() / max(1, totalFrames)
                if (cov >= 0.35) {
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
        val antiSwallowScore = if (targetCheckCount > 0) {
            min(100.0, ((clearHitCount.toDouble() / targetCheckCount) / 0.85) * 100.0)
        } else {
            min(100.0, (completenessRatio / 0.85) * 100.0)
        }

        val totalArt = (0.40 * onsetScore + 0.35 * clarityBandScore + 0.25 * antiSwallowScore).coerceIn(0.0, 100.0)
        val summary = when {
            swallowedTotal >= 3 -> "检出 $swallowedTotal 处快词/句尾轻微吞字"
            brightnessMetric < 52.0 -> "2–6kHz 咬字明亮度偏暗，略闷在喉咙"
            totalArt >= 85.0 -> "字头干脆利落，咬字归韵清晰"
            else -> "吐字整体自然，连音处可再收紧字头"
        }
        return ArticulationMetrics(totalArt, brightnessMetric, swallowedTotal, worstSwallowPhrase, summary)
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
        artResult: ArticulationMetrics
    ): PerformanceDiagnostics {
        // 1. 分音区实测音准统计
        val paired = ArrayList<Triple<Double, Double, Double>>()
        for (i in times.indices) {
            if (refVoiced[i] && userVoiced[i] && refMidi[i] > 0 && userMidi[i] > 0) {
                val sc = (userMidi[i] - refMidi[i]) * 100.0
                paired.add(Triple(refMidi[i], sc, abs(sc)))
            }
        }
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
                val sub = paired.filter { if (idx == 2) it.first >= bLo else (it.first >= bLo && it.first < bHi) }
                if (sub.isNotEmpty()) {
                    val bias = sub.map { it.second }.average()
                    val absErr = sub.map { it.third }.average()
                    val minN = PitchMath.midiToNoteName(sub.minOf { it.first })
                    val maxN = PitchMath.midiToNoteName(sub.maxOf { it.first })
                    val noteRange = if (minN == maxN) minN else "$minN–$maxN"
                    registers.add(RegisterPitchStat(label, noteRange, round1(bias), round1(absErr), sub.size))
                }
            }
        }

        // 2. 节奏分布统计
        val activePhrases = phraseEvals.filter { it.coverage >= 0.25 }
        var onBeat = 0; var early = 0; var late = 0
        for (p in activePhrases) {
            when {
                p.onsetOffsetMs < -75.0 -> early++
                p.onsetOffsetMs > 75.0 -> late++
                else -> onBeat++
            }
        }
        val worstRhythm = activePhrases.maxByOrNull { abs(it.onsetOffsetMs) }
        val worstRhythmDetail = if (worstRhythm != null && abs(worstRhythm.onsetOffsetMs) > 75.0) {
            val dir = if (worstRhythm.onsetOffsetMs < 0) "抢拍" else "拖拍"
            "第 ${worstRhythm.phraseIndex + 1} 句$dir ${String.format("%+.0fms", worstRhythm.onsetOffsetMs)}"
        } else {
            if (activePhrases.isEmpty()) "等待完整跟唱" else "各句进拍误差均在 ±75ms 内"
        }

        // 3. 长音尾段趋势检测
        val tailDrops = ArrayList<Double>()
        var worstTailPhrase: PhraseEvaluation? = null
        var worstTailDrop = 0.0
        for (ph in phrases) {
            val phDrops = ArrayList<Double>()
            for (note in ph.notes) {
                if (note.endTime - note.startTime < 0.35) continue
                val vals = times.indices
                    .filter { times[it] in (note.startTime + 0.04)..(note.endTime - 0.02) && userVoiced[it] && userMidi[it] > 0 }
                    .map { userMidi[it] }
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
        fun shortLyric(p: PhraseEvaluation): String {
            val tr = p.lyric.trim()
            if (tr.isEmpty()) return "第 ${p.phraseIndex + 1} 乐句"
            return "「${if (tr.length > 16) tr.take(16) + "…" else tr}」"
        }
        fun fmtJump(sec: Double, suffix: String): String {
            val s = sec.toInt().coerceAtLeast(0)
            return "${s / 60}:${String.format("%02d", s % 60)} $suffix"
        }

        val worstReg = registers.maxByOrNull { abs(it.signedCentBias) }
        if (worstReg != null && abs(worstReg.signedCentBias) >= 20.0) {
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
            items.add(DiagnosisItem(badge, if (abs(worstReg.signedCentBias) >= 35) "warn" else "amber", body, tip, jt, fmtJump(jt, "合听校准")))
        }

        val weak = phraseEvals.filter { it.coverage >= 0.20 && it.score < 86.0 }.minByOrNull { it.score }
        if (weak != null) {
            val detail = when {
                abs(weak.signedCentBias) >= 30 -> "实测音高${if (weak.signedCentBias < 0) "偏低" else "偏高"} ${abs(weak.signedCentBias).toInt()}¢"
                abs(weak.onsetOffsetMs) >= 95 -> "进唱${if (weak.onsetOffsetMs < 0) "抢拍" else "拖拍"} ${abs(weak.onsetOffsetMs).toInt()}ms"
                weak.stabilityScore < 72 -> "长音稳音仅 ${weak.stabilityScore.toInt()} 分，后半段气息发晃"
                else -> "综合音准波动约 ${weak.meanCentError.toInt()}¢"
            }
            items.add(
                DiagnosisItem(
                    badge = "最弱乐句定位 · 第 ${weak.phraseIndex + 1} 句",
                    severity = if (weak.score < 68) "warn" else "amber",
                    body = "${shortLyric(weak)} 仅得 ${weak.score.roundToInt()} 分：$detail（${weak.feedback}）。",
                    actionTip = "点右侧按钮切到「我+原唱合听」反复对照这句的落音。",
                    jumpTime = weak.startTime,
                    jumpLabel = fmtJump(weak.startTime, "合听这句")
                )
            )
        }

        if (worstRhythm != null && (early >= 2 || late >= 2 || abs(worstRhythm.onsetOffsetMs) >= 110)) {
            val domEarly = early >= late
            val cnt = if (domEarly) early else late
            items.add(
                DiagnosisItem(
                    badge = if (domEarly) "节奏偏快抢拍（$cnt 句）" else "进唱微拖拍（$cnt 句）",
                    severity = "amber",
                    body = "共 ${activePhrases.size} 句中准拍 $onBeat 句、抢拍 $early 句、拖拍 $late 句；${shortLyric(worstRhythm)} 偏移最明显（${String.format("%+.0fms", worstRhythm.onsetOffsetMs)}）。",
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
                    body = "本场长音尾段平均下落 ${abs(avgTailDrop).toInt()}¢，第 ${worstTailPhrase.phraseIndex + 1} 句 ${shortLyric(worstTailPhrase)} 尾音掉高最明显。",
                    actionTip = "拖长音时保持小腹微绷，音收干净前不要提前松气。",
                    jumpTime = worstTailPhrase.startTime,
                    jumpLabel = fmtJump(worstTailPhrase.startTime, "听尾音")
                )
            )
        }

        if (dims.effectiveArticulation < 78.0 || artResult.swallowedCount >= 3) {
            val swPh = artResult.worstSwallowPhraseIndex?.let { idx -> phraseEvals.firstOrNull { it.phraseIndex == idx } }
            val jt = swPh?.startTime ?: activePhrases.firstOrNull()?.startTime ?: 0.0
            val body = if (artResult.swallowedCount >= 3 && swPh != null) {
                "全曲检出 ${artResult.swallowedCount} 处快词/句尾吞字（第 ${swPh.phraseIndex + 1} 句 ${shortLyric(swPh)} 最明显），咬字明亮度 ${artResult.brightness.toInt()}%。"
            } else {
                "2–6kHz 咬字明亮度 ${artResult.brightness.toInt()}%（${artResult.summary}），吐字得分 ${dims.effectiveArticulation.toInt()} 分。"
            }
            items.add(
                DiagnosisItem(
                    badge = if (artResult.swallowedCount >= 3) "快词/句尾轻微吞字" else "吐字明亮度待提升",
                    severity = "info",
                    body = body,
                    actionTip = "开口位置往前放，把快词字头按节奏念清再带旋律唱。",
                    jumpTime = jt,
                    jumpLabel = fmtJump(jt, "听吐字")
                )
            )
        } else if (activePhrases.isNotEmpty() && userDynRange > 0 && refDynRange > 4.0 && userDynRange < max(7.5, refDynRange * 0.58)) {
            val midPh = activePhrases[activePhrases.size / 2]
            items.add(
                DiagnosisItem(
                    badge = "情感强弱层次偏平",
                    severity = "info",
                    body = "整曲音量动态跨度仅 ${String.format("%.1f", userDynRange)} dB（原唱为 ${String.format("%.1f", refDynRange)} dB），主歌与副歌强弱对比还不够拉开。",
                    actionTip = "主歌收气轻唱、副歌首字加重气量形成反差，感情分能直接拉高。",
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
                    body = "第 ${best.phraseIndex + 1} 句 ${shortLyric(best)} 拿到 ${best.score.roundToInt()} 分 ${best.rating}！$techSuffix。",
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
