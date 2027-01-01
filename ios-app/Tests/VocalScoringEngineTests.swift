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
        XCTAssertTrue(log.contains("SubOct & High"))
        XCTAssertTrue(log.contains("RefMidi"))
        XCTAssertTrue(log.contains("UsrMidi"))
        XCTAssertTrue(log.contains("Lowest Phrases"))
    }

    func testV230SwipeResistsSubharmonicHarmonyDropAndBidirectionalCleaner() {
        let sr = 44_100.0
        let n = 2048
        let tracker = RealtimePitchTracker(frameSize: n)

        // 1. 合唱三度/五度和声 + 低音贝斯串扰（复现《爱错》D#4 掉 D#2 -2400¢ 与 G#3 掉 G#2 -1200¢）：SWIPE+MPM 必须锁主唱基频！
        let lead1 = 311.13 // D#4
        let twoPi = 2.0 * Double.pi
        var chorusSamples = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let wt = twoPi * Double(i) / sr
            var v = 0.8 * sin(lead1 * wt)
            v += 0.7 * sin(2.0 * lead1 * wt)
            v += 0.45 * sin(3.0 * lead1 * wt)
            v += 0.4 * sin(392.0 * wt)
            v += 0.3 * sin(784.0 * wt)
            v += 0.4 * sin(80.0 * wt)
            chorusSamples[i] = Float(v * 0.25)
        }
        let fr1 = tracker.detectSingleFrame(samples: chorusSamples, sampleRate: sr, timestamp: 0)
        XCTAssertTrue(fr1.isVoiced)
        XCTAssertLessThan(abs(1200.0 * log2(fr1.frequency / lead1)), 35.0, "合唱三度和声不应掉到 D#2 次谐波，实测 \(fr1.frequency)Hz")

        let lead2 = 207.65 // G#3
        var fifthSamples = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let wt = twoPi * Double(i) / sr
            var v = 0.75 * sin(lead2 * wt)
            v += 0.85 * sin(2.0 * lead2 * wt)
            v += 0.5 * sin(3.0 * lead2 * wt)
            v += 0.38 * sin(311.13 * wt)
            v += 0.3 * sin(622.25 * wt)
            fifthSamples[i] = Float(v * 0.25)
        }
        let fr2 = tracker.detectSingleFrame(samples: fifthSamples, sampleRate: sr, timestamp: 0)
        XCTAssertTrue(fr2.isVoiced)
        XCTAssertLessThan(abs(1200.0 * log2(fr2.frequency / lead2)), 35.0, "五度和声不应掉到 G#2 次谐波，实测 \(fr2.frequency)Hz")

        // 2. v5 双向参考清洗：既能把持续高潮 D6(86) 折回 D5(74)，也能把持续低次谐波 G#2(44)/D#2(39) 折回 G#3(56)/D#4(63)，并清掉男声 C#6 齿音
        var mixedRef: [PitchFrame] = []
        for k in 0..<500 {
            let m: Double
            let conf: Double
            if k >= 100 && k < 150 {
                m = 44.0; conf = 0.85 // 连续 0.5s 掉低八度 G#2
            } else if k >= 200 && k < 210 {
                m = 39.0; conf = 0.82 // 短时 -24 次谐波 D#2（真音 D#4 = 63）
            } else if k >= 180 && k < 230 {
                m = 63.0; conf = 0.92 // D#4 乐句上下文
            } else if k >= 300 && k < 350 {
                m = 86.0; conf = 0.88 // 连续高潮 +12 二次谐波 D6（真音 D5 = 74）
            } else if k >= 420 && k < 425 {
                m = 85.0; conf = 0.65 // 齿音擦音假 C#6
            } else {
                m = (k % 80 < 40) ? 58.0 : 68.0 // 正常音域 A#3–G#4 (p85=68, 74 <= 68+8=76)
                conf = 0.92
            }
            mixedRef.append(PitchFrame(time: Double(k) * 0.01, frequency: PitchMath.midiToFreq(m), midi: m, confidence: conf, rmsDb: -15, isVoiced: true))
        }
        let cleaned = CoreMLSeparationService.cleanReferenceOctaveOutliers(frames: mixedRef)
        XCTAssertEqual(cleaned[125].midi, 56.0, accuracy: 0.3, "连续 G#2 次谐波段应被折回 G#3")
        XCTAssertEqual(cleaned[205].midi, 63.0, accuracy: 0.3, "D#2 (-24) 次谐波应被折回 D#4")
        XCTAssertEqual(cleaned[325].midi, 74.0, accuracy: 0.3, "高潮 D6 谐波段应被折回 D5")
        XCTAssertFalse(cleaned[422].isVoiced, "低清晰度超高频齿音 C#6 应被滤除")

        // 3. LRC 智能拆分 >8.5s 超长副歌连句
        let lrc = LRCParser.parse("[00:00.00]第一句歌词\n[00:05.00]第二句歌词\n[00:10.00]第三句歌词\n[00:15.00]第四句歌词")
        let longChorus = (0..<1800).map { k -> PitchFrame in
            let t = Double(k) * 0.01
            let isDip = (abs(t - 5.0) < 0.08) || (abs(t - 10.0) < 0.08) || (abs(t - 15.0) < 0.08)
            return PitchFrame(time: t, frequency: PitchMath.midiToFreq(64.0), midi: 64.0, confidence: 0.9, rmsDb: isDip ? -38.0 : -14.0, isVoiced: !isDip)
        }
        let splitPhrases = CoreMLSeparationService.segmentPhrases(frames: longChorus, hopSeconds: 0.01, lrc: lrc)
        XCTAssertGreaterThanOrEqual(splitPhrases.count, 3, "18 秒超长副歌应按歌词气口自然拆分为多句，实测 \(splitPhrases.count)")

        // 4. 快速换音 ±20ms 容差不会给持续跑调放水，且平淡无动态演唱的感情分仍明显低于真实起伏演唱
        let hop = 0.01
        var refF: [PitchFrame] = []
        var fastJitterGood: [PitchFrame] = []
        var offKeyFlat: [PitchFrame] = []
        for i in 0..<1000 {
            let t = Double(i) * hop
            let pIdx = Int(t / 2.5)
            let localT = t - Double(pIdx) * 2.5
            if localT >= 0.3 && localT <= 2.2 {
                // 每 0.25s 换一次音的快速 R&B 旋律，各句强弱梯度明显 (-21, -17, -13, -10 dB)
                let noteStep = Int((localT - 0.3) / 0.25)
                let rm = 60.0 + Double((noteStep % 2 == 0) ? 0 : 5)
                let db = -21.0 + Double(pIdx) * 3.6
                refF.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(rm), midi: rm, confidence: 0.95, rmsDb: db, isVoiced: true, articulationClarity: 0.7))
                // 正常快歌演唱：音准完全准确，仅换音微早 20ms + 外放非线性压缩动态
                let uIdx = min(999, i + 2)
                let uLocal = (Double(uIdx) * hop) - Double(pIdx) * 2.5
                let uStep = max(0, Int((uLocal - 0.3) / 0.25))
                let umGood = 60.0 + Double((uStep % 2 == 0) ? 0 : 5)
                let uDbComp = -16.0 + tanh((db + 16.0) / 5.0) * 5.2
                fastJitterGood.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(umGood), midi: umGood, confidence: 0.92, rmsDb: uDbComp, isVoiced: true, articulationClarity: 0.7))
                // 跑调 +2.5 半音 + 毫无强弱变化的平淡演唱
                offKeyFlat.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(rm + 2.5), midi: rm + 2.5, confidence: 0.92, rmsDb: -18.0, isVoiced: true, articulationClarity: 0.7))
            } else {
                let s = PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80, isVoiced: false)
                refF.append(s); fastJitterGood.append(s); offKeyFlat.append(s)
            }
        }
        let phs = CoreMLSeparationService.segmentPhrases(frames: refF, hopSeconds: hop)
        let refObj = ReferenceAnalysis(songId: "v230-rnb", title: "快速R&B与区分度回归", duration: 10.0, sampleRate: 44100, hopSeconds: hop, estimatedBpm: 96, estimatedKey: "C Major", separationMode: "ai_mdx", frames: refF, phrases: phs, analysisVersion: CoreMLSeparationService.currentAnalysisVersion)
        let goodRep = VocalScoringEngine.evaluatePerformance(reference: refObj, userFrames: fastJitterGood)
        let badRep = VocalScoringEngine.evaluatePerformance(reference: refObj, userFrames: offKeyFlat, config: ScoringConfig(allowOctaveShift: false))
        XCTAssertGreaterThanOrEqual(goodRep.dimensions.pitch, 95.0, "20ms 换音微差不应误扣快歌音准，实测 \(goodRep.dimensions.pitch)")
        XCTAssertGreaterThanOrEqual(goodRep.dimensions.expression, 90.0, "非线性压缩但强弱走势一致应得高感情分，实测 \(goodRep.dimensions.expression)")
        XCTAssertLessThan(badRep.dimensions.pitch, 25.0, "持续跑调 +2.5 半音绝不可放水，实测 \(badRep.dimensions.pitch)")
        XCTAssertLessThan(badRep.dimensions.expression, 65.0, "平淡无强弱对比演唱感情分必须明显偏低，实测 \(badRep.dimensions.expression)")
    }

    func testV240SwiftF0NeuralPitchAndCoachHelpers() throws {
        // 1. 验证端侧内置 116KB SwiftF0 神经权重已打包且可用
        let engine = SwiftF0Engine.shared
        XCTAssertTrue(engine.isAvailable, "swift_f0_weights.bin 必须已内置到 App Bundle 中")
        XCTAssertGreaterThanOrEqual(engine.modelSizeKB, 100)

        // 2. 验证 SwiftF0 神经推理在 440Hz 复合泛音与 207.65Hz+纯五度和声(次谐波陷阱)上的精确度
        let sr = 44100.0
        let count = Int(sr * 1.2)
        var sig440 = [Float](repeating: 0, count: count)
        var sigHarmony = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sr
            let a = 0.30 * sin(2.0 * .pi * 440.0 * t)
            let b = 0.16 * sin(2.0 * .pi * 880.0 * t)
            sig440[i] = Float(a + b)

            let h1 = 0.28 * sin(2.0 * .pi * 207.65 * t)
            let h2 = 0.22 * sin(2.0 * .pi * 415.30 * t)
            let h3 = 0.18 * sin(2.0 * .pi * 311.13 * t)
            sigHarmony[i] = Float(h1 + h2 + h3)
        }

        let frames440 = try XCTUnwrap(engine.extractTrack(monoSamples: sig440, sampleRate: sr, hopSize: 441, rmsDbThreshold: -55.0))
        let mid440 = frames440.dropFirst(15).dropLast(15).filter { $0.isVoiced && $0.frequency > 0 }.map(\.frequency).sorted()
        XCTAssertFalse(mid440.isEmpty, "440Hz 信号应被 SwiftF0 识别为有声")
        let med440 = mid440[mid440.count / 2]
        XCTAssertEqual(med440, 440.0, accuracy: 3.5, "SwiftF0 440Hz 偏差过大：\(med440)")

        let framesHarm = try XCTUnwrap(engine.extractTrack(monoSamples: sigHarmony, sampleRate: sr, hopSize: 441, rmsDbThreshold: -55.0))
        let midHarm = framesHarm.dropFirst(15).dropLast(15).filter { $0.isVoiced && $0.frequency > 0 }.map(\.frequency).sorted()
        XCTAssertFalse(midHarm.isEmpty, "207.65Hz+五度和声应被 SwiftF0 识别为有声")
        let medHarm = midHarm[midHarm.count / 2]
        XCTAssertEqual(medHarm, 207.65, accuracy: 4.5, "SwiftF0 在纯五度和声下不得掉入 103.8Hz 次谐波：实测 \(medHarm)")

        // 3. 验证 AI 声乐私教时间戳解析与端点归一化
        let links = AIVocalCoachService.extractTimestampLinks(from: "失分集中在 [02:46 第19句] 和 [03:05 第21句]，另外 02:46 重复应去重。")
        XCTAssertEqual(links.count, 2)
        XCTAssertEqual(links[0].seconds, 166.0, accuracy: 0.1)
        XCTAssertEqual(links[1].seconds, 185.0, accuracy: 0.1)

        let ep = try AIVocalCoachService.normalizedEndpoint(from: "https://api.deepseek.com/v1/")
        XCTAssertEqual(ep.absoluteString, "https://api.deepseek.com/v1/chat/completions")
    }

    func testV241CoachMarkdownRawSecondsAndLiveSegmentMatching() {
        // 1. 验证 AI 私教 Markdown 块级解析与原始秒数时间戳自动美化
        let sampleMd = """
        # 本场复盘
        ## 1. 本场核心短板定位
        - `[184.2 第33句]` 音高平均 **-41¢**，且 `other>150c=22.9%`
        1. **换声区降 Key 扒唱**：先用 0.85x 慢速跟练
        ---
        > 注意放松喉咙
        """
        let blocks = AICoachMarkdownParser.parseBlocks(sampleMd)
        XCTAssertEqual(blocks.count, 6)
        XCTAssertEqual(blocks[0], .heading(level: 1, text: "本场复盘"))
        XCTAssertEqual(blocks[1], .heading(level: 2, text: "1. 本场核心短板定位"))
        if case .bullet(_, let bText) = blocks[2] {
            let spans = AICoachMarkdownParser.parseInlineSpans(bText)
            XCTAssertTrue(spans.contains(.timestamp("03:04 第33句")), "原始秒数应美化为 03:04 第33句：\(spans)")
            XCTAssertTrue(spans.contains(.bold("-41¢")))
            XCTAssertTrue(spans.contains(.code("other>150c=22.9%")))
        } else {
            XCTFail("Expected bullet block")
        }
        XCTAssertEqual(blocks[4], .divider)
        XCTAssertEqual(blocks[5], .quote(text: "注意放松喉咙"))

        let rawLinks = AIVocalCoachService.extractTimestampLinks(from: "重点在 `[184.2 第33句]` 和 `[210.3 第38句]`，以及 [03:04] 去重。")
        XCTAssertEqual(rawLinks.count, 2)
        XCTAssertEqual(rawLinks[0].label, "03:04 第33句")
        XCTAssertEqual(rawLinks[0].seconds, 184.2, accuracy: 0.1)
        XCTAssertEqual(rawLinks[1].label, "03:30 第38句")
        XCTAssertEqual(rawLinks[1].seconds, 210.3, accuracy: 0.1)

        // 2. 验证 Live 片段视频「歌词 + 旋律双重定位」与片段打分（含相同旋律不同歌词的重复段区分！）
        let hop = 0.01
        let songDur = 40.0
        let totalN = Int(songDur / hop)
        var songFrames: [PitchFrame] = []
        // 构造 4 段各 8 秒乐句：
        // P0 (2..9s): 主歌一 (旋律 A, 歌词: 北风吹过寂寞的夜空)
        // P1 (11..18s): 副歌一 (旋律 B 高音爬升, 歌词: 多少不能原谅的错 却不能重来)
        // P2 (20..27s): 主歌二 (同旋律 A, 歌词: 窗外雨声敲打着回忆)
        // P3 (29..36s): 副歌二 (同旋律 B, 歌词: 我从哪里起飞 爱错爱错)
        func melodyA(_ localT: Double) -> Double {
            if localT < 2.0 { return 60.0 }
            if localT < 4.0 { return 62.0 }
            if localT < 5.5 { return 64.0 }
            return 62.0
        }
        func melodyB(_ localT: Double) -> Double {
            if localT < 2.0 { return 67.0 }
            if localT < 4.0 { return 71.0 }
            if localT < 5.5 { return 74.0 }
            return 72.0
        }
        let segSpecs: [(Double, Double, String, (Double) -> Double)] = [
            (2.0, 9.0, "北风吹过寂寞的夜空", melodyA),
            (11.0, 18.0, "多少不能原谅的错 却不能重来", melodyB),
            (20.0, 27.0, "窗外雨声敲打着回忆", melodyA),
            (29.0, 36.0, "我从哪里起飞 爱错爱错", melodyB),
        ]
        for i in 0..<totalN {
            let t = Double(i) * hop
            if let seg = segSpecs.first(where: { t >= $0.0 && t <= $0.1 }) {
                let m = seg.3(t - seg.0)
                songFrames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(m), midi: m, confidence: 0.96, rmsDb: -16.0, isVoiced: true, articulationClarity: 0.72))
            } else {
                songFrames.append(PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80.0, isVoiced: false))
            }
        }
        let songPhrases = segSpecs.enumerated().map { idx, seg in
            let sub = songFrames.filter { $0.time >= seg.0 && $0.time <= seg.1 }
            let notes = CoreMLSeparationService.quantizeNotes(in: sub, hopSeconds: hop)
            return VocalPhrase(index: idx, startTime: seg.0, endTime: seg.1, lyric: seg.2, notes: notes)
        }
        let songRef = ReferenceAnalysis(
            songId: "seg-test-song",
            title: "爱错",
            duration: songDur,
            sampleRate: 44100,
            hopSeconds: hop,
            estimatedBpm: 90,
            estimatedKey: "C Major",
            separationMode: "ai_mdx",
            frames: songFrames,
            phrases: songPhrases
        )

        // 构造一个 9 秒的片段视频（只唱了第 3 段 主歌二 20..27s，片段前有 1 秒静音 -> 理想 offset = +19.0s）
        var clipFrames: [PitchFrame] = []
        for i in 0..<900 {
            let t = Double(i) * hop
            if t >= 1.0 && t <= 8.0 {
                let m = melodyA(t - 1.0) + 0.08
                clipFrames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(m), midi: m, confidence: 0.95, rmsDb: -16.0, isVoiced: true, articulationClarity: 0.70))
            } else {
                clipFrames.append(PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80.0, isVoiced: false))
            }
        }
        let clipAna = ReferenceAnalysis(
            songId: "clip-1",
            title: "主歌二片段",
            duration: 9.0,
            sampleRate: 44100,
            hopSeconds: hop,
            estimatedBpm: 90,
            estimatedKey: "C Major",
            separationMode: "ai_mdx",
            frames: clipFrames,
            phrases: CoreMLSeparationService.segmentPhrases(frames: clipFrames, hopSeconds: hop)
        )

        // 带 ASR 识别到的主歌二模糊歌词（故意错 1 个字）-> 必须精准锁定第 3 句（主歌二）而不是旋律完全相同的第 1 句！
        let match = LiveSegmentMatcher.matchClipSync(
            clipAnalysis: clipAna,
            songReference: songRef,
            recognizedLyrics: "窗外雨声敲打这回忆"
        )
        XCTAssertTrue(match.isPartialClip)
        let top = match.candidates.first
        XCTAssertNotNil(top)
        XCTAssertEqual(top?.startPhraseIdx, 2, "应通过歌词+旋律双重定位锁定主歌二(idx=2)，实测 \(String(describing: top))")
        XCTAssertEqual(top?.offsetSec ?? 0, 19.0, accuracy: 0.15)
        XCTAssertGreaterThan(top?.lyricScore ?? 0, 60.0)

        // 片段打分模式：不应因只唱了 1/4 首歌而被完整度拉低，总分应 >= 850 分！
        let evalOut = LiveSegmentMatcher.evaluateSegment(
            clipAnalysis: clipAna,
            songReference: songRef,
            candidate: top,
            segmentOnlyMode: true
        )
        XCTAssertGreaterThanOrEqual(evalOut.report.totalScore1000, 850, "片段模式应公正打高分，实测 \(evalOut.report.totalScore1000)")
        XCTAssertEqual(evalOut.report.phrases.count, 1)
        XCTAssertEqual(evalOut.report.phrases.first?.lyric, "窗外雨声敲打着回忆")
        XCTAssertEqual(evalOut.userAudioOffsetSec, 19.0, accuracy: 0.15)

        // 歌词关键字搜索测试
        let hits = LiveSegmentMatcher.searchPhrasesByKeyword(query: "原谅的错", phrases: songPhrases)
        XCTAssertEqual(hits.first?.phraseIdx, 1)
    }

    func testV242ABSegmentSlicingAndSungRangeDetection() throws {
        let hop = 0.01
        let songDur = 40.0
        let totalN = Int(songDur / hop)
        var songFrames: [PitchFrame] = []
        let spans: [(Double, Double, Double, String)] = [
            (2.0, 9.0, 62.0, "第一段主歌"),
            (11.0, 18.0, 65.0, "第二段主歌"),
            (20.0, 27.0, 69.0, "高潮副歌A-B精练"),
            (29.0, 36.0, 67.0, "尾声收尾")
        ]
        for i in 0..<totalN {
            let t = Double(i) * hop
            if let sp = spans.first(where: { t >= $0.0 && t <= $0.1 }) {
                songFrames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(sp.2), midi: sp.2, confidence: 0.96, rmsDb: -16.0, isVoiced: true, articulationClarity: 0.72))
            } else {
                songFrames.append(PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80.0, isVoiced: false))
            }
        }
        let songPhrases = spans.enumerated().map { idx, sp in
            let sub = songFrames.filter { $0.time >= sp.0 && $0.time <= sp.1 }
            return VocalPhrase(index: idx, startTime: sp.0, endTime: sp.1, lyric: sp.3, notes: CoreMLSeparationService.quantizeNotes(in: sub, hopSeconds: hop))
        }
        let songRef = ReferenceAnalysis(
            songId: "ab-test-song",
            title: "测试精练曲",
            duration: songDur,
            sampleRate: 44100,
            hopSeconds: hop,
            estimatedBpm: 92,
            estimatedKey: "C Major",
            separationMode: "ai_mdx",
            frames: songFrames,
            phrases: songPhrases
        )

        // 用户仅在扒唱模式唱了第 3 句 A–B 段 (20..27s)
        var abUserFrames: [PitchFrame] = []
        for i in 2000...2700 {
            let t = Double(i) * hop
            let m = 69.0 + 0.06
            abUserFrames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(m), midi: m, confidence: 0.95, rmsDb: -16.0, isVoiced: true, articulationClarity: 0.72))
        }

        // 1. 整首打分会被完整度惩罚拖低，而 A–B 段独立分析必须公正给高分且不扣未唱完分
        let fullRep = VocalScoringEngine.evaluatePerformance(reference: songRef, userFrames: abUserFrames)
        XCTAssertLessThan(fullRep.totalScore1000, 500, "整曲打分应因只唱 1/4 而偏低")

        let (abRep, slicedRef) = VocalScoringEngine.evaluateSegmentPerformance(
            reference: songRef,
            userFrames: abUserFrames,
            startTime: 19.8,
            endTime: 27.2,
            label: "A-B",
            userAudioOffsetSec: 19.8,
            recordedPlaybackRate: 0.75
        )
        XCTAssertTrue(abRep.isSegmentReport)
        XCTAssertGreaterThanOrEqual(abRep.totalScore1000, 850, "A–B 独立分析不应受未唱段落惩罚，实测 \(abRep.totalScore1000)")
        XCTAssertGreaterThanOrEqual(abRep.dimensions.completeness, 90.0)
        XCTAssertEqual(abRep.phrases.count, 1)
        XCTAssertEqual(abRep.phrases.first?.lyric, "高潮副歌A-B精练")
        XCTAssertEqual(abRep.userAudioOffsetSec ?? 0, 19.8, accuracy: 0.01)
        XCTAssertEqual(abRep.recordedPlaybackRate ?? 0, 0.75, accuracy: 0.01)
        XCTAssertEqual(slicedRef.phrases.count, 1)
        XCTAssertTrue(abRep.title.contains("A-B"))

        // 2. 验证 A–B 框选切入单个长句内部时自动裁切乐句起止边界
        let halfSlice = VocalScoringEngine.sliceReference(reference: songRef, startTime: 22.0, endTime: 25.0, label: "A-B")
        XCTAssertEqual(halfSlice.phrases.count, 1)
        XCTAssertEqual(halfSlice.phrases[0].startTime, 22.0, accuracy: 0.05)
        XCTAssertEqual(halfSlice.phrases[0].endTime, 25.0, accuracy: 0.05)

        // 3. 验证正常模式提前结束时的已唱段落自动检测
        let sung = try XCTUnwrap(VocalScoringEngine.detectSungRange(reference: songRef, userFrames: abUserFrames))
        XCTAssertEqual(sung.sungPhraseCount, 1)
        XCTAssertEqual(sung.totalPhraseCount, 4)
        XCTAssertEqual(sung.firstPhraseNumber, 3)
        XCTAssertEqual(sung.lastPhraseNumber, 3)

        // 4. 验证新增片段元数据序列化与反序列化完整保留
        let enc = JSONEncoder()
        let data = try enc.encode(abRep)
        let decoded = try JSONDecoder().decode(VocalReport.self, from: data)
        XCTAssertTrue(decoded.isSegmentReport)
        XCTAssertEqual(decoded.userAudioOffsetSec ?? 0, 19.8, accuracy: 0.01)
        XCTAssertEqual(decoded.recordedPlaybackRate ?? 0, 0.75, accuracy: 0.01)
    }

    func testV243SixDimensionCalibrationAndCoachGrounding() {
        let hop = 0.01
        let dur = 18.0
        let totalN = Int(dur / hop)
        // 构造 6 句压缩主歌参考谱（refDyn ≈ 7.2dB，每句 2.2s 含长音，模拟《爱错》主歌片段）
        let refDbByPhrase = [-17.5, -16.0, -17.0, -15.5, -16.5, -15.0]
        var refFrames: [PitchFrame] = []
        var flatHalfSemitoneUsr: [PitchFrame] = []
        var breathSagUsr: [PitchFrame] = []
        var verseExpressiveUsr: [PitchFrame] = []
        var halfMissedUsr: [PitchFrame] = []

        for i in 0..<totalN {
            let t = Double(i) * hop
            let pIdx = Int(t / 3.0)
            let localT = t - Double(pIdx) * 3.0
            if pIdx < 6 && localT >= 0.4 && localT <= 2.6 {
                let u = (localT - 0.4) / 2.2 // 0..1
                let rm = 60.0 + Double(pIdx % 3) * 2.0
                let rDb = refDbByPhrase[pIdx] + 2.5 * sin(Double.pi * u)
                refFrames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(rm), midi: rm, confidence: 0.95, rmsDb: rDb, isVoiced: true, articulationClarity: 0.22))

                // Case A: 全程稳定偏低 48¢ + 近麦男声 clarity=0.085（此前明亮度被线性压缩成 9%、音准被虚高到 95+）
                let mA = rm - 0.48
                flatHalfSemitoneUsr.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(mA), midi: mA, confidence: 0.93, rmsDb: rDb, isVoiced: true, articulationClarity: 0.085))

                // Case B: 长音泄气下滑 -60¢ + 呼吸声压抖动 ±5dB（此前因 stdDev<22¢ 误拿气息 99 分）
                let mB = rm - 0.60 * u
                let dbB = rDb + 5.2 * sin(2.0 * Double.pi * 2.2 * localT) - 3.0 * u
                breathSagUsr.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(mB), midi: mB, confidence: 0.92, rmsDb: dbB, isVoiced: true, articulationClarity: 0.20))

                // Case C: 主歌短片段里句间音量顺序与压缩原唱略反（如离麦距离漂移），但演唱动态丰富 11dB 且句内有呼吸起伏
                let exprPhraseBase = [-13.5, -18.0, -14.5, -18.5, -15.0, -19.0][pIdx]
                let dbC = exprPhraseBase + 4.5 * sin(Double.pi * u)
                verseExpressiveUsr.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(rm), midi: rm, confidence: 0.94, rmsDb: dbC, isVoiced: true, articulationClarity: 0.20))

                // Case D: 每句只唱前 47% 后半句断气漏唱（此前 #8 覆盖 47% 却拿 96 分）
                if u <= 0.47 {
                    halfMissedUsr.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(rm), midi: rm, confidence: 0.94, rmsDb: rDb, isVoiced: true, articulationClarity: 0.20))
                } else {
                    halfMissedUsr.append(PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80, isVoiced: false))
                }
            } else {
                let s = PitchFrame(time: t, frequency: 0, midi: 0, confidence: 0, rmsDb: -80, isVoiced: false)
                refFrames.append(s); flatHalfSemitoneUsr.append(s); breathSagUsr.append(s); verseExpressiveUsr.append(s); halfMissedUsr.append(s)
            }
        }

        let phrases = CoreMLSeparationService.segmentPhrases(frames: refFrames, hopSeconds: hop)
        let ref = ReferenceAnalysis(
            songId: "v243-cal",
            title: "六维校准基准曲",
            duration: dur,
            sampleRate: 44100,
            hopSeconds: hop,
            estimatedBpm: 90,
            estimatedKey: "C Major",
            separationMode: "ai_mdx",
            frames: refFrames,
            phrases: phrases
        )

        // 1. 稳定偏低 48¢ 的音准应落在真实的 78–89 区间（不再虚高到 95+）；近麦男声明亮度不再被压到 9%
        let repA = VocalScoringEngine.evaluatePerformance(reference: ref, userFrames: flatHalfSemitoneUsr)
        XCTAssertLessThan(repA.dimensions.pitch, 90.0, "全程偏低 48¢ 音准不得虚高到 90+，实测 \(repA.dimensions.pitch)")
        XCTAssertGreaterThan(repA.dimensions.pitch, 75.0, "48¢ 微偏不应误判崩盘，实测 \(repA.dimensions.pitch)")
        let brightA = repA.diagnostics?.articulationBrightness ?? 0
        XCTAssertGreaterThanOrEqual(brightA, 35.0, "近麦男声对数标定咬字明亮度不应被压到 9%，实测 \(brightA)%")

        // 2. 长音尾段泄气下落 -60¢ + 呼吸晃动必须明显拉低气息分（不再白送 99 分）
        let repB = VocalScoringEngine.evaluatePerformance(reference: ref, userFrames: breathSagUsr)
        XCTAssertLessThan(repB.dimensions.breathStability, 78.0, "长音泄气掉高 60¢ + 音量晃动必须拉低气息分，实测 \(repB.dimensions.breathStability)")

        // 3. 压缩主歌短段中正常富有起伏的演唱，感情分不应误崩到 50 分
        let repC = VocalScoringEngine.evaluatePerformance(reference: ref, userFrames: verseExpressiveUsr)
        XCTAssertGreaterThanOrEqual(repC.dimensions.expression, 70.0, "主歌富有动态起伏的演唱感情分不应崩到 50，实测 \(repC.dimensions.expression)")

        // 4. 半句漏唱 (cov=47%) 单句得分必须明显低于 85（不再拿 96 分 Perfect）
        let repD = VocalScoringEngine.evaluatePerformance(reference: ref, userFrames: halfMissedUsr)
        let firstPhraseScore = repD.phrases.first?.score ?? 100
        XCTAssertLessThan(firstPhraseScore, 83.0, "仅覆盖 47% 的乐句不得拿 96 分，实测 \(firstPhraseScore)")

        // 5. AI 私教输入日志必须自带中文六维实得分核对表与最低/最高分提示，杜绝把感情 E 错看成气息 B
        let coachInput = AIVocalCoachService.buildCoachInputLog(report: repB, reference: ref)
        XCTAssertTrue(coachInput.contains("本场六维实得分核对表"))
        XCTAssertTrue(coachInput.contains("感情（Expression）"))
        XCTAssertTrue(coachInput.contains("气息（Breath）"))
        XCTAssertTrue(coachInput.contains("【本场最低分维度】"))
    }

    func testV246PendingImportJobDeterministicIdsAndPersistence() throws {
        let id1 = PendingImportJob.makeJobId(source: "netease", urlId: "25642214")
        let id2 = PendingImportJob.makeJobId(source: "netease", urlId: "25642214")
        XCTAssertEqual(id1, id2)
        XCTAssertEqual(id1, "online_netease_25642214")

        let d1 = PendingImportJob.makeDirectJobId(urlString: "https://example.com/song.mp3")
        let d2 = PendingImportJob.makeDirectJobId(urlString: "https://example.com/song.mp3")
        let d3 = PendingImportJob.makeDirectJobId(urlString: "https://example.com/other.mp3")
        XCTAssertEqual(d1, d2)
        XCTAssertNotEqual(d1, d3)

        let partial = PendingImportJob(
            id: id1,
            title: "爱错",
            artist: "王力宏",
            source: "netease",
            urlId: "25642214",
            lyricId: "25642214",
            downloadedAudioFilename: nil,
            downloadedBytes: 3_145_728,
            expectedBytes: 6_291_456,
            stage: "downloading"
        )
        XCTAssertFalse(partial.isAudioReady)
        XCTAssertTrue(partial.statusSummary.contains("50%"))
        XCTAssertTrue(partial.statusSummary.contains("断点续传"))

        let data = try JSONEncoder().encode(partial)
        let decoded = try JSONDecoder().decode(PendingImportJob.self, from: data)
        XCTAssertEqual(decoded.id, partial.id)
        XCTAssertEqual(decoded.downloadedBytes, 3_145_728)

        let ready = PendingImportJob(
            id: id1,
            title: "爱错",
            artist: "王力宏",
            source: "netease",
            urlId: "25642214",
            lyricId: "25642214",
            downloadedAudioFilename: "original.mp3",
            downloadedBytes: 6_291_456,
            expectedBytes: 6_291_456,
            stage: "downloaded"
        )
        XCTAssertTrue(ready.isAudioReady)
        XCTAssertTrue(ready.statusSummary.contains("AI 分离"))
    }
}
