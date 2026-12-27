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
    private val recentMidis = ArrayDeque<Double>(4)

    fun resetState() {
        prevMidi = null
        pendingOnsetMidi = null
        unvoicedGap = 0
        recentMidis.clear()
    }

    fun processRealtimeFrame(samples: FloatArray, sampleRate: Double, timestamp: Double): PitchFrame {
        val isContinuing = prevMidi != null && unvoicedGap <= 8
        var frame = detectSingleFrame(
            samples = samples,
            sampleRate = sampleRate,
            timestamp = timestamp,
            hintMidi = if (isContinuing) prevMidi else null,
            clarityBonus = if (isContinuing) -0.12 else 0.0,
            rmsBonusDb = if (isContinuing) -6.0 else 0.0
        )
        if (!frame.isVoiced || frame.midi <= 0.0) {
            unvoicedGap += 1
            if (unvoicedGap > 3) pendingOnsetMidi = null
            if (unvoicedGap > 12) {
                prevMidi = null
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

        val prev = prevMidi
        if (prev != null && unvoicedGap <= 10) {
            val diff = frame.midi - prev
            if (abs(diff - 12.0) < 1.4 && frame.confidence < 0.96) {
                val fixed = frame.midi - 12.0
                frame = frame.copy(midi = fixed, frequency = PitchMath.midiToFreq(fixed))
            } else if (abs(diff + 12.0) < 1.4 && frame.confidence < 0.96) {
                val fixed = frame.midi + 12.0
                frame = frame.copy(midi = fixed, frequency = PitchMath.midiToFreq(fixed))
            }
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

        // 1. 65Hz 高通滤波（去除喷麦、手持低频震动与低音喇叭串音，提升气声/假声与弱音捕获率）
        val rc = 1.0 / (2.0 * kotlin.math.PI * 65.0)
        val dt = 1.0 / max(8000.0, sampleRate)
        val alpha = rc / (rc + dt)
        val centered = DoubleArray(n)
        val cumsum = DoubleArray(n)
        var prevIn = samples[0].toDouble()
        var prevOut = 0.0
        var runningSq = 0.0
        for (i in 0 until n) {
            val cur = samples[i].toDouble()
            val y = alpha * (prevOut + cur - prevIn)
            centered[i] = y
            prevIn = cur
            prevOut = y
            runningSq += y * y
            cumsum[i] = runningSq
        }

        val rmsDb = 20.0 * log10(sqrt(runningSq / n + 1e-12) + 1e-12)
        val effectiveRmsGate = rmsDbThreshold + rmsBonusDb
        val highVoiceProbeGate = max(-58.0, effectiveRmsGate - 10.0)
        if (rmsDb < highVoiceProbeGate || runningSq < 1e-9) {
            return PitchFrame(timestamp, 0.0, 0.0, 0.0, rmsDb, false)
        }

        // FFT 快速计算自相关，并顺带统计 1800–6000Hz 唇齿咬字明亮度
        val re = DoubleArray(fftLength)
        val im = DoubleArray(fftLength)
        for (i in 0 until n) re[i] = centered[i]
        FFT.transform(re, im, inverse = false)
        var vocalBandPower = 0.0
        var artBandPower = 0.0
        val binHz = sampleRate / fftLength.toDouble()
        val halfFft = fftLength / 2
        for (i in 0 until fftLength) {
            val p = re[i] * re[i] + im[i] * im[i]
            re[i] = p
            im[i] = 0.0
            if (i in 1 until halfFft) {
                val f = i * binHz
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

        val cutoff = 0.92 * maxPeakVal
        var chosen = if (hintMidi != null) {
            keyMaxima.firstOrNull { peak ->
                if (peak.second < 0.90 * maxPeakVal) return@firstOrNull false
                val f = sampleRate / peak.first.toDouble()
                f in minFrequency..maxFrequency && abs(PitchMath.freqToMidi(f) - hintMidi) <= 3.0
            } ?: keyMaxima.firstOrNull { it.second >= cutoff } ?: keyMaxima.first()
        } else {
            keyMaxima.firstOrNull { it.second >= cutoff } ?: keyMaxima.first()
        }

        // 倍周期基频校验：若 2*tau（真实基频）自相关峰显著强于当前峰（高出 > 0.035），则判定当前峰为二次谐波并切回基频
        val doubleTau = chosen.first * 2
        if (doubleTau < maxTau) {
            val tol = max(2, kotlin.math.round(doubleTau * 0.06).toInt())
            val fundPeak = keyMaxima
                .filter { abs(it.first - doubleTau) <= tol }
                .maxByOrNull { it.second }
            if (fundPeak != null && fundPeak.second > chosen.second + 0.035) {
                chosen = fundPeak
            }
        }
        val (refinedTau, refinedClarity) = parabolicInterpolation(nsdf, chosen.first)
        if (refinedTau <= 0.0) return PitchFrame(timestamp, 0.0, 0.0, 0.0, rmsDb, false)

        val freq = sampleRate / refinedTau
        if (freq < minFrequency || freq > maxFrequency) {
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
