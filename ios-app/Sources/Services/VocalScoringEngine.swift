import Accelerate
import Foundation

/// 评分配置参数（与 Python ScoringConfig 1:1 对应）
public struct ScoringConfig: Sendable {
    public var allowOctaveShift: Bool
    public var keyTransposeSemitones: Double
    public var maxLatencySearchMs: Double
    public var transientIgnoreSec: Double

    public init(
        allowOctaveShift: Bool = true,
        keyTransposeSemitones: Double = 0.0,
        maxLatencySearchMs: Double = 300.0,
        transientIgnoreSec: Double = 0.08
    ) {
        self.allowOctaveShift = allowOctaveShift
        self.keyTransposeSemitones = keyTransposeSemitones
        self.maxLatencySearchMs = maxLatencySearchMs
        self.transientIgnoreSec = transientIgnoreSec
    }
}

/// 魅 KTV 式多维唱功评分引擎（与 Python `vocal_lab/scoring.py` 数学等价）：
/// - 支持实时逐帧音准评级与单句即时结算（跟唱中 < 2ms 零卡顿）
/// - 支持全曲结束后的延迟自动对齐、男女跨八度自适应、6 维雷达图评分、颤音/滑音检出与逐句问题定位
public enum VocalScoringEngine {

    // MARK: - 全民K歌式人性化音准评分映射（带自然颤音容差，跑调给 OK/Good，仅真正漏唱/完全偏离才判 Miss）
    public static func centErrorToScore(_ absCents: Double) -> Double {
        if absCents <= 20.0 { return 100.0 }
        if absCents <= 45.0 { return 100.0 - (absCents - 20.0) * (4.0 / 25.0) }     // 96..100
        if absCents <= 90.0 { return 96.0 - (absCents - 45.0) * (16.0 / 45.0) }     // 80..96
        if absCents <= 150.0 { return 80.0 - (absCents - 90.0) * (25.0 / 60.0) }    // 55..80
        if absCents <= 220.0 { return 55.0 - (absCents - 150.0) * (35.0 / 70.0) }   // 20..55
        if absCents <= 270.0 { return 20.0 - (absCents - 220.0) * (15.0 / 50.0) }   // 5..20
        return max(0.0, 5.0 - (absCents - 270.0) * 0.05)
    }

    public static func scoreToGrade(_ total: Double) -> String {
        if total >= 95.0 { return "SSS" }
        if total >= 90.0 { return "SS" }
        if total >= 85.0 { return "S" }
        if total >= 75.0 { return "A" }
        if total >= 65.0 { return "B" }
        return "C"
    }

    public static func phraseScoreToRating(_ score: Double, coverage: Double = 1.0) -> String {
        if coverage < 0.16 { return "Miss" }
        if score >= 85.0 { return "Perfect" }
        if score >= 70.0 { return "Great" }
        if score >= 52.0 { return "Good" }
        if score >= 28.0 { return "OK" }
        return "Miss"
    }

    /// 全民K歌式实时单句结算：
    /// - 自动在 ±250ms 范围内搜索最佳节奏对齐（彻底消除蓝牙/外放延迟和轻微抢拖拍导致的误判 Miss）
    /// - 剔除起音/辅音最差 15% 瞬态帧 + 自动八度适配 + 音准/节奏/参与度综合判定
    /// - 只要确实跟着唱了，即使有跑调也给 Good / OK，仅真正没唱或极度偏离才判 Miss
    public static func evaluateRealtimePhrase(
        phrase: VocalPhrase,
        userFrames: [PitchFrame],
        keyTranspose: Double = 0.0,
        allowOctaveShift: Bool = true
    ) -> (score: Double, rating: String) {
        let searchStart = phrase.startTime - 0.30
        let searchEnd = phrase.endTime + 0.30
        let inRange = userFrames.filter { $0.isVoiced && $0.midi > 0 && $0.time >= searchStart && $0.time <= searchEnd }
        guard inRange.count >= 3, !phrase.notes.isEmpty else { return (0, "Miss") }

        let totalNoteDur = max(0.20, phrase.notes.reduce(0.0) { $0 + max(0.05, $1.endTime - $1.startTime) })
        let shifts: [Double] = [-0.25, -0.20, -0.15, -0.10, -0.05, 0.0, 0.05, 0.10, 0.15, 0.20, 0.25]

        var bestScore = 0.0
        var bestCoverage = 0.0

        for dt in shifts {
            var frameScores: [Double] = []
            var hitNoteIndices = Set<Int>()

            for fr in inRange {
                let adjTime = fr.time - dt
                // 优先匹配直接命中的音符块，其次容忍 ±0.11s 音符边缘过渡（气口/微抢拍）
                var matchedIdx: Int?
                var bestDist = 0.11
                for (nIdx, note) in phrase.notes.enumerated() {
                    if adjTime >= note.startTime && adjTime <= note.endTime {
                        matchedIdx = nIdx
                        break
                    }
                    let edgeDist = adjTime < note.startTime ? (note.startTime - adjTime) : (adjTime - note.endTime)
                    if edgeDist < bestDist {
                        bestDist = edgeDist
                        matchedIdx = nIdx
                    }
                }
                guard let mIdx = matchedIdx else { continue }
                hitNoteIndices.insert(mIdx)
                let note = phrase.notes[mIdx]
                let target = note.midiPitch + keyTranspose
                var diffSemitones = abs(fr.midi - target)
                if allowOctaveShift {
                    diffSemitones = min(diffSemitones, min(abs(fr.midi - 12 - target), abs(fr.midi + 12 - target)))
                }
                frameScores.append(centErrorToScore(diffSemitones * 100.0))
            }

            guard !frameScores.isEmpty else { continue }

            // 剔除最差 15% 瞬态帧（起音滑音/辅音咬字）
            let sortedScores = frameScores.sorted(by: >)
            let keepCount = max(1, Int(ceil(Double(sortedScores.count) * 0.85)))
            let trimmedPitch = sortedScores.prefix(keepCount).reduce(0, +) / Double(keepCount)

            let expectedFrames = max(4.0, totalNoteDur / 0.012)
            let frameCov = min(1.0, Double(frameScores.count) / expectedFrames)
            let noteCov = Double(hitNoteIndices.count) / Double(phrase.notes.count)
            let coverage = max(frameCov, noteCov * 0.85)

            let rhythmScore = max(58.0, 100.0 - abs(dt) * 145.0)
            let participationScore = min(100.0, 55.0 + coverage * 45.0)
            let blended = 0.62 * trimmedPitch + 0.23 * rhythmScore + 0.15 * participationScore
            let covFactor = coverage < 0.35 ? pow(coverage / 0.35, 0.65) : 1.0
            let candScore = blended * covFactor

            if candScore > bestScore {
                bestScore = candScore
                bestCoverage = coverage
            }
        }

        let rounded = (bestScore * 10).rounded() / 10
        return (rounded, phraseScoreToRating(rounded, coverage: bestCoverage))
    }

