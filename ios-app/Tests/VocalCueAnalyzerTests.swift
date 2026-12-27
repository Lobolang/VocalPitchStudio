import AVFoundation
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

    func testOfflineAutoTuneMixDecodesMono48kM4AWithoutErrorZero() throws {
        let tmp = FileManager.default.temporaryDirectory
        let m4aURL = tmp.appendingPathComponent("test_mono48k_\(UUID().uuidString).m4a")
        let bgmURL = tmp.appendingPathComponent("test_bgm44k_\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: m4aURL)
            try? FileManager.default.removeItem(at: bgmURL)
        }

        // 1. 写入真实单声道 48kHz AAC (.m4a)，精确复现 iPhone 临时干声格式
        let monoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let m4aSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        do {
            let m4aFile = try AVAudioFile(forWriting: m4aURL, settings: m4aSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buf = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: 24_000)!
            buf.frameLength = 24_000
            if let ch = buf.floatChannelData?[0] {
                for i in 0..<24_000 { ch[i] = 0.35 * Float(sin(2.0 * .pi * 440.0 * Double(i) / 48_000.0)) }
            }
            try m4aFile.write(from: buf)
        }

        // 2. 写入真实立体声 44.1kHz WAV BGM
        let stereoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false)!
        let wavSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            let wavFile = try AVAudioFile(forWriting: bgmURL, settings: wavSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buf = AVAudioPCMBuffer(pcmFormat: stereoFmt, frameCapacity: 22_050)!
            buf.frameLength = 22_050
            if let ch = buf.floatChannelData {
                for i in 0..<22_050 {
                    let v = 0.2 * Float(sin(2.0 * .pi * 220.0 * Double(i) / 44_100.0))
                    ch[0][i] = v
                    ch[1][i] = v
                }
            }
            try wavFile.write(from: buf)
        }

        let uFrames = (0..<50).map { PitchFrame(time: Double($0) * 0.01, frequency: 440.0, midi: 69.0, confidence: 0.9, rmsDb: -18.0, isVoiced: true) }
        let rFrames = (0..<50).map { PitchFrame(time: Double($0) * 0.01, frequency: PitchMath.midiToFreq(71.0), midi: 71.0, confidence: 0.9, rmsDb: -15.0, isVoiced: true) }

        let demo = try VoiceDemoLabService.generateOfflineAutoTuneMix(
            userVoiceURL: m4aURL,
            accompanimentURL: bgmURL,
            userFrames: uFrames,
            referenceFrames: rFrames,
            latencyMs: 30.0,
            octaveShiftSemitones: 0
        )
        defer {
            try? FileManager.default.removeItem(at: demo.vocalOnlyURL)
            try? FileManager.default.removeItem(at: demo.fullMixURL)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: demo.fullMixURL.path))
        let size = (try FileManager.default.attributesOfItem(atPath: demo.fullMixURL.path)[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(size, 40_000)
    }

    func testWordLevelLyricCueMappingMarksFalsettoAndBreath() {
        let n1 = NoteBlock(startTime: 1.0, endTime: 2.0, midiPitch: 64.0)
        let n2 = NoteBlock(startTime: 2.6, endTime: 3.8, midiPitch: 74.0)
        let cues = VocalCueSheet(
            breathPoints: [BreathCue(time: 2.3, gapDuration: 0.6, isDeepBreath: true)],
            noteCues: [
                n1.id: NoteVocalCue(dynamicLevel: .strong, isFalsetto: false, hasVibrato: false, slideKind: .none, isPeakNote: false),
                n2.id: NoteVocalCue(dynamicLevel: .soft, isFalsetto: true, hasVibrato: false, slideKind: .none, isPeakNote: false, isLongSoft: true),
            ],
            envelopeStepSec: 0.1,
            envelope: [],
            peakMidi: 74.0
        )
        let segs = VocalCueAnalyzer.buildStyledLyricSegments(
            text: "看着尘埃 掉下来世界",
            lineStart: 1.0,
            lineEnd: 3.8,
            notes: [n1, n2],
            cueSheet: cues
        )
        XCTAssertTrue(segs.contains { $0.cue == .falsetto })
        XCTAssertTrue(segs.contains { $0.cue == .strong })
        XCTAssertTrue(segs.contains { $0.cue == .breath })
    }

    func testSpeakerModeCapturesSoftC5AndRejectsChaoticBleed() {
        let sr = 48_000.0
        let tracker = RealtimePitchTracker(
            frameSize: 2048,
            minFrequency: 90.0,
            maxFrequency: 1350.0,
            clarityThreshold: 0.52,
            rmsDbThreshold: -35.0,
            requireStableOnset: true
        )

        // 1. 轻声 C5 (523.25Hz) 仅 -42 dBFS（低于 -35 dB 主门限 7 dB），连续 3 帧应稳稳捕捉！
        let ampSoftC5: Float = Float(pow(10.0, -42.0 / 20.0)) * 1.414
        var softFrame = [Float](repeating: 0, count: 2048)
        for i in 0..<2048 {
            softFrame[i] = ampSoftC5 * Float(sin(2.0 * .pi * 523.25 * Double(i) / sr))
        }
        _ = tracker.processRealtimeFrame(samples: softFrame, sampleRate: sr, timestamp: 0.01)
        let f2 = tracker.processRealtimeFrame(samples: softFrame, sampleRate: sr, timestamp: 0.02)
        let f3 = tracker.processRealtimeFrame(samples: softFrame, sampleRate: sr, timestamp: 0.03)
        XCTAssertTrue(f2.isVoiced || f3.isVoiced, "轻声 C5 高音应被稳稳捕捉")
        let detectedMidi = f3.isVoiced ? f3.midi : f2.midi
        XCTAssertEqual(detectedMidi, 72.0, accuracy: 0.5)

        // 2. 外放串音单帧随机跳频尖刺（连续帧间隔 > 5 半音）应被 2 帧锁定过滤掉！
        tracker.resetState()
        let ampBleed: Float = Float(pow(10.0, -32.0 / 20.0)) * 1.414
        let randomFreqs = [130.0, 290.0, 150.0, 410.0]
        var emittedCount = 0
        for (idx, freq) in randomFreqs.enumerated() {
            var buf = [Float](repeating: 0, count: 2048)
            for i in 0..<2048 { buf[i] = ampBleed * Float(sin(2.0 * .pi * freq * Double(i) / sr)) }
            let fr = tracker.processRealtimeFrame(samples: buf, sampleRate: sr, timestamp: 1.0 + Double(idx) * 0.01)
            if fr.isVoiced { emittedCount += 1 }
        }
        XCTAssertEqual(emittedCount, 0, "外放乱跳串音应被全部拦截")
    }

    func testQuantizeNotesSplitsThreeNoteMelismaAndPreservesVibrato() {
        // 1. 模拟《烟火里的尘埃》“埃”三段连贯转音（A4 69 -> 平滑滑至 B4 71 -> 平滑落至 G4 67）
        var melismaFrames: [PitchFrame] = []
        let hop = 0.01
        var t = 0.0
        func appendPitch(_ midi: Double, count: Int) {
            for _ in 0..<count {
                melismaFrames.append(PitchFrame(time: t, frequency: PitchMath.midiToFreq(midi), midi: midi, confidence: 0.9, rmsDb: -16.0, isVoiced: true))
                t += hop
            }
        }
        appendPitch(69.0, count: 35) // A4 350ms
        for k in 1...6 { appendPitch(69.0 + 2.0 * Double(k) / 6.0, count: 1) } // 60ms 连贯滑音
        appendPitch(71.0, count: 30) // B4 300ms
        for k in 1...6 { appendPitch(71.0 - 4.0 * Double(k) / 6.0, count: 1) } // 60ms 连贯滑落
        appendPitch(67.0, count: 35) // G4 350ms

        let notes = CoreMLSeparationService.quantizeNotes(in: melismaFrames, hopSeconds: hop)
        XCTAssertEqual(notes.count, 3, "三段连贯转音必须拆出 3 块独立音符条，不能吞并成一整块 A4")
        XCTAssertEqual(notes[0].midiPitch, 69.0, accuracy: 0.6)
        XCTAssertEqual(notes[1].midiPitch, 71.0, accuracy: 0.6)
        XCTAssertEqual(notes[2].midiPitch, 67.0, accuracy: 0.6)

        // 2. 模拟自然颤音长音（A4 69 ± 0.45 半音 6Hz 摆动 1 秒）不应被误切成碎块
        var vibFrames: [PitchFrame] = []
        for k in 0..<100 {
            let tk = Double(k) * hop
            let m = 69.0 + 0.45 * sin(2.0 * .pi * 6.0 * tk)
            vibFrames.append(PitchFrame(time: tk, frequency: PitchMath.midiToFreq(m), midi: m, confidence: 0.9, rmsDb: -16.0, isVoiced: true))
        }
        let vibNotes = CoreMLSeparationService.quantizeNotes(in: vibFrames, hopSeconds: hop)
        XCTAssertEqual(vibNotes.count, 1, "自然颤音长音应保持为 1 块完整音符")
        XCTAssertEqual(vibNotes[0].midiPitch, 69.0, accuracy: 0.3)
    }

    func testAiVadDropsInstrumentalSoloButKeepsClimaxPostLyricVocal() {
        let sr = 1000.0
        let dur = 20.0
        let total = Int(sr * dur)
        var monoVoc = [Float](repeating: 0.0005, count: total)
        let monoAcc = [Float](repeating: 0.15, count: total)

        // 1. 0..3s 前奏纯乐器微弱串音（ratio ~ 10%）
        for i in 1000..<2500 { monoVoc[i] = 0.05 }
        // 2. 5..8s 正常歌词演唱（ratio ~ 60%）
        for i in 5000..<8000 { monoVoc[i] = 0.20 }
        // 3. 11..13s 歌词外高潮长拖音（ratio ~ 75%，大音量）
        for i in 11000..<13000 { monoVoc[i] = 0.26 }
        // 4. 16..18s 无歌词吉他独奏微串音（ratio ~ 8%）
        for i in 16000..<18000 { monoVoc[i] = 0.045 }

        let lrc = LRCLyrics(lines: [LRCLine(time: 5.0, endTime: 19.0, text: "尘埃")])
        let rawFrames = [
            PitchFrame(time: 1.5, frequency: 440.0, midi: 69.0, confidence: 0.75, rmsDb: -26.0, isVoiced: true), // 前奏乐器
            PitchFrame(time: 6.5, frequency: 440.0, midi: 69.0, confidence: 0.85, rmsDb: -14.0, isVoiced: true), // 歌词内人声
            PitchFrame(time: 12.0, frequency: 523.25, midi: 72.0, confidence: 0.60, rmsDb: -12.0, isVoiced: true), // 歌词外高潮长拖音
            PitchFrame(time: 17.0, frequency: 330.0, midi: 64.0, confidence: 0.80, rmsDb: -27.0, isVoiced: true), // 无歌词吉他间奏
        ]

        let filtered = CoreMLSeparationService.filterInstrumentalFrames(
            frames: rawFrames,
            monoVocal: monoVoc,
            monoAcc: monoAcc,
            sampleRate: sr,
            duration: dur,
            lrc: lrc,
            isAiSeparated: true,
            adaptiveRmsDb: -44.0,
            vocalP95Db: -12.0
        )
        XCTAssertFalse(filtered[0].isVoiced, "前奏纯乐器串音必须被拦截")
        XCTAssertTrue(filtered[1].isVoiced, "歌词内正常演唱必须保留")
        XCTAssertTrue(filtered[2].isVoiced, "高潮长拖音即使超出歌词估时也必须由 AI-VAD 保留")
        XCTAssertFalse(filtered[3].isVoiced, "无歌词纯吉他间奏串音必须被拦截不判 Miss")
    }
}
