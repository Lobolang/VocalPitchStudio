package com.vocalpitchstudio.app

import com.vocalpitchstudio.app.audio.VocalCueAnalyzer
import com.vocalpitchstudio.app.audio.VocalCueSheet
import com.vocalpitchstudio.app.audio.VocalDynamicLevel
import com.vocalpitchstudio.app.audio.VocalSlideKind
import com.vocalpitchstudio.app.model.NoteBlock
import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.PitchMath
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.VocalPhrase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.sin

class VocalCueAnalyzerTest {

    @Test
    fun detectsBreathFalsettoStrongVibratoSlideAndEnvelope() {
        val frames = ArrayList<PitchFrame>()
        for (i in 0 until 80) {
            val t = 1.0 + i * 0.01
            val vib = 0.35 * sin(2.0 * PI * 5.5 * (t - 1.0))
            val midi = 67.0 + vib
            frames.add(PitchFrame(t, PitchMath.midiToFreq(midi), midi, 0.92, -12.0, true))
        }
        for (i in 0 until 60) {
            val t = 1.8 + i * 0.01
            frames.add(PitchFrame(t, 0.0, 0.0, 0.05, -68.0, false))
        }
        for (i in 0 until 70) {
            val t = 2.4 + i * 0.01
            frames.add(PitchFrame(t, PitchMath.midiToFreq(72.0), 72.0, 0.88, -24.0, true))
        }
        for (i in 0 until 55) {
            val t = 3.15 + i * 0.01
            val m = if (i < 4) 60.0 + i * 0.5 else 62.0
            frames.add(PitchFrame(t, PitchMath.midiToFreq(m), m, 0.90, -17.0, true))
        }

        val n1 = NoteBlock(1.0, 1.8, 67.0)
        val n2 = NoteBlock(2.4, 3.1, 72.0)
        val n3 = NoteBlock(3.15, 3.7, 62.0)

        val ref = ReferenceAnalysis(
            songId = "test-cue",
            title = "Test Cue Song",
            duration = 4.0,
            sampleRate = 44100,
            hopSeconds = 0.01,
            estimatedBpm = 90.0,
            estimatedKey = "C Major",
            separationMode = "onnx_mdx",
            frames = frames,
            phrases = listOf(VocalPhrase(0, 1.0, 3.7, "测试乐句", listOf(n1, n2, n3)))
        )

        val sheet = VocalCueAnalyzer.analyze(ref)

        assertTrue(sheet.breathPoints.size >= 2)
        assertTrue(sheet.breathPoints.any { it.time in 1.8..2.4 && it.isDeepBreath })

        val cue1 = sheet.noteCues[VocalCueSheet.noteKey(n1)]
        assertNotNull(cue1)
        assertEquals(VocalDynamicLevel.STRONG, cue1?.dynamicLevel)
        assertEquals(true, cue1?.hasVibrato)

        val cue2 = sheet.noteCues[VocalCueSheet.noteKey(n2)]
        assertNotNull(cue2)
        assertEquals(true, cue2?.isFalsetto)
        assertEquals(true, cue2?.isPeakNote)

        val cue3 = sheet.noteCues[VocalCueSheet.noteKey(n3)]
        assertEquals(VocalSlideKind.UP, cue3?.slideKind)

        assertTrue(sheet.envelopeValue(1.4) > sheet.envelopeValue(2.1) + 0.3f)
    }

    @Test
    fun offlineAutoTunePreservesDurationAndProducesValidAudio() {
        val sr = 44_100.0
        val count = 22_050
        val mono = FloatArray(count) { i -> (0.4 * sin(2.0 * PI * 440.0 * i / sr)).toFloat() }
        val uFrames = List(50) { k -> PitchFrame(k * 0.01, 440.0, 69.0, 0.9, -18.0, true) }
        val rFrames = List(50) { k -> PitchFrame(k * 0.01, PitchMath.midiToFreq(71.0), 71.0, 0.9, -14.0, true) }

        val (outL, outR) = com.vocalpitchstudio.app.audio.VoiceDemoLabService.processOfflineAutoTuneVocal(
            mono = mono,
            sampleRate = sr,
            userFrames = uFrames,
            referenceFrames = rFrames,
            latencySec = 0.0,
            octaveShiftSemitones = 0
        )

        assertEquals(count, outL.size)
        assertEquals(count, outR.size)
        val peak = outL.maxOf { kotlin.math.abs(it) }
        assertTrue(peak > 0.1f)
        assertTrue(outL.all { it.isFinite() })
    }