    // MARK: - 终局 6 维完整评估
    public static func evaluatePerformance(
        reference: ReferenceAnalysis,
        userFrames: [PitchFrame],
        config: ScoringConfig = ScoringConfig(),
        recordingFilename: String? = nil
    ) -> VocalReport {
        let hop = reference.hopSeconds > 0 ? reference.hopSeconds : 0.01
        let duration = max(reference.duration, 0.5)
        let numSteps = max(1, Int(duration / hop))
        let times = (0..<numSteps).map { Double($0) * hop }

        let refSampled = sampleTrack(reference.frames, at: times)
        let usrRaw = sampleTrack(userFrames, at: times)

        let refMidi: [Double] = (0..<numSteps).map { i in
            refSampled.voiced[i] ? (refSampled.midi[i] + config.keyTransposeSemitones) : 0.0
        }

        // 1. 全局延迟对齐（±300ms 互相关）
        let (lagFrames, lagMs) = estimateGlobalLatency(
            refVoiced: refSampled.voiced,
            refDb: refSampled.rmsDb,
            userVoiced: usrRaw.voiced,
            userDb: usrRaw.rmsDb,
            hopSeconds: hop,
            maxLagMs: config.maxLatencySearchMs
        )

        let usrAligned: (midi: [Double], rmsDb: [Double], voiced: [Bool], clarity: [Double], conf: [Double])
        if lagFrames != 0 {
            let shiftedTimes = times.map { $0 + Double(lagFrames) * hop }
            usrAligned = sampleTrack(userFrames, at: shiftedTimes)
        } else {
            usrAligned = usrRaw
        }

        // 2. 智能男女跨八度自适应
        let octaveShift = detectOctaveShift(
            refMidi: refMidi,
            refVoiced: refSampled.voiced,
            userMidi: usrAligned.midi,
            userVoiced: usrAligned.voiced,
            allowOctaveShift: config.allowOctaveShift
        )
        let usrMidiEval: [Double] = (0..<numSteps).map { i in
            usrAligned.voiced[i] ? (usrAligned.midi[i] - Double(octaveShift)) : 0.0
        }

        // 3. 逐句评估
        let phrases = reference.phrases.isEmpty
            ? [VocalPhrase(index: 0, startTime: 0, endTime: duration, lyric: "", notes: [])]
            : reference.phrases

        let phraseEvals = phrases.map { phrase in
            evaluateSinglePhrase(
                phrase: phrase,
                times: times,
                refMidi: refMidi,
                refVoiced: refSampled.voiced,
                userMidi: usrMidiEval,
                userVoiced: usrAligned.voiced,
                userDb: usrAligned.rmsDb,
                transientIgnoreSec: config.transientIgnoreSec
            )
        }

        // 4. 聚合 6 大维度
        var totalRefVoiced = 0
        var totalBothVoiced = 0
        for i in 0..<numSteps {
            if refSampled.voiced[i] {
                totalRefVoiced += 1
                if usrAligned.voiced[i] { totalBothVoiced += 1 }
            }
        }
        let completenessRatio = Double(totalBothVoiced) / Double(max(1, totalRefVoiced))
        let completenessScore = round1(min(100.0, (completenessRatio / 0.85) * 100.0))

        let weights = phraseEvals.map { max(0.2, $0.endTime - $0.startTime) }
        let weightSum = weights.reduce(0, +)
        let pitchDim = zip(phraseEvals, weights).reduce(0.0) { $0 + $1.0.pitchScore * $1.1 } / weightSum
        let rhythmDim = zip(phraseEvals, weights).reduce(0.0) { $0 + $1.0.rhythmScore * $1.1 } / weightSum
        let breathDim = zip(phraseEvals, weights).reduce(0.0) { $0 + $1.0.stabilityScore * $1.1 } / weightSum

        // 表现力与情感 Expression
        var rEnv: [Double] = []
        var uEnv: [Double] = []
        for i in 0..<numSteps where refSampled.voiced[i] && usrAligned.voiced[i] {
            rEnv.append(refSampled.rmsDb[i])
            uEnv.append(usrAligned.rmsDb[i])
        }
        var userDynRange = 0.0
        var refDynRange = 0.0
        let expressionDim: Double
        if rEnv.count >= 20 {
            let corrScore: Double
            if stdDev(rEnv) > 0.5 && stdDev(uEnv) > 0.5 {
                let c = pearsonCorrelation(rEnv, uEnv)
                corrScore = max(0.0, min(100.0, (c + 0.2) * 100.0))
            } else {
                corrScore = 70.0
            }
            let sortedU = uEnv.sorted()
            let p95 = sortedU[min(sortedU.count - 1, Int(Double(sortedU.count) * 0.95))]
            let p10 = sortedU[Int(Double(sortedU.count) * 0.10)]
            userDynRange = p95 - p10
            let sortedR = rEnv.sorted()
            let rp95 = sortedR[min(sortedR.count - 1, Int(Double(sortedR.count) * 0.95))]
            let rp10 = sortedR[Int(Double(sortedR.count) * 0.10)]
            refDynRange = rp95 - rp10
            let dynScore = max(30.0, min(100.0, 50.0 + (userDynRange / 16.0) * 50.0))
            expressionDim = 0.60 * corrScore + 0.40 * dynScore
        } else {
            expressionDim = 0.0
        }

        // 声乐技巧 Techniques（颤音 + 滑音 + 音域跨度）
        var (techEvents, vibratoCount, glissandoCount) = detectVibratoAndGlissando(
            times: times,
            userMidi: usrAligned.midi,
            userVoiced: usrAligned.voiced,
            hopSeconds: hop
        )

        let voicedUserMidis = (0..<numSteps)
            .compactMap { (usrAligned.voiced[$0] && usrAligned.midi[$0] > 0) ? usrAligned.midi[$0] : nil }
            .sorted()

        let lowestNote: String?
        let highestNote: String?
        let spanSemitones: Double
        if voicedUserMidis.count >= 10 {
            let lowM = voicedUserMidis[Int(Double(voicedUserMidis.count) * 0.02)]
            let highM = voicedUserMidis[min(voicedUserMidis.count - 1, Int(Double(voicedUserMidis.count) * 0.98))]
            lowestNote = PitchMath.midiToNoteName(lowM)
            highestNote = PitchMath.midiToNoteName(highM)
            spanSemitones = highM - lowM
            techEvents.append(TechniqueEvent(
                kind: "high_note",
                startTime: 0,
                endTime: duration,
                detail: "有效音域 \(lowestNote!) - \(highestNote!)（跨度 \(String(format: "%.1f", spanSemitones)) 半音）",
                value: (highM * 100).rounded() / 100
            ))
        } else {
            lowestNote = nil
            highestNote = nil
            spanSemitones = 0
        }

        let techniquesDim: Double
        if completenessRatio < 0.15 {
            techniquesDim = 0.0
        } else {
            let vibBonus = min(18.0, Double(vibratoCount) * 4.5)
            let glissBonus = min(10.0, Double(glissandoCount) * 3.5)
            let rangeBonus = min(10.0, max(0.0, (spanSemitones - 8.0) * 1.25))
            techniquesDim = min(100.0, 62.0 + vibBonus + glissBonus + rangeBonus)
        }

        // 吐字 Articulation（字头起音清晰度 40% + 2–6kHz 咬字明亮度 35% + 短音/句尾防吞字率 25%）
        let artResult = evaluateArticulation(
            phrases: phrases,
            times: times,
            refDb: refSampled.rmsDb,
            refVoiced: refSampled.voiced,
            userDb: usrAligned.rmsDb,
            userVoiced: usrAligned.voiced,
            userClarity: usrAligned.clarity,
            userConf: usrAligned.conf,
            completenessRatio: completenessRatio
        )

        let dims = DimensionScores(
            pitch: round1(pitchDim),
            rhythm: round1(rhythmDim),
            breathStability: round1(breathDim),
            expression: round1(expressionDim),
            articulation: round1(artResult.score),
            techniques: round1(techniquesDim),
            completeness: completenessScore
        )

        // 魅K同款六维加权：音准30% + 节奏20% + 气息15% + 感情15% + 吐字10% + 技巧10%（完整度用于顶部显示及防漏唱封顶）
        var weightedTotal =
            0.30 * dims.pitch +
            0.20 * dims.rhythm +
            0.15 * dims.breathStability +
            0.15 * dims.expression +
            0.10 * dims.articulation +
            0.10 * dims.techniques

        if completenessRatio < 0.30 {
            weightedTotal = min(weightedTotal, completenessRatio * 180.0)
        }
        let totalScore = round1(max(0.0, min(100.0, weightedTotal)))
        let grade = scoreToGrade(totalScore)

        // 5. 声音画像标签与逐曲实测数据驱动诊断
        var tags: [String] = []
        if dims.pitch >= 92 { tags.append("行走的CD") }
        else if dims.pitch >= 82 { tags.append("音准稳健派") }
        if dims.rhythm >= 90 { tags.append("人体节拍器") }
        if dims.articulation >= 86 { tags.append("咬字清晰") }
        if vibratoCount >= 2 { tags.append("颤音大师") }
        if glissandoCount >= 2 { tags.append("丝滑转音") }
        if dims.breathStability >= 88 { tags.append("丹田稳如松") }
        if dims.expression >= 85 { tags.append("情感爆发力") }
        if octaveShift != 0 { tags.append("跨八度适配") }
        if tags.isEmpty { tags.append("潜力新声") }

        let diagnostics = buildPerformanceDiagnostics(
            phrases: phrases,
            phraseEvals: phraseEvals,
            times: times,
            refMidi: refMidi,
            refVoiced: refSampled.voiced,
            userMidi: usrMidiEval,
            userVoiced: usrAligned.voiced,
            dims: dims,
            userDynRange: userDynRange,
            refDynRange: refDynRange,
            vibratoCount: vibratoCount,
            glissandoCount: glissandoCount,
            spanSemitones: spanSemitones,
            artResult: artResult
        )

        let advice = diagnostics.items.map { item in
            if let tip = item.actionTip, !tip.isEmpty {
                return "【\(item.badge)】\(item.body) 练法：\(tip)"
            }
            return "【\(item.badge)】\(item.body)"
        }

        let highlights = Array(phraseEvals.sorted { $0.score > $1.score }.prefix(3))
        let weakSpots = Array(phraseEvals.sorted { $0.score < $1.score }.filter { $0.score < 88.0 }.prefix(3))

        return VocalReport(
            songId: reference.songId,
            title: reference.title,
            totalScore: totalScore,
            grade: grade,
            dimensions: dims,
            estimatedLatencyMs: round1(lagMs),
            octaveShiftSemitones: octaveShift,
            lowestNote: lowestNote,
            highestNote: highestNote,
            vibratoCount: vibratoCount,
            glissandoCount: glissandoCount,
            personaTags: tags,
            summaryAdvice: advice,
            techniques: techEvents,
            phrases: phraseEvals,
            highlights: highlights,
            weakSpots: weakSpots,
            userFrames: userFrames,
            userRecordingFilename: recordingFilename,
            diagnostics: diagnostics
        )
    }

