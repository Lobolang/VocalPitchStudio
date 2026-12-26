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

        let usrAligned: (midi: [Double], rmsDb: [Double], voiced: [Bool])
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
            let dynRange = p95 - p10
            let dynScore = max(30.0, min(100.0, 50.0 + (dynRange / 16.0) * 50.0))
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

        let dims = DimensionScores(
            pitch: round1(pitchDim),
            rhythm: round1(rhythmDim),
            breathStability: round1(breathDim),
            expression: round1(expressionDim),
            techniques: round1(techniquesDim),
            completeness: completenessScore
        )

        var weightedTotal =
            0.35 * dims.pitch +
            0.20 * dims.rhythm +
            0.15 * dims.breathStability +
            0.10 * dims.expression +
            0.10 * dims.techniques +
            0.10 * dims.completeness

        if completenessRatio < 0.30 {
            weightedTotal = min(weightedTotal, completenessRatio * 180.0)
        }
        let totalScore = round1(max(0.0, min(100.0, weightedTotal)))
        let grade = scoreToGrade(totalScore)

        // 5. 声音画像标签与改进建议
        var tags: [String] = []
        if dims.pitch >= 92 { tags.append("行走的CD") }
        else if dims.pitch >= 82 { tags.append("音准稳健派") }
        if dims.rhythm >= 90 { tags.append("人体节拍器") }
        if vibratoCount >= 2 { tags.append("颤音大师") }
        if glissandoCount >= 2 { tags.append("丝滑转音") }
        if dims.breathStability >= 88 { tags.append("丹田稳如松") }
        if dims.expression >= 85 { tags.append("情感爆发力") }
        if octaveShift != 0 { tags.append("跨八度适配") }
        if tags.isEmpty { tags.append("潜力新声") }

        var advice: [String] = []
        let activePhrases = phraseEvals.filter { $0.coverage > 0.3 }
        let avgBias = activePhrases.isEmpty ? 0.0 : activePhrases.map(\.signedCentBias).reduce(0, +) / Double(activePhrases.count)
        let avgOnset = activePhrases.isEmpty ? 0.0 : activePhrases.map(\.onsetOffsetMs).reduce(0, +) / Double(activePhrases.count)

        if dims.pitch < 80 {
            if avgBias < -20 {
                advice.append("整体音高略偏低（约 \(Int(abs(avgBias))) 音分），建议发声位置靠前、抬高软腭。")
            } else if avgBias > 20 {
                advice.append("整体音高略偏高（约 \(Int(abs(avgBias))) 音分），高音区注意放松喉位避免挤卡。")
            } else {
                advice.append("部分乐句音准波动较大，建议开启 0.85x 慢速跟唱逐句校准音高条。")
            }
        }
        if dims.rhythm < 80 {
            if avgOnset < -70 {
                advice.append("进唱普遍偏快（抢拍），建议多听伴奏底鼓与重拍再开口。")
            } else if avgOnset > 70 {
                advice.append("进唱略有拖拍，可在换气点提前半拍做好气息准备。")
            }
        }
        if dims.breathStability < 78 {
            advice.append("长音尾段有轻微晃动或断气，建议用「练声仪」每天练习长音稳音。")
        }
        if advice.isEmpty {
            advice.append("整体唱功非常出色！可尝试关闭跨八度容错或升调 +1~2 半音挑战更高难度。")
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
            userRecordingFilename: recordingFilename
        )
    }

    // MARK: - Internal Helpers
    private static func sampleTrack(
        _ frames: [PitchFrame],
        at times: [Double]
    ) -> (midi: [Double], rmsDb: [Double], voiced: [Bool]) {
        let n = times.count
        guard !frames.isEmpty else {
            return ([Double](repeating: 0, count: n), [Double](repeating: -90, count: n), [Bool](repeating: false, count: n))
        }
        let sorted = frames.sorted { $0.time < $1.time }
        var outMidi = [Double](repeating: 0, count: n)
        var outDb = [Double](repeating: -90, count: n)
        var outVoiced = [Bool](repeating: false, count: n)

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
                if fr.isVoiced && fr.midi > 0 {
                    outVoiced[i] = true
                    outMidi[i] = fr.midi
                }
            }
        }
        return (outMidi, outDb, outVoiced)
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
