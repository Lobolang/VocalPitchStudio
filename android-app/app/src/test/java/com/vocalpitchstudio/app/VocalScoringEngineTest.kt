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

    @Test
    fun testOriginalVocalWithBleedAndHarmonicSpikesScoresOver940() {
        val hop = 0.01
        val duration = 12.0
        val count = (duration / hop).toInt()
        val lagSec = 0.16

        val refFrames = ArrayList<PitchFrame>(count)
        val userFrames = ArrayList<PitchFrame>(count)
        for (i in 0 until count) {
            val t = i * hop
            val targetMidi: Double?
            val targetDb: Double
            when {
                t in 1.2..3.6 -> {
                    targetMidi = if (t < 2.2) 50.0 else 54.0
                    targetDb = -18.0
                }
                t in 4.4..7.0 -> {
                    val base = if (t < 5.6) 57.0 else 61.0
                    val vib = if (t >= 5.8) 0.40 * sin(2.0 * PI * 5.5 * t) else 0.0
                    targetMidi = base + vib
                    targetDb = -15.0
                }
                t in 8.0..10.6 -> {
                    val base = if (t < 9.2) 64.0 else 66.0
                    val vib = if (t >= 9.3) 0.45 * sin(2.0 * PI * 5.6 * t) else 0.0
                    targetMidi = base + vib
                    targetDb = -12.0
                }
                else -> {
                    targetMidi = null
                    targetDb = -72.0
                }
            }
            if (targetMidi != null) {
                refFrames.add(PitchFrame(t, PitchMath.midiToFreq(targetMidi), targetMidi, 0.94, targetDb, true, 0.68))
                val isSpike = (targetMidi < 55.0) && (i % 20 == 0)
                val um = if (isSpike) targetMidi + 12.0 else targetMidi
                userFrames.add(PitchFrame(t + lagSec, PitchMath.midiToFreq(um), um, 0.91, targetDb, true, 0.72))
            } else {
                refFrames.add(PitchFrame(t, 0.0, 0.0, 0.0, -80.0, false))
                val isPreBleed = (t in 4.0..4.38) || (t in 7.6..7.98)
                val isViolin = t in 0.2..0.9
                when {
                    isViolin -> userFrames.add(PitchFrame(t + lagSec, PitchMath.midiToFreq(83.0), 83.0, 0.80, -26.0, true))
                    isPreBleed -> userFrames.add(PitchFrame(t + lagSec, PitchMath.midiToFreq(60.0), 60.0, 0.72, -28.0, true))
                    else -> userFrames.add(PitchFrame(t + lagSec, 0.0, 0.0, 0.0, -80.0, false))
                }
            }
        }

        val phrases = SongSeparationService.segmentPhrases(refFrames, hop)
        val ref = ReferenceAnalysis("orig-bench", "原唱基准回归", duration, 44100, hop, 76.0, "D Major", "ai_mdx", refFrames, phrases, SongSeparationService.CURRENT_ANALYSIS_VERSION)
        val report = VocalScoringEngine.evaluatePerformance(ref, userFrames)

        assertTrue("Expected >= 940, got ${report.totalScore1000}", report.totalScore1000 >= 940)
        assertTrue("Expected rhythm >= 95, got ${report.dimensions.rhythm}", report.dimensions.rhythm >= 95.0)
        assertTrue("Expected breath >= 92, got ${report.dimensions.breathStability}", report.dimensions.breathStability >= 92.0)
        assertTrue("Expected highestNote != B5, got ${report.highestNote}", report.highestNote != "B5")
        val lowReg = report.diagnostics?.registers?.firstOrNull()
        if (lowReg != null) {
            assertTrue("Expected low register bias < 15c, got ${lowReg.signedCentBias}", abs(lowReg.signedCentBias) < 15.0)
        }
        report.diagnostics?.items?.forEach { item ->
            assertTrue("Duplicate phrase label found: ${item.body}", !item.body.contains("句 第"))
        }
    }

    @Test
    fun testMpmResistsSecondHarmonicAndReferenceCleanerRemovesOctaveSpike() {
        val sr = 44_100.0
        val f0 = 146.83
        val samples = FloatArray(2048) { i ->
            val phase = 2.0 * PI * f0 * i / sr
            (0.35 * sin(phase) + 0.65 * sin(2.0 * phase) + 0.20 * sin(3.0 * phase)).toFloat()
        }
        val tracker = RealtimePitchTracker(frameSize = 2048)
        val fr = tracker.detectSingleFrame(samples, sr, 0.0)
        assertTrue(fr.isVoiced)
        val centsErr = abs(1200.0 * log2(fr.frequency / f0))
        assertTrue("Expected fundamental D3, got centsErr=$centsErr", centsErr < 25.0)

        val spiked = List(60) { k ->
            val m = if (k == 25 || k == 26) 72.0 else 60.0
            PitchFrame(k * 0.01, PitchMath.midiToFreq(m), m, 0.85, -16.0, true)
        }
        val cleaned = SongSeparationService.cleanReferenceOctaveOutliers(spiked)
        assertEquals(60.0, cleaned[25].midi, 0.2)
        assertEquals(60.0, cleaned[26].midi, 0.2)

        val lrc = LRCParser.parse("[00:00.00]作词：测试\n[00:10.00]假如爱有天意 终究会在一起\n[00:18.00]下一句歌词")
        assertEquals(2, lrc.singingLines().size)
        assertEquals("假如爱有天意 终究会在一起", lrc.lyricsInSpan(13.0, 16.0))
    }

    @Test
    fun testV221SustainedOctaveCleanerDoublePeriodAndDebugLog() {
        val sr = 44_100.0
        val f0 = 146.83
        val samples = FloatArray(2048) { i ->
            val phase = 2.0 * PI * f0 * i / sr
            (0.22 * sin(phase) + 0.95 * sin(2.0 * phase) + 0.25 * sin(3.0 * phase)).toFloat()
        }
        val tracker = RealtimePitchTracker(frameSize = 2048)
        val fr = tracker.detectSingleFrame(samples, sr, 0.0)
        assertTrue(fr.isVoiced)
        val centsErr = abs(1200.0 * log2(fr.frequency / f0))
        assertTrue("Expected fundamental D3, got $centsErr", centsErr < 25.0)

        val longRef = List(400) { k ->
            val m = when {
                k in 300 until 360 -> 84.0
                k % 100 < 50 -> 55.0
                else -> 69.0
            }
            PitchFrame(k * 0.01, PitchMath.midiToFreq(m), m, 0.90, -15.0, true)
        }
        val cleaned = SongSeparationService.cleanReferenceOctaveOutliers(longRef)
        assertEquals(72.0, cleaned[330].midi, 0.2)

        val hop = 0.01
        val refFrames = ArrayList<PitchFrame>(800)
        val usrFrames = ArrayList<PitchFrame>(800)
        for (i in 0 until 800) {
            val t = i * hop
            val inP1 = t in 0.5..2.5
            val inP2 = t in 3.2..5.2
            val inP3 = t in 5.8..7.5
            if (inP1 || inP2 || inP3) {
                val rm = if (inP1) 57.0 else if (inP2) 64.0 else 67.0
                val db = if (inP1) -20.0 else if (inP2) -15.0 else -11.0
                refFrames.add(PitchFrame(t, PitchMath.midiToFreq(rm), rm, 0.95, db, true, 0.7))
                val um = if (inP3 && (i % 5 < 3)) rm + 12.0 else rm
                val uDb = -16.0 + (db + 16.0) * 0.55
                usrFrames.add(PitchFrame(t + 0.15, PitchMath.midiToFreq(um), um, 0.90, uDb, true, 0.7))
            } else {
                val silent = PitchFrame(t, 0.0, 0.0, 0.0, -80.0, false)
                refFrames.add(silent)
                usrFrames.add(silent)
            }
        }
        val phrases = SongSeparationService.segmentPhrases(refFrames, hop)
        val ref = ReferenceAnalysis("v221-test", "八度与诊断日志回归", 8.0, 44100, hop, 90.0, "A Minor", "ai_mdx", refFrames, phrases, SongSeparationService.CURRENT_ANALYSIS_VERSION)
        val report = VocalScoringEngine.evaluatePerformance(ref, usrFrames, ScoringConfig(allowOctaveShift = true))
        assertTrue("Expected pitch >= 95, got ${report.dimensions.pitch}", report.dimensions.pitch >= 95.0)
        assertTrue("Expected expression >= 88, got ${report.dimensions.expression}", report.dimensions.expression >= 88.0)

        val log = VocalScoringEngine.buildDebugDiagnosticLog(report, ref)
        assertTrue(log.contains("VocalPitchStudio Debug Log"))
        assertTrue(log.contains("RawDiff"))
        assertTrue(log.contains("SubOct & High"))
        assertTrue(log.contains("RefMidi"))
        assertTrue(log.contains("UsrMidi"))
        assertTrue(log.contains("Lowest Phrases"))
    }

    @Test
    fun testV230SwipeResistsSubharmonicHarmonyDropAndBidirectionalCleaner() {
        val sr = 44_100.0
        val n = 2048
        val tracker = RealtimePitchTracker(frameSize = n)

        val lead1 = 311.13
        val chorusSamples = FloatArray(n) { i ->
            val t = i / sr
            val v = 0.8 * sin(2 * PI * lead1 * t) + 0.7 * sin(2 * PI * 2 * lead1 * t) + 0.45 * sin(2 * PI * 3 * lead1 * t) +
                0.4 * sin(2 * PI * 392.0 * t) + 0.3 * sin(2 * PI * 784.0 * t) + 0.4 * sin(2 * PI * 80.0 * t)
            (v * 0.25).toFloat()
        }
        val fr1 = tracker.detectSingleFrame(chorusSamples, sr, 0.0)
        assertTrue(fr1.isVoiced)
        assertTrue("Expected D#4, got ${fr1.frequency}Hz", abs(1200.0 * log2(fr1.frequency / lead1)) < 35.0)

        val lead2 = 207.65
        val fifthSamples = FloatArray(n) { i ->
            val t = i / sr
            val v = 0.75 * sin(2 * PI * lead2 * t) + 0.85 * sin(2 * PI * 2 * lead2 * t) + 0.5 * sin(2 * PI * 3 * lead2 * t) +
                0.38 * sin(2 * PI * 311.13 * t) + 0.3 * sin(2 * PI * 622.25 * t)
            (v * 0.25).toFloat()
        }
        val fr2 = tracker.detectSingleFrame(fifthSamples, sr, 0.0)
        assertTrue(fr2.isVoiced)
        assertTrue("Expected G#3, got ${fr2.frequency}Hz", abs(1200.0 * log2(fr2.frequency / lead2)) < 35.0)

        val mixedRef = List(500) { k ->
            val (m, conf) = when {
                k in 100 until 150 -> 44.0 to 0.85
                k in 200 until 210 -> 39.0 to 0.82
                k in 180 until 230 -> 63.0 to 0.92
                k in 300 until 350 -> 86.0 to 0.88
                k in 420 until 425 -> 85.0 to 0.65
                else -> (if (k % 80 < 40) 58.0 else 68.0) to 0.92
            }
            PitchFrame(k * 0.01, PitchMath.midiToFreq(m), m, conf, -15.0, true)
        }
        val cleaned = SongSeparationService.cleanReferenceOctaveOutliers(mixedRef)
        assertEquals(56.0, cleaned[125].midi, 0.3)
        assertEquals(63.0, cleaned[205].midi, 0.3)
        assertEquals(74.0, cleaned[325].midi, 0.3)
        assertTrue("Expected sibilant C#6 unvoiced", !cleaned[422].isVoiced)

        val lrc = LRCParser.parse("[00:00.00]第一句歌词\n[00:05.00]第二句歌词\n[00:10.00]第三句歌词\n[00:15.00]第四句歌词")
        val longChorus = List(1800) { k ->
            val t = k * 0.01
            val isDip = abs(t - 5.0) < 0.08 || abs(t - 10.0) < 0.08 || abs(t - 15.0) < 0.08
            PitchFrame(t, PitchMath.midiToFreq(64.0), 64.0, 0.9, if (isDip) -38.0 else -14.0, !isDip)
        }
        val splitPhrases = SongSeparationService.segmentPhrases(longChorus, 0.01, lrc)
        assertTrue("Expected >= 3 split phrases, got ${splitPhrases.size}", splitPhrases.size >= 3)

        val hop = 0.01
        val refF = ArrayList<PitchFrame>(1000)
        val fastGood = ArrayList<PitchFrame>(1000)
        val offKeyFlat = ArrayList<PitchFrame>(1000)
        for (i in 0 until 1000) {
            val t = i * hop
            val pIdx = (t / 2.5).toInt()
            val localT = t - pIdx * 2.5
            if (localT in 0.3..2.2) {
                val noteStep = ((localT - 0.3) / 0.25).toInt()
                val rm = 60.0 + if (noteStep % 2 == 0) 0.0 else 5.0
                val db = -21.0 + pIdx * 3.6
                refF.add(PitchFrame(t, PitchMath.midiToFreq(rm), rm, 0.95, db, true, 0.7))
                val uIdx = minOf(999, i + 2)
                val uLocal = uIdx * hop - pIdx * 2.5
                val uStep = maxOf(0, ((uLocal - 0.3) / 0.25).toInt())
                val umGood = 60.0 + if (uStep % 2 == 0) 0.0 else 5.0
                val uDbComp = -16.0 + kotlin.math.tanh((db + 16.0) / 5.0) * 5.2
                fastGood.add(PitchFrame(t, PitchMath.midiToFreq(umGood), umGood, 0.92, uDbComp, true, 0.7))
                offKeyFlat.add(PitchFrame(t, PitchMath.midiToFreq(rm + 2.5), rm + 2.5, 0.92, -18.0, true, 0.7))
            } else {
                val s = PitchFrame(t, 0.0, 0.0, 0.0, -80.0, false)
                refF.add(s); fastGood.add(s); offKeyFlat.add(s)
            }
        }
        val phs = SongSeparationService.segmentPhrases(refF, hop)
        val refObj = ReferenceAnalysis("v230-rnb", "快速R&B与区分度回归", 10.0, 44100, hop, 96.0, "C Major", "ai_mdx", refF, phs, SongSeparationService.CURRENT_ANALYSIS_VERSION)
        val goodRep = VocalScoringEngine.evaluatePerformance(refObj, fastGood)
        val badRep = VocalScoringEngine.evaluatePerformance(refObj, offKeyFlat, ScoringConfig(allowOctaveShift = false))
        assertTrue("Expected pitch >= 95, got ${goodRep.dimensions.pitch}", goodRep.dimensions.pitch >= 95.0)
        assertTrue("Expected expression >= 90, got ${goodRep.dimensions.expression}", goodRep.dimensions.expression >= 90.0)
        assertTrue("Expected offKey pitch < 25, got ${badRep.dimensions.pitch}", badRep.dimensions.pitch < 25.0)
        assertTrue("Expected flat expression < 65, got ${badRep.dimensions.expression}", badRep.dimensions.expression < 65.0)
    }

    @Test
    fun testV240AIExtensionsCoachLinksAndSafeDefaults() {
        val snap = com.vocalpitchstudio.app.audio.AIExtensionSnapshot()
        assertTrue("Soft speaker gate must default to false to preserve existing behavior", !snap.enableSoftVoiceSpeakerGate)
        assertTrue("Coach should be unconfigured without API key", !snap.isCoachConfigured)

        val links = com.vocalpitchstudio.app.audio.AIVocalCoachService.extractTimestampLinks(
            "重点问题在 [02:46 第19句] 与 [03:05 第21句]，复述 02:46 应去重。"
        )
        assertEquals(2, links.size)
        assertEquals(166.0, links[0].seconds, 0.1)
        assertEquals(185.0, links[1].seconds, 0.1)

        val ep = com.vocalpitchstudio.app.audio.AIVocalCoachService.normalizedEndpoint("https://api.deepseek.com/v1/")
        assertEquals("https://api.deepseek.com/v1/chat/completions", ep)
    }

    @Test
    fun testV241CoachMarkdownRawSecondsAndLiveSegmentMatching() {
        val sampleMd = """
            # 本场复盘
            ## 1. 本场核心短板定位
            - `[184.2 第33句]` 音高平均 **-41¢**，且 `other>150c=22.9%`
            1. **换声区降 Key 扒唱**：先用 0.85x 慢速跟练
            ---
            > 注意放松喉咙
        """.trimIndent()
        val blocks = com.vocalpitchstudio.app.ui.AICoachMarkdownParser.parseBlocks(sampleMd)
        assertEquals(6, blocks.size)
        assertTrue(blocks[0] is com.vocalpitchstudio.app.ui.AICoachMarkdownBlock.Heading)
        assertTrue(blocks[1] is com.vocalpitchstudio.app.ui.AICoachMarkdownBlock.Heading)
        val bullet = blocks[2] as com.vocalpitchstudio.app.ui.AICoachMarkdownBlock.Bullet
        val spans = com.vocalpitchstudio.app.ui.AICoachMarkdownParser.parseInlineSpans(bullet.text)
        assertTrue("Expected normalized timestamp 03:04 第33句 in $spans", spans.contains(com.vocalpitchstudio.app.ui.AICoachInlineSpan.Timestamp("03:04 第33句")))
        assertTrue(spans.contains(com.vocalpitchstudio.app.ui.AICoachInlineSpan.Bold("-41¢")))
        assertTrue(spans.contains(com.vocalpitchstudio.app.ui.AICoachInlineSpan.Code("other>150c=22.9%")))

        val rawLinks = com.vocalpitchstudio.app.audio.AIVocalCoachService.extractTimestampLinks(
            "重点在 `[184.2 第33句]` 和 `[210.3 第38句]`，以及 [03:04] 去重。"
        )
        assertEquals(2, rawLinks.size)
        assertEquals("03:04 第33句", rawLinks[0].label)
        assertEquals(184.2, rawLinks[0].seconds, 0.1)
        assertEquals("03:30 第38句", rawLinks[1].label)
        assertEquals(210.3, rawLinks[1].seconds, 0.1)

        // Live 片段「歌词 + 旋律双重定位」与片段打分回归
        val hop = 0.01
        val songDur = 40.0
        val totalN = (songDur / hop).toInt()
        fun melodyA(lt: Double): Double = when {
            lt < 2.0 -> 60.0
            lt < 4.0 -> 62.0
            lt < 5.5 -> 64.0
            else -> 62.0
        }
        fun melodyB(lt: Double): Double = when {
            lt < 2.0 -> 67.0
            lt < 4.0 -> 71.0
            lt < 5.5 -> 74.0
            else -> 72.0
        }
        data class Seg(val s: Double, val e: Double, val lyr: String, val fn: (Double) -> Double)
        val specs = listOf(
            Seg(2.0, 9.0, "北风吹过寂寞的夜空", ::melodyA),
            Seg(11.0, 18.0, "多少不能原谅的错 却不能重来", ::melodyB),
            Seg(20.0, 27.0, "窗外雨声敲打着回忆", ::melodyA),
            Seg(29.0, 36.0, "我从哪里起飞 爱错爱错", ::melodyB)
        )
        val songFrames = ArrayList<PitchFrame>(totalN)
        for (i in 0 until totalN) {
            val t = i * hop
            val seg = specs.firstOrNull { t in it.s..it.e }
            if (seg != null) {
                val m = seg.fn(t - seg.s)
                songFrames.add(PitchFrame(t, PitchMath.midiToFreq(m), m, 0.96, -16.0, true, 0.72))
            } else {
                songFrames.add(PitchFrame(t, 0.0, 0.0, 0.0, -80.0, false))
            }
        }
        val songPhrases = specs.mapIndexed { idx, seg ->
            val sub = songFrames.filter { it.time in seg.s..seg.e }
            val notes = SongSeparationService.quantizeNotes(sub, hop)
            com.vocalpitchstudio.app.model.VocalPhrase(idx, seg.s, seg.e, seg.lyr, notes)
        }
        val songRef = ReferenceAnalysis("seg-test-song", "爱错", songDur, 44100, hop, 90.0, "C Major", "ai_mdx", songFrames, songPhrases)

        val clipFrames = ArrayList<PitchFrame>(900)
        for (i in 0 until 900) {
            val t = i * hop
            if (t in 1.0..8.0) {
                val m = melodyA(t - 1.0) + 0.08
                clipFrames.add(PitchFrame(t, PitchMath.midiToFreq(m), m, 0.95, -16.0, true, 0.70))
            } else {
                clipFrames.add(PitchFrame(t, 0.0, 0.0, 0.0, -80.0, false))
            }
        }
        val clipAna = ReferenceAnalysis("clip-1", "主歌二片段", 9.0, 44100, hop, 90.0, "C Major", "ai_mdx", clipFrames, SongSeparationService.segmentPhrases(clipFrames, hop))

        val match = com.vocalpitchstudio.app.audio.LiveSegmentMatcher.matchClipSync(
            clipAnalysis = clipAna,
            songReference = songRef,
            recognizedLyrics = "窗外雨声敲打这回忆"
        )
        assertTrue(match.isPartialClip)
        val top = match.candidates.firstOrNull()
        assertTrue(top != null)
        assertEquals(2, top!!.startPhraseIdx)
        assertEquals(19.0, top.offsetSec, 0.15)
        assertTrue("Expected lyricScore > 60, got ${top.lyricScore}", top.lyricScore > 60.0)

        val evalOut = com.vocalpitchstudio.app.audio.LiveSegmentMatcher.evaluateSegment(
            clipAnalysis = clipAna,
            songReference = songRef,
            candidate = top,
            segmentOnlyMode = true
        )
        assertTrue("Expected segment score >= 850, got ${evalOut.report.totalScore1000}", evalOut.report.totalScore1000 >= 850)
        assertEquals(1, evalOut.report.phrases.size)
        assertEquals("窗外雨声敲打着回忆", evalOut.report.phrases.first().lyric)
        assertEquals(19.0, evalOut.userAudioOffsetSec, 0.15)

        val hits = com.vocalpitchstudio.app.audio.LiveSegmentMatcher.searchPhrasesByKeyword("原谅的错", songPhrases)
        assertEquals(1, hits.firstOrNull()?.first)
    }

    @Test
    fun testV242ABSegmentSlicingAndSungRangeDetection() {
        val hop = 0.01
        val songDur = 40.0
        val totalN = (songDur / hop).toInt()
        data class Sp(val s: Double, val e: Double, val m: Double, val lyr: String)
        val spans = listOf(
            Sp(2.0, 9.0, 62.0, "第一段主歌"),
            Sp(11.0, 18.0, 65.0, "第二段主歌"),
            Sp(20.0, 27.0, 69.0, "高潮副歌A-B精练"),
            Sp(29.0, 36.0, 67.0, "尾声收尾")
        )
        val songFrames = ArrayList<PitchFrame>(totalN)
        for (i in 0 until totalN) {
            val t = i * hop
            val sp = spans.firstOrNull { t in it.s..it.e }
            if (sp != null) {
                songFrames.add(PitchFrame(t, PitchMath.midiToFreq(sp.m), sp.m, 0.96, -16.0, true, 0.72))
            } else {
                songFrames.add(PitchFrame(t, 0.0, 0.0, 0.0, -80.0, false))
            }
        }
        val songPhrases = spans.mapIndexed { idx, sp ->
            val sub = songFrames.filter { it.time in sp.s..sp.e }
            com.vocalpitchstudio.app.model.VocalPhrase(idx, sp.s, sp.e, sp.lyr, SongSeparationService.quantizeNotes(sub, hop))
        }
        val songRef = ReferenceAnalysis("ab-test-song", "测试精练曲", songDur, 44100, hop, 92.0, "C Major", "ai_mdx", songFrames, songPhrases)

        val abUserFrames = (2000..2700).map { i ->
            val t = i * hop
            val m = 69.0 + 0.06
            PitchFrame(t, PitchMath.midiToFreq(m), m, 0.95, -16.0, true, 0.72)
        }

        val fullRep = VocalScoringEngine.evaluatePerformance(songRef, abUserFrames)
        assertTrue("Expected full score < 500 for 1/4 song, got ${fullRep.totalScore1000}", fullRep.totalScore1000 < 500)

        val (abRep, slicedRef) = VocalScoringEngine.evaluateSegmentPerformance(
            reference = songRef,
            userFrames = abUserFrames,
            startTime = 19.8,
            endTime = 27.2,
            label = "A-B",
            userAudioOffsetSec = 19.8,
            recordedPlaybackRate = 0.75
        )
        assertTrue(abRep.isSegmentReport)
        assertTrue("Expected A-B score >= 850, got ${abRep.totalScore1000}", abRep.totalScore1000 >= 850)
        assertTrue(abRep.dimensions.completeness >= 90.0)
        assertEquals(1, abRep.phrases.size)
        assertEquals("高潮副歌A-B精练", abRep.phrases.first().lyric)
        assertEquals(19.8, abRep.userAudioOffsetSec ?: 0.0, 0.01)
        assertEquals(0.75, abRep.recordedPlaybackRate ?: 0.0, 0.01)
        assertEquals(1, slicedRef.phrases.size)
        assertTrue(abRep.title.contains("A-B"))

        val halfSlice = VocalScoringEngine.sliceReference(songRef, 22.0, 25.0, "A-B")
        assertEquals(1, halfSlice.phrases.size)
        assertEquals(22.0, halfSlice.phrases[0].startTime, 0.05)
        assertEquals(25.0, halfSlice.phrases[0].endTime, 0.05)

        val sung = VocalScoringEngine.detectSungRange(songRef, abUserFrames)
        assertTrue(sung != null)
        assertEquals(1, sung!!.sungPhraseCount)
        assertEquals(4, sung.totalPhraseCount)
        assertEquals(3, sung.firstPhraseNumber)
        assertEquals(3, sung.lastPhraseNumber)
    }

    @Test
    fun testV243SixDimensionCalibrationAndCoachGrounding() {
        val hop = 0.01
        val dur = 18.0
        val totalN = (dur / hop).toInt()
        val refDbByPhrase = doubleArrayOf(-17.5, -16.0, -17.0, -15.5, -16.5, -15.0)
        val exprPhraseBase = doubleArrayOf(-13.5, -18.0, -14.5, -18.5, -15.0, -19.0)
        val refFrames = ArrayList<PitchFrame>(totalN)
        val flatHalfSemitoneUsr = ArrayList<PitchFrame>(totalN)
        val breathSagUsr = ArrayList<PitchFrame>(totalN)
        val verseExpressiveUsr = ArrayList<PitchFrame>(totalN)
        val halfMissedUsr = ArrayList<PitchFrame>(totalN)

        for (i in 0 until totalN) {
            val t = i * hop
            val pIdx = (t / 3.0).toInt()
            val localT = t - pIdx * 3.0
            if (pIdx < 6 && localT in 0.4..2.6) {
                val u = (localT - 0.4) / 2.2
                val rm = 60.0 + (pIdx % 3) * 2.0
                val rDb = refDbByPhrase[pIdx] + 2.5 * sin(PI * u)
                refFrames.add(PitchFrame(t, PitchMath.midiToFreq(rm), rm, 0.95, rDb, true, 0.22))

                val mA = rm - 0.48
                flatHalfSemitoneUsr.add(PitchFrame(t, PitchMath.midiToFreq(mA), mA, 0.93, rDb, true, 0.085))

                val mB = rm - 0.60 * u
                val dbB = rDb + 5.2 * sin(2.0 * PI * 2.2 * localT) - 3.0 * u
                breathSagUsr.add(PitchFrame(t, PitchMath.midiToFreq(mB), mB, 0.92, dbB, true, 0.20))

                val dbC = exprPhraseBase[pIdx] + 4.5 * sin(PI * u)
                verseExpressiveUsr.add(PitchFrame(t, PitchMath.midiToFreq(rm), rm, 0.94, dbC, true, 0.20))

                if (u <= 0.47) {
                    halfMissedUsr.add(PitchFrame(t, PitchMath.midiToFreq(rm), rm, 0.94, rDb, true, 0.20))
                } else {
                    halfMissedUsr.add(PitchFrame(t, 0.0, 0.0, 0.0, -80.0, false))
                }
            } else {
                val s = PitchFrame(t, 0.0, 0.0, 0.0, -80.0, false)
                refFrames.add(s); flatHalfSemitoneUsr.add(s); breathSagUsr.add(s); verseExpressiveUsr.add(s); halfMissedUsr.add(s)
            }
        }

        val phrases = SongSeparationService.segmentPhrases(refFrames, hop)
        val ref = ReferenceAnalysis("v243-cal", "六维校准基准曲", dur, 44100, hop, 90.0, "C Major", "ai_mdx", refFrames, phrases)

        val repA = VocalScoringEngine.evaluatePerformance(ref, flatHalfSemitoneUsr)
        assertTrue("Expected 48c flat pitch < 90, got ${repA.dimensions.pitch}", repA.dimensions.pitch < 90.0)
        assertTrue("Expected 48c flat pitch > 75, got ${repA.dimensions.pitch}", repA.dimensions.pitch > 75.0)
        val brightA = repA.diagnostics?.articulationBrightness ?: 0.0
        assertTrue("Expected calibrated brightness >= 35%, got $brightA%", brightA >= 35.0)

        val repB = VocalScoringEngine.evaluatePerformance(ref, breathSagUsr)
        assertTrue("Expected breath sag < 78, got ${repB.dimensions.breathStability}", repB.dimensions.breathStability < 78.0)

        val repC = VocalScoringEngine.evaluatePerformance(ref, verseExpressiveUsr)
        assertTrue("Expected verse expressive >= 70, got ${repC.dimensions.expression}", repC.dimensions.expression >= 70.0)

        val repD = VocalScoringEngine.evaluatePerformance(ref, halfMissedUsr)
        val p0Score = repD.phrases.firstOrNull()?.score ?: 100.0
        assertTrue("Expected 47% coverage phrase score < 83, got $p0Score", p0Score < 83.0)

        val coachInput = com.vocalpitchstudio.app.audio.AIVocalCoachService.buildCoachInputLog(repB, ref)
        assertTrue(coachInput.contains("本场六维实得分核对表"))
        assertTrue(coachInput.contains("感情（Expression）"))
        assertTrue(coachInput.contains("气息（Breath）"))
        assertTrue(coachInput.contains("【本场最低分维度】"))
    }

    @Test
    fun testV246PendingImportJobDeterministicIdsAndSummary() {
        val id1 = com.vocalpitchstudio.app.audio.PendingImportJob.makeJobId("netease", "25642214")
        val id2 = com.vocalpitchstudio.app.audio.PendingImportJob.makeJobId("netease", "25642214")
        assertEquals(id1, id2)
        assertEquals("online_netease_25642214", id1)

        val d1 = com.vocalpitchstudio.app.audio.PendingImportJob.makeDirectJobId("https://example.com/song.mp3")
        val d2 = com.vocalpitchstudio.app.audio.PendingImportJob.makeDirectJobId("https://example.com/song.mp3")
        val d3 = com.vocalpitchstudio.app.audio.PendingImportJob.makeDirectJobId("https://example.com/other.mp3")
        assertEquals(d1, d2)
        assertTrue(d1 != d3)

        val partial = com.vocalpitchstudio.app.audio.PendingImportJob(
            id = id1,
            title = "爱错",
            artist = "王力宏",
            source = "netease",
            urlId = "25642214",
            lyricId = "25642214",
            downloadedBytes = 3_145_728L,
            expectedBytes = 6_291_456L,
            stage = "downloading"
        )
        assertTrue(!partial.isAudioReady)
        assertTrue(partial.statusSummary().contains("50%"))
        assertTrue(partial.statusSummary().contains("断点续传"))

        val ready = partial.copy(downloadedAudioFilename = "original.mp3", stage = "downloaded")
        assertTrue(ready.isAudioReady)
        assertTrue(ready.statusSummary().contains("AI 分离"))
    }
}
