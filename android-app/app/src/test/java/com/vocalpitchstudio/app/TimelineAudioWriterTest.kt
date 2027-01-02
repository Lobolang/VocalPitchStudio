package com.vocalpitchstudio.app

import com.vocalpitchstudio.app.audio.AtomicWavPassWriter
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlin.math.sin

class TimelineAudioWriterTest {

    private fun makeSineShorts(freq: Double, durationSec: Double, sampleRate: Int, amp: Double = 0.5): ShortArray {
        val count = (durationSec * sampleRate).roundToInt()
        return ShortArray(count) { i ->
            (amp * 32767.0 * sin(2.0 * PI * freq * i / sampleRate)).roundToInt().coerceIn(-32767, 32767).toShort()
        }
    }

    private fun readWavPcm(file: File): Pair<Int, ShortArray> {
        val bytes = file.readBytes()
        assertTrue(bytes.size >= 44)
        val hdr = ByteBuffer.wrap(bytes, 0, 44).order(ByteOrder.LITTLE_ENDIAN)
        val sr = hdr.getInt(24)
        val dataSize = hdr.getInt(40)
        assertEquals(bytes.size - 44, dataSize)
        val sampleCount = dataSize / 2
        val pcm = ShortArray(sampleCount)
        val dataBuf = ByteBuffer.wrap(bytes, 44, dataSize).order(ByteOrder.LITTLE_ENDIAN)
        for (i in 0 until sampleCount) pcm[i] = dataBuf.short
        return sr to pcm
    }

    @Test
    fun forwardSeekZeroFillsAndAlignsPostSeekAudio() {
        val sr = 44_100
        val file = File.createTempFile("vps_seek_fwd_", ".wav")
        try {
            val writer = AtomicWavPassWriter(sr)
            val gen = writer.openSession(file)
            // 0..1s: 440Hz
            val seg1 = makeSineShorts(440.0, 1.0, sr, amp = 0.5)
            writer.writeShorts(seg1, seg1.size, ownerGen = gen)
            // Simulate tapping +10s: jump from 1.0s to 11.0s
            writer.seekOrZeroFillToSample(11L * sr, ownerGen = gen)
            // 11..12s: 880Hz
            val seg2 = makeSineShorts(880.0, 1.0, sr, amp = 0.6)
            writer.writeShorts(seg2, seg2.size, ownerGen = gen)
            writer.close(gen)

            val (readSr, pcm) = readWavPcm(file)
            assertEquals(sr, readSr)
            assertEquals(12 * sr, pcm.size)

            val firstPeak = (0.2 * sr).toInt().until((0.8 * sr).toInt()).maxOf { abs(pcm[it].toInt()) }
            assertTrue("Pre-seek audio should have energy", firstPeak > 10_000)

            val gapPeak = (1 * sr).until(11 * sr).maxOf { abs(pcm[it].toInt()) }
            assertEquals("Skipped +10s gap must be exact silence", 0, gapPeak)

            val postPeak = (11.2 * sr).toInt().until((11.8 * sr).toInt()).maxOf { abs(pcm[it].toInt()) }
            assertTrue("Post-seek audio should align at 11..12s", postPeak > 12_000)
        } finally {
            file.delete()
        }
    }

    @Test
    fun backwardSeekTruncatesOldTailAndOverwritesCleanly() {
        val sr = 44_100
        val file = File.createTempFile("vps_seek_bwd_", ".wav")
        try {
            val writer = AtomicWavPassWriter(sr)
            val gen = writer.openSession(file)
            val initial = makeSineShorts(300.0, 3.0, sr, amp = 0.2)
            writer.writeShorts(initial, initial.size, ownerGen = gen)

            // Rewind to 1.0s and re-sing 0.5s
            writer.truncateToSample(1L * sr, ownerGen = gen)
            val redo = makeSineShorts(600.0, 0.5, sr, amp = 0.8)
            writer.writeShorts(redo, redo.size, ownerGen = gen)
            writer.close(gen)

            val (_, pcm) = readWavPcm(file)
            assertEquals((1.5 * sr).roundToInt(), pcm.size)

            val beforePeak = (0.1 * sr).toInt().until((0.9 * sr).toInt()).maxOf { abs(pcm[it].toInt()) }
            val afterPeak = (1.1 * sr).toInt().until((1.4 * sr).toInt()).maxOf { abs(pcm[it].toInt()) }
            assertTrue(beforePeak < 8_000)
            assertTrue(afterPeak > 20_000)
        } finally {
            file.delete()
        }
    }

    @Test
    fun rotatePassKeepsActiveSessionWritableWhileNewSessionBlocksStaleWriter() {
        val sr = 44_100
        val fileA = File.createTempFile("vps_pass_a_", ".wav")
        val fileB = File.createTempFile("vps_pass_b_", ".wav")
        val fileC = File.createTempFile("vps_pass_c_", ".wav")
        try {
            val writer = AtomicWavPassWriter(sr)
            val gen1 = writer.openSession(fileA)
            val chunk = makeSineShorts(440.0, 0.25, sr, amp = 0.5)
            writer.writeShorts(chunk, chunk.size, ownerGen = gen1)

            // Rotate within same session (A-B pass 2): gen1 must still write to fileB
            writer.rotatePass(fileB)
            writer.writeShorts(chunk, chunk.size, ownerGen = gen1)
            assertEquals(chunk.size.toLong(), writer.writtenSampleCount(gen1))

            // Open brand-new session (e.g. one-tap restart): stale gen1 must NOT write or close fileC
            val gen2 = writer.openSession(fileC)
            writer.writeShorts(chunk, chunk.size, ownerGen = gen1)
            assertEquals(0L, writer.writtenSampleCount(gen2))
            writer.close(gen1) // must be ignored!
            writer.writeShorts(chunk, chunk.size, ownerGen = gen2)
            assertEquals(chunk.size.toLong(), writer.writtenSampleCount(gen2))
            writer.close(gen2)

            val (_, pcmB) = readWavPcm(fileB)
            val (_, pcmC) = readWavPcm(fileC)
            assertEquals(chunk.size, pcmB.size)
            assertEquals(chunk.size, pcmC.size)
        } finally {
            fileA.delete()
            fileB.delete()
            fileC.delete()
        }
    }
}
