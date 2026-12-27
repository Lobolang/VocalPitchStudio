import XCTest
@testable import VocalPitchStudio

final class VocalCueAnalyzerTests: XCTestCase {
    func testDetectsBreathFalsettoStrongVibratoAndEnvelope() {
        var frames: [PitchFrame] = []
        // Note 1: 1.0..1.8s G4 (67) strong -12 dB + vibrato (5.5 Hz, ±35 cents)
        for i in 0..<80 {
            let t = 1.0 + Double(i) * 0.01
            let vib = 0.35 * sin(2.0 * .pi * 5.5 * (t - 1.0))
            let midi = 67.0 + vib
            frames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(midi), midi: midi, confidence: 0.92, rmsDb: -12.0, isVoiced: true))
        }
        // Gap 1.8..2.4s (0.6s breath!) -> unvoiced
        for i in 0..<60 {
            let t = 1.8 + Double(i) * 0.01
            frames.append(PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0.05, rmsDb: -68.0, isVoiced: false))
        }
        // Note 2: 2.4..3.1s C5 (72) high pitch + soft -24 dB -> falsetto + peak
        for i in 0..<70 {
            let t = 2.4 + Double(i) * 0.01
            frames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(72.0), midi: 72.0, confidence: 0.88, rmsDb: -24.0, isVoiced: true))
        }
        // Note 3: 3.15..3.7s D4 (62) mid -17 dB with upward slide on attack
        for i in 0..<55 {
            let t = 3.15 + Double(i) * 0.01
            let m = i < 4 ? (60.0 + Double(i) * 0.5) : 62.0
            frames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(m), midi: m, confidence: 0.9, rmsDb: -17.0, isVoiced: true))
        }

        let n1 = NoteBlock(startTime: 1.0, endTime: 1.8, midiPitch: 67.0)
        let n2 = NoteBlock(startTime: 2.4, endTime: 3.1, midiPitch: 72.0)
        let n3 = NoteBlock(startTime: 3.15, endTime: 3.7, midiPitch: 62.0)

        let ref = ReferenceAnalysis(
            songId: "test-cue",
            title: "Test Cue Song",
            duration: 4.0,
            sampleRate: 44100,
            hopSeconds: 0.01,
            estimatedBpm: 90,
            estimatedKey: "C Major",
            separationMode: "coreml_mdx",
            frames: frames,
            phrases: [VocalPhrase(index: 0, startTime: 1.0, endTime: 3.7, lyric: "测试乐句", notes: [n1, n2, n3])]
        )

        let sheet = VocalCueAnalyzer.analyze(reference: ref)

        // 1. 应检测到进唱气口 + 1.8..2.4s 中间深吸气口
        XCTAssertGreaterThanOrEqual(sheet.breathPoints.count, 2)
        XCTAssertTrue(sheet.breathPoints.contains { $0.time >= 1.8 && $0.time <= 2.4 && $0.isDeepBreath })

        // 2. Note 1: strong + vibrato
        let cue1 = sheet.noteCues[n1.id]
        XCTAssertNotNil(cue1)
        XCTAssertEqual(cue1?.dynamicLevel, .strong)
        XCTAssertEqual(cue1?.hasVibrato, true)

        // 3. Note 2: high soft -> falsetto + peak
        let cue2 = sheet.noteCues[n2.id]
        XCTAssertNotNil(cue2)
        XCTAssertEqual(cue2?.isFalsetto, true)
        XCTAssertEqual(cue2?.isPeakNote, true)

        // 4. Note 3: upward slide
        let cue3 = sheet.noteCues[n3.id]
        XCTAssertEqual(cue3?.slideKind, .up)

        // 5. Envelope wave should reflect loud Note 1 vs silent gap
        XCTAssertGreaterThan(sheet.envelopeValue(at: 1.4), sheet.envelopeValue(at: 2.1) + 0.3)
    }

    func testOfflineAutoTunePreservesDurationAndProducesValidAudio() {
        let sr = 44_100.0
        let count = 22_050 // 0.5s sine wave at A4 (440Hz -> MIDI 69)
        var mono = [Float](repeating: 0, count: count)
        for i in 0..<count {
            mono[i] = 0.4 * Float(sin(2.0 * .pi * 440.0 * Double(i) / sr))
        }
        var uFrames: [PitchFrame] = []
        var rFrames: [PitchFrame] = []
        for k in 0..<50 {
            let t = Double(k) * 0.01
            uFrames.append(PitchFrame(time: t, frequency: 440.0, midi: 69.0, confidence: 0.9, rmsDb: -18.0, isVoiced: true))
            rFrames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(71.0), midi: 71.0, confidence: 0.9, rmsDb: -14.0, isVoiced: true))
        }

        let (outL, outR) = VoiceDemoLabService.processOfflineAutoTuneVocal(
            mono: mono,
            sampleRate: sr,
            userFrames: uFrames,
            referenceFrames: rFrames,
            latencySec: 0.0,
            octaveShiftSemitones: 0
        )

        XCTAssertEqual(outL.count, count)
        XCTAssertEqual(outR.count, count)
        let peak = outL.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peak, 0.1)
        XCTAssertTrue(outL.allSatisfy { $0.isFinite })
    }

    func testKuwoSearchAndLyricParsingFiltersShortRingtones() {
        let rawSearch = """
        {'abslist':[{'DC_TARGETID':'40614186','DURATION':'11','NAME':'告白气球(铃声)','ARTIST':'周杰伦','ALBUM':'周杰伦的床边故事'},{'DC_TARGETID':'51685512','DURATION':'269','NAME':'晴天&nbsp;(Live)','ARTIST':'周杰伦','ALBUM':'叶惠美'}]}
        """
        let items = OnlineMusicService.parseKuwoSearchText(rawSearch)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].urlId, "51685512")
        XCTAssertEqual(items[0].name, "晴天 (Live)")
        XCTAssertEqual(items[0].artist, "周杰伦")
        XCTAssertEqual(items[0].source, "kuwo")

        let lrcJson = """
        {"code":200,"data":{"lrclist":[{"lineLyric":"故事的小黄花","time":"29.26"},{"lineLyric":"从出生那年就飘着","time":"32.66"}]}}
        """.data(using: .utf8)!
        let parsed = OnlineMusicService.parseKuwoLyricJSON(lrcJson)
        XCTAssertEqual(parsed?.lines.count, 2)
        XCTAssertEqual(parsed?.lines.first?.text, "故事的小黄花")
        XCTAssertEqual(parsed?.lines.first?.time ?? 0, 29.26, accuracy: 0.01)
    }
}
