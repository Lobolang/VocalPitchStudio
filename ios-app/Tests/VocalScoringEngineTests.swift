import XCTest
@testable import VocalPitchStudio

final class VocalScoringEngineTests: XCTestCase {

    func testLRCParserMultiTimestampsAndOffset() {
        let raw = """
        [ti:星光练唱]
        [ar:测试歌手]
        [offset:500]
        [00:01.00][00:10.50]第一句和重复句
        [00:05.250]第二句歌词
        """
        let lrc = LRCParser.parse(raw)
        XCTAssertEqual(lrc.title, "星光练唱")
        XCTAssertEqual(lrc.artist, "测试歌手")
        XCTAssertEqual(lrc.lines.count, 3)
        XCTAssertEqual(lrc.lines[0].time, 0.5, accuracy: 0.02)
        XCTAssertEqual(lrc.activeLineIndex(at: 5.0), 1)
    }

    func testMPMPureSinePitchAccuracyUnder2Cents() {
        let sr = 44_100.0
        let targetHz = 440.0 // A4 = MIDI 69
        let frameSize = 2048
        var samples = [Float](repeating: 0, count: frameSize)
        for i in 0..<frameSize {
            samples[i] = 0.5 * sin(Float(2.0 * Double.pi * targetHz * Double(i) / sr))
        }

        let tracker = RealtimePitchTracker(frameSize: frameSize)
        let frame = tracker.detectSingleFrame(samples: samples, sampleRate: sr, timestamp: 0)
        XCTAssertTrue(frame.isVoiced)
        XCTAssertGreaterThan(frame.confidence, 0.95)
        let centError = abs(1200.0 * log2(frame.frequency / targetHz))
        XCTAssertLessThan(centError, 2.0)
    }

    func testSixDimensionScoringOctaveShiftAndVibrato() {
        let hop = 0.01
        let duration = 6.0
        let count = Int(duration / hop)

        var refFrames: [PitchFrame] = []
        var userFrames: [PitchFrame] = []
        var userOctaveDown: [PitchFrame] = []
        var userOffPitch: [PitchFrame] = []

        for i in 0..<count {
            let t = Double(i) * hop
            // 构造两句：0.5..2.5s (MIDI 64), 3.2..5.2s (MIDI 67)
            let inP1 = t >= 0.5 && t <= 2.5
            let inP2 = t >= 3.2 && t <= 5.2
            if inP1 || inP2 {
                let refMidi = inP1 ? 64.0 : 67.0
                let db = inP1 ? -18.0 : -12.0
                refFrames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(refMidi), midi: refMidi, confidence: 0.96, rmsDb: db, isVoiced: true))

                // 模拟用户：带 5.8Hz 自然颤音 ±42 音分 + +10 音分微偏
                let vib = 0.42 * sin(2.0 * Double.pi * 5.8 * t)
                let uMidi = refMidi + 0.10 + vib
                userFrames.append(PitchFrame(time: t + 0.05, frequency: PitchMath.midiToFreq(uMidi), midi: uMidi, confidence: 0.94, rmsDb: db, isVoiced: true))
                userOctaveDown.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(uMidi - 12), midi: uMidi - 12, confidence: 0.94, rmsDb: db, isVoiced: true))
                userOffPitch.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(refMidi + 2.5), midi: refMidi + 2.5, confidence: 0.94, rmsDb: db, isVoiced: true))
            } else {
                refFrames.append(PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80, isVoiced: false))
                userFrames.append(PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80, isVoiced: false))
                userOctaveDown.append(PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80, isVoiced: false))
                userOffPitch.append(PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80, isVoiced: false))
            }
        }

        let phrases = CoreMLSeparationService.segmentPhrases(frames: refFrames, hopSeconds: hop)
        let ref = ReferenceAnalysis(
            songId: "unit-test",
            title: "单元测试曲",
            duration: duration,
            sampleRate: 44100,
            hopSeconds: hop,
            estimatedBpm: 120,
            estimatedKey: "C Major",
            separationMode: "dsp_fallback",
            frames: refFrames,
            phrases: phrases
        )

        // 1. 正常高水平演唱（含 +50ms 延迟与自然颤音）
        let goodReport = VocalScoringEngine.evaluatePerformance(reference: ref, userFrames: userFrames)
        XCTAssertGreaterThanOrEqual(goodReport.totalScore, 82.0)
        XCTAssertGreaterThanOrEqual(goodReport.vibratoCount, 1)

        // 2. 低八度 (-12 半音) 自动容错
        let octReport = VocalScoringEngine.evaluatePerformance(
            reference: ref,
            userFrames: userOctaveDown,
            config: ScoringConfig(allowOctaveShift: true)
        )
        XCTAssertEqual(octReport.octaveShiftSemitones, -12)
        XCTAssertGreaterThanOrEqual(octReport.totalScore, 82.0)

        // 3. 大跑调 (+2.5 半音) 音准分显著下降
        let badReport = VocalScoringEngine.evaluatePerformance(
            reference: ref,
            userFrames: userOffPitch,
            config: ScoringConfig(allowOctaveShift: false)
        )
        XCTAssertLessThan(badReport.dimensions.pitch, 20.0)
    }
}
