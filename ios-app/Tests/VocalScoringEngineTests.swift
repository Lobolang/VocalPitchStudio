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

        // 1. 正常高水平演唱（含 +50ms 延迟、自然颤音与魅K同款六维含吐字 & 逐曲诊断）
        let goodReport = VocalScoringEngine.evaluatePerformance(reference: ref, userFrames: userFrames)
        XCTAssertGreaterThanOrEqual(goodReport.totalScore, 80.0)
        XCTAssertEqual(goodReport.totalScore1000, goodReport.dimensions.totalPoints1000Raw)
        XCTAssertGreaterThanOrEqual(goodReport.vibratoCount, 1)
        XCTAssertGreaterThanOrEqual(goodReport.dimensions.articulation, 60.0)
        XCTAssertEqual(goodReport.dimensions.radarItems.map(\.label), ["音准", "节奏", "感情", "气息", "吐字", "技巧"])
        XCTAssertNotNil(goodReport.diagnostics)
        XCTAssertFalse(goodReport.diagnostics?.items.isEmpty ?? true)

        // 2. 低八度 (-12 半音) 自动容错
        let octReport = VocalScoringEngine.evaluatePerformance(
            reference: ref,
            userFrames: userOctaveDown,
            config: ScoringConfig(allowOctaveShift: true)
        )
        XCTAssertEqual(octReport.octaveShiftSemitones, -12)
        XCTAssertGreaterThanOrEqual(octReport.totalScore, 80.0)

        // 3. 大跑调 (+2.5 半音) 音准分显著下降
        let badReport = VocalScoringEngine.evaluatePerformance(
            reference: ref,
            userFrames: userOffPitch,
            config: ScoringConfig(allowOctaveShift: false)
        )
        XCTAssertLessThan(badReport.dimensions.pitch, 20.0)

        // 4. 全民K歌式实时单句容错：+180ms 延迟且微偏 75 音分不应判 Miss，而应给 Great/Good
        let delayedPhraseFrames = refFrames.compactMap { fr -> PitchFrame? in
            guard fr.isVoiced && fr.time >= 0.5 && fr.time <= 2.5 else { return nil }
            let shiftedM = fr.midi + 0.75
            return PitchFrame(time: fr.time + 0.18, frequency: PitchMath.midiToFreq(shiftedM), midi: shiftedM, confidence: 0.85, rmsDb: -25, isVoiced: true)
        }
        let rt = VocalScoringEngine.evaluateRealtimePhrase(phrase: phrases[0], userFrames: delayedPhraseFrames)
        XCTAssertNotEqual(rt.rating, "Miss")
        XCTAssertGreaterThanOrEqual(rt.score, 65.0)

        // 5. 高音弱假声 (-44 dBFS, 784 Hz = G5) 能被准确捕捉不漏录
        let sr = 44_100.0
        let falsettoHz = 784.0
        var softSamples = [Float](repeating: 0, count: 2048)
        for i in 0..<2048 {
            softSamples[i] = 0.009 * sin(Float(2.0 * Double.pi * falsettoHz * Double(i) / sr))
        }
        let softTracker = RealtimePitchTracker(frameSize: 2048)
        let softFrame = softTracker.detectSingleFrame(samples: softSamples, sampleRate: sr, timestamp: 0)
        XCTAssertTrue(softFrame.isVoiced)
        XCTAssertLessThan(abs(1200.0 * log2(softFrame.frequency / falsettoHz)), 8.0)
    }

    func testOnlineMusicSearchJSONParsing() {
        let json = """
        [
            {"id":"25642214","name":"爱错","artist":["王力宏"],"album":"心中的日月","url_id":"25642214","lyric_id":"25642214","source":"netease"}
        ]
        """.data(using: .utf8)!
        let items = OnlineMusicService.parseSearchJSON(json, defaultSource: "netease")
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].name, "爱错")
        XCTAssertEqual(items[0].artist, "王力宏")
        XCTAssertEqual(items[0].urlId, "25642214")

        let directJson = """
        {"result":{"songs":[{"id":25642214,"name":"爱错(Live)","ar":[{"name":"王力宏"}],"al":{"name":"MUSIC-MAN"}}]}}
        """.data(using: .utf8)!
        let directItems = OnlineMusicService.parseNeteaseCloudSearchJSON(directJson)
        XCTAssertEqual(directItems.count, 1)
        XCTAssertEqual(directItems[0].artist, "王力宏")
        XCTAssertEqual(directItems[0].urlId, "25642214")
    }
}
