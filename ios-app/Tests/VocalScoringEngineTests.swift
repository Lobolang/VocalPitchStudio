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

        // 1. 正常高水平演唱（含 +50ms 延迟、自然颤音与六维含吐字 & 逐曲诊断）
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

    func testOriginalVocalWithBleedAndHarmonicSpikesScoresOver940() {
        let hop = 0.01
        let duration = 12.0
        let count = Int(duration / hop)
        let lagSec = 0.16

        var refFrames: [PitchFrame] = []
        var userFrames: [PitchFrame] = []
        // 三段真实抒情乐句（含低音 D3=50、中音 A3=57、副歌 F#4=66 + 自然 5.5Hz 颤音）
        for i in 0..<count {
            let t = Double(i) * hop
            let targetMidi: Double?
            let targetDb: Double
            if t >= 1.2 && t <= 3.6 {
                targetMidi = t < 2.2 ? 50.0 : 54.0 // D3 -> F#3
                targetDb = -18.0
            } else if t >= 4.4 && t <= 7.0 {
                let base = t < 5.6 ? 57.0 : 61.0   // A3 -> C#4
                let vib = t >= 5.8 ? (0.40 * sin(2.0 * .pi * 5.5 * t)) : 0.0
                targetMidi = base + vib
                targetDb = -15.0
            } else if t >= 8.0 && t <= 10.6 {
                let base = t < 9.2 ? 64.0 : 66.0   // E4 -> F#4
                let vib = t >= 9.3 ? (0.45 * sin(2.0 * .pi * 5.6 * t)) : 0.0
                targetMidi = base + vib
                targetDb = -12.0
            } else {
                targetMidi = nil
                targetDb = -72.0
            }

            if let m = targetMidi {
                refFrames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(m), midi: m, confidence: 0.94, rmsDb: targetDb, isVoiced: true, articulationClarity: 0.68))
                // 模拟原唱外放录制：+160ms 全局延迟 + 低音区 5% 二次谐波 +12 半音尖刺
                let isSpike = (m < 55.0) && (i % 20 == 0)
                let um = isSpike ? (m + 12.0) : m
                userFrames.append(PitchFrame(time: t + lagSec, frequency: PitchMath.midiToFreq(um), midi: um, confidence: 0.91, rmsDb: targetDb, isVoiced: true, articulationClarity: 0.72))
            } else {
                refFrames.append(PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80, isVoiced: false))
                // 模拟句前 -0.35s 伴奏/混响串音 + 间奏小提琴 B5 (MIDI 83) 串音！
                let isPrePhraseBleed = (t >= 4.0 && t <= 4.38) || (t >= 7.6 && t <= 7.98)
                let isViolinInterlude = (t >= 0.2 && t <= 0.9)
                if isViolinInterlude {
                    userFrames.append(PitchFrame(time: t + lagSec, frequency: PitchMath.midiToFreq(83.0), midi: 83.0, confidence: 0.80, rmsDb: -26, isVoiced: true))
                } else if isPrePhraseBleed {
                    userFrames.append(PitchFrame(time: t + lagSec, frequency: PitchMath.midiToFreq(60.0), midi: 60.0, confidence: 0.72, rmsDb: -28, isVoiced: true))
                } else {
                    userFrames.append(PitchFrame(time: t + lagSec, frequency: 0, midi: 0, confidence: 0, rmsDb: -80, isVoiced: false))
                }
            }
        }

        let phrases = CoreMLSeparationService.segmentPhrases(frames: refFrames, hopSeconds: hop)
        let ref = ReferenceAnalysis(
            songId: "orig-bench",
            title: "原唱基准回归",
            duration: duration,
            sampleRate: 44100,
            hopSeconds: hop,
            estimatedBpm: 76,
            estimatedKey: "D Major",
            separationMode: "ai_mdx",
            frames: refFrames,
            phrases: phrases,
            analysisVersion: CoreMLSeparationService.currentAnalysisVersion
        )

        let report = VocalScoringEngine.evaluatePerformance(reference: ref, userFrames: userFrames)
        XCTAssertGreaterThanOrEqual(report.totalScore1000, 940, "原唱基准应达到 940+，实测 \(report.totalScore1000)")
        XCTAssertGreaterThanOrEqual(report.dimensions.rhythm, 95.0, "句前伴奏串音不应触发误判抢拍，节奏实测 \(report.dimensions.rhythm)")
        XCTAssertGreaterThanOrEqual(report.dimensions.breathStability, 92.0, "自然颤音不应扣气息分，气息实测 \(report.dimensions.breathStability)")
        XCTAssertNotEqual(report.highestNote, "B5", "间奏小提琴不应污染有效音域上限")
        if let lowReg = report.diagnostics?.registers.first {
            XCTAssertLessThan(abs(lowReg.signedCentBias), 15.0, "5% 倍频尖刺不应把低音区拉偏，实测 \(lowReg.signedCentBias)¢")
        }
        for item in report.diagnostics?.items ?? [] {
            XCTAssertFalse(item.body.contains("句 第"), "诊断文案不应出现重复的『第 X 句 第 X 乐句』")
        }
    }

    func testMPMResistsSecondHarmonicAndReferenceCleanerRemovesOctaveSpike() {
        // 1. 模拟手机外放男声低音 D3 (146.83Hz)：基频较弱(0.35)、二次谐波强(0.65)
        let sr = 44_100.0
        let f0 = 146.83
        var samples = [Float](repeating: 0, count: 2048)
        for i in 0..<2048 {
            let phase = 2.0 * Double.pi * f0 * Double(i) / sr
            samples[i] = Float(0.35 * sin(phase) + 0.65 * sin(2.0 * phase) + 0.20 * sin(3.0 * phase))
        }
        let tracker = RealtimePitchTracker(frameSize: 2048)
        let frame = tracker.detectSingleFrame(samples: samples, sampleRate: sr, timestamp: 0)
        XCTAssertTrue(frame.isVoiced)
        XCTAssertLessThan(abs(1200.0 * log2(frame.frequency / f0)), 25.0, "弱基频低音不应误判成高八度二次谐波")

        // 2. 离线参考轨倍频尖刺清洗 + 歌词跨气口分句继承
        var refFrames = (0..<60).map { k in
            let m = (k == 25 || k == 26) ? 72.0 : 60.0 // 中间 2 帧 +12 倍频跳变
            return PitchFrame(time: Double(k) * 0.01, frequency: PitchMath.midiToFreq(m), midi: m, confidence: 0.85, rmsDb: -16, isVoiced: true)
        }
        refFrames = CoreMLSeparationService.cleanReferenceOctaveOutliers(frames: refFrames)
        XCTAssertEqual(refFrames[25].midi, 60.0, accuracy: 0.2)
        XCTAssertEqual(refFrames[26].midi, 60.0, accuracy: 0.2)

        let lrc = LRCParser.parse("[00:00.00]作词：测试\n[00:10.00]假如爱有天意 终究会在一起\n[00:18.00]下一句歌词")
        XCTAssertEqual(lrc.singingLines.count, 2)
        XCTAssertEqual(lrc.lyrics(inStart: 13.0, endTime: 16.0), "假如爱有天意 终究会在一起")
    }

    func testV221SustainedOctaveCleanerDoublePeriodAndDebugLog() {
        // 1. 极弱基频男低音 D3 (0.22 基频 + 0.95 二次谐波 + 0.25 三次谐波)，2*tau 倍周期校验应稳锁真实基频 D3
        let sr = 44_100.0
        let f0 = 146.83
        var samples = [Float](repeating: 0, count: 2048)
        for i in 0..<2048 {
            let phase = 2.0 * Double.pi * f0 * Double(i) / sr
            samples[i] = Float(0.22 * sin(phase) + 0.95 * sin(2.0 * phase) + 0.25 * sin(3.0 * phase))
        }
        let tracker = RealtimePitchTracker(frameSize: 2048)
        let fr = tracker.detectSingleFrame(samples: samples, sampleRate: sr, timestamp: 0)
        XCTAssertTrue(fr.isVoiced)
        XCTAssertLessThan(abs(1200.0 * log2(fr.frequency / f0)), 25.0, "极弱基频低音不应锁死到高八度二次谐波")

        // 2. 连续 0.6s (60 帧) 持续 +12 半音高八度离群段 (C6 = MIDI 84) 落回 C5 (MIDI 72)
        var longRef: [PitchFrame] = []
        for k in 0..<400 {
            let m: Double
            if k >= 300 && k < 360 {
                m = 84.0 // 连续 0.6s 误锁 C6
            } else {
                m = (k % 100 < 50) ? 55.0 : 67.0 // 全曲真实音域 G3–G4
            }
            longRef.append(PitchFrame(time: Double(k) * 0.01, frequency: PitchMath.midiToFreq(m), midi: m, confidence: 0.90, rmsDb: -15, isVoiced: true))
        }
        // 让 C6-12 = C5 (72) 落回 p90+3.5，这里把正常高音设为 69 (A4)，songP90=69, 72 <= 72.5
        longRef = longRef.enumerated().map { idx, f in
            if idx < 300 || idx >= 360 {
                let m = (idx % 100 < 50) ? 55.0 : 69.0
                return PitchFrame(time: f.time, frequency: PitchMath.midiToFreq(m), midi: m, confidence: 0.90, rmsDb: -15, isVoiced: true)
            }
            return f
        }
        let cleaned = CoreMLSeparationService.cleanReferenceOctaveOutliers(frames: longRef)
        XCTAssertEqual(cleaned[330].midi, 72.0, accuracy: 0.2, "连续 0.6s C6 谐波段应被降八度折回 C5")

        // 3. 副歌单句精确 +12 八度跳变在 allowOctaveShift=true 时不再冤扣音准，同时真跑调 (+2.5 半音) 依然严罚，且可生成诊断日志
        let hop = 0.01
        var refFrames: [PitchFrame] = []
        var usrFrames: [PitchFrame] = []
        for i in 0..<800 {
            let t = Double(i) * hop
            let inP1 = t >= 0.5 && t <= 2.5
            let inP2 = t >= 3.2 && t <= 5.2
            let inP3 = t >= 5.8 && t <= 7.5
            if inP1 || inP2 || inP3 {
                let rm = inP1 ? 57.0 : (inP2 ? 64.0 : 67.0)
                let db = inP1 ? -20.0 : (inP2 ? -15.0 : -11.0)
                refFrames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(rm), midi: rm, confidence: 0.95, rmsDb: db, isVoiced: true, articulationClarity: 0.7))
                // 第 3 句模拟 60% 帧强混触发 +12 八度跳变（类似《爱错》副歌外放），同时模拟外放 AGC 把动态压窄一半
                let um = (inP3 && (i % 5 < 3)) ? (rm + 12.0) : rm
                let uDb = -16.0 + (db + 16.0) * 0.55
                usrFrames.append(PitchFrame(time: t + 0.15, frequency: PitchMath.midiToFreq(um), midi: um, confidence: 0.90, rmsDb: uDb, isVoiced: true, articulationClarity: 0.7))
            } else {
                let silent = PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80, isVoiced: false)
                refFrames.append(silent)
                usrFrames.append(silent)
            }
        }
        let phrases = CoreMLSeparationService.segmentPhrases(frames: refFrames, hopSeconds: hop)
        let ref = ReferenceAnalysis(songId: "v221-test", title: "八度与诊断日志回归", duration: 8.0, sampleRate: 44100, hopSeconds: hop, estimatedBpm: 90, estimatedKey: "A Minor", separationMode: "ai_mdx", frames: refFrames, phrases: phrases, analysisVersion: CoreMLSeparationService.currentAnalysisVersion)
        let report = VocalScoringEngine.evaluatePerformance(reference: ref, userFrames: usrFrames, config: ScoringConfig(allowOctaveShift: true))
        XCTAssertGreaterThanOrEqual(report.dimensions.pitch, 95.0, "精确 +12 八度对应不应拉低音准分，实测 \(report.dimensions.pitch)")
        XCTAssertGreaterThanOrEqual(report.dimensions.expression, 88.0, "外放 AGC 压缩后感情分应保持高相关，实测 \(report.dimensions.expression)")

        let log = VocalScoringEngine.buildDebugDiagnosticLog(report: report, reference: ref)
        XCTAssertTrue(log.contains("VocalPitchStudio Debug Log"))
        XCTAssertTrue(log.contains("RawDiff"))
        XCTAssertTrue(log.contains("RefMidi"))
        XCTAssertTrue(log.contains("UsrMidi"))
        XCTAssertTrue(log.contains("Lowest Phrases"))
    }
}
