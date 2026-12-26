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
    private val minFrequency: Double = 75.0,
    private val maxFrequency: Double = 1150.0,
    private val clarityThreshold: Double = 0.72,
    private val rmsDbThreshold: Double = -45.0
) {
    private val fftLength: Int = run {
        var n = 1
        while (n < frameSize * 2) n = n shl 1
        n
    }

    private var prevMidi: Double? = null
    private var unvoicedGap: Int = 0
    private val recentMidis = ArrayDeque<Double>(4)

    fun resetState() {
        prevMidi = null
        unvoicedGap = 0
        recentMidis.clear()
    }

    fun processRealtimeFrame(samples: FloatArray, sampleRate: Double, timestamp: Double): PitchFrame {
        var frame = detectSingleFrame(samples, sampleRate, timestamp)
        if (!frame.isVoiced || frame.midi <= 0.0) {
            unvoicedGap += 1
            if (unvoicedGap > 6) {
                prevMidi = null
                recentMidis.clear()
            }
            return frame
        }

        val prev = prevMidi
        if (prev != null && unvoicedGap <= 4) {
            val diff = frame.midi - prev
            if (abs(diff - 12.0) < 1.2 && frame.confidence < 0.95) {
                val fixed = frame.midi - 12.0
                frame = frame.copy(midi = fixed, frequency = PitchMath.midiToFreq(fixed))
            } else if (abs(diff + 12.0) < 1.2 && frame.confidence < 0.95) {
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

    fun detectSingleFrame(samples: FloatArray, sampleRate: Double, timestamp: Double): PitchFrame {
        val n = min(samples.size, frameSize)
        if (n < 256) return PitchFrame(timestamp, 0.0, 0.0, 0.0, -90.0, false)

        var sumSq = 0.0
        var sum = 0.0
        for (i in 0 until n) {
            val v = samples[i].toDouble()
            sum += v
            sumSq += v * v
        }
        val rmsDb = 20.0 * log10(sqrt(sumSq / n + 1e-12) + 1e-12)
        if (rmsDb < rmsDbThreshold) {
            return PitchFrame(timestamp, 0.0, 0.0, 0.0, rmsDb, false)
        }

        val mean = sum / n
        val centered = DoubleArray(n)
        val cumsum = DoubleArray(n)
        var runningSq = 0.0
        for (i in 0 until n) {
            val c = samples[i].toDouble() - mean
            centered[i] = c
            runningSq += c * c
            cumsum[i] = runningSq
        }
        if (runningSq < 1e-8) {
            return PitchFrame(timestamp, 0.0, 0.0, 0.0, rmsDb, false)
        }

        // FFT 快速计算自相关
        val re = DoubleArray(fftLength)
        val im = DoubleArray(fftLength)
        for (i in 0 until n) re[i] = centered[i]
        FFT.transform(re, im, inverse = false)
        for (i in 0 until fftLength) {
            re[i] = re[i] * re[i] + im[i] * im[i]
            im[i] = 0.0
        }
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

        val maxPeakVal = keyMaxima.maxOfOrNull { it.second } ?: 0.0
        if (keyMaxima.isEmpty() || maxPeakVal < clarityThreshold) {
            return PitchFrame(timestamp, 0.0, 0.0, max(0.0, maxPeakVal), rmsDb, false)
        }

        val cutoff = 0.88 * maxPeakVal
        val chosen = keyMaxima.firstOrNull { it.second >= cutoff } ?: keyMaxima.first()
        val (refinedTau, refinedClarity) = parabolicInterpolation(nsdf, chosen.first)
        if (refinedTau <= 0.0) return PitchFrame(timestamp, 0.0, 0.0, 0.0, rmsDb, false)

        val freq = sampleRate / refinedTau
        if (freq < minFrequency || freq > maxFrequency) {
            return PitchFrame(timestamp, 0.0, 0.0, refinedClarity, rmsDb, false)
        }

        val midi = PitchMath.freqToMidi(freq)
        return PitchFrame(timestamp, freq, midi, min(1.0, max(0.0, refinedClarity)), rmsDb, true)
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