    // MARK: - 吐字清晰度评估（字头起音 + 2–6kHz 咬字明亮度 + 快词/句尾防吞字）
    private struct ArticulationMetrics {
        var score: Double
        var brightness: Double
        var swallowedCount: Int
        var worstSwallowPhraseIndex: Int?
        var summary: String
    }

    private static func evaluateArticulation(
        phrases: [VocalPhrase],
        times: [Double],
        refDb: [Double],
        refVoiced: [Bool],
        userDb: [Double],
        userVoiced: [Bool],
        userClarity: [Double],
        userConf: [Double],
        completenessRatio: Double
    ) -> ArticulationMetrics {
        guard completenessRatio >= 0.15, !times.isEmpty else {
            return ArticulationMetrics(score: 0, brightness: 0, swallowedCount: 0, worstSwallowPhraseIndex: nil, summary: "发声片段过少")
        }

        // 1. 字头起音与音节分离度（40%）
        var onsetContrasts: [Double] = []
        let allNotes = phrases.flatMap(\.notes)
        for note in allNotes {
            let t0 = note.startTime
            var preMin = 0.0
            var hasPre = false
            var attackPeak = -90.0
            var hasAttack = false
            for i in 0..<times.count {
                let t = times[i]
                if t >= t0 - 0.07 && t < t0 + 0.01 {
                    if !hasPre || userDb[i] < preMin { preMin = userDb[i]; hasPre = true }
                } else if t >= t0 - 0.01 && t <= t0 + 0.14 && userVoiced[i] {
                    if !hasAttack || userDb[i] > attackPeak { attackPeak = userDb[i]; hasAttack = true }
                }
            }
            if hasAttack {
                let contrast = hasPre ? max(0.0, attackPeak - preMin) : 4.0
                onsetContrasts.append(min(22.0, contrast))
            }
        }
        // 辅助：局部包络调制深度（防含糊平推哼唱）
        var localMods: [Double] = []
        var refMods: [Double] = []
        if times.count >= 7 {
            for i in 2..<(times.count - 2) where userVoiced[i] && refVoiced[i] {
                let uAvg = (userDb[i - 2] + userDb[i - 1] + userDb[i] + userDb[i + 1] + userDb[i + 2]) / 5.0
                let rAvg = (refDb[i - 2] + refDb[i - 1] + refDb[i] + refDb[i + 1] + refDb[i + 2]) / 5.0
                localMods.append(abs(userDb[i] - uAvg))
                refMods.append(abs(refDb[i] - rAvg))
            }
        }
        let onsetScore: Double
        if !onsetContrasts.isEmpty {
            let avgContrast = onsetContrasts.reduce(0, +) / Double(onsetContrasts.count)
            onsetScore = max(45.0, min(100.0, 52.0 + (avgContrast / 10.5) * 48.0))
        } else if !localMods.isEmpty {
            let uM = localMods.reduce(0, +) / Double(localMods.count)
            let rM = max(0.3, refMods.reduce(0, +) / Double(refMods.count))
            onsetScore = max(50.0, min(98.0, 58.0 + min(1.0, uM / rM) * 40.0))
        } else {
            onsetScore = 76.0
        }

        // 2. 2–6kHz 咬字频带明亮度（35%，旧帧无频谱字段时回退到清浊音清晰度）
        let spectralVals = (0..<times.count)
            .compactMap { (userVoiced[$0] && userClarity[$0] > 0.001) ? userClarity[$0] : nil }
            .sorted()
        let clarityBandScore: Double
        let brightnessMetric: Double
        if spectralVals.count >= 8 {
            let p75 = spectralVals[min(spectralVals.count - 1, Int(Double(spectralVals.count) * 0.75))]
            brightnessMetric = round1(max(0.0, min(100.0, p75 * 115.0)))
            clarityBandScore = max(40.0, min(100.0, 44.0 + (p75 / 0.62) * 56.0))
        } else {
            let confVals = (0..<times.count).compactMap { userVoiced[$0] ? userConf[$0] : nil }
            let avgConf = confVals.isEmpty ? 0.75 : confVals.reduce(0, +) / Double(confVals.count)
            brightnessMetric = round1(max(0.0, min(100.0, avgConf * 92.0)))
            clarityBandScore = max(55.0, min(96.0, 55.0 + avgConf * 40.0))
        }

        // 3. 快词短音与句尾防吞字率（25%）
        var targetCheckCount = 0
        var clearHitCount = 0
        var swallowedTotal = 0
        var worstSwallowPhrase: Int?
        var worstSwallowInPhrase = 0

        for ph in phrases {
            var phSwallowed = 0
            for (nIdx, note) in ph.notes.enumerated() {
                let dur = note.endTime - note.startTime
                let isShortOrEnding = (dur <= 0.36) || (nIdx == ph.notes.count - 1)
                guard isShortOrEnding else { continue }
                targetCheckCount += 1

                var totalFrames = 0
                var voicedFrames = 0
                for i in 0..<times.count where times[i] >= note.startTime - 0.04 && times[i] <= note.endTime + 0.04 {
                    totalFrames += 1
                    if userVoiced[i] { voicedFrames += 1 }
                }
                let cov = Double(voicedFrames) / Double(max(1, totalFrames))
                if cov >= 0.35 {
                    clearHitCount += 1
                } else {
                    swallowedTotal += 1
                    phSwallowed += 1
                }
            }
            if phSwallowed > worstSwallowInPhrase {
                worstSwallowInPhrase = phSwallowed
                worstSwallowPhrase = ph.index
            }
        }
        let antiSwallowScore: Double
        if targetCheckCount > 0 {
            let hitRatio = Double(clearHitCount) / Double(targetCheckCount)
            antiSwallowScore = min(100.0, (hitRatio / 0.85) * 100.0)
        } else {
            antiSwallowScore = min(100.0, (completenessRatio / 0.85) * 100.0)
        }

        let totalArt = max(0.0, min(100.0, 0.40 * onsetScore + 0.35 * clarityBandScore + 0.25 * antiSwallowScore))
        let summary: String
        if swallowedTotal >= 3 {
            summary = "检出 \(swallowedTotal) 处快词/句尾轻微吞字"
        } else if brightnessMetric < 52.0 {
            summary = "2–6kHz 咬字明亮度偏暗，略闷在喉咙"
        } else if totalArt >= 85.0 {
            summary = "字头干脆利落，咬字归韵清晰"
        } else {
            summary = "吐字整体自然，连音处可再收紧字头"
        }
        return ArticulationMetrics(
            score: totalArt,
            brightness: brightnessMetric,
            swallowedCount: swallowedTotal,
            worstSwallowPhraseIndex: worstSwallowPhrase,
            summary: summary
        )
    }

