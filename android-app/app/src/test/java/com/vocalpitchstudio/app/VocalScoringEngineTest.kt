package com.vocalpitchstudio.app

import com.vocalpitchstudio.app.audio.LRCParser
import com.vocalpitchstudio.app.audio.RealtimePitchTracker
import com.vocalpitchstudio.app.audio.ScoringConfig
import com.vocalpitchstudio.app.audio.SongSeparationService
import com.vocalpitchstudio.app.audio.VocalScoringEngine
import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.PitchMath
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.log2
import kotlin.math.sin

class VocalScoringEngineTest {

    @Test
    fun testLrcParserMultiTimestampAndOffset() {
        val raw = """
            [ti:星光练唱]
            [ar:测试歌手]
            [offset:500]
            [00:01.00][00:10.50]第一句和重复句
            [00:05.250]第二句歌词
        """.trimIndent()
        val lrc = LRCParser.parse(raw)
        assertEquals("星光练唱", lrc.title)
        assertEquals(3, lrc.lines.size)
        assertEquals(0.5, lrc.lines[0].time, 0.02)
        assertEquals(1, lrc.activeLineIndex(5.0))
    }

    @Test
    fun testMpmSineAccuracyUnder2Cents() {
        val sr = 44_100.0
        val targetHz = 440.0
        val n = 2048
        val samples = FloatArray(n) { i -> (0.5 * sin(2.0 * PI * targetHz * i / sr)).toFloat() }
        val tracker = RealtimePitchTracker(frameSize = n)
        val fr = tracker.detectSingleFrame(samples, sr, 0.0)
        assertTrue(fr.isVoiced)
        assertTrue(fr.confidence > 0.95)
        val centsErr = abs(1200.0 * log2(fr.frequency / targetHz))
        assertTrue("Expected < 2 cents, got $centsErr", centsErr < 2.0)
    }

    @Test
    fun testSixDimensionScoringOctaveAndVibrato() {
        val hop = 0.01
        val duration = 6.0
        val count = (duration / hop).toInt()
        val refFrames = ArrayList<PitchFrame>(count)
        val userFrames = ArrayList<PitchFrame>(count)
        val octaveDown = ArrayList<PitchFrame>(count)
        val offPitch = ArrayList<PitchFrame>(count)

        for (i in 0 until count) {
            val t = i * hop
            val p1 = t in 0.5..2.5
            val p2 = t in 3.2..5.2
            if (p1 || p2) {
                val rm = if (p1) 64.0 else 67.0
                val db = if (p1) -18.0 else -12.0
                refFrames.add(PitchFrame(t, PitchMath.midiToFreq(rm), rm, 0.96, db, true))

                val vib = 0.42 * sin(2.0 * PI * 5.8 * t)
                val um = rm + 0.10 + vib
                userFrames.add(PitchFrame(t + 0.05, PitchMath.midiToFreq(um), um, 0.94, db, true))
                octaveDown.add(PitchFrame(t, PitchMath.midiToFreq(um - 12), um - 12, 0.94, db, true))
                offPitch.add(PitchFrame(t, PitchMath.midiToFreq(rm + 2.5), rm + 2.5, 0.94, db, true))
            } else {
                val silent = PitchFrame(t, 0.0, 0.0, 0.0, -80.0, false)
                refFrames.add(silent)
                userFrames.add(silent)
                octaveDown.add(silent)
                offPitch.add(silent)
            }
        }

        val phrases = SongSeparationService.segmentPhrases(refFrames, hop)
        val ref = ReferenceAnalysis("u1", "测试", duration, 44100, hop, 120.0, "C Major", "dsp_offline", refFrames, phrases)

        val good = VocalScoringEngine.evaluatePerformance(ref, userFrames)
        assertTrue("Expected >= 80, got ${good.totalScore}", good.totalScore >= 80.0)
        assertEquals(good.dimensions.totalPoints1000Raw, good.totalScore1000)
        assertTrue("Expected vibrato >= 1", good.vibratoCount >= 1)
        assertTrue("Expected articulation >= 60, got ${good.dimensions.articulation}", good.dimensions.articulation >= 60.0)
        assertEquals(listOf("音准", "节奏", "感情", "气息", "吐字", "技巧"), good.dimensions.radarItems().map { it.first })
        assertTrue("Expected non-empty diagnostics", good.diagnostics?.items?.isNotEmpty() == true)

        val oct = VocalScoringEngine.evaluatePerformance(ref, octaveDown, ScoringConfig(allowOctaveShift = true))
        assertEquals(-12, oct.octaveShiftSemitones)
        assertTrue(oct.totalScore >= 80.0)

        val bad = VocalScoringEngine.evaluatePerformance(ref, offPitch, ScoringConfig(allowOctaveShift = false))
        assertTrue(bad.dimensions.pitch < 20.0)

        // 全民K歌式实时单句容错：+180ms 延迟且偏 75 音分不应误判 Miss
        val delayed = refFrames.filter { it.isVoiced && it.time in 0.5..2.5 }.map { fr ->
            val m = fr.midi + 0.75
            PitchFrame(fr.time + 0.18, PitchMath.midiToFreq(m), m, 0.85, -25.0, true)
        }
        val (rtScore, rtRating) = VocalScoringEngine.evaluateRealtimePhrase(phrases[0], delayed)
        assertTrue("Expected non-Miss, got $rtRating ($rtScore)", rtRating != "Miss" && rtScore >= 65.0)

        // 高音弱假声 (-44 dBFS, 784 Hz = G5) 稳定捕捉不漏录
        val sr = 44_100.0
        val falsettoHz = 784.0
        val soft = FloatArray(2048) { i -> (0.009 * sin(2.0 * PI * falsettoHz * i / sr)).toFloat() }
        val softTracker = RealtimePitchTracker(frameSize = 2048)
        val softFr = softTracker.detectSingleFrame(soft, sr, 0.0)
        assertTrue("Expected soft falsetto voiced", softFr.isVoiced)
        assertTrue(abs(1200.0 * log2(softFr.frequency / falsettoHz)) < 8.0)
    }

    @Test
    fun testOnlineMusicSearchJsonParsing() {
        val json = """
            [{"id":"25642214","name":"爱错","artist":["王力宏"],"album":"心中的日月","url_id":"25642214","lyric_id":"25642214","source":"netease"}]
        """.trimIndent()
        val items = com.vocalpitchstudio.app.audio.OnlineMusicService.parseSearchJson(json, "netease")
        assertEquals(1, items.size)
        assertEquals("爱错", items[0].name)
        assertEquals("王力宏", items[0].artist)
        assertEquals("25642214", items[0].urlId)

        val directJson = """{"result":{"songs":[{"id":25642214,"name":"爱错(Live)","ar":[{"name":"王力宏"}],"al":{"name":"MUSIC-MAN"}}]}}"""
        val directItems = com.vocalpitchstudio.app.audio.OnlineMusicService.parseNeteaseCloudSearchJson(directJson)
        assertEquals(1, directItems.size)
        assertEquals("王力宏", directItems[0].artist)
        assertEquals("25642214", directItems[0].urlId)
    }
}
