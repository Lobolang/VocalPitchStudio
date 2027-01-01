package com.vocalpitchstudio.app

import com.vocalpitchstudio.app.audio.MdxNetSeparator
import kotlinx.coroutines.CancellationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.util.Random
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.sin
import kotlin.math.sqrt

class MdxNetSeparatorTest {

    @Test
    fun fft7680MatchesDirectDftAndRoundTripsAccurately() {
        val n = MdxNetSeparator.N_FFT
        val rng = Random(42L)
        val origRe = DoubleArray(n) { rng.nextGaussian() * 0.5 }
        val origIm = DoubleArray(n) { rng.nextGaussian() * 0.5 }

        val re = origRe.copyOf()
        val im = origIm.copyOf()
        MdxNetSeparator.fft7680(re, im, inverse = false)

        // Compare against exact brute-force DFT at key bins covering prime factors 3, 5, 15, 512
        val testBins = intArrayOf(0, 1, 3, 5, 15, 16, 127, 512, 1024, 2559, 3071, 4609, 7679)
        for (k in testBins) {
            var sumR = 0.0
            var sumI = 0.0
            val w = -2.0 * PI * k / n
            for (m in 0 until n) {
                val a = w * m
                val c = cos(a)
                val s = sin(a)
                sumR += origRe[m] * c - origIm[m] * s
                sumI += origRe[m] * s + origIm[m] * c
            }
            val mag = max(1.0, sqrt(sumR * sumR + sumI * sumI))
            val err = sqrt((re[k] - sumR) * (re[k] - sumR) + (im[k] - sumI) * (im[k] - sumI))
            assertTrue("Bin $k DFT mismatch: err=$err mag=$mag", err / mag < 1e-4)
        }

        // Inverse round-trip must recover original signal accurately
        MdxNetSeparator.fft7680(re, im, inverse = true)
        var maxErr = 0.0
        for (i in 0 until n) {
            val e = max(abs(re[i] - origRe[i]), abs(im[i] - origIm[i]))
            if (e > maxErr) maxErr = e
        }
        assertTrue("Round-trip max error too high: $maxErr", maxErr < 1e-4)
    }

    @Test
    fun stereoPackedForwardAndInverseMatchSeparateChannels() {
        val n = MdxNetSeparator.N_FFT
        val dimF = MdxNetSeparator.DIM_F
        val dimT = MdxNetSeparator.DIM_T
        val strideCh = dimF * dimT
        val rng = Random(12345L)

        val inL = FloatArray(n) { (rng.nextGaussian() * 0.35).toFloat() }
        val inR = FloatArray(n) { (rng.nextGaussian() * 0.35).toFloat() }
        val hann = DoubleArray(n) { i -> 0.5 * (1.0 - cos(2.0 * PI * i / n)) }

        // Reference separate FFTs for L and R
        val refLRe = DoubleArray(n) { inL[it] * hann[it] }
        val refLIm = DoubleArray(n)
        val refRRe = DoubleArray(n) { inR[it] * hann[it] }
        val refRIm = DoubleArray(n)
        MdxNetSeparator.fft7680(refLRe, refLIm, inverse = false)
        MdxNetSeparator.fft7680(refRRe, refRIm, inverse = false)

        // Stereo-packed single-FFT forward STFT
        val ws = MdxNetSeparator.Fft7680Workspace()
        val tensor = FloatArray(4 * strideCh)
        val frameT = 7
        ws.forwardStereoFrame(inL, inR, baseSample = 0, tensorData = tensor, t = frameT)

        var maxSpecErr = 0.0
        for (k in 0 until dimF) {
            val idx = k * dimT + frameT
            val e0 = abs(tensor[idx] - refLRe[k])
            val e1 = abs(tensor[strideCh + idx] - refLIm[k])
            val e2 = abs(tensor[2 * strideCh + idx] - refRRe[k])
            val e3 = abs(tensor[3 * strideCh + idx] - refRIm[k])
            maxSpecErr = max(maxSpecErr, max(max(e0, e1), max(e2, e3)))
        }
        assertTrue("Packed forward STFT max error too high: $maxSpecErr", maxSpecErr < 2e-3)

        // Reference separate IFFTs for L and R (band-limited to 0..DIM_F-1)
        val invLRe = DoubleArray(n)
        val invLIm = DoubleArray(n)
        val invRRe = DoubleArray(n)
        val invRIm = DoubleArray(n)
        for (k in 0 until dimF) {
            val idx = k * dimT + frameT
            val lr = tensor[idx].toDouble()
            val li = tensor[strideCh + idx].toDouble()
            val rr = tensor[2 * strideCh + idx].toDouble()
            val ri = tensor[3 * strideCh + idx].toDouble()
            invLRe[k] = lr; invLIm[k] = li
            invRRe[k] = rr; invRIm[k] = ri
            if (k > 0) {
                invLRe[n - k] = lr; invLIm[n - k] = -li
                invRRe[n - k] = rr; invRIm[n - k] = -ri
            }
        }
        MdxNetSeparator.fft7680(invLRe, invLIm, inverse = true)
        MdxNetSeparator.fft7680(invRRe, invRIm, inverse = true)

        // Stereo-packed single-IFFT inverse OLA
        val outL = FloatArray(n)
        val outR = FloatArray(n)
        ws.inverseStereoFrameToOla(tensor, t = frameT, outL = outL, outR = outR, outOffset = 0)

        var maxTimeErr = 0.0
        for (i in 0 until n) {
            val expL = invLRe[i] * hann[i]
            val expR = invRRe[i] * hann[i]
            val e = max(abs(outL[i] - expL), abs(outR[i] - expR))
            if (e > maxTimeErr) maxTimeErr = e
        }
        assertTrue("Packed inverse ISTFT max error too high: $maxTimeErr", maxTimeErr < 1e-4)
    }

    @Test
    fun trimmedHannOverlapHasZeroEdgeBleedAndSmoothUnityPartition() {
        val ov = MdxNetSeparator.overlapAudioLen
        val trim = MdxNetSeparator.TRIM_T * MdxNetSeparator.HOP
        val fade = MdxNetSeparator.buildTrimmedHannFadeIn(ov, trim)

        assertEquals(ov, fade.size)
        for (i in 0 until trim) {
            assertEquals("Left edge must be 0 to trim U-Net boundary", 0f, fade[i], 1e-6f)
        }
        for (i in (ov - trim) until ov) {
            assertEquals("Right edge must be 1 to trim previous U-Net boundary", 1f, fade[i], 1e-6f)
        }
        assertEquals("Midpoint must be 0.5", 0.5f, fade[ov / 2], 1e-3f)
        for (i in 1 until ov) {
            assertTrue("Fade curve must be monotonically non-decreasing at $i", fade[i] >= fade[i - 1] - 1e-6f)
        }
    }

    @Test
    fun separateStreamingHonorsCancellationImmediately() {
        val dummy = File("non_existent_dummy.onnx")
        try {
            MdxNetSeparator.separateStreaming(
                modelFile = dummy,
                inputPcm = dummy,
                outVocPcm = dummy,
                outAccPcm = dummy,
                sampleRate = 44100,
                totalFrames = 44100,
                isCancelled = { true }
            )
            fail("Expected CancellationException when isCancelled() is true")
        } catch (_: CancellationException) {
            // Expected immediate cooperative cancellation
        }
    }
}