    // MARK: - 逐曲实测数据驱动诊断构建器（每首歌、每次演唱均基于真实声学指标生成）
    private static func buildPerformanceDiagnostics(
        phrases: [VocalPhrase],
        phraseEvals: [PhraseEvaluation],
        times: [Double],
        refMidi: [Double],
        refVoiced: [Bool],
        userMidi: [Double],
        userVoiced: [Bool],
        dims: DimensionScores,
        userDynRange: Double,
        refDynRange: Double,
        vibratoCount: Int,
        glissandoCount: Int,
        spanSemitones: Double,
        artResult: ArticulationMetrics
    ) -> PerformanceDiagnostics {
        // 1. 分音区实测偏差（自动按本曲有效音域拆分为低/中/高三音区）
        var pairedSamples: [(refM: Double, signedCents: Double, absCents: Double)] = []
        for i in 0..<times.count where refVoiced[i] && userVoiced[i] && refMidi[i] > 0 && userMidi[i] > 0 {
            let sc = (userMidi[i] - refMidi[i]) * 100.0
            pairedSamples.append((refMidi[i], sc, abs(sc)))
        }
        var registers: [RegisterPitchStat] = []
        if pairedSamples.count >= 12 {
            let sortedRef = pairedSamples.map(\.refM).sorted()
            let loM = sortedRef[Int(Double(sortedRef.count) * 0.05)]
            let hiM = sortedRef[min(sortedRef.count - 1, Int(Double(sortedRef.count) * 0.95))]
            let range = max(3.0, hiM - loM)
            let cut1 = loM + range / 3.0
            let cut2 = loM + 2.0 * range / 3.0

            let buckets: [(String, Double, Double)] = [
                ("低音区", loM, cut1),
                ("中音区", cut1, cut2),
                ("高音/换声区", cut2, hiM + 0.01)
            ]
            for (idx, b) in buckets.enumerated() {
                let items = pairedSamples.filter { s in
                    idx == 2 ? (s.refM >= b.1) : (s.refM >= b.1 && s.refM < b.2)
                }
                guard !items.isEmpty else { continue }
                let bias = items.map(\.signedCents).reduce(0, +) / Double(items.count)
                let absErr = items.map(\.absCents).reduce(0, +) / Double(items.count)
                let minNote = PitchMath.midiToNoteName(items.map(\.refM).min() ?? b.1)
                let maxNote = PitchMath.midiToNoteName(items.map(\.refM).max() ?? b.2)
                let noteRange = (minNote == maxNote) ? minNote : "\(minNote)–\(maxNote)"
                registers.append(RegisterPitchStat(
                    label: b.0,
                    noteRange: noteRange,
                    signedCentBias: round1(bias),
                    meanAbsCents: round1(absErr),
                    sampleCount: items.count
                ))
            }
        }

        // 2. 节奏进唱分布（准拍 / 抢拍 / 拖拍 + 最严重乐句定位）
        let activePhrases = phraseEvals.filter { $0.coverage >= 0.25 }
        var onBeat = 0, early = 0, late = 0
        for p in activePhrases {
            if p.onsetOffsetMs < -75 { early += 1 }
            else if p.onsetOffsetMs > 75 { late += 1 }
            else { onBeat += 1 }
        }
        let worstRhythmPhrase = activePhrases.max(by: { abs($0.onsetOffsetMs) < abs($1.onsetOffsetMs) })
        let worstRhythmDetail: String
        if let wr = worstRhythmPhrase, abs(wr.onsetOffsetMs) > 75 {
            let dir = wr.onsetOffsetMs < 0 ? "抢拍" : "拖拍"
            worstRhythmDetail = "第 \(wr.phraseIndex + 1) 句\(dir) \(String(format: "%+.0fms", wr.onsetOffsetMs))"
        } else {
            worstRhythmDetail = activePhrases.isEmpty ? "等待完整跟唱" : "各句进拍误差均在 ±75ms 内"
        }

        // 3. 长音尾段音高趋势检测（前半段 vs 尾段 35% 音高变化，抓尾音掉高泄气）
        var tailDrops: [Double] = []
        var worstTailPhrase: PhraseEvaluation?
        var worstTailDrop = 0.0
        for ph in phrases {
            var phDrops: [Double] = []
            for note in ph.notes where (note.endTime - note.startTime) >= 0.35 {
                let vals = (0..<times.count)
                    .filter { times[$0] >= note.startTime + 0.04 && times[$0] <= note.endTime - 0.02 && userVoiced[$0] && userMidi[$0] > 0 }
                    .map { userMidi[$0] }
                guard vals.count >= 8 else { continue }
                let headEnd = max(2, Int(Double(vals.count) * 0.45))
                let tailStart = min(vals.count - 2, Int(Double(vals.count) * 0.65))
                let headAvg = vals[0..<headEnd].reduce(0, +) / Double(headEnd)
                let tailAvg = vals[tailStart..<vals.count].reduce(0, +) / Double(vals.count - tailStart)
                let deltaCents = (tailAvg - headAvg) * 100.0
                tailDrops.append(deltaCents)
                phDrops.append(deltaCents)
            }
            if !phDrops.isEmpty {
                let avgPhDrop = phDrops.reduce(0, +) / Double(phDrops.count)
                if avgPhDrop < worstTailDrop {
                    worstTailDrop = avgPhDrop
                    worstTailPhrase = phraseEvals.first(where: { $0.phraseIndex == ph.index })
                }
            }
        }
        let avgTailDrop = tailDrops.isEmpty ? 0.0 : round1(tailDrops.reduce(0, +) / Double(tailDrops.count))
        let tailDropSummary: String
        if avgTailDrop < -18.0 {
            if let wp = worstTailPhrase {
                tailDropSummary = "尾音平均下落 \(Int(abs(avgTailDrop)))¢（第 \(wp.phraseIndex + 1) 句最明显）"
            } else {
                tailDropSummary = "长音尾段平均下落 \(Int(abs(avgTailDrop)))¢，注意尾音撑住气息"
            }
        } else if avgTailDrop > 22.0 {
            tailDropSummary = "长音尾段略向上顶高 +\(Int(avgTailDrop))¢"
        } else {
            tailDropSummary = tailDrops.isEmpty ? "本曲以短音为主，气息连贯" : "长音尾段稳健（漂移仅 \(String(format: "%+.0f¢", avgTailDrop))）"
        }

        let meanAbsCent = activePhrases.isEmpty ? 0.0 : round1(activePhrases.map(\.meanCentError).reduce(0, +) / Double(activePhrases.count))
        let meanOnset = activePhrases.isEmpty ? 0.0 : round1(activePhrases.map(\.onsetOffsetMs).reduce(0, +) / Double(activePhrases.count))

        // 4. 动态构建本场专属诊断条目（每条绑定真实歌词 + 量化数据 + 一键跳复盘合听时间戳）
        var items: [DiagnosisItem] = []

        func shortLyric(_ p: PhraseEvaluation) -> String {
            let trimmed = p.lyric.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "第 \(p.phraseIndex + 1) 乐句" }
            let clipped = trimmed.count > 16 ? String(trimmed.prefix(16)) + "…" : trimmed
            return "「\(clipped)」"
        }
        func fmtJump(_ sec: Double, suffix: String) -> String {
            let s = max(0, Int(sec))
            return String(format: "%d:%02d %@", s / 60, s % 60, suffix)
        }

