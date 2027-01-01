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
        maxLatencySearchMs: Double = 350.0,
        transientIgnoreSec: Double = 0.08
    ) {
        self.allowOctaveShift = allowOctaveShift
        self.keyTransposeSemitones = keyTransposeSemitones
        self.maxLatencySearchMs = maxLatencySearchMs
        self.transientIgnoreSec = transientIgnoreSec
    }
}

/// 多维唱功评分引擎（与 Python `vocal_lab/scoring.py` 数学等价）：
/// - 支持实时逐帧音准评级与单句即时结算（跟唱中 < 2ms 零卡顿）
/// - 支持全曲结束后的延迟自动对齐、男女跨八度自适应、6 维雷达图评分、颤音/滑音检出与逐句问题定位
public enum VocalScoringEngine {

    // MARK: - v2.4.3 校准后的精准音准评分映射（保留 ±18¢ 自然微颤容差，50¢ 半音中点 84 分、100¢ 整半音 52 分，杜绝明显跑调虚高）
    public static func centErrorToScore(_ absCents: Double) -> Double {
        if absCents <= 18.0 { return 100.0 }
        if absCents <= 35.0 { return 100.0 - (absCents - 18.0) * (8.0 / 17.0) }     // 92..100
        if absCents <= 60.0 { return 92.0 - (absCents - 35.0) * (14.0 / 25.0) }     // 78..92 (50¢ = 83.6)
        if absCents <= 100.0 { return 78.0 - (absCents - 60.0) * (26.0 / 40.0) }    // 52..78 (100¢ = 52)
        if absCents <= 160.0 { return 52.0 - (absCents - 100.0) * (32.0 / 60.0) }   // 20..52 (150¢ = 25.3)
        if absCents <= 240.0 { return 20.0 - (absCents - 160.0) * (16.0 / 80.0) }   // 4..20
        return max(0.0, 4.0 - (absCents - 240.0) * 0.04)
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

        // 1. 全局延迟对齐（±350ms 音高+发声包络联合互相关，抗纯伴奏串音干扰）
        let (lagFrames, lagMs) = estimateGlobalLatency(
            refVoiced: refSampled.voiced,
            refDb: refSampled.rmsDb,
            refMidi: refMidi,
            userVoiced: usrRaw.voiced,
            userDb: usrRaw.rmsDb,
            userMidi: usrRaw.midi,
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

        // 3. 逐句评估（传入前后乐句边界，基于整句音高+发声联合对齐测算真实进拍，彻底消除前奏/间奏串音触发 -350ms 误判抢拍）
        let phrases = reference.phrases.isEmpty
            ? [VocalPhrase(index: 0, startTime: 0, endTime: duration, lyric: "", notes: [])]
            : reference.phrases

        let phraseEvals = phrases.enumerated().map { (pIdx, phrase) in
            let prevEnd = pIdx > 0 ? phrases[pIdx - 1].endTime : 0.0
            let nextStart = (pIdx + 1 < phrases.count) ? phrases[pIdx + 1].startTime : duration
            return evaluateSinglePhrase(
                phrase: phrase,
                prevPhraseEnd: prevEnd,
                nextPhraseStart: nextStart,
                times: times,
                hopSeconds: hop,
                refMidi: refMidi,
                refVoiced: refSampled.voiced,
                refDb: refSampled.rmsDb,
                userMidi: usrMidiEval,
                userVoiced: usrAligned.voiced,
                userDb: usrAligned.rmsDb,
                transientIgnoreSec: config.transientIgnoreSec,
                allowOctaveShift: config.allowOctaveShift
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

        // 表现力与情感 Expression（v2.4.3 三维平衡：30% 宏观动态跨度 + 25% 句内/句间强弱塑造 + 45% 原唱情感走势贴合，修复主歌/A-B短片段误崩 50 分）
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
            let sortedU = uEnv.sorted()
            let p95 = sortedU[min(sortedU.count - 1, Int(Double(sortedU.count) * 0.95))]
            let p10 = sortedU[Int(Double(sortedU.count) * 0.10)]
            userDynRange = p95 - p10
            let sortedR = rEnv.sorted()
            let rp95 = sortedR[min(sortedR.count - 1, Int(Double(sortedR.count) * 0.95))]
            let rp10 = sortedR[Int(Double(sortedR.count) * 0.10)]
            refDynRange = rp95 - rp10

            let rStdAll = stdDev(rEnv)
            let uStdAll = stdDev(uEnv)
            if rStdAll <= 0.5 {
                // 极平参考轨（如纯合成测试信号），给中性表现分避免误判
                expressionDim = uStdAll <= 0.5 ? 78.0 : 82.0
            } else if uStdAll <= 0.5 {
                // 原唱有明显强弱起伏但演唱完全死平无动态
                expressionDim = 22.0
            } else {
                let smoothWin = min(25, max(5, rEnv.count / 12))
                let rMacro = movingAverage(rEnv, window: smoothWin)
                let uMacro = movingAverage(uEnv, window: smoothWin)
                var bestCorr = -1.0
                if stdDev(rMacro) > 0.35 && stdDev(uMacro) > 0.35 {
                    bestCorr = max(bestCorr, pearsonCorrelation(rMacro, uMacro))
                }

                // 乐句级平均响度走势 + 句内去均值强弱曲线（剥离离麦远近慢漂移，短主歌/A-B 片段同样精准）
                var phRefMeans: [Double] = []
                var phUsrMeans: [Double] = []
                var intraPhraseSpreads: [Double] = []
                var centeredR: [Double] = []
                var centeredU: [Double] = []
                for ph in phrases {
                    let s = max(0, Int((ph.startTime / hop).rounded(.down)))
                    let e = min(numSteps - 1, Int((ph.endTime / hop).rounded(.up)))
                    guard s <= e else { continue }
                    var prVals: [Double] = []
                    var puVals: [Double] = []
                    for i in s...e where refSampled.voiced[i] && usrAligned.voiced[i] {
                        prVals.append(refSampled.rmsDb[i])
                        puVals.append(usrAligned.rmsDb[i])
                    }
                    if prVals.count >= 10 {
                        let rm = prVals.reduce(0, +) / Double(prVals.count)
                        let um = puVals.reduce(0, +) / Double(puVals.count)
                        phRefMeans.append(rm)
                        phUsrMeans.append(um)
                        if puVals.count >= 15 {
                            let su = puVals.sorted()
                            let uSpread = su[min(su.count - 1, Int(Double(su.count) * 0.85))] - su[Int(Double(su.count) * 0.15)]
                            intraPhraseSpreads.append(uSpread)
                            for k in 0..<prVals.count {
                                centeredR.append(prVals[k] - rm)
                                centeredU.append(puVals[k] - um)
                            }
                        }
                    }
                }
                if phRefMeans.count >= 4 && stdDev(phRefMeans) > 0.4 && stdDev(phUsrMeans) > 0.4 {
                    bestCorr = max(bestCorr, max(
                        pearsonCorrelation(phRefMeans, phUsrMeans),
                        spearmanCorrelation(phRefMeans, phUsrMeans)
                    ))
                }
                if centeredR.count >= 25 {
                    let cWin = min(15, max(5, centeredR.count / 12))
                    let crSmooth = movingAverage(centeredR, window: cWin)
                    let cuSmooth = movingAverage(centeredU, window: cWin)
                    if stdDev(crSmooth) > 0.35 && stdDev(cuSmooth) > 0.35 {
                        bestCorr = max(bestCorr, pearsonCorrelation(crSmooth, cuSmooth))
                    }
                }
                if bestCorr < -0.99 { bestCorr = 0.0 }

                let targetDynSpan = min(14.0, max(7.5, refDynRange * 0.85))
                let rawDynScore = min(100.0, 35.0 + (userDynRange / targetDynSpan) * 65.0)
                let dynSpanScore = userDynRange > (refDynRange * 1.9 + 6.5) ? min(rawDynScore, 92.0) : rawDynScore

                let avgIntraSpread = intraPhraseSpreads.isEmpty ? 0.0 : (intraPhraseSpreads.reduce(0, +) / Double(intraPhraseSpreads.count))
                let interPhraseSpan: Double = (phUsrMeans.count >= 2) ? ((phUsrMeans.max() ?? 0) - (phUsrMeans.min() ?? 0)) : 0.0
                let phrasingActivity = max(avgIntraSpread, interPhraseSpan)
                let phrasingScore = max(25.0, min(100.0, 35.0 + min(1.0, phrasingActivity / 6.0) * 65.0))

                // 录音室重压限主歌/短段 (refDyn < 10.5dB) 自动抬高相关度保底，防止主歌微弱响度差被放大成 50 分悬崖
                let compressedWeight = max(0.0, min(1.0, (10.5 - refDynRange) / 3.5))
                let corrFloor = 28.0 + compressedWeight * 22.0
                let corrNorm = max(0.0, min(1.0, (bestCorr + 0.30) / 0.98))
                let contourScore = corrFloor + corrNorm * (100.0 - corrFloor)

                expressionDim = 0.30 * dynSpanScore + 0.25 * phrasingScore + 0.45 * contourScore
            }
        } else {
            expressionDim = 0.0
        }

        // 声乐技巧 Techniques（仅在人声乐句内检测真实颤音 + 滑音 + 干净有效音域，排除间奏乐器与倍频毛刺）
        var (techEvents, vibratoCount, glissandoCount) = detectVibratoAndGlissando(
            times: times,
            userMidi: usrAligned.midi,
            userVoiced: usrAligned.voiced,
            userConf: usrAligned.conf,
            phrases: phrases,
            hopSeconds: hop
        )

        // 有效音域仅统计人声乐句内连续 ≥60ms 的稳定人声帧，并剔除 +12 倍频毛刺，防止间奏小提琴/泛音拉出幽灵 B5
        var inPhraseMask = [Bool](repeating: false, count: numSteps)
        for ph in phrases {
            let s = max(0, Int(((ph.startTime - 0.25) / hop).rounded(.down)))
            let e = min(numSteps - 1, Int(((ph.endTime + 0.25) / hop).rounded(.up)))
            if s <= e {
                for i in s...e { inPhraseMask[i] = true }
            }
        }
        var cleanVocalMidis: [Double] = []
        var runStart = -1
        for i in 0...numSteps {
            let valid = (i < numSteps) && inPhraseMask[i] && usrAligned.voiced[i] && usrAligned.midi[i] > 0
            if valid {
                if runStart < 0 { runStart = i }
            } else if runStart >= 0 {
                if (i - runStart) >= 6 {
                    for k in runStart..<i {
                        let m = usrAligned.midi[k]
                        // 若参考轨同时发声且两者差值刚好落在一个八度倍频毛刺区，则跳过该帧
                        if refSampled.voiced[k] && refMidi[k] > 0 {
                            let evalDiff = usrMidiEval[k] - refMidi[k]
                            if abs(evalDiff) > 8.5 { continue }
                        }
                        cleanVocalMidis.append(m)
                    }
                }
                runStart = -1
            }
        }
        let voicedUserMidis: [Double]
        if cleanVocalMidis.count >= 10 {
            voicedUserMidis = cleanVocalMidis.sorted()
        } else {
            voicedUserMidis = (0..<numSteps)
                .compactMap { (usrAligned.voiced[$0] && usrAligned.midi[$0] > 0) ? usrAligned.midi[$0] : nil }
                .sorted()
        }

        let lowestNote: String?
        let highestNote: String?
        let spanSemitones: Double
        if voicedUserMidis.count >= 10 {
            let lowM = voicedUserMidis[Int(Double(voicedUserMidis.count) * 0.03)]
            let highM = voicedUserMidis[min(voicedUserMidis.count - 1, Int(Double(voicedUserMidis.count) * 0.97))]
            lowestNote = PitchMath.midiToNoteName(lowM)
            highestNote = PitchMath.midiToNoteName(highM)
            spanSemitones = max(0.0, highM - lowM)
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

        let refVoicedMidis = (0..<numSteps).compactMap { (refSampled.voiced[$0] && refMidi[$0] > 0) ? refMidi[$0] : nil }.sorted()
        let refSpanSemitones: Double = refVoicedMidis.count >= 10
            ? max(0.0, refVoicedMidis[min(refVoicedMidis.count - 1, Int(Double(refVoicedMidis.count) * 0.97))] - refVoicedMidis[Int(Double(refVoicedMidis.count) * 0.03)])
            : 12.0

        let techniquesDim: Double
        if completenessRatio < 0.15 {
            techniquesDim = 0.0
        } else {
            let vibBonus = min(18.0, Double(vibratoCount) * 4.5)
            let glissBonus = min(10.0, Double(glissandoCount) * 3.5)
            let rangeBaseline = min(8.0, max(5.0, refSpanSemitones * 0.65))
            let rangeBonus = min(10.0, max(0.0, (spanSemitones - rangeBaseline) * 1.25))
            techniquesDim = min(100.0, 62.0 + vibBonus + glissBonus + rangeBonus)
        }

        // 吐字 Articulation（字头起音清晰度 40% + 2–6kHz 对数校准咬字明亮度 35% + 短音/句尾防吞字率 25%）
        let artResult = evaluateArticulation(
            phrases: phrases,
            times: times,
            refDb: refSampled.rmsDb,
            refVoiced: refSampled.voiced,
            refClarity: refSampled.clarity,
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

        // 1000 分制综合总分：严格等于六维实得分相加（音准/300 + 节奏/200 + 感情/150 + 气息/150 + 吐字/100 + 技巧/100）
        var totalPts1000 = Double(dims.totalPoints1000Raw)
        if completenessRatio < 0.30 {
            totalPts1000 = min(totalPts1000, completenessRatio * 1800.0)
        }
        let totalScore = round1(max(0.0, min(1000.0, totalPts1000)) / 10.0)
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
            artResult: artResult,
            allowOctaveShift: config.allowOctaveShift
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
        var swallowRatio: Double
        var worstSwallowPhraseIndex: Int?
        var summary: String
    }

    private static func evaluateArticulation(
        phrases: [VocalPhrase],
        times: [Double],
        refDb: [Double],
        refVoiced: [Bool],
        refClarity: [Double],
        userDb: [Double],
        userVoiced: [Bool],
        userClarity: [Double],
        userConf: [Double],
        completenessRatio: Double
    ) -> ArticulationMetrics {
        guard completenessRatio >= 0.15, !times.isEmpty else {
            return ArticulationMetrics(score: 0, brightness: 0, swallowedCount: 0, swallowRatio: 0, worstSwallowPhraseIndex: nil, summary: "发声片段过少")
        }

        // 1. 字头起音与音节分离度（40%，兼容抒情连音唱法）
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
                let contrast = hasPre ? max(0.0, attackPeak - preMin) : 4.5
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
            onsetScore = max(48.0, min(100.0, 56.0 + (avgContrast / 8.5) * 44.0))
        } else if !localMods.isEmpty {
            let uM = localMods.reduce(0, +) / Double(localMods.count)
            let rM = max(0.3, refMods.reduce(0, +) / Double(refMods.count))
            onsetScore = max(50.0, min(98.0, 58.0 + min(1.0, uM / rM) * 40.0))
        } else {
            onsetScore = 76.0
        }

        // 2. 2–6kHz 咬字频带明亮度（35%，v2.4.3 对数分贝标定 + 原唱相对标定，修复近麦男声被线性尺度误压到 9% 的问题）
        let spectralVals = (0..<times.count)
            .compactMap { (userVoiced[$0] && userClarity[$0] > 0.001) ? userClarity[$0] : nil }
            .sorted()
        let clarityBandScore: Double
        let brightnessMetric: Double
        if spectralVals.count >= 8 {
            let p75 = spectralVals[min(spectralVals.count - 1, Int(Double(spectralVals.count) * 0.75))]
            let userBandDb = 20.0 * log10(max(1e-4, p75 / 1.85))
            let absBright = max(5.0, min(100.0, ((userBandDb + 38.0) / 26.0) * 100.0))
            let refSpectral = (0..<times.count)
                .compactMap { (refVoiced[$0] && refClarity[$0] > 0.001) ? refClarity[$0] : nil }
                .sorted()
            if refSpectral.count >= 8 {
                let refP75 = refSpectral[min(refSpectral.count - 1, Int(Double(refSpectral.count) * 0.75))]
                let refBandDb = 20.0 * log10(max(1e-4, refP75 / 1.85))
                let relBright = max(20.0, min(100.0, 75.0 + (userBandDb - refBandDb) * 2.4))
                brightnessMetric = round1(0.55 * absBright + 0.45 * relBright)
            } else {
                brightnessMetric = round1(absBright)
            }
            clarityBandScore = max(35.0, min(100.0, 35.0 + brightnessMetric * 0.65))
        } else {
            let confVals = (0..<times.count).compactMap { userVoiced[$0] ? userConf[$0] : nil }
            let avgConf = confVals.isEmpty ? 0.75 : confVals.reduce(0, +) / Double(confVals.count)
            brightnessMetric = round1(max(0.0, min(100.0, avgConf * 92.0)))
            clarityBandScore = max(55.0, min(96.0, 55.0 + avgConf * 40.0))
        }

        // 3. 快词短音与句尾防吞字率（25%）：排除 <140ms 转音碎片，放宽 ±80ms 对齐并兼容轻气声句尾
        var targetCheckCount = 0
        var clearHitCount = 0
        var swallowedTotal = 0
        var worstSwallowPhrase: Int?
        var worstSwallowInPhrase = 0

        for ph in phrases {
            var phSwallowed = 0
            for (nIdx, note) in ph.notes.enumerated() {
                let dur = note.endTime - note.startTime
                let isEnding = (nIdx == ph.notes.count - 1) && dur >= 0.12
                let isShortSyllable = (dur >= 0.14 && dur <= 0.36)
                guard isShortSyllable || isEnding else { continue }
                targetCheckCount += 1

                var totalFrames = 0
                var activeFrames = 0
                for i in 0..<times.count where times[i] >= note.startTime - 0.08 && times[i] <= note.endTime + 0.08 {
                    totalFrames += 1
                    if userVoiced[i] || userDb[i] >= -44.0 { activeFrames += 1 }
                }
                let cov = Double(activeFrames) / Double(max(1, totalFrames))
                if cov >= 0.32 {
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
        let swallowRatio = targetCheckCount > 0 ? (Double(swallowedTotal) / Double(targetCheckCount)) : 0.0
        let antiSwallowScore: Double
        if targetCheckCount > 0 {
            let hitRatio = Double(clearHitCount) / Double(targetCheckCount)
            antiSwallowScore = min(100.0, (hitRatio / 0.85) * 100.0)
        } else {
            antiSwallowScore = min(100.0, (completenessRatio / 0.85) * 100.0)
        }

        let totalArt = max(0.0, min(100.0, 0.40 * onsetScore + 0.35 * clarityBandScore + 0.25 * antiSwallowScore))
        let summary: String
        if swallowedTotal >= 6 && swallowRatio >= 0.14 {
            summary = "检出 \(swallowedTotal) 处快词/句尾轻微吞字"
        } else if brightnessMetric < 42.0 {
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
            swallowRatio: swallowRatio,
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
        artResult: ArticulationMetrics,
        allowOctaveShift: Bool
    ) -> PerformanceDiagnostics {
        // 1. 分音区实测偏差（开启八度适配时折叠精确 ±12 半音八度对应帧，并用 p02/p98 展示真实音区上下界，绝不被单个孤立 D6/C6 拉歪）
        var rawPaired: [(refM: Double, signedCents: Double, absCents: Double)] = []
        for i in 0..<times.count where refVoiced[i] && userVoiced[i] && refMidi[i] > 0 && userMidi[i] > 0 {
            let diff = octaveAwareDiffSemitones(userMidi[i] - refMidi[i], allowOctaveShift: allowOctaveShift)
            let sc = diff * 100.0
            rawPaired.append((refMidi[i], sc, abs(sc)))
        }
        let overallMedAbs: Double = {
            guard !rawPaired.isEmpty else { return 0.0 }
            let s = rawPaired.map(\.absCents).sorted()
            return s[s.count / 2]
        }()
        let pairedSamples = overallMedAbs < 220.0
            ? rawPaired.filter { $0.absCents <= 450.0 }
            : rawPaired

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
                    idx == 2 ? (s.refM >= b.1 && s.refM <= hiM + 2.5) : (s.refM >= b.1 && s.refM < b.2)
                }
                guard !items.isEmpty else { continue }
                let bias = trimmedMean(items.map(\.signedCents), trimFraction: 0.12)
                let absErr = trimmedMean(items.map(\.absCents), trimFraction: 0.12)
                let sortedBucketRef = items.map(\.refM).sorted()
                let minNote = PitchMath.midiToNoteName(sortedBucketRef[Int(Double(sortedBucketRef.count) * 0.02)])
                let maxNote = PitchMath.midiToNoteName(sortedBucketRef[min(sortedBucketRef.count - 1, Int(Double(sortedBucketRef.count) * 0.98))])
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

        // 2. 节奏进唱分布（±85ms 内判准拍，与新节奏阶梯一致）
        let activePhrases = phraseEvals.filter { $0.coverage >= 0.25 }
        var onBeat = 0, early = 0, late = 0
        for p in activePhrases {
            if p.onsetOffsetMs < -85 { early += 1 }
            else if p.onsetOffsetMs > 85 { late += 1 }
            else { onBeat += 1 }
        }
        let worstRhythmPhrase = activePhrases.max(by: { abs($0.onsetOffsetMs) < abs($1.onsetOffsetMs) })
        let worstRhythmDetail: String
        if let wr = worstRhythmPhrase, abs(wr.onsetOffsetMs) > 85 {
            let dir = wr.onsetOffsetMs < 0 ? "抢拍" : "拖拍"
            worstRhythmDetail = "第 \(wr.phraseIndex + 1) 句\(dir) \(String(format: "%+.0fms", wr.onsetOffsetMs))"
        } else {
            worstRhythmDetail = activePhrases.isEmpty ? "等待完整跟唱" : "各句进拍误差均在 ±85ms 内"
        }

        // 3. 长音尾段音高趋势检测（剔除倍频尖刺，抓真尾音掉高泄气）
        var tailDrops: [Double] = []
        var worstTailPhrase: PhraseEvaluation?
        var worstTailDrop = 0.0
        for ph in phrases {
            var phDrops: [Double] = []
            for note in ph.notes where (note.endTime - note.startTime) >= 0.35 {
                let rawVals = (0..<times.count)
                    .filter { times[$0] >= note.startTime + 0.04 && times[$0] <= note.endTime - 0.02 && userVoiced[$0] && userMidi[$0] > 0 }
                    .map { userMidi[$0] }
                guard rawVals.count >= 8 else { continue }
                let sVals = rawVals.sorted()
                let noteMed = sVals[sVals.count / 2]
                let vals = rawVals.filter { abs($0 - noteMed) <= 3.5 }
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

        // 4. 动态构建本场专属诊断条目（干净无重复文案，每条绑定真实歌词与一键跳回合听）
        var items: [DiagnosisItem] = []

        func phraseLabel(_ p: PhraseEvaluation) -> String {
            let trimmed = p.lyric.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "第 \(p.phraseIndex + 1) 句" }
            let clipped = trimmed.count > 16 ? String(trimmed.prefix(16)) + "…" : trimmed
            return "第 \(p.phraseIndex + 1) 句「\(clipped)」"
        }
        func shortLyricOnly(_ p: PhraseEvaluation) -> String {
            let trimmed = p.lyric.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "第 \(p.phraseIndex + 1) 句" }
            let clipped = trimmed.count > 16 ? String(trimmed.prefix(16)) + "…" : trimmed
            return "「\(clipped)」"
        }
        func fmtJump(_ sec: Double, suffix: String) -> String {
            let s = max(0, Int(sec))
            return String(format: "%d:%02d %@", s / 60, s % 60, suffix)
        }

        // 条目 1：分音区音准定位
        if let worstReg = registers.max(by: { abs($0.signedCentBias) < abs($1.signedCentBias) }),
           abs(worstReg.signedCentBias) >= 24.0 {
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
                severity: abs(worstReg.signedCentBias) >= 38 ? "warn" : "amber",
                body: body,
                actionTip: tip,
                jumpTime: jt,
                jumpLabel: fmtJump(jt, suffix: "合听校准")
            ))
        }

        // 条目 2：最弱乐句精准定位（避免与 feedback 重复拼接同一句音准描述）
        if let weak = phraseEvals.filter({ $0.coverage >= 0.20 && $0.score < 86.0 }).min(by: { $0.score < $1.score }) {
            let jt = weak.startTime
            let summaryPart: String
            if !weak.feedback.isEmpty && weak.feedback != "表现稳定" {
                summaryPart = weak.feedback
            } else if abs(weak.signedCentBias) >= 30 {
                summaryPart = "实测音高\(weak.signedCentBias < 0 ? "偏低" : "偏高") \(Int(abs(weak.signedCentBias)))¢"
            } else if abs(weak.onsetOffsetMs) >= 110 {
                summaryPart = "进唱\(weak.onsetOffsetMs < 0 ? "抢拍" : "拖拍") \(Int(abs(weak.onsetOffsetMs)))ms"
            } else if weak.stabilityScore < 72 {
                summaryPart = "长音稳音仅 \(Int(weak.stabilityScore)) 分，后半段气息发晃"
            } else {
                summaryPart = "综合音准波动约 \(Int(weak.meanCentError))¢"
            }
            items.append(DiagnosisItem(
                badge: "最弱乐句定位 · 第 \(weak.phraseIndex + 1) 句",
                severity: weak.score < 68 ? "warn" : "amber",
                body: "\(shortLyricOnly(weak)) 仅得 \(Int(weak.score.rounded())) 分：\(summaryPart)。",
                actionTip: "点右侧按钮切到「我+原唱合听」反复对照这句的落音。",
                jumpTime: jt,
                jumpLabel: fmtJump(jt, suffix: "合听这句")
            ))
        }

        // 条目 3：节奏分布诊断（不靠均值抵消，分别看抢拍和拖拍）
        if let wr = worstRhythmPhrase, (early >= 3 || late >= 3 || abs(wr.onsetOffsetMs) >= 140) {
            let dominantEarly = early >= late
            let count = dominantEarly ? early : late
            let jt = wr.startTime
            let badge = dominantEarly ? "节奏偏快抢拍（\(count) 句）" : "进唱微拖拍（\(count) 句）"
            let body = "共 \(activePhrases.count) 句中准拍 \(onBeat) 句、抢拍 \(early) 句、拖拍 \(late) 句；\(phraseLabel(wr)) 偏移最明显（\(String(format: "%+.0fms", wr.onsetOffsetMs))）。"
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
                body: "本场长音尾段平均下落 \(Int(abs(avgTailDrop)))¢，\(phraseLabel(wp)) 尾音掉高最明显。",
                actionTip: "拖长音时保持小腹微绷，音收干净前不要提前松气。",
                jumpTime: wp.startTime,
                jumpLabel: fmtJump(wp.startTime, suffix: "听尾音")
            ))
        }

        if dims.articulation < 78.0 || (artResult.swallowedCount >= 6 && artResult.swallowRatio >= 0.14) {
            let swPhrase = artResult.worstSwallowPhraseIndex.flatMap { idx in phraseEvals.first(where: { $0.phraseIndex == idx }) }
            let jt = swPhrase?.startTime ?? activePhrases.first?.startTime ?? 0
            let body: String
            if artResult.swallowedCount >= 6 && artResult.swallowRatio >= 0.14, let sp = swPhrase {
                body = "全曲检出 \(artResult.swallowedCount) 处快词/句尾轻微吞字（\(phraseLabel(sp)) 最明显），咬字明亮度 \(Int(artResult.brightness))%。"
            } else {
                body = "2–6kHz 咬字明亮度 \(Int(artResult.brightness))%（\(artResult.summary)），吐字得分 \(Int(dims.articulation.rounded())) 分。"
            }
            items.append(DiagnosisItem(
                badge: (artResult.swallowedCount >= 6 && artResult.swallowRatio >= 0.14) ? "快词/句尾轻微吞字" : "吐字明亮度待提升",
                severity: "info",
                body: body,
                actionTip: "开口位置往前放，把快词字头按节奏念清再带旋律唱。",
                jumpTime: jt,
                jumpLabel: fmtJump(jt, suffix: "听吐字")
            ))
        } else if !activePhrases.isEmpty && (dims.expression < 72.0 || (userDynRange > 0 && refDynRange > 4.0 && userDynRange < max(7.5, refDynRange * 0.58))) {
            let midPhrase = activePhrases[activePhrases.count / 2]
            let exprBody = (userDynRange < max(7.5, refDynRange * 0.58))
                ? "整曲音量动态跨度仅 \(String(format: "%.1f", userDynRange)) dB（原唱为 \(String(format: "%.1f", refDynRange)) dB），主歌与副歌强弱对比还不够拉开。"
                : "本场感情表现 \(Int(dims.expression.rounded())) 分（强弱跨度 \(String(format: "%.1f", userDynRange)) dB），强弱推进落点与原唱起伏略有错位。"
            items.append(DiagnosisItem(
                badge: "情感强弱层次可加强",
                severity: "info",
                body: exprBody,
                actionTip: "主歌收气轻唱、句尾轻放、副歌首字加重气量形成反差，感情分能直接拉高。",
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
                body: "\(phraseLabel(best)) 拿到 \(Int(best.score.rounded())) 分 \(best.rating)！\(techSuffix)。",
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
        refMidi: [Double],
        userVoiced: [Bool],
        userDb: [Double],
        userMidi: [Double],
        hopSeconds: Double,
        maxLagMs: Double
    ) -> (Int, Double) {
        let n = refVoiced.count
        let maxLag = max(1, Int(((maxLagMs / 1000.0) / hopSeconds).rounded()))
        let refEnv = (0..<n).map { refVoiced[$0] ? max(0.0, min(1.0, (refDb[$0] + 60.0) / 60.0)) : 0.0 }
        let usrEnv = (0..<n).map { userVoiced[$0] ? max(0.0, min(1.0, (userDb[$0] + 60.0) / 60.0)) : 0.0 }

        var bestLag = 0
        var bestScore = -Double.infinity

        for lag in (-maxLag)...maxLag {
            let startRef = lag >= 0 ? 0 : -lag
            let startUsr = lag >= 0 ? lag : 0
            let length = n - abs(lag)
            if length < 10 { continue }

            var dot = 0.0, na = 0.0, nb = 0.0
            var pitchMatchSum = 0.0
            var refActive = 0
            for k in 0..<length {
                let ri = startRef + k
                let ui = startUsr + k
                let a = refEnv[ri]
                let b = usrEnv[ui]
                dot += a * b
                na += a * a
                nb += b * b
                if refVoiced[ri] && refMidi[ri] > 0 {
                    refActive += 1
                    if userVoiced[ui] && userMidi[ui] > 0 {
                        let d = abs(userMidi[ui] - refMidi[ri])
                        let octInv = min(d, min(abs(d - 12.0), abs(d + 12.0)))
                        pitchMatchSum += centErrorToScore(octInv * 100.0) / 100.0
                    }
                }
            }
            let envCorr = dot / (sqrt(na * nb) + 1e-9)
            let pitchCorr = refActive > 0 ? (pitchMatchSum / Double(refActive)) : 0.0
            let combined = 0.55 * envCorr + 0.45 * pitchCorr - Double(abs(lag)) * 0.0002
            if combined > bestScore {
                bestScore = combined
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

    /// 开启八度适配时，仅折叠精确的 ±12 半音八度对应（±95¢ 内，如跨八度演唱或强混二次谐波），
    /// 绝不把大跑调（如 -10.9 半音）误折成准音！
    private static func octaveAwareDiffSemitones(_ rawDiff: Double, allowOctaveShift: Bool) -> Double {
        guard allowOctaveShift else { return rawDiff }
        if abs(rawDiff - 12.0) <= 0.95 { return rawDiff - 12.0 }
        if abs(rawDiff + 12.0) <= 0.95 { return rawDiff + 12.0 }
        return rawDiff
    }

    /// ±20ms（±2 帧）音节换音过渡容差：
    /// 稳音段前后参考音高完全一致，对跑调零放水；快速 R&B/流行换音瞬间避免 20ms 微时差误判 500–700¢ 悬崖扣分。
    private static func localTransitionDiffSemitones(
        index: Int,
        userMidiVal: Double,
        refMidi: [Double],
        refVoiced: [Bool],
        allowOctaveShift: Bool
    ) -> Double {
        var bestDiff = octaveAwareDiffSemitones(userMidiVal - refMidi[index], allowOctaveShift: allowOctaveShift)
        var bestAbs = abs(bestDiff)
        let lo = max(0, index - 2)
        let hi = min(refMidi.count - 1, index + 2)
        for k in lo...hi where k != index && refVoiced[k] && refMidi[k] > 0 {
            let cand = octaveAwareDiffSemitones(userMidiVal - refMidi[k], allowOctaveShift: allowOctaveShift)
            let ca = abs(cand)
            if ca < bestAbs {
                bestAbs = ca
                bestDiff = cand
            }
        }
        return bestDiff
    }

    private static func evaluateSinglePhrase(
        phrase: VocalPhrase,
        prevPhraseEnd: Double,
        nextPhraseStart: Double,
        times: [Double],
        hopSeconds: Double,
        refMidi: [Double],
        refVoiced: [Bool],
        refDb: [Double],
        userMidi: [Double],
        userVoiced: [Bool],
        userDb: [Double],
        transientIgnoreSec: Double,
        allowOctaveShift: Bool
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
        // 半句漏唱门控（≥65% 覆盖零惩罚；如仅唱 47% 则真实折算，杜绝半句空唱拿 96/100）
        let covGate = coverage >= 0.65 ? 1.0 : pow(max(0.0, coverage) / 0.65, 0.55)

        let nonTransient = bothIndices.filter { times[$0] >= phrase.startTime + transientIgnoreSec }
        let evalIndices = nonTransient.count >= 3 ? nonTransient : bothIndices

        let pitchScore: Double
        let meanCentError: Double
        let signedCentBias: Double
        if !evalIndices.isEmpty {
            let signedCents = evalIndices.map {
                localTransitionDiffSemitones(
                    index: $0,
                    userMidiVal: userMidi[$0],
                    refMidi: refMidi,
                    refVoiced: refVoiced,
                    allowOctaveShift: allowOctaveShift
                ) * 100.0
            }
            let absCents = signedCents.map(abs)
            // 仅剔除最差 6% 瞬态起音/偶发尖刺帧（此前 12% 会掩盖真实跑调率）
            let sortedScores = absCents.map(centErrorToScore).sorted(by: >)
            let keepN = max(1, Int(ceil(Double(sortedScores.count) * 0.94)))
            pitchScore = (sortedScores.prefix(keepN).reduce(0, +) / Double(keepN)) * covGate

            // 诊断偏差采用抗离群截尾均值
            let medAbs = absCents.sorted()[absCents.count / 2]
            let cleanSigned = medAbs < 250.0 ? signedCents.filter { abs($0) <= 550.0 } : signedCents
            let effectiveSigned = cleanSigned.count >= 3 ? cleanSigned : signedCents
            meanCentError = trimmedMean(effectiveSigned.map(abs), trimFraction: 0.12)
            signedCentBias = trimmedMean(effectiveSigned, trimFraction: 0.12)
        } else {
            pitchScore = 0
            meanCentError = 200
            signedCentBias = 0
        }

        // 节奏进唱偏移 + 句内音符起止时值 F1（70% 进拍准度 + 30% 句内节奏轮廓）
        let onsetOffsetMs: Double
        let rhythmScore: Double
        if coverage >= 0.15 && !times.isEmpty {
            let n = times.count
            let winStart = max(prevPhraseEnd + 0.02, phrase.startTime - 0.25)
            let winEnd = min(nextPhraseStart - 0.02, phrase.endTime + 0.25)
            let winStartIdx = max(0, Int((winStart / hopSeconds).rounded(.down)))
            let winEndIdx = min(n - 1, Int((winEnd / hopSeconds).rounded(.up)))
            let phraseDur = phrase.endTime - phrase.startTime
            let maxLagSec: Double
            if phraseDur < 0.90 {
                let minGap = min(max(0.0, phrase.startTime - prevPhraseEnd), max(0.0, nextPhraseStart - phrase.endTime))
                maxLagSec = min(0.32, max(0.14, minGap * 0.65))
            } else {
                maxLagSec = 0.32
            }
            let maxPhraseLag = max(1, Int((maxLagSec / hopSeconds).rounded()))

            var bestLag = 0
            var bestAlign = -Double.infinity
            if winStartIdx <= winEndIdx {
                for lag in (-maxPhraseLag)...maxPhraseLag {
                    var score = -Double(abs(lag)) * 0.035
                    for i in winStartIdx...winEndIdx {
                        let j = i + lag
                        let uV = (j >= 0 && j < n) ? userVoiced[j] : false
                        let rV = refVoiced[i]
                        if rV && uV {
                            let d = octaveAwareDiffSemitones(userMidi[j] - refMidi[i], allowOctaveShift: allowOctaveShift)
                            let pm = centErrorToScore(abs(d) * 100.0) / 100.0
                            score += 0.55 + 0.45 * pm
                        } else if !rV && !uV {
                            score += 0.35
                        } else if rV && !uV {
                            score -= 0.25
                        } else {
                            score -= 0.10
                        }
                    }
                    if score > bestAlign {
                        bestAlign = score
                        bestLag = lag
                    }
                }
            }
            onsetOffsetMs = Double(bestLag) * hopSeconds * 1000.0
            let absMs = abs(onsetOffsetMs)
            // ±50ms 满分，50–120ms 线性区分，不再 ±95ms 一刀切满分
            let onsetPart: Double
            if absMs <= 50.0 {
                onsetPart = 100.0
            } else if absMs <= 120.0 {
                onsetPart = 100.0 - (absMs - 50.0) * (18.0 / 70.0)
            } else if absMs <= 240.0 {
                onsetPart = 82.0 - (absMs - 120.0) * (32.0 / 120.0)
            } else if absMs <= 380.0 {
                onsetPart = 50.0 - (absMs - 240.0) * (32.0 / 140.0)
            } else {
                onsetPart = max(0.0, 18.0 - (absMs - 380.0) * 0.08)
            }
            var rOn = 0, uOn = 0, bothOn = 0
            for i in indices {
                let j = i + bestLag
                let rv = refVoiced[i]
                let uv = (j >= 0 && j < n) ? userVoiced[j] : false
                if rv { rOn += 1 }
                if uv { uOn += 1 }
                if rv && uv { bothOn += 1 }
            }
            let f1 = (2.0 * Double(bothOn)) / Double(max(1, rOn + uOn))
            let internalPart = min(100.0, (f1 / 0.86) * 100.0)
            rhythmScore = (0.70 * onsetPart + 0.30 * internalPart) * covGate
        } else {
            onsetOffsetMs = 0
            rhythmScore = 0
        }

        // 长音气息稳音评估（v2.4.3 三维实测：45% 中段稳音趋势 + 30% 尾段撑住度 + 25% 气息音量平稳与不断气，保护自然颤音、严抓真泄气）
        var noteStabilities: [Double] = []
        let vibCancelWin = max(7, Int((0.18 / hopSeconds).rounded()))
        for note in phrase.notes where (note.endTime - note.startTime) >= 0.30 {
            let noteDur = note.endTime - note.startTime
            let noteIdx = indices.filter {
                times[$0] >= note.startTime + 0.05 && times[$0] <= note.endTime - 0.04 && userVoiced[$0] && userMidi[$0] > 0
            }
            guard noteIdx.count >= 6 else { continue }
            let rawU = noteIdx.map { userMidi[$0] }
            let sortedU = rawU.sorted()
            let medU = sortedU[sortedU.count / 2]
            // 剔除单帧倍频毛刺
            let cleanIdx = noteIdx.filter { abs(userMidi[$0] - medU) <= 3.5 }
            guard cleanIdx.count >= 6 else { continue }

            // (a) 中段稳音度（结合趋势标准差与首尾跨度，修复 60¢ 单调泄气却因 stdDev<22¢ 拿满分的问题）
            let valsU = cleanIdx.map { userMidi[$0] }
            let absTrend = movingAverage(valsU, window: min(vibCancelWin, max(5, valsU.count / 2)))
            let absStd = stdDev(absTrend) * 100.0
            let absSpan = ((absTrend.max() ?? 0) - (absTrend.min() ?? 0)) * 100.0
            let absDrift = max(absStd * 1.65, absSpan * 0.55)

            let pairedResiduals = cleanIdx.compactMap { idx -> Double? in
                guard refVoiced[idx] && refMidi[idx] > 0 else { return nil }
                return octaveAwareDiffSemitones(userMidi[idx] - refMidi[idx], allowOctaveShift: allowOctaveShift)
            }
            let effectiveDrift: Double
            if pairedResiduals.count >= 6 {
                let relTrend = movingAverage(pairedResiduals, window: min(vibCancelWin, max(5, pairedResiduals.count / 2)))
                let relStd = stdDev(relTrend) * 100.0
                let relSpan = ((relTrend.max() ?? 0) - (relTrend.min() ?? 0)) * 100.0
                effectiveDrift = min(absDrift, max(relStd * 1.65, relSpan * 0.55))
            } else {
                effectiveDrift = absDrift
            }
            let midScore = max(0.0, min(100.0, 100.0 - max(0.0, effectiveDrift - 14.0) * (100.0 / 66.0)))

            // (b) 长音尾段撑住度（对比原唱自身尾音走势，泄气下落加权 1.15x）
            let headEnd = max(2, Int(Double(valsU.count) * 0.45))
            let tailStart = min(valsU.count - 2, Int(Double(valsU.count) * 0.65))
            let uHeadAvg = valsU[0..<headEnd].reduce(0, +) / Double(headEnd)
            let uTailAvg = valsU[tailStart..<valsU.count].reduce(0, +) / Double(valsU.count - tailStart)
            let uTailDeltaCents = (uTailAvg - uHeadAvg) * 100.0
            let signedNetTail: Double
            if pairedResiduals.count >= 6 {
                let pHeadEnd = max(2, Int(Double(pairedResiduals.count) * 0.45))
                let pTailStart = min(pairedResiduals.count - 2, Int(Double(pairedResiduals.count) * 0.65))
                let pHead = pairedResiduals[0..<pHeadEnd].reduce(0, +) / Double(pHeadEnd)
                let pTail = pairedResiduals[pTailStart..<pairedResiduals.count].reduce(0, +) / Double(pairedResiduals.count - pTailStart)
                signedNetTail = (pTail - pHead) * 100.0
            } else {
                signedNetTail = uTailDeltaCents
            }
            let weightedTail = signedNetTail < 0 ? abs(signedNetTail) * 1.15 : abs(signedNetTail)
            let tailSupportScore = max(0.0, min(100.0, 100.0 - max(0.0, weightedTail - 12.0) * 1.15))

            // (c) 气息声压平稳度 + 长音尾段不断气覆盖
            let uNoteDbs = cleanIdx.map { userDb[$0] }
            let uDbStd = stdDev(uNoteDbs)
            let rNoteDbs = cleanIdx.compactMap { refVoiced[$0] ? refDb[$0] : nil }
            let rDbStd = rNoteDbs.count >= 4 ? stdDev(rNoteDbs) : 2.0
            let excessDbStd = max(0.0, uDbStd - max(1.5, rDbStd * 1.10))
            var tailSustainFactor = 1.0
            if noteDur >= 0.45 {
                let tailCutStart = note.startTime + noteDur * 0.70
                var tRef = 0, tUsr = 0
                for idx in indices where times[idx] >= tailCutStart && times[idx] <= note.endTime - 0.02 {
                    if refVoiced[idx] {
                        tRef += 1
                        if userVoiced[idx] || userDb[idx] >= -44.0 { tUsr += 1 }
                    }
                }
                if tRef >= 4 {
                    let tCov = Double(tUsr) / Double(tRef)
                    tailSustainFactor = min(1.0, 0.45 + 0.55 * (tCov / 0.70))
                }
            }
            let ampScore = max(25.0, min(100.0, 100.0 - excessDbStd * 16.0)) * tailSustainFactor

            let sNote = 0.45 * midScore + 0.30 * tailSupportScore + 0.25 * ampScore
            noteStabilities.append(sNote)
        }

        let stabilityScore: Double
        if !noteStabilities.isEmpty {
            stabilityScore = (noteStabilities.reduce(0, +) / Double(noteStabilities.count)) * covGate
        } else if coverage > 0.25 {
            let dbs = indices.filter { userVoiced[$0] }.map { userDb[$0] }
            let dbStd = dbs.count > 3 ? stdDev(dbs) : 12.0
            stabilityScore = max(40.0, min(100.0, 100.0 - max(0.0, dbStd - 4.0) * 5.0)) * covGate
        } else {
            stabilityScore = 0
        }

        let rawScore = 0.55 * pitchScore + 0.25 * rhythmScore + 0.20 * stabilityScore
        let covFactor = coverage < 0.60 ? min(1.0, pow(coverage / 0.60, 0.35)) : 1.0
        let finalScore = round1(rawScore * covFactor)

        var tips: [String] = []
        if coverage < 0.25 {
            tips.append("漏唱较多")
        } else {
            if meanCentError <= 42 { tips.append("音准精准") }
            else if signedCentBias > 35 { tips.append("音高偏高约 \(Int(abs(signedCentBias)))¢") }
            else if signedCentBias < -35 { tips.append("音高偏低约 \(Int(abs(signedCentBias)))¢") }
            else { tips.append("音高波动略大") }

            if onsetOffsetMs < -115 { tips.append("进唱抢拍 \(Int(abs(onsetOffsetMs)))ms") }
            else if onsetOffsetMs > 115 { tips.append("进唱拖拍 \(Int(abs(onsetOffsetMs)))ms") }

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
        userConf: [Double],
        phrases: [VocalPhrase],
        hopSeconds: Double
    ) -> ([TechniqueEvent], Int, Int) {
        var events: [TechniqueEvent] = []
        var vibratoCount = 0
        var glissandoCount = 0

        let n = times.count
        let fps = 1.0 / hopSeconds

        var inPhrase = [Bool](repeating: phrases.isEmpty, count: n)
        for ph in phrases {
            let s = max(0, Int(((ph.startTime - 0.20) / hopSeconds).rounded(.down)))
            let e = min(n - 1, Int(((ph.endTime + 0.20) / hopSeconds).rounded(.up)))
            if s <= e {
                for i in s...e { inPhrase[i] = true }
            }
        }

        var segments: [(Int, Int)] = []
        var start = -1
        for i in 0..<n {
            if inPhrase[i] && userVoiced[i] && userMidi[i] > 0 {
                if start < 0 { start = i }
            } else if start >= 0 {
                segments.append((start, i))
                start = -1
            }
        }
        if start >= 0 { segments.append((start, n)) }

        let minVibFrames = max(24, Int((0.52 * fps).rounded()))
        let minVibGapFrames = max(40, Int((1.60 * fps).rounded()))
        let glissFrames = max(8, Int((0.14 * fps).rounded()))
        var lastGlobalVibEnd = -minVibGapFrames - 1

        for (segS, segE) in segments {
            let segLen = segE - segS
            let segMidi = Array(userMidi[segS..<segE])
            let segConf = Array(userConf[segS..<segE])

            // 1. 滑音检测（要求高置信度单调滑音 + 稳定落点，排除辅音/旋律正常换音）
            if segLen >= glissFrames + 10 {
                let onset = Array(segMidi[0..<glissFrames])
                let onsetConf = segConf[0..<glissFrames].reduce(0, +) / Double(glissFrames)
                let totalDelta = onset.last! - onset.first!
                var monoMatches = 0
                for k in 1..<onset.count {
                    let d = onset[k] - onset[k - 1]
                    if (totalDelta > 0 && d >= -0.04) || (totalDelta < 0 && d <= 0.04) {
                        monoMatches += 1
                    }
                }
                let monoRatio = Double(monoMatches) / Double(max(1, onset.count - 1))
                let tailStd = stdDev(Array(segMidi[glissFrames..<(glissFrames + 10)]))
                if onsetConf >= 0.74 && abs(totalDelta) >= 1.8 && abs(totalDelta) <= 7.0 && monoRatio >= 0.85 && tailStd <= 0.24 {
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

            // 2. 颤音检测（全局最小间距 1.6s + 真实可听幅度 ≥±34¢ + 4.6–7.4Hz 周期纯净度，过滤抒情长音微抖误计）
            if segLen >= minVibFrames {
                let win = min(segLen, Int((0.78 * fps).rounded()))
                let step = max(1, Int((0.25 * fps).rounded()))

                var offset = 0
                while offset <= segLen - minVibFrames {
                    let wEnd = min(segLen, offset + win)
                    let sub = Array(segMidi[offset..<wEnd])
                    if sub.count >= minVibFrames {
                        let (residualCents, slopePerFrame) = linearDetrendCentsWithSlope(sub)
                        let slopePerSec = abs(slopePerFrame) * fps
                        let maxAbsRes = residualCents.map(abs).max() ?? 999.0
                        let ampCents = sqrt(2.0) * stdDev(residualCents)
                        if slopePerSec <= 2.0 && maxAbsRes <= 140.0 && ampCents >= 34.0 && ampCents <= 125.0 {
                            var zeroCrossings = 0
                            var lastSign = 0
                            for c in residualCents {
                                if abs(c) < 10.0 { continue }
                                let sign = c > 0 ? 1 : -1
                                if lastSign != 0 && sign != lastSign { zeroCrossings += 1 }
                                lastSign = sign
                            }
                            let (peakFreq, bandRatio) = dominantVibratoFrequency(residualCents, hopSeconds: hopSeconds)
                            if zeroCrossings >= 5 && peakFreq >= 4.6 && peakFreq <= 7.4 && bandRatio >= 0.62 {
                                let absStart = segS + offset
                                let absEnd = segS + wEnd - 1
                                if absStart > lastGlobalVibEnd + minVibGapFrames {
                                    vibratoCount += 1
                                    lastGlobalVibEnd = absEnd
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

    private static func linearDetrendCentsWithSlope(_ values: [Double]) -> ([Double], Double) {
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
        let res = values.enumerated().map { (i, y) in
            (y - (slope * Double(i) + intercept)) * 100.0
        }
        return (res, slope)
    }

    private static func movingAverage(_ values: [Double], window: Int) -> [Double] {
        guard values.count >= window, window >= 2 else { return values }
        var out: [Double] = []
        out.reserveCapacity(values.count - window + 1)
        var sum = values[0..<window].reduce(0, +)
        out.append(sum / Double(window))
        for i in window..<values.count {
            sum += values[i] - values[i - window]
            out.append(sum / Double(window))
        }
        return out
    }

    private static func trimmedMean(_ values: [Double], trimFraction: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        if values.count < 5 {
            return values.reduce(0, +) / Double(values.count)
        }
        let sorted = values.sorted()
        let trim = min(sorted.count / 3, Int(Double(sorted.count) * trimFraction))
        let slice = sorted[trim..<(sorted.count - trim)]
        return slice.reduce(0, +) / Double(max(1, slice.count))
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

    private static func computeRanks(_ vals: [Double], count n: Int) -> [Double] {
        let indexed = vals.prefix(n).enumerated().sorted { $0.element < $1.element }
        var out = [Double](repeating: 0, count: n)
        var i = 0
        while i < n {
            var j = i
            while j + 1 < n && abs(indexed[j + 1].element - indexed[i].element) < 1e-9 {
                j += 1
            }
            let avgRank = 0.5 * Double(i + j) + 1.0
            for k in i...j { out[indexed[k].offset] = avgRank }
            i = j + 1
        }
        return out
    }

    private static func spearmanCorrelation(_ a: [Double], _ b: [Double]) -> Double {
        let n = min(a.count, b.count)
        guard n > 2 else { return 0 }
        return pearsonCorrelation(computeRanks(a, count: n), computeRanks(b, count: n))
    }

    private static func round1(_ v: Double) -> Double {
        (v * 10.0).rounded() / 10.0
    }

    // MARK: - 应用内完整实测诊断日志（供真机测试一键复制排查音准/倍频/节奏/动态根因）
    public static func buildDebugDiagnosticLog(report: VocalReport, reference: ReferenceAnalysis?) -> String {
        var lines: [String] = []
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.3.0"
        let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "23"
        lines.append("=== VocalPitchStudio Debug Log (iOS v\(appVer) Build \(appBuild)) ===")
        lines.append("Song: \(report.title) | ID: \(report.songId)")
        if let ref = reference {
            lines.append("Ref: mode=\(ref.separationMode) ver=v\(ref.analysisVersion) dur=\(String(format: "%.1fs", ref.duration)) sr=\(ref.sampleRate) phrases=\(ref.phrases.count) frames=\(ref.frames.count)")
        } else {
            lines.append("Ref: <not loaded>")
        }
        let d = report.dimensions
        lines.append("Score: \(report.totalScore1000)/1000 (\(report.grade)) | P=\(Int(d.pitch.rounded()))(\(Int((d.pitch * 3).rounded()))/300) R=\(Int(d.rhythm.rounded()))(\(Int((d.rhythm * 2).rounded()))/200) E=\(Int(d.expression.rounded()))(\(Int((d.expression * 1.5).rounded()))/150) B=\(Int(d.breathStability.rounded()))(\(Int((d.breathStability * 1.5).rounded()))/150) A=\(Int(d.articulation.rounded()))(\(Int(d.articulation.rounded()))/100) T=\(Int(d.techniques.rounded()))(\(Int(d.techniques.rounded()))/100) Cov=\(Int(d.completeness.rounded()))%")
        lines.append("Meta: lag=\(String(format: "%.0fms", report.estimatedLatencyMs)) oct=\(report.octaveShiftSemitones) range=\(report.lowestNote ?? "--")–\(report.highestNote ?? "--") vib=\(report.vibratoCount) gliss=\(report.glissandoCount) userFrames=\(report.userFrames.count)")

        if let diag = report.diagnostics {
            let regStr = diag.registers.map { "\($0.label)(\($0.noteRange)):\(String(format: "%+.0f¢", $0.signedCentBias))/abs\(Int($0.meanAbsCents))¢(n=\($0.sampleCount))" }.joined(separator: " | ")
            lines.append("Registers: \(regStr)")
            lines.append("Rhythm: on=\(diag.onBeatCount) early=\(diag.earlyCount) late=\(diag.lateCount) meanOnset=\(String(format: "%+.0fms", diag.meanOnsetMs)) | \(diag.worstRhythmDetail)")
            lines.append("Dyn & Art: userDyn=\(String(format: "%.1fdB", diag.userDynamicRangeDb)) refDyn=\(String(format: "%.1fdB", diag.refDynamicRangeDb)) bright=\(Int(diag.articulationBrightness))% swallow=\(diag.swallowedNoteCount) tailDrop=\(String(format: "%+.0f¢", diag.tailPitchDropCents))")
        }

        // 原始未折叠帧级统计（直接看 ref 还是 user 跳了 ±12 半音！）
        if let ref = reference, !report.userFrames.isEmpty {
            let hop = ref.hopSeconds > 0 ? ref.hopSeconds : 0.01
            let n = max(1, Int(max(ref.duration, 0.5) / hop))
            let times = (0..<n).map { Double($0) * hop }
            let lagSec = report.estimatedLatencyMs / 1000.0
            let refS = sampleTrack(ref.frames, at: times)
            let usrS = sampleTrack(report.userFrames, at: times.map { $0 + lagSec })

            func statsStr(_ arr: [Double]) -> String {
                guard !arr.isEmpty else { return "empty" }
                let s = arr.sorted()
                let p: (Double) -> String = { q in
                    let v = s[min(s.count - 1, max(0, Int(Double(s.count - 1) * q)))]
                    return "\(PitchMath.midiToNoteName(v))(\(String(format: "%.1f", v)))"
                }
                return "min=\(p(0)) p05=\(p(0.05)) med=\(p(0.50)) p95=\(p(0.95)) max=\(p(1.0)) n=\(s.count)"
            }
            let rMidis = (0..<n).compactMap { refS.voiced[$0] ? refS.midi[$0] : nil }
            let uMidis = (0..<n).compactMap { usrS.voiced[$0] ? usrS.midi[$0] : nil }
            lines.append("RefMidi: \(statsStr(rMidis))")
            lines.append("UsrMidi: \(statsStr(uMidis))")

            var both = 0, exact50 = 0, octPlus = 0, octMinus = 0, oct24 = 0, otherErr = 0
            for i in 0..<n where refS.voiced[i] && usrS.voiced[i] {
                both += 1
                let diffC = (usrS.midi[i] - Double(report.octaveShiftSemitones) - refS.midi[i]) * 100.0
                if abs(diffC) <= 50.0 { exact50 += 1 }
                else if abs(diffC - 1200.0) <= 150.0 { octPlus += 1 }
                else if abs(diffC + 1200.0) <= 150.0 { octMinus += 1 }
                else if abs(abs(diffC) - 2400.0) <= 180.0 { oct24 += 1; otherErr += 1 }
                else if abs(diffC) > 150.0 { otherErr += 1 }
            }
            let b = Double(max(1, both))
            let refLowPct = Double(rMidis.filter { $0 < 48.0 }.count) * 100.0 / Double(max(1, rMidis.count))
            let usrLowPct = Double(uMidis.filter { $0 < 48.0 }.count) * 100.0 / Double(max(1, uMidis.count))
            let refHiPct = Double(rMidis.filter { $0 > 77.0 }.count) * 100.0 / Double(max(1, rMidis.count))
            let usrHiPct = Double(uMidis.filter { $0 > 77.0 }.count) * 100.0 / Double(max(1, uMidis.count))
            lines.append(String(
                format: "RawDiff(n=%d): within50c=%.1f%% | +12oct=%.1f%% | -12oct=%.1f%% | ±24oct=%.1f%% | other>150c=%.1f%%",
                both, Double(exact50) * 100 / b, Double(octPlus) * 100 / b, Double(octMinus) * 100 / b, Double(oct24) * 100 / b, Double(otherErr) * 100 / b
            ))
            lines.append(String(
                format: "SubOct & High: ref<C3=%.1f%% usr<C3=%.1f%% | ref>F5=%.1f%% usr>F5=%.1f%%",
                refLowPct, usrLowPct, refHiPct, usrHiPct
            ))

            lines.append("--- Lowest Phrases (up to 12) ---")
            let worstPhrases = report.phrases.sorted { $0.score < $1.score }.prefix(12)
            for p in worstPhrases {
                let sIdx = max(0, Int((p.startTime / hop).rounded(.down)))
                let eIdx = min(n - 1, Int((p.endTime / hop).rounded(.up)))
                var pr: [Double] = [], pu: [Double] = [], pDiff: [Double] = []
                var pOctP = 0, pOctM = 0, pOth = 0
                if sIdx <= eIdx {
                    for i in sIdx...eIdx {
                        if refS.voiced[i] { pr.append(refS.midi[i]) }
                        if usrS.voiced[i] { pu.append(usrS.midi[i]) }
                        if refS.voiced[i] && usrS.voiced[i] {
                            let dc = (usrS.midi[i] - Double(report.octaveShiftSemitones) - refS.midi[i]) * 100.0
                            pDiff.append(dc)
                            if abs(dc - 1200.0) <= 150.0 { pOctP += 1 }
                            else if abs(dc + 1200.0) <= 150.0 { pOctM += 1 }
                            else if abs(dc) > 150.0 { pOth += 1 }
                        }
                    }
                }
                func rng(_ a: [Double]) -> String {
                    guard !a.isEmpty else { return "--" }
                    let s = a.sorted()
                    return "\(PitchMath.midiToNoteName(s.first!))/\(PitchMath.midiToNoteName(s[s.count / 2]))/\(PitchMath.midiToNoteName(s.last!))"
                }
                let rawMedC = pDiff.isEmpty ? 0.0 : pDiff.sorted()[pDiff.count / 2]
                let dn = Double(max(1, pDiff.count))
                let lyr = p.lyric.isEmpty ? "(无词)" : String(p.lyric.prefix(14))
                lines.append(String(
                    format: "#%d [%.1f-%.1fs] sc=%.0f(P%.0f R%.0f B%.0f cov%.0f%% lag%+.0fms) | ref=%@ usr=%@ | rawMed=%+.0f¢ +12:%.0f%% -12:%.0f%% oth:%.0f%% | %@",
                    p.phraseIndex + 1, p.startTime, p.endTime, p.score, p.pitchScore, p.rhythmScore, p.stabilityScore,
                    p.coverage * 100.0, p.onsetOffsetMs, rng(pr), rng(pu), rawMedC,
                    Double(pOctP) * 100.0 / dn, Double(pOctM) * 100.0 / dn, Double(pOth) * 100.0 / dn, lyr
                ))
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - v2.4.2 局部片段 / 扒唱 A–B 段切片与独立打分（绝不因未唱完其余部分而扣完整度分）

    /// 将完整歌曲参考谱精确切片到 [startTime, endTime]（支持切进单句内部，保留真实时间戳与歌词）
    public static func sliceReference(
        reference: ReferenceAnalysis,
        startTime: Double,
        endTime: Double,
        label: String = "A-B"
    ) -> ReferenceAnalysis {
        let s = max(0.0, min(reference.duration, min(startTime, endTime)))
        let e = max(s + 0.5, min(reference.duration, max(startTime, endTime)))

        var slicedPhrases: [VocalPhrase] = []
        for ph in reference.phrases {
            let overlap = min(e, ph.endTime) - max(s, ph.startTime)
            let dur = max(0.2, ph.endTime - ph.startTime)
            guard overlap >= min(0.45, dur * 0.32) else { continue }

            // 若 A–B 仅框选了长乐句的一部分，则同步裁切该句边界与音符块，防止句外未选部分拉低完整度
            let needTrimStart = s > ph.startTime + 0.45
            let needTrimEnd = e < ph.endTime - 0.45
            if needTrimStart || needTrimEnd {
                let ns = max(ph.startTime, s)
                let ne = min(ph.endTime, e)
                let trimmedNotes = ph.notes.compactMap { n -> NoteBlock? in
                    let ov = min(ne + 0.08, n.endTime) - max(ns - 0.08, n.startTime)
                    guard ov >= 0.05 else { return nil }
                    return NoteBlock(
                        startTime: max(ns, n.startTime),
                        endTime: min(ne, n.endTime),
                        midiPitch: n.midiPitch,
                        confidence: n.confidence
                    )
                }
                if ne - ns >= 0.35 {
                    slicedPhrases.append(VocalPhrase(
                        index: ph.index,
                        startTime: ns,
                        endTime: ne,
                        lyric: ph.lyric,
                        notes: trimmedNotes
                    ))
                }
            } else {
                slicedPhrases.append(ph)
            }
        }

        if slicedPhrases.isEmpty {
            let insideNotes = reference.phrases.flatMap(\.notes).filter {
                min(e, $0.endTime) - max(s, $0.startTime) >= 0.05
            }
            slicedPhrases = [VocalPhrase(index: 0, startTime: s, endTime: e, lyric: "", notes: insideNotes)]
        }

        let segStart = min(s, slicedPhrases.first?.startTime ?? s)
        let segEnd = max(e, slicedPhrases.last?.endTime ?? e)
        let padStart = max(0.0, segStart - 0.35)
        let padEnd = min(reference.duration, segEnd + 0.35)
        let slicedFrames = reference.frames.filter { $0.time >= padStart && $0.time <= padEnd }

        func fmt(_ sec: Double) -> String {
            let v = max(0, Int(sec.rounded()))
            return String(format: "%02d:%02d", v / 60, v % 60)
        }
        let baseTitle = reference.title
        let titleOut = label.isEmpty ? baseTitle : "\(baseTitle) (\(label) \(fmt(s))–\(fmt(e)))"

        return ReferenceAnalysis(
            songId: reference.songId,
            title: titleOut,
            duration: min(reference.duration, segEnd + 0.4),
            sampleRate: reference.sampleRate,
            hopSeconds: reference.hopSeconds,
            estimatedBpm: reference.estimatedBpm,
            estimatedKey: reference.estimatedKey,
            separationMode: reference.separationMode,
            frames: slicedFrames,
            phrases: slicedPhrases,
            analysisVersion: reference.analysisVersion
        )
    }

    /// 独立评估 [startTime, endTime] 区间（扒唱 A–B 段 / 提前结束已唱段落）的六维唱功报告
    public static func evaluateSegmentPerformance(
        reference: ReferenceAnalysis,
        userFrames: [PitchFrame],
        startTime: Double,
        endTime: Double,
        label: String = "A-B",
        config: ScoringConfig = ScoringConfig(),
        userAudioOffsetSec: Double = 0.0,
        recordedPlaybackRate: Double = 1.0,
        recordingFilename: String? = nil
    ) -> (report: VocalReport, slicedReference: ReferenceAnalysis) {
        let slicedRef = sliceReference(reference: reference, startTime: startTime, endTime: endTime, label: label)
        let segStart = slicedRef.phrases.first?.startTime ?? startTime
        let segEnd = slicedRef.phrases.last?.endTime ?? endTime
        let filteredUser = userFrames.filter { $0.time >= segStart - 0.50 && $0.time <= segEnd + 0.50 }

        var rep = evaluatePerformance(
            reference: slicedRef,
            userFrames: filteredUser,
            config: config,
            recordingFilename: recordingFilename
        )
        rep.segmentStartTime = segStart
        rep.segmentEndTime = segEnd
        rep.userAudioOffsetSec = userAudioOffsetSec
        rep.recordedPlaybackRate = recordedPlaybackRate
        return (rep, slicedRef)
    }

    /// 检测正常跟唱提前结束时的实际已唱段落范围（判断用户是否只唱了部分乐句）
    public static func detectSungRange(
        reference: ReferenceAnalysis,
        userFrames: [PitchFrame]
    ) -> (startTime: Double, endTime: Double, firstPhraseNumber: Int, lastPhraseNumber: Int, sungPhraseCount: Int, totalPhraseCount: Int)? {
        let phrases = reference.phrases
        guard !phrases.isEmpty else { return nil }
        let voicedTimes = userFrames.compactMap { ($0.isVoiced && $0.midi > 0) ? $0.time : nil }
        guard voicedTimes.count >= 12 else { return nil }

        var activeIndices: [Int] = []
        for (idx, ph) in phrases.enumerated() {
            let phDur = max(0.3, ph.endTime - ph.startTime)
            let hitCount = voicedTimes.filter { $0 >= ph.startTime - 0.25 && $0 <= ph.endTime + 0.25 }.count
            // 至少覆盖该句 ~18% 或 >= 8 帧（80ms）视为已开口唱到该句
            if hitCount >= max(6, Int((phDur / 0.01) * 0.16)) {
                activeIndices.append(idx)
            }
        }
        guard let firstIdx = activeIndices.first, let lastIdx = activeIndices.last else { return nil }
        return (
            startTime: phrases[firstIdx].startTime,
            endTime: phrases[lastIdx].endTime,
            firstPhraseNumber: phrases[firstIdx].index + 1,
            lastPhraseNumber: phrases[lastIdx].index + 1,
            sungPhraseCount: activeIndices.count,
            totalPhraseCount: phrases.count
        )
    }
}