    @Test
    fun kuwoSearchAndLyricParsingFiltersShortRingtones() {
        val rawSearch = """
            {'abslist':[{'DC_TARGETID':'40614186','DURATION':'11','NAME':'告白气球(铃声)','ARTIST':'周杰伦','ALBUM':'周杰伦的床边故事'},{'DC_TARGETID':'51685512','DURATION':'269','NAME':'晴天&nbsp;(Live)','ARTIST':'周杰伦','ALBUM':'叶惠美'}]}
        """.trimIndent()
        val items = com.vocalpitchstudio.app.audio.OnlineMusicService.parseKuwoSearchText(rawSearch)
        assertEquals(1, items.size)
        assertEquals("51685512", items[0].urlId)
        assertEquals("晴天 (Live)", items[0].name)
        assertEquals("周杰伦", items[0].artist)
        assertEquals("kuwo", items[0].source)

        val lrcJson = """
            {"code":200,"data":{"lrclist":[{"lineLyric":"故事的小黄花","time":"29.26"},{"lineLyric":"从出生那年就飘着","time":"32.66"}]}}
        """.trimIndent()
        val parsed = com.vocalpitchstudio.app.audio.OnlineMusicService.parseKuwoLyricJson(lrcJson)
        assertNotNull(parsed)
        assertEquals(2, parsed!!.lines.size)
        assertEquals("故事的小黄花", parsed.lines.first().text)
        assertEquals(29.26, parsed.lines.first().time, 0.01)
    }

    @Test
    fun wordLevelLyricCueMappingMarksFalsettoStrongAndBreath() {
        val n1 = NoteBlock(1.0, 2.0, 64.0)
        val n2 = NoteBlock(2.6, 3.8, 74.0)
        val sheet = VocalCueSheet(
            breathPoints = listOf(com.vocalpitchstudio.app.audio.BreathCue(2.3, 0.6, true)),
            noteCues = mapOf(
                VocalCueSheet.noteKey(n1) to com.vocalpitchstudio.app.audio.NoteVocalCue(VocalDynamicLevel.STRONG, false, false, VocalSlideKind.NONE, false),
                VocalCueSheet.noteKey(n2) to com.vocalpitchstudio.app.audio.NoteVocalCue(VocalDynamicLevel.SOFT, true, false, VocalSlideKind.NONE, false, true)
            ),
            envelopeStepSec = 0.1,
            envelope = FloatArray(0),
            peakMidi = 74.0
        )
        val segs = VocalCueAnalyzer.buildStyledLyricSegments(
            text = "看着尘埃 掉下来世界",
            lineStart = 1.0,
            lineEnd = 3.8,
            notes = listOf(n1, n2),
            cueSheet = sheet
        )
        assertTrue(segs.any { it.cue == com.vocalpitchstudio.app.audio.LyricSegmentCue.FALSETTO })
        assertTrue(segs.any { it.cue == com.vocalpitchstudio.app.audio.LyricSegmentCue.STRONG })
        assertTrue(segs.any { it.cue == com.vocalpitchstudio.app.audio.LyricSegmentCue.BREATH })
    }

    @Test
    fun speakerModeCapturesSoftC5AndRejectsChaoticBleed() {
        val sr = 44_100.0
        val tracker = com.vocalpitchstudio.app.audio.RealtimePitchTracker(
            frameSize = 2048,
            minFrequency = 90.0,
            maxFrequency = 1350.0,
            clarityThreshold = 0.52,
            rmsDbThreshold = -35.0,
            requireStableOnset = true
        )
        val ampSoft = (Math.pow(10.0, -42.0 / 20.0) * 1.414).toFloat()
        val soft = FloatArray(2048) { i -> (ampSoft * sin(2.0 * PI * 523.25 * i / sr)).toFloat() }
        tracker.processRealtimeFrame(soft, sr, 0.01)
        val f2 = tracker.processRealtimeFrame(soft, sr, 0.02)
        val f3 = tracker.processRealtimeFrame(soft, sr, 0.03)
        assertTrue(f2.isVoiced || f3.isVoiced)
        val midi = if (f3.isVoiced) f3.midi else f2.midi
        assertEquals(72.0, midi, 0.5)

        tracker.resetState()
        val ampBleed = (Math.pow(10.0, -32.0 / 20.0) * 1.414).toFloat()
        val freqs = doubleArrayOf(130.0, 290.0, 150.0, 410.0)
        var emitted = 0
        freqs.forEachIndexed { idx, freq ->
            val buf = FloatArray(2048) { i -> (ampBleed * sin(2.0 * PI * freq * i / sr)).toFloat() }
            if (tracker.processRealtimeFrame(buf, sr, 1.0 + idx * 0.01).isVoiced) emitted++
        }
        assertEquals(0, emitted)
    }