        // 条目 1：分音区音准定位
        if let worstReg = registers.max(by: { abs($0.signedCentBias) < abs($1.signedCentBias) }),
           abs(worstReg.signedCentBias) >= 20.0 {
            let isFlat = worstReg.signedCentBias < 0
            let isHigh = worstReg.label.contains("高音")
            let jumpP = phraseEvals.filter { $0.coverage >= 0.25 }.max(by: { abs($0.signedCentBias) < abs($1.signedCentBias) })
            let jt = jumpP?.startTime ?? 0
            let otherRegs = registers.filter { $0.label != worstReg.label }
            let otherAvg = otherRegs.isEmpty ? 0 : Int(otherRegs.map { abs($0.signedCentBias) }.reduce(0, +) / Double(otherRegs.count))

            let badge = isHigh ? (isFlat ? "高音换声区偏低" : "高音区偏高挤卡") : "\(worstReg.label)\(isFlat ? "略偏低" : "略偏高")"
            let body = "你在 \(worstReg.noteRange) \(worstReg.label)平均\(isFlat ? "偏低" : "偏高") \(Int(abs(worstReg.signedCentBias)))¢（其余音区仅偏 \(otherAvg)¢），\(isHigh && isFlat ? "换声区气息支撑不足导致音高没顶到位。" : (isHigh ? "顶高音时喉位略微上抬导致偏紧。" : "该音区音高落点还不够扎实。"))"
            let tip = isHigh && isFlat
                ? "KTV 调音台可先降 -1 或 -2 半音找轻松高位置，再升回原调巩固。"
                : (isHigh ? "高音前先打开口腔与软腭，放松下巴避免硬挤。" : "点击右侧合听对比原唱，重点校准该音区起始音。")
            items.append(DiagnosisItem(
                badge: badge,
                severity: abs(worstReg.signedCentBias) >= 35 ? "warn" : "amber",
                body: body,
                actionTip: tip,
                jumpTime: jt,
                jumpLabel: fmtJump(jt, suffix: "合听校准")
            ))
        }

        // 条目 2：最弱乐句精准定位
        if let weak = phraseEvals.filter({ $0.coverage >= 0.20 && $0.score < 86.0 }).min(by: { $0.score < $1.score }) {
            let jt = weak.startTime
            let detail: String
            if abs(weak.signedCentBias) >= 30 {
                detail = "实测音高\(weak.signedCentBias < 0 ? "偏低" : "偏高") \(Int(abs(weak.signedCentBias)))¢"
            } else if abs(weak.onsetOffsetMs) >= 95 {
                detail = "进唱\(weak.onsetOffsetMs < 0 ? "抢拍" : "拖拍") \(Int(abs(weak.onsetOffsetMs)))ms"
            } else if weak.stabilityScore < 72 {
                detail = "长音稳音仅 \(Int(weak.stabilityScore)) 分，后半段气息发晃"
            } else {
                detail = "综合音准波动约 \(Int(weak.meanCentError))¢"
            }
            items.append(DiagnosisItem(
                badge: "最弱乐句定位 · 第 \(weak.phraseIndex + 1) 句",
                severity: weak.score < 68 ? "warn" : "amber",
                body: "\(shortLyric(weak)) 仅得 \(Int(weak.score.rounded())) 分：\(detail)（\(weak.feedback)）。",
                actionTip: "点右侧按钮切到「我+原唱合听」反复对照这句的落音。",
                jumpTime: jt,
                jumpLabel: fmtJump(jt, suffix: "合听这句")
            ))
        }

        // 条目 3：节奏分布诊断（不靠均值抵消，分别看抢拍和拖拍）
        if let wr = worstRhythmPhrase, (early >= 2 || late >= 2 || abs(wr.onsetOffsetMs) >= 110) {
            let dominantEarly = early >= late
            let count = dominantEarly ? early : late
            let jt = wr.startTime
            let badge = dominantEarly ? "节奏偏快抢拍（\(count) 句）" : "进唱微拖拍（\(count) 句）"
            let body = "共 \(activePhrases.count) 句中准拍 \(onBeat) 句、抢拍 \(early) 句、拖拍 \(late) 句；\(shortLyric(wr)) 偏移最明显（\(String(format: "%+.0fms", wr.onsetOffsetMs))）。"
            let tip = dominantEarly
                ? "听清伴奏鼓点重拍再开口，开「我+原唱合听」对齐字头重叠瞬间。"
                : "前一句收尾提前半拍吸气，给下一句字头留出准备时间。"
            items.append(DiagnosisItem(
                badge: badge,
                severity: "amber",
                body: body,
                actionTip: tip,
                jumpTime: jt,
                jumpLabel: fmtJump(jt, suffix: "听进拍")
            ))
        }

