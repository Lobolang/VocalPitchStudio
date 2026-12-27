package com.vocalpitchstudio.app.audio

import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.PitchMath
import kotlin.math.abs
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/**
 * 实时高精度音高识别引擎（McLeod Pitch Method / NSDF，与 Python/iOS 数学 1:1 对齐）。
 */
class RealtimePitchTracker(
    val frameSize: Int = 2048,
    private val minFrequency: Double = 60.0,
    private val maxFrequency: Double = 1180.0,
    private val clarityThreshold: Double = 0.45,
    private val rmsDbThreshold: Double = -54.0,
    private val requireStableOnset: Boolean = false
) {
    private val fftLength: Int = run {
        var n = 1
        while (n < frameSize * 2) n = n shl 1
        n
    }

    private var prevMidi: Double? = null
    private var pendingOnsetMidi: Double? = null
    private var unvoicedGap: Int = 0
    private var stableStreak: Int = 0
    private val recentMidis = ArrayDeque<Double>(4)

    fun resetState() {
        prevMidi = null
        pendingOnsetMidi = null
        unvoicedGap = 0
        stableStreak = 0
        recentMidis.clear()
    }

    fun processRealtimeFrame(samples: FloatArray, sampleRate: Double, timestamp: Double): PitchFrame {
        val isContinuing = prevMidi != null && unvoicedGap <= 8 && stableStreak >= 2
        var frame = detectSingleFrame(
            samples = samples,
            sampleRate = sampleRate,
            timestamp = timestamp,
            hintMidi = if (isContinuing) prevMidi else null,
            clarityBonus = if (isContinuing) -0.10 else 0.0,
            rmsBonusDb = if (isContinuing) -6.0 else 0.0
        )
        if (!frame.isVoiced || frame.midi <= 0.0) {
            unvoicedGap += 1
            if (unvoicedGap > 3) pendingOnsetMidi = null
            if (unvoicedGap > 12) {
                prevMidi = null
                stableStreak = 0
                recentMidis.clear()
            }
            return frame
        }

        if (requireStableOnset && prevMidi == null) {
            val pend = pendingOnsetMidi
            if (pend != null && abs(frame.midi - pend) <= 2.2) {
                pendingOnsetMidi = null
            } else {
                pendingOnsetMidi = frame.midi
                return PitchFrame(timestamp, 0.0, 0.0, frame.confidence, frame.rmsDb, false)
            }
        }

        // 仅当连续稳定建立 ≥3 帧且当前帧置信度偏低 (< 0.84) 时才拦截孤立 ±12 八度抖动，
        // 绝不再让首帧误检反锁整句高置信度真音，同时严控纠正结果不出 [minFrequency, maxFrequency]！
        val prev = prevMidi
        if (prev != null && unvoicedGap <= 8 && stableStreak >= 3 && frame.confidence < 0.84) {
            val diff = frame.midi - prev
            if (abs(diff - 12.0) < 1.4) {
                val fixed = frame.midi - 12.0
                val fixedHz = PitchMath.midiToFreq(fixed)
                if (fixedHz in minFrequency..maxFrequency) {
                    frame = frame.copy(midi = fixed, frequency = fixedHz)
                }
            } else if (abs(diff + 12.0) < 1.4) {
                val fixed = frame.midi + 12.0
                val fixedHz = PitchMath.midiToFreq(fixed)
                if (fixedHz in minFrequency..maxFrequency) {
                    frame = frame.copy(midi = fixed, frequency = fixedHz)
                }
            }
        }

        if (prev != null && abs(frame.midi - prev) <= 5.0) {
            stableStreak = min(stableStreak + 1, 20)
        } else {
            stableStreak = 1
        }
        prevMidi = frame.midi
        unvoicedGap = 0

        recentMidis.addLast(frame.midi)
        if (recentMidis.size > 3) recentMidis.removeFirst()
        if (recentMidis.size == 3) {
            val med = recentMidis.sorted()[1]
            frame = frame.copy(midi = med, frequency = PitchMath.midiToFreq(med))
        }
        return frame
    }

    fun detectSingleFrame(
        samples: FloatArray,
        sampleRate: Double,
        timestamp: Double,
        hintMidi: Double? = null,
        clarityBonus: Double = 0.0,
        rmsBonusDb: Double = 0.0
    ): PitchFrame {
        val n = min(samples.size, frameSize)
        if (n < 256) return PitchFrame(timestamp, 0.0, 0.0, 0.0, -90.0, false)

        // 1. 二阶 Butterworth 高通滤波（12 dB/oct 滚降，强力削减底鼓/贝斯/喷麦低频串音，人声主音区几乎零衰减）
        val fc = (minFrequency * 0.92).coerceIn(68.0, 90.0)
        val w0 = 2.0 * kotlin.math.PI * fc / max(8000.0, sampleRate)
        val cosW0 = kotlin.math.cos(w0)
        val sinW0 = kotlin.math.sin(w0)
        val alpha = sinW0 / sqrt(2.0)
        val a0 = 1.0 + alpha
        val b0 = ((1.0 + cosW0) * 0.5) / a0
        val b1 = -(1.0 + cosW0) / a0
        val b2 = b0
        val a1 = (-2.0 * cosW0) / a0
        val a2 = (1.0 - alpha) / a0

        val centered = DoubleArray(n)
        val cumsum = DoubleArray(n)
        var x1 = samples[0].toDouble()
        var x2 = x1
        var y1 = 0.0
        var y2 = 0.0
        var runningSq = 0.0
        for (i in 0 until n) {
            val x0 = samples[i].toDouble()
            val y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            centered[i] = y0
            x2 = x1; x1 = x0
            y2 = y1; y1 = y0
            runningSq += y0 * y0
            cumsum[i] = runningSq
        }

        val rmsDb = 20.0 * log10(sqrt(runningSq / n + 1e-12) + 1e-12)
        val effectiveRmsGate = rmsDbThreshold + rmsBonusDb
        val highVoiceProbeGate = max(-58.0, effectiveRmsGate - 10.0)
        if (rmsDb < highVoiceProbeGate || runningSq < 1e-9) {
            return PitchFrame(timestamp, 0.0, 0.0, 0.0, rmsDb, false)
        }

        // 2. FFT 快速计算自相关，顺带保留 0–4800Hz 幅度谱供 SWIPE 谐波筛分 + 1800–6000Hz 咬字明亮度
        val re = DoubleArray(fftLength)
        val im = DoubleArray(fftLength)
        for (i in 0 until n) re[i] = centered[i]
        FFT.transform(re, im, inverse = false)
        var vocalBandPower = 0.0
        var artBandPower = 0.0
        val binHz = sampleRate / fftLength.toDouble()
        val halfFft = fftLength / 2
        val maxSpecBin = min(halfFft - 1, (4800.0 / binHz).toInt() + 2)
        val ampSpec = DoubleArray(maxSpecBin + 1)
        val minSpecBin = max(1, (minFrequency / binHz).toInt())
        var maxSpecAmp = 1e-12

        for (i in 0 until fftLength) {
            val p = re[i] * re[i] + im[i] * im[i]
            re[i] = p
            im[i] = 0.0
            if (i in 1 until halfFft) {
                val f = i * binHz
                if (i <= maxSpecBin) {
                    val a = sqrt(p)
                    ampSpec[i] = a
                    if (i >= minSpecBin && a > maxSpecAmp) maxSpecAmp = a
                }
                if (f in 150.0..7000.0) {
                    vocalBandPower += p
                    if (f in 1800.0..6000.0) artBandPower += p
                }
            }
        }
        val bandRatio = if (vocalBandPower > 1e-12) artBandPower / vocalBandPower else 0.0
        val articulationClarity = (sqrt(bandRatio) * 1.85).coerceIn(0.0, 1.0)
        FFT.transform(re, im, inverse = true)

        val nsdf = DoubleArray(n)
        nsdf[0] = 1.0
        for (tau in 1 until n) {
            val m = (runningSq - cumsum[tau - 1]) + cumsum[n - 1 - tau]
            nsdf[tau] = if (m > 1e-12) 2.0 * re[tau] / m else 0.0
        }

        val minTau = max(2, (sampleRate / maxFrequency).toInt())
        val maxTau = min(n / 2, (sampleRate / minFrequency).toInt())
        if (minTau >= maxTau) return PitchFrame(timestamp, 0.0, 0.0, 0.0, rmsDb, false)

        var startSearch = 1
        while (startSearch < maxTau && nsdf[startSearch] > 0.0) startSearch++

        val keyMaxima = ArrayList<Pair<Int, Double>>()
        var inPos = false
        var curIdx = -1
        var curVal = -1.0

        for (tau in max(startSearch, 1) until maxTau) {
            val v = nsdf[tau]
            if (v > 0.0) {
                if (!inPos) {
                    inPos = true
                    curIdx = tau
                    curVal = v
                } else if (v > curVal) {
                    curIdx = tau
                    curVal = v
                }
            } else if (inPos) {
                if (curIdx >= minTau) keyMaxima.add(curIdx to curVal)
                inPos = false
                curIdx = -1
                curVal = -1.0
            }
        }
        if (inPos && curIdx >= minTau) keyMaxima.add(curIdx to curVal)

        val effectiveClarity = max(0.32, clarityThreshold + clarityBonus)
        val maxPeakVal = keyMaxima.maxOfOrNull { it.second } ?: 0.0
        if (keyMaxima.isEmpty() || maxPeakVal < effectiveClarity) {
            return PitchFrame(timestamp, 0.0, 0.0, max(0.0, maxPeakVal), rmsDb, false)
        }

        // 3. SWIPE + MPM 联合谐波筛分选峰：
        // 既靠 3f0/5f0 奇次谐波拦住手机外放弱基频触发的 +12 二次谐波，
        // 又靠整数倍谐波能量压制合唱和声/撕裂音/贝斯触发的 -12/-19/-24 次谐波暴跌！
        fun peakAmp(freqHz: Double): Double {
            if (freqHz <= 0.0 || freqHz >= 4800.0) return 0.0
            val center = freqHz / binHz
            val tolBins = max(1.5, (freqHz * 0.042) / binHz)
            val lo = max(1, kotlin.math.floor(center - tolBins).toInt())
            val hi = min(maxSpecBin, kotlin.math.ceil(center + tolBins).toInt())
            if (lo > hi) return 0.0
            var best = 0.0
            for (b in lo..hi) {
                if (ampSpec[b] > best) best = ampSpec[b]
            }
            return best / maxSpecAmp
        }

        val hWeights = doubleArrayOf(1.00, 0.68, 0.52, 0.42, 0.35, 0.30)
        val hhWeights = doubleArrayOf(0.95, 0.65, 0.48)
        fun swipeScore(f: Double): Double {
            var numH = 0.0; var denH = 0.0
            val hAmps = DoubleArray(6)
            for (idx in hWeights.indices) {
                val hf = (idx + 1) * f
                if (hf >= 4600.0) break
                val a = peakAmp(hf)
                hAmps[idx] = a
                numH += hWeights[idx] * a
                denH += hWeights[idx]
            }
            val harm = numH / max(1e-9, denH)

            // 剔除和声拍频/次谐波伪峰（偶次谐波占比 >75% 且基频弱、无 3f+5f 完整奇次泛音序列）
            val a1 = hAmps[0]; val a2 = hAmps[1]; val a3 = hAmps[2]; val a4 = hAmps[3]; val a5 = hAmps[4]; val a6 = hAmps[5]
            val oddSum = a1 + a3 + a5
            val evenSum = a2 + a4 + a6
            var phantomPenalty = 0.0
            if (evenSum > 0.35 && a1 < 0.26 * max(a2, 1e-6)) {
                val oddEvenRatio = oddSum / max(evenSum, 1e-6)
                if (oddEvenRatio < 0.32 && !(a3 >= 0.15 && a5 >= 0.10)) {
                    phantomPenalty = 0.28 + (0.32 - oddEvenRatio) * 0.85
                }
            } else if (a1 < 0.06 && !(a3 >= 0.12 && a5 >= 0.10)) {
                phantomPenalty = 0.25
            }

            val hhVals = DoubleArray(3)
            var numHH = 0.0; var denHH = 0.0
            for (idx in hhWeights.indices) {
                val hhf = (idx + 0.5) * f
                if (hhf < minFrequency * 0.6 || hhf >= 4600.0) continue
                val a = peakAmp(hhf)
                hhVals[idx] = a
                numHH += hhWeights[idx] * a
                denHH += hhWeights[idx]
            }
            var halfHarm = if (denHH > 0.0) numHH / denHH else 0.0
            val hasOddSeries = hhVals[1] >= 0.15 && hhVals[2] >= 0.10
            if (hhVals[0] < 0.18 * max(a1, 0.5) && !hasOddSeries) {
                halfHarm *= 0.20
            }
            return harm - 0.55 * halfHarm - phantomPenalty
        }

        val anchor = keyMaxima.firstOrNull { it.second >= 0.84 * maxPeakVal } ?: keyMaxima.first()
        val bestPeak = keyMaxima.maxByOrNull { it.second } ?: anchor
        val candMap = LinkedHashMap<Int, Pair<Int, Double>>()
        candMap[anchor.first] = anchor
        candMap[bestPeak.first] = bestPeak
        for (p in keyMaxima) {
            if (p.second >= 0.72 * maxPeakVal) candMap[p.first] = p
        }
        for (base in listOf(anchor, bestPeak)) {
            for (mult in doubleArrayOf(0.25, 1.0 / 3.0, 0.5, 2.0)) {
                val targetTau = base.first * mult
                if (targetTau >= minTau && targetTau < maxTau) {
                    val tol = max(2, kotlin.math.round(targetTau * 0.065).toInt())
                    val bestNear = keyMaxima
                        .filter { abs(it.first - targetTau) <= tol && it.second >= 0.58 * maxPeakVal }
                        .maxByOrNull { it.second }
                    if (bestNear != null) candMap[bestNear.first] = bestNear
                }
            }
        }

        var chosen = anchor
        var bestCombined = Double.NEGATIVE_INFINITY
        for (cand in candMap.values) {
            val f = sampleRate / cand.first.toDouble()
            if (f < minFrequency || f > maxFrequency) continue
            val nsdfNorm = cand.second / maxPeakVal
            val specS = swipeScore(f)
            val m = PitchMath.freqToMidi(f)
            val hintBonus = if (hintMidi != null && abs(m - hintMidi) <= 3.0) 0.04 else 0.0
            val total = 0.42 * nsdfNorm + 0.58 * specS + hintBonus
            if (total > bestCombined) {
                bestCombined = total
                chosen = cand
            }
        }

        val (refinedTau, refinedClarity) = parabolicInterpolation(nsdf, chosen.first)
        if (refinedTau <= 0.0) return PitchFrame(timestamp, 0.0, 0.0, 0.0, rmsDb, false)

        val freq = sampleRate / refinedTau
        if (freq < minFrequency || freq > maxFrequency) {
            return PitchFrame(timestamp, 0.0, 0.0, refinedClarity, rmsDb, false)
        }
        // 高于 A5 (880Hz) 拦截低清晰度齿音擦音 (s/sh/x 假 C6/D6 尖刺)，真高音/纯假声清晰度高不受影响
        if (freq > 880.0 && refinedClarity < max(0.62, effectiveClarity + 0.14)) {
            return PitchFrame(timestamp, 0.0, 0.0, refinedClarity, rmsDb, false)
        }
        if (rmsDb < effectiveRmsGate) {
            val highClarityReq = max(0.54, effectiveClarity + 0.02)
            if (freq < 245.0 || freq > 1050.0 || refinedClarity < highClarityReq) {
                return PitchFrame(timestamp, 0.0, 0.0, refinedClarity, rmsDb, false)
            }
        }

        val midi = PitchMath.freqToMidi(freq)
        return PitchFrame(timestamp, freq, midi, min(1.0, max(0.0, refinedClarity)), rmsDb, true, articulationClarity)
    }

    fun extractTrack(monoSamples: FloatArray, sampleRate: Double, hopSize: Int): List<PitchFrame> {
        resetState()
        val padded = if (monoSamples.size < frameSize) {
            monoSamples.copyOf(frameSize)
        } else {
            monoSamples
        }
        val frames = ArrayList<PitchFrame>(padded.size / max(1, hopSize) + 1)
        val window = FloatArray(frameSize)
        var start = 0
        while (start + frameSize <= padded.size) {
            System.arraycopy(padded, start, window, 0, frameSize)
            val centerTime = (start + frameSize * 0.5) / sampleRate
            frames.add(processRealtimeFrame(window, sampleRate, centerTime))
            start += hopSize
        }
        return frames
    }

    private fun parabolicInterpolation(array: DoubleArray, idx: Int): Pair<Double, Double> {
        if (idx <= 0 || idx >= array.lastIndex) return idx.toDouble() to array[idx]
        val y0 = array[idx - 1]
        val y1 = array[idx]
        val y2 = array[idx + 1]
        val denom = y0 - 2.0 * y1 + y2
        if (abs(denom) < 1e-12) return idx.toDouble() to y1
        val delta = (0.5 * (y0 - y2) / denom).coerceIn(-0.5, 0.5)
        return (idx + delta) to (y1 - 0.25 * (y0 - y2) * delta)
    }
}