    @Test
    fun quantizeNotesSplitsThreeNoteMelismaAndPreservesVibrato() {
        val hop = 0.01
        val melisma = ArrayList<PitchFrame>()
        var t = 0.0
        fun addPitch(midi: Double, count: Int) {
            repeat(count) {
                melisma.add(PitchFrame(t, PitchMath.midiToFreq(midi), midi, 0.9, -16.0, true))
                t += hop
            }
        }
        addPitch(69.0, 35)
        for (k in 1..6) addPitch(69.0 + 2.0 * k / 6.0, 1)
        addPitch(71.0, 30)
        for (k in 1..6) addPitch(71.0 - 4.0 * k / 6.0, 1)
        addPitch(67.0, 35)

        val notes = com.vocalpitchstudio.app.audio.SongSeparationService.quantizeNotes(melisma, hop)
        assertEquals(3, notes.size)
        assertEquals(69.0, notes[0].midiPitch, 0.6)
        assertEquals(71.0, notes[1].midiPitch, 0.6)
        assertEquals(67.0, notes[2].midiPitch, 0.6)

        val vib = (0 until 100).map { k ->
            val tk = k * hop
            val m = 69.0 + 0.45 * sin(2.0 * PI * 6.0 * tk)
            PitchFrame(tk, PitchMath.midiToFreq(m), m, 0.9, -16.0, true)
        }
        val vibNotes = com.vocalpitchstudio.app.audio.SongSeparationService.quantizeNotes(vib, hop)
        assertEquals(1, vibNotes.size)
        assertEquals(69.0, vibNotes[0].midiPitch, 0.3)
    }

    @Test
    fun aiVadDropsInstrumentalSoloButKeepsClimaxPostLyricVocal() {
        val dur = 20.0
        val domEnv = FloatArray(500) { 0.05f } // step 0.04s -> 20s
        for (i in 25..62) domEnv[i] = 0.10f     // 1..2.5s intro leak
        for (i in 125..200) domEnv[i] = 0.60f   // 5..8s lyric singing
        for (i in 275..325) domEnv[i] = 0.75f   // 11..13s post-lyric climax vocal
        for (i in 400..450) domEnv[i] = 0.08f   // 16..18s guitar solo leak

        val lrc = com.vocalpitchstudio.app.model.LRCLyrics(
            lines = listOf(com.vocalpitchstudio.app.model.LRCLine(5.0, "尘埃", 19.0))
        )
        val raw = listOf(
            PitchFrame(1.5, 440.0, 69.0, 0.75, -26.0, true),
            PitchFrame(6.5, 440.0, 69.0, 0.85, -14.0, true),
            PitchFrame(12.0, 523.25, 72.0, 0.60, -12.0, true),
            PitchFrame(17.0, 330.0, 64.0, 0.80, -27.0, true)
        )
        val filtered = com.vocalpitchstudio.app.audio.SongSeparationService.filterFramesWithAiVad(
            frames = raw,
            vocalDominanceEnv = domEnv,
            envBlockSec = 0.04,
            duration = dur,
            lrc = lrc,
            isAiSeparated = true,
            rmsDbThreshold = -44.0,
            vocalP95Db = -12.0
        )
        assertEquals(false, filtered[0].isVoiced)
        assertEquals(true, filtered[1].isVoiced)
        assertEquals(true, filtered[2].isVoiced)
        assertEquals(false, filtered[3].isVoiced)
    }
}