        // 条目 4：气息尾音 / 吐字吞字 / 情感动态（挑本场最突出的 1–2 项）
        if avgTailDrop < -18.0, let wp = worstTailPhrase {
            items.append(DiagnosisItem(
                badge: "长音尾段泄气掉高",
                severity: "warn",
                body: "本场长音尾段平均下落 \(Int(abs(avgTailDrop)))¢，第 \(wp.phraseIndex + 1) 句 \(shortLyric(wp)) 尾音掉高最明显。",
                actionTip: "拖长音时保持小腹微绷，音收干净前不要提前松气。",
                jumpTime: wp.startTime,
                jumpLabel: fmtJump(wp.startTime, suffix: "听尾音")
            ))
        }

        if dims.articulation < 78.0 || artResult.swallowedCount >= 3 {
            let swPhrase = artResult.worstSwallowPhraseIndex.flatMap { idx in phraseEvals.first(where: { $0.phraseIndex == idx }) }
            let jt = swPhrase?.startTime ?? activePhrases.first?.startTime ?? 0
            let body: String
            if artResult.swallowedCount >= 3, let sp = swPhrase {
                body = "全曲检出 \(artResult.swallowedCount) 处快词/句尾吞字（第 \(sp.phraseIndex + 1) 句 \(shortLyric(sp)) 最明显），咬字明亮度 \(Int(artResult.brightness))%。"
            } else {
                body = "2–6kHz 咬字明亮度 \(Int(artResult.brightness))%（\(artResult.summary)），吐字得分 \(Int(dims.articulation)) 分。"
            }
            items.append(DiagnosisItem(
                badge: artResult.swallowedCount >= 3 ? "快词/句尾轻微吞字" : "吐字明亮度待提升",
                severity: "info",
                body: body,
                actionTip: "开口位置往前放，把快词字头按节奏念清再带旋律唱。",
                jumpTime: jt,
                jumpLabel: fmtJump(jt, suffix: "听吐字")
            ))
        } else if !activePhrases.isEmpty && userDynRange > 0 && refDynRange > 4.0 && userDynRange < max(7.5, refDynRange * 0.58) {
            let midPhrase = activePhrases[activePhrases.count / 2]
            items.append(DiagnosisItem(
                badge: "情感强弱层次偏平",
                severity: "info",
                body: "整曲音量动态跨度仅 \(String(format: "%.1f", userDynRange)) dB（原唱为 \(String(format: "%.1f", refDynRange)) dB），主歌与副歌强弱对比还不够拉开。",
                actionTip: "主歌收气轻唱、副歌首字加重气量形成反差，感情分能直接拉高。",
                jumpTime: midPhrase.startTime,
                jumpLabel: fmtJump(midPhrase.startTime, suffix: "对比原唱")
            ))
        }

        // 条目 5：本场高光亮点（每场都有具体正向反馈 + 可点击听高光）
        if let best = phraseEvals.filter({ $0.coverage >= 0.25 }).max(by: { $0.score < $1.score }) {
            var techParts: [String] = []
            if vibratoCount > 0 { techParts.append("\(vibratoCount) 次自然颤音") }
            if glissandoCount > 0 { techParts.append("\(glissandoCount) 次丝滑滑音") }
            if spanSemitones >= 10 { techParts.append("音域跨度 \(String(format: "%.1f", spanSemitones)) 半音") }
            let techSuffix = techParts.isEmpty ? "气息与吐字衔接顺滑" : "全曲检出 \(techParts.joined(separator: " + "))"
            items.append(DiagnosisItem(
                badge: "本场高光亮点",
                severity: "good",
                body: "第 \(best.phraseIndex + 1) 句 \(shortLyric(best)) 拿到 \(Int(best.score.rounded())) 分 \(best.rating)！\(techSuffix)。",
                actionTip: nil,
                jumpTime: best.startTime,
                jumpLabel: fmtJump(best.startTime, suffix: "听高光")
            ))
        }

        if items.isEmpty {
            items.append(DiagnosisItem(
                badge: "演唱完成度提示",
                severity: "info",
                body: "有效发声片段较少，建议开启「原唱引导」并调大原唱音量完整跟唱几句后再生成诊断。",
                actionTip: nil,
                jumpTime: nil,
                jumpLabel: nil
            ))
        }

        return PerformanceDiagnostics(
            registers: registers,
            onBeatCount: onBeat,
            earlyCount: early,
            lateCount: late,
            worstRhythmDetail: worstRhythmDetail,
            tailPitchDropCents: avgTailDrop,
            tailDropSummary: tailDropSummary,
            userDynamicRangeDb: round1(userDynRange),
            refDynamicRangeDb: round1(refDynRange),
            articulationBrightness: artResult.brightness,
            swallowedNoteCount: artResult.swallowedCount,
            articulationSummary: artResult.summary,
            meanAbsCentError: meanAbsCent,
            meanOnsetMs: meanOnset,
            items: Array(items.prefix(5))
        )
    }

    // MARK: - Internal Helpers
    private static func sampleTrack(
        _ frames: [PitchFrame],
        at times: [Double]
    ) -> (midi: [Double], rmsDb: [Double], voiced: [Bool], clarity: [Double], conf: [Double]) {
        let n = times.count
        guard !frames.isEmpty else {
            return (
                [Double](repeating: 0, count: n),
                [Double](repeating: -90, count: n),
                [Bool](repeating: false, count: n),
                [Double](repeating: 0, count: n),
                [Double](repeating: 0, count: n)
            )
        }
        let sorted = frames.sorted { $0.time < $1.time }
        var outMidi = [Double](repeating: 0, count: n)
        var outDb = [Double](repeating: -90, count: n)
        var outVoiced = [Bool](repeating: false, count: n)
        var outClarity = [Double](repeating: 0, count: n)
        var outConf = [Double](repeating: 0, count: n)

        var cursor = 0
        for i in 0..<n {
            let t = times[i]
            while cursor + 1 < sorted.count && sorted[cursor + 1].time <= t {
                cursor += 1
            }
            var bestIdx = cursor
            if cursor + 1 < sorted.count && abs(sorted[cursor + 1].time - t) < abs(sorted[cursor].time - t) {
                bestIdx = cursor + 1
            }
            let fr = sorted[bestIdx]
            if abs(fr.time - t) <= 0.04 {
                outDb[i] = fr.rmsDb
                outClarity[i] = fr.articulationClarity
                outConf[i] = fr.confidence
                if fr.isVoiced && fr.midi > 0 {
                    outVoiced[i] = true
                    outMidi[i] = fr.midi
                }
            }
        }
        return (outMidi, outDb, outVoiced, outClarity, outConf)
    }

    private static func estimateGlobalLatency(
        refVoiced: [Bool],
        refDb: [Double],
        userVoiced: [Bool],
        userDb: [Double],
        hopSeconds: Double,
        maxLagMs: Double
    ) -> (Int, Double) {
        let n = refVoiced.count
        let maxLag = max(1, Int(((maxLagMs / 1000.0) / hopSeconds).rounded()))
        let refEnv = (0..<n).map { refVoiced[$0] ? max(0.0, min(1.0, (refDb[$0] + 60.0) / 60.0)) : 0.0 }
        let usrEnv = (0..<n).map { userVoiced[$0] ? max(0.0, min(1.0, (userDb[$0] + 60.0) / 60.0)) : 0.0 }

        var bestLag = 0
        var bestCorr = -1.0

        for lag in (-maxLag)...maxLag {
            let startRef = lag >= 0 ? 0 : -lag
            let startUsr = lag >= 0 ? lag : 0
            let length = n - abs(lag)
            if length < 10 { continue }

            var dot = 0.0, na = 0.0, nb = 0.0
            for k in 0..<length {
                let a = refEnv[startRef + k]
                let b = usrEnv[startUsr + k]
                dot += a * b
                na += a * a
                nb += b * b
            }
            let corr = dot / (sqrt(na * nb) + 1e-9)
            if corr > bestCorr {
                bestCorr = corr
                bestLag = lag
            }
        }
        return (bestLag, Double(bestLag) * hopSeconds * 1000.0)
    }

    private static func detectOctaveShift(
        refMidi: [Double],
        refVoiced: [Bool],
        userMidi: [Double],
        userVoiced: [Bool],
        allowOctaveShift: Bool
    ) -> Int {
        guard allowOctaveShift else { return 0 }
        var pairs: [(Double, Double)] = []
        for i in 0..<refMidi.count {
            if refVoiced[i] && userVoiced[i] && refMidi[i] > 0 && userMidi[i] > 0 {
                pairs.append((refMidi[i], userMidi[i]))
            }
        }
        guard pairs.count >= 15 else { return 0 }

        var bestShift = 0
        var bestErr = Double.infinity
        for shift in [0, -12, 12] {
            let errs = pairs.map { abs(($0.1 - Double(shift)) - $0.0) }.sorted()
            let med = errs[errs.count / 2]
            let penalty = shift == 0 ? 0.0 : 0.35
            if med + penalty < bestErr {
                bestErr = med + penalty
                bestShift = shift
            }
        }
        return bestShift
    }

    private static func evaluateSinglePhrase(
        phrase: VocalPhrase,
        times: [Double],
        refMidi: [Double],
        refVoiced: [Bool],
        userMidi: [Double],
        userVoiced: [Bool],
        userDb: [Double],
        transientIgnoreSec: Double
    ) -> PhraseEvaluation {
        var indices: [Int] = []
        for i in 0..<times.count where times[i] >= phrase.startTime && times[i] <= phrase.endTime {
            indices.append(i)
        }

        let refCount = indices.filter { refVoiced[$0] }.count
        guard refCount > 0 else {
            return PhraseEvaluation(
                phraseIndex: phrase.index, startTime: phrase.startTime, endTime: phrase.endTime,
                lyric: phrase.lyric, score: 0, rating: "Miss",
                pitchScore: 0, rhythmScore: 0, stabilityScore: 0,
                meanCentError: 0, signedCentBias: 0, onsetOffsetMs: 0, coverage: 0,
                feedback: "本句无有效参考音高"
            )
        }

        let bothIndices = indices.filter { refVoiced[$0] && userVoiced[$0] }
        let userAnyCount = indices.filter { userVoiced[$0] }.count
        // 结合重叠率与句内发声占比，避免轻微抢拖拍或辅音气口导致误判为漏唱
        let rawOverlapCov = Double(bothIndices.count) / Double(refCount)
        let softVoicedCov = min(1.0, Double(userAnyCount) / Double(refCount))
        let coverage = max(rawOverlapCov, softVoicedCov * 0.78)

        let nonTransient = bothIndices.filter { times[$0] >= phrase.startTime + transientIgnoreSec }
        let evalIndices = nonTransient.count >= 3 ? nonTransient : bothIndices

        let pitchScore: Double
        let meanCentError: Double
        let signedCentBias: Double
        if !evalIndices.isEmpty {
            let signedCents = evalIndices.map { (userMidi[$0] - refMidi[$0]) * 100.0 }
            let absCents = signedCents.map(abs)
            // 剔除最差 12% 瞬态起音/滑音毛刺帧（全民K歌式平滑容错）
            let sortedScores = absCents.map(centErrorToScore).sorted(by: >)
            let keepN = max(1, Int(ceil(Double(sortedScores.count) * 0.88)))
            pitchScore = sortedScores.prefix(keepN).reduce(0, +) / Double(keepN)
            meanCentError = absCents.reduce(0, +) / Double(absCents.count)
            signedCentBias = signedCents.reduce(0, +) / Double(signedCents.count)
        } else {
            pitchScore = 0
            meanCentError = 200
            signedCentBias = 0
        }

        // 节奏进唱偏移
        let refOnsetIdx = indices.first(where: { refVoiced[$0] }) ?? indices[0]
        let refOnset = times[refOnsetIdx]
        let extUserOnset = (0..<times.count).first(where: {
            times[$0] >= (phrase.startTime - 0.35) && times[$0] <= (phrase.endTime + 0.2) && userVoiced[$0]
        })

        let onsetOffsetMs: Double
        let rhythmScore: Double
        if let uIdx = extUserOnset {
            onsetOffsetMs = (times[uIdx] - refOnset) * 1000.0
            let absMs = abs(onsetOffsetMs)
            if absMs <= 60.0 {
                rhythmScore = 100.0
            } else if absMs <= 220.0 {
                rhythmScore = 100.0 - (absMs - 60.0) * (65.0 / 160.0)
            } else {
                rhythmScore = max(0.0, 35.0 - (absMs - 220.0) * 0.15)
            }
        } else {
            onsetOffsetMs = 0
            rhythmScore = 0
        }

        // 长音稳音评估
        var noteStabilities: [Double] = []
        for note in phrase.notes where (note.endTime - note.startTime) >= 0.30 {
            let vals = indices
                .filter { times[$0] >= note.startTime + 0.05 && times[$0] <= note.endTime - 0.04 && userVoiced[$0] }
                .map { userMidi[$0] }
            guard vals.count >= 6 else { continue }
            let driftCents: Double
            if vals.count >= 7 {
                var trend: [Double] = []
                for k in 2..<(vals.count - 2) {
                    trend.append((vals[k - 2] + vals[k - 1] + vals[k] + vals[k + 1] + vals[k + 2]) / 5.0)
                }
                driftCents = stdDev(trend) * 100.0
            } else {
                driftCents = stdDev(vals) * 100.0
            }
            let sNote = max(0.0, min(100.0, 100.0 - max(0.0, driftCents - 18.0) * (100.0 / 72.0)))
            noteStabilities.append(sNote)
        }

        let stabilityScore: Double
        if !noteStabilities.isEmpty {
            stabilityScore = noteStabilities.reduce(0, +) / Double(noteStabilities.count)
        } else if coverage > 0.25 {
            let dbs = indices.filter { userVoiced[$0] }.map { userDb[$0] }
            let dbStd = dbs.count > 3 ? stdDev(dbs) : 12.0
            stabilityScore = max(40.0, min(95.0, 100.0 - max(0.0, dbStd - 4.0) * 5.0))
        } else {
            stabilityScore = 0
        }

        let rawScore = 0.55 * pitchScore + 0.25 * rhythmScore + 0.20 * stabilityScore
        let covFactor = coverage < 0.48 ? min(1.0, pow(coverage / 0.48, 0.72)) : 1.0
        let finalScore = round1(rawScore * covFactor)

        var tips: [String] = []
        if coverage < 0.25 {
            tips.append("漏唱较多")
        } else {
            if meanCentError <= 42 { tips.append("音准精准") }
            else if signedCentBias > 35 { tips.append("音高偏高约 \(Int(abs(signedCentBias))) 音分") }
            else if signedCentBias < -35 { tips.append("音高偏低约 \(Int(abs(signedCentBias))) 音分") }
            else { tips.append("音高波动略大") }

            if onsetOffsetMs < -95 { tips.append("进唱抢拍 \(Int(abs(onsetOffsetMs)))ms") }
            else if onsetOffsetMs > 95 { tips.append("进唱拖拍 \(Int(abs(onsetOffsetMs)))ms") }

            if stabilityScore < 68 { tips.append("长音气息略晃") }
        }

        return PhraseEvaluation(
            phraseIndex: phrase.index,
            startTime: phrase.startTime,
            endTime: phrase.endTime,
            lyric: phrase.lyric,
            score: finalScore,
            rating: phraseScoreToRating(finalScore, coverage: coverage),
            pitchScore: round1(pitchScore),
            rhythmScore: round1(rhythmScore),
            stabilityScore: round1(stabilityScore),
            meanCentError: round1(meanCentError),
            signedCentBias: round1(signedCentBias),
            onsetOffsetMs: round1(onsetOffsetMs),
            coverage: (coverage * 1000).rounded() / 1000,
            feedback: tips.isEmpty ? "表现稳定" : tips.joined(separator: "，")
        )
    }

    private static func detectVibratoAndGlissando(
        times: [Double],
        userMidi: [Double],
        userVoiced: [Bool],
        hopSeconds: Double
    ) -> ([TechniqueEvent], Int, Int) {
        var events: [TechniqueEvent] = []
        var vibratoCount = 0
        var glissandoCount = 0

        let n = times.count
        let fps = 1.0 / hopSeconds

        var segments: [(Int, Int)] = []
        var start = -1
        for i in 0..<n {
            if userVoiced[i] && userMidi[i] > 0 {
                if start < 0 { start = i }
            } else if start >= 0 {
                segments.append((start, i))
                start = -1
            }
        }
        if start >= 0 { segments.append((start, n)) }

        let minVibFrames = max(12, Int((0.35 * fps).rounded()))
        let glissFrames = max(6, Int((0.15 * fps).rounded()))

        for (segS, segE) in segments {
            let segLen = segE - segS
            let segMidi = Array(userMidi[segS..<segE])

            // 1. 滑音检测
            if segLen >= glissFrames + 8 {
                let onset = Array(segMidi[0..<glissFrames])
                let totalDelta = onset.last! - onset.first!
                var monoMatches = 0
                for k in 1..<onset.count {
                    let d = onset[k] - onset[k - 1]
                    if (totalDelta > 0 && d >= -0.05) || (totalDelta < 0 && d <= 0.05) {
                        monoMatches += 1
                    }
                }
                let monoRatio = Double(monoMatches) / Double(max(1, onset.count - 1))
                let tailStd = stdDev(Array(segMidi[glissFrames..<(glissFrames + 8)]))
                if abs(totalDelta) >= 1.4 && abs(totalDelta) <= 7.0 && monoRatio >= 0.78 && tailStd <= 0.35 {
                    glissandoCount += 1
                    let dir = totalDelta > 0 ? "上滑音" : "下滑音"
                    events.append(TechniqueEvent(
                        kind: "glissando",
                        startTime: (times[segS] * 1000).rounded() / 1000,
                        endTime: (times[segS + glissFrames] * 1000).rounded() / 1000,
                        detail: "\(dir) \(String(format: "%.1f", abs(totalDelta))) 半音",
                        value: (abs(totalDelta) * 100).rounded() / 100
                    ))
                }
            }

            // 2. 颤音检测（线性去趋势 + 4.4–7.6 Hz DFT 能量占比检验）
            if segLen >= minVibFrames {
                let win = min(segLen, Int((0.75 * fps).rounded()))
                let step = max(1, Int((0.25 * fps).rounded()))
                var lastVibEnd = -1

                var offset = 0
                while offset <= segLen - minVibFrames {
                    let wEnd = min(segLen, offset + win)
                    let sub = Array(segMidi[offset..<wEnd])
                    if sub.count >= minVibFrames {
                        let residualCents = linearDetrendCents(sub)
                        let ampCents = sqrt(2.0) * stdDev(residualCents)
                        if ampCents >= 22.0 && ampCents <= 130.0 {
                            let (peakFreq, bandRatio) = dominantVibratoFrequency(residualCents, hopSeconds: hopSeconds)
                            if peakFreq >= 4.4 && peakFreq <= 7.6 && bandRatio >= 0.45 {
                                let absStart = segS + offset
                                let absEnd = segS + wEnd - 1
                                if absStart > lastVibEnd {
                                    vibratoCount += 1
                                    lastVibEnd = absEnd
                                    events.append(TechniqueEvent(
                                        kind: "vibrato",
                                        startTime: (times[absStart] * 1000).rounded() / 1000,
                                        endTime: (times[absEnd] * 1000).rounded() / 1000,
                                        detail: "自然颤音 \(String(format: "%.1f", peakFreq))Hz · 幅度 ±\(Int(ampCents)) 音分",
                                        value: (peakFreq * 100).rounded() / 100
                                    ))
                                }
                            }
                        }
                    }
                    offset += step
                }
            }
        }
        return (events, vibratoCount, glissandoCount)
    }

    private static func linearDetrendCents(_ values: [Double]) -> [Double] {
        let n = Double(values.count)
        let meanX = (n - 1.0) * 0.5
        let meanY = values.reduce(0, +) / n
        var num = 0.0, den = 0.0
        for (i, y) in values.enumerated() {
            let dx = Double(i) - meanX
            num += dx * (y - meanY)
            den += dx * dx
        }
        let slope = den > 1e-12 ? num / den : 0
        let intercept = meanY - slope * meanX
        return values.enumerated().map { (i, y) in
            (y - (slope * Double(i) + intercept)) * 100.0
        }
    }

    /// 计算 0.5–12 Hz 范围内频谱能量分布与颤音带 (4.2–7.8 Hz) 主频
    private static func dominantVibratoFrequency(_ signal: [Double], hopSeconds: Double) -> (Double, Double) {
        let m = signal.count
        var windowed = [Double](repeating: 0, count: m)
        for i in 0..<m {
            let w = 0.5 * (1.0 - cos(2.0 * .pi * Double(i) / Double(max(1, m - 1))))
            windowed[i] = signal[i] * w
        }

        let df = 0.25
        var totalPower = 1e-9
        var bandPower = 0.0
        var bestFreq = 0.0
        var bestMag = -1.0

        var f = 1.0
        while f <= 14.0 {
            var re = 0.0, im = 0.0
            let omega = 2.0 * .pi * f * hopSeconds
            for i in 0..<m {
                let angle = omega * Double(i)
                re += windowed[i] * cos(angle)
                im -= windowed[i] * sin(angle)
            }
            let power = re * re + im * im
            totalPower += power
            if f >= 4.2 && f <= 7.8 {
                bandPower += power
                if power > bestMag {
                    bestMag = power
                    bestFreq = f
                }
            }
            f += df
        }
        return (bestFreq, bandPower / totalPower)
    }

    private static func stdDev(_ values: [Double]) -> Double {
        guard values.count > 1 else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return sqrt(variance)
    }

    private static func pearsonCorrelation(_ a: [Double], _ b: [Double]) -> Double {
        let n = min(a.count, b.count)
        guard n > 1 else { return 0 }
        let ma = a.reduce(0, +) / Double(n)
        let mb = b.reduce(0, +) / Double(n)
        var num = 0.0, da = 0.0, db = 0.0
        for i in 0..<n {
            let xa = a[i] - ma
            let xb = b[i] - mb
            num += xa * xb
            da += xa * xa
            db += xb * xb
        }
        return num / (sqrt(da * db) + 1e-12)
    }

    private static func round1(_ v: Double) -> Double {
        (v * 10.0).rounded() / 10.0
    }
}
