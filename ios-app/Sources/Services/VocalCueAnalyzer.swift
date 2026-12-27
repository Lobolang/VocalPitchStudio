import Foundation

/// 原唱音符强弱分级（基于 AI 干声逐帧 RMS 相对本曲中位数计算）
public enum VocalDynamicLevel: String, Sendable, Hashable {
    case soft
    case mid
    case strong
}

/// 原唱音符滑音 / 转音类型
public enum VocalSlideKind: String, Sendable, Hashable {
    case none
    case up
    case down
    case run
}

/// 单个换气点（气口）
public struct BreathCue: Identifiable, Sendable, Hashable {
    public var id: Double { time }
    public var time: Double
    public var gapDuration: Double
    public var isDeepBreath: Bool

    public var shortLabel: String {
        isDeepBreath ? "深吸" : "气口"
    }
}

/// 单个原唱音符的唱法提示
public struct NoteVocalCue: Sendable, Hashable {
    public var dynamicLevel: VocalDynamicLevel
    public var isFalsetto: Bool
    public var hasVibrato: Bool
    public var slideKind: VocalSlideKind
    public var isPeakNote: Bool
    public var isLongSoft: Bool

    public init(
        dynamicLevel: VocalDynamicLevel,
        isFalsetto: Bool,
        hasVibrato: Bool,
        slideKind: VocalSlideKind,
        isPeakNote: Bool,
        isLongSoft: Bool = false
    ) {
        self.dynamicLevel = dynamicLevel
        self.isFalsetto = isFalsetto
        self.hasVibrato = hasVibrato
        self.slideKind = slideKind
        self.isPeakNote = isPeakNote
        self.isLongSoft = isLongSoft
    }

    /// 返回最核心的单个微标（避免画面杂乱重叠）
    public var primaryBadge: String? {
        if isFalsetto { return "☁️ 假声" }
        if isPeakNote { return "🔺 顶音" }
        if hasVibrato { return "〰️ 颤音" }
        switch slideKind {
        case .run: return "⚡ 转音"
        case .up: return "↗️ 滑音"
        case .down: return "↘️ 滑落"
        case .none: break
        }
        if dynamicLevel == .strong { return "🔥 强推" }
        if dynamicLevel == .soft && isLongSoft { return "💧 柔唱" }
        return nil
    }
}

/// 歌词行内词级唱法分段（用于居中歌词行直接标出具体哪个词是假声/强推/柔唱/气口）
public enum LyricSegmentCue: Sendable, Hashable {
    case normal
    case falsetto
    case strong
    case soft
    case breath
}

public struct StyledLyricSegment: Sendable, Hashable {
    public let text: String
    public let cue: LyricSegmentCue

    public init(text: String, cue: LyricSegmentCue) {
        self.text = text
        self.cue = cue
    }
}

/// 一首歌的完整原唱唱法标注表（纯端侧离线即时计算，零额外模型、兼容所有历史已导入歌曲）
public struct VocalCueSheet: Sendable {
    public var breathPoints: [BreathCue]
    public var noteCues: [String: NoteVocalCue]
    /// 固定 10Hz（每 0.1s 一个点）的归一化原唱强弱包络 (0.0 ... 1.0)
    public var envelopeStepSec: Double
    public var envelope: [Float]
    public var peakMidi: Double

    public static let empty = VocalCueSheet(
        breathPoints: [],
        noteCues: [:],
        envelopeStepSec: 0.1,
        envelope: [],
        peakMidi: 0
    )

    public func envelopeValue(at time: Double) -> Float {
        guard !envelope.isEmpty, envelopeStepSec > 0 else { return 0 }
        let idx = Int((time / envelopeStepSec).rounded())
        guard idx >= 0 && idx < envelope.count else { return 0 }
        return envelope[idx]
    }
}

/// 从现有 `Kim_Vocal_2` AI 分离干声提取的 `ReferenceAnalysis` 自动计算：
/// 1. 换气点（气口）
/// 2. 强弱动态分级 & 10Hz 底部强弱波浪带
/// 3. 高音假声 / 轻混提示
/// 4. 颤音、上下滑音、快速转音、整曲顶音标注
public enum VocalCueAnalyzer {
    public static func analyze(reference: ReferenceAnalysis?) -> VocalCueSheet {
        guard let ref = reference, !ref.frames.isEmpty else { return .empty }
        let frames = ref.frames
        let allNotes = ref.phrases.flatMap(\.notes).sorted { $0.startTime < $1.startTime }
        guard !allNotes.isEmpty else { return .empty }

        let voicedFrames = frames.filter { $0.isVoiced && $0.midi > 0 }
        guard !voicedFrames.isEmpty else { return .empty }

        // 1. 统计全曲响度分布、音域分布与谐波明亮度分布（过滤偶发倍频离群音符）
        let sortedRms = voicedFrames.map(\.rmsDb).sorted()
        let medianRms = percentile(sortedRms, 0.50)
        let strongRms = percentile(sortedRms, 0.82)
        let softRms = percentile(sortedRms, 0.25)

        let rawMidis = allNotes.map(\.midiPitch).sorted()
        let songMedianMidi = percentile(rawMidis, 0.50)
        let cleanMidis = rawMidis.filter { $0 <= songMedianMidi + 17.0 }
        let effectiveMidis = cleanMidis.count >= 3 ? cleanMidis : rawMidis
        // 假声/轻混必须处于本曲真正的高音区（≥ E4 且位于全曲前 22% 音高）且显著轻于胸声中位与强推
        let highPitchThreshold = max(64.0, percentile(effectiveMidis, 0.78))
        let peakMidi = percentile(effectiveMidis, 0.96)
        let rmsSpread = max(4.0, strongRms - softRms)
        let falsettoRmsCeiling = min(medianRms - 1.8, strongRms - max(4.2, rmsSpread * 0.55))

        let claritySamples = voicedFrames.compactMap { $0.articulationClarity > 0.01 ? $0.articulationClarity : nil }.sorted()
        let hasSpectralClarity = claritySamples.count >= 15
        let medianClarity = hasSpectralClarity ? percentile(claritySamples, 0.50) : 0.0

        // 2. 构建 10Hz 底部原唱强弱包络（直接映射 -54dB ... strongRms+4dB 到 0...1）
        let stepSec = 0.1
        let dur = max(ref.duration, frames.last?.time ?? 0)
        let binCount = max(1, Int(ceil(dur / stepSec)) + 1)
        var binMaxDb = [Double](repeating: -90.0, count: binCount)
        for fr in frames {
            guard fr.isVoiced else { continue }
            let idx = Int(fr.time / stepSec)
            if idx >= 0 && idx < binCount {
                if fr.rmsDb > binMaxDb[idx] { binMaxDb[idx] = fr.rmsDb }
            }
        }
        let dbFloor = max(-56.0, softRms - 14.0)
        let dbCeil = max(dbFloor + 12.0, strongRms + 3.5)
        var envelope = [Float](repeating: 0, count: binCount)
        for i in 0..<binCount {
            let db = binMaxDb[i]
            if db <= dbFloor {
                envelope[i] = 0.04
            } else {
                let norm = (db - dbFloor) / (dbCeil - dbFloor)
                envelope[i] = Float(max(0.06, min(1.0, norm)))
            }
        }

        // 3. 检测换气点（气口）：相邻音符块之间 0.18s...1.45s 的真实静音/换气间隙
        var breaths: [BreathCue] = []
        // 首句进唱前 0.22s 给一个进唱气口提示
        if let firstNote = allNotes.first, firstNote.startTime >= 0.35 {
            breaths.append(BreathCue(time: firstNote.startTime - 0.22, gapDuration: 0.6, isDeepBreath: true))
        }
        for i in 1..<allNotes.count {
            let prev = allNotes[i - 1]
            let next = allNotes[i]
            let gap = next.startTime - prev.endTime
            guard gap >= 0.18 && gap <= 1.45 else { continue }
            // 确认间隙中段确实是非发声或能量显著跌落
            let midT = (prev.endTime + next.startTime) * 0.5
            let gapFrames = sliceFrames(frames, from: prev.endTime + 0.03, to: next.startTime - 0.03)
            let voicedCount = gapFrames.filter(\.isVoiced).count
            let mostlySilent = gapFrames.isEmpty || Double(voicedCount) / Double(gapFrames.count) <= 0.35
            if mostlySilent {
                // 避免 0.9s 内重复密集群集气口
                if let lastB = breaths.last, (midT - lastB.time) < 0.85 { continue }
                let markT = max(prev.endTime + 0.08, next.startTime - min(0.24, gap * 0.45))
                breaths.append(BreathCue(time: markT, gapDuration: gap, isDeepBreath: gap >= 0.55))
            }
        }

        // 4. 检测快速转音簇（相邻间隔 <= 0.12s，连续 >= 3 个短音 <= 0.28s 且音高起伏）
        var runNoteIds = Set<String>()
        var runCluster: [NoteBlock] = []
        func flushRunCluster() {
            if runCluster.count >= 3 {
                var pitchChanges = 0
                for k in 1..<runCluster.count {
                    if abs(runCluster[k].midiPitch - runCluster[k - 1].midiPitch) >= 0.8 {
                        pitchChanges += 1
                    }
                }
                if pitchChanges >= 2 {
                    // 标记转音簇首音代表即可，避免每个短音都叠字
                    runNoteIds.insert(runCluster[0].id)
                }
            }
            runCluster.removeAll(keepingCapacity: true)
        }
        for note in allNotes {
            let durN = note.endTime - note.startTime
            if durN <= 0.30 {
                if let last = runCluster.last, (note.startTime - last.endTime) <= 0.12 {
                    runCluster.append(note)
                } else {
                    flushRunCluster()
                    runCluster.append(note)
                }
            } else {
                flushRunCluster()
            }
        }
        flushRunCluster()

        // 5. 逐音符计算强弱、假声、颤音、滑音、顶音
        var noteCues: [String: NoteVocalCue] = [:]
        noteCues.reserveCapacity(allNotes.count)
        var peakTaggedCount = 0

        for note in allNotes {
            let seg = sliceFrames(frames, from: note.startTime, to: note.endTime).filter { $0.isVoiced && $0.midi > 0 }
            let noteRms: Double = {
                guard !seg.isEmpty else { return medianRms }
                let s = seg.map(\.rmsDb).sorted()
                return s[s.count / 2]
            }()

            let dyn: VocalDynamicLevel
            if noteRms >= max(medianRms + 2.0, strongRms - 0.8) {
                dyn = .strong
            } else if noteRms <= min(medianRms - 2.4, softRms + 0.8) {
                dyn = .soft
            } else {
                dyn = .mid
            }

            let noteDur = note.endTime - note.startTime
            let noteClarity: Double = {
                guard hasSpectralClarity, !seg.isEmpty else { return 0.0 }
                let cs = seg.compactMap { $0.articulationClarity > 0.01 ? $0.articulationClarity : nil }.sorted()
                return cs.isEmpty ? medianClarity : cs[cs.count / 2]
            }()
            // 结合高音区 + 轻声压 + 频谱泛音收敛（假声/气声高频金属泛音显著低于真声强混），避免把正常中强混声误标为假声！
            let spectralSupportsFalsetto = !hasSpectralClarity
                || noteClarity <= medianClarity * 0.98
                || noteRms <= softRms + 0.5
            let isFalsetto = noteDur >= 0.14
                && note.midiPitch >= highPitchThreshold
                && note.midiPitch <= songMedianMidi + 17.0
                && noteRms <= falsettoRmsCeiling
                && spectralSupportsFalsetto

            let hasVibrato = detectVibrato(in: seg, duration: noteDur)

            let slideKind: VocalSlideKind
            if runNoteIds.contains(note.id) {
                slideKind = .run
            } else {
                slideKind = detectSlide(in: seg, centerMidi: note.midiPitch)
            }

            var isPeak = false
            if peakMidi > 0 && note.midiPitch >= peakMidi - 0.45 && note.midiPitch <= peakMidi + 1.5 && noteDur >= 0.18 && peakTaggedCount < 4 {
                isPeak = true
                peakTaggedCount += 1
            }

            noteCues[note.id] = NoteVocalCue(
                dynamicLevel: dyn,
                isFalsetto: isFalsetto,
                hasVibrato: hasVibrato,
                slideKind: slideKind,
                isPeakNote: isPeak,
                isLongSoft: (note.endTime - note.startTime) >= 0.22
            )
        }

        return VocalCueSheet(
            breathPoints: breaths,
            noteCues: noteCues,
            envelopeStepSec: stepSec,
            envelope: envelope,
            peakMidi: peakMidi
        )
    }

    private static func detectVibrato(in seg: [PitchFrame], duration: Double) -> Bool {
        guard duration >= 0.42, seg.count >= 16 else { return false }
        // 取中后段（跳过前 20% 起音）检测周期性波动
        let startIdx = seg.count / 5
        let sub = Array(seg[startIdx...])
        guard sub.count >= 12 else { return false }
        let meanMidi = sub.reduce(0.0) { $0 + $1.midi } / Double(sub.count)
        let devCents = sub.map { ($0.midi - meanMidi) * 100.0 }
        let maxAbs = devCents.map { abs($0) }.max() ?? 0
        guard maxAbs >= 18.0 && maxAbs <= 145.0 else { return false }

        // 统计穿过 0 线的次数来估算颤音频率
        var zeroCrossings = 0
        var lastSign = 0
        for c in devCents {
            if abs(c) < 8.0 { continue }
            let sign = c > 0 ? 1 : -1
            if lastSign != 0 && sign != lastSign {
                zeroCrossings += 1
            }
            lastSign = sign
        }
        let span = max(0.2, (sub.last?.time ?? 0) - (sub.first?.time ?? 0))
        let estHz = Double(zeroCrossings) / (2.0 * span)
        return zeroCrossings >= 4 && estHz >= 4.0 && estHz <= 8.2
    }

    private static func detectSlide(in seg: [PitchFrame], centerMidi: Double) -> VocalSlideKind {
        guard seg.count >= 6 else { return .none }
        let headCount = min(4, seg.count / 3)
        if headCount >= 2 {
            let startM = seg[0].midi
            let settledM = seg[headCount].midi
            if (settledM - startM) >= 1.25 && abs(settledM - centerMidi) <= 1.0 {
                return .up
            }
        }
        let tailStart = max(0, seg.count - 4)
        let preTailM = seg[tailStart].midi
        let endM = seg[seg.count - 1].midi
        if (preTailM - endM) >= 1.35 && abs(preTailM - centerMidi) <= 1.0 {
            return .down
        }
        return .none
    }

    private static func sliceFrames(_ frames: [PitchFrame], from startT: Double, to endT: Double) -> [PitchFrame] {
        guard !frames.isEmpty, endT >= startT else { return [] }
        var lo = 0, hi = frames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].time < startT { lo = mid + 1 } else { hi = mid }
        }
        let s = lo
        lo = s; hi = frames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].time <= endT { lo = mid + 1 } else { hi = mid }
        }
        guard s < hi else { return [] }
        return Array(frames[s..<hi])
    }

    /// 将该句歌词时间窗口内的 假声/强推/柔唱音符与句中气口 按时间比例精确映射到具体字词上
    public static func buildStyledLyricSegments(
        text: String,
        lineStart: Double,
        lineEnd: Double,
        notes: [NoteBlock],
        cueSheet: VocalCueSheet
    ) -> [StyledLyricSegment] {
        let chars = Array(text)
        let n = chars.count
        guard n > 0 else { return [] }
        let lineNotes = notes.filter { $0.endTime > lineStart - 0.20 && $0.startTime < lineEnd }
        // 若该句后接长达十几秒的间奏，用实际音符起止区间收紧映射窗口，确保假声/强推/气口精准落在对应字词上！
        let maxReasonableDur = max(3.5, Double(n) * 0.65 + 2.2)
        let effStart: Double
        let effEnd: Double
        if let firstN = lineNotes.first, let lastN = lineNotes.last {
            effStart = min(lineStart, firstN.startTime)
            effEnd = min(lineEnd, max(firstN.endTime + 0.25, lastN.endTime))
        } else {
            effStart = lineStart
            effEnd = min(lineEnd, lineStart + maxReasonableDur)
        }
        let span = max(0.35, effEnd - effStart)

        var charCues = [LyricSegmentCue](repeating: .normal, count: n)
        for note in lineNotes {
            guard let cue = cueSheet.noteCues[note.id] else { continue }
            let mapped: LyricSegmentCue
            if cue.isFalsetto {
                mapped = .falsetto
            } else if cue.dynamicLevel == .strong {
                mapped = .strong
            } else if cue.dynamicLevel == .soft && cue.isLongSoft {
                mapped = .soft
            } else {
                continue
            }
            let f0 = max(0.0, min(1.0, (note.startTime - effStart) / span))
            let f1 = max(f0, min(1.0, (note.endTime - effStart) / span))
            let i0 = max(0, min(n - 1, Int(floor(f0 * Double(n)))))
            let i1 = max(i0, min(n - 1, Int(ceil(f1 * Double(n))) - 1))
            for idx in i0...i1 {
                // 优先级：假声 > 强推 > 柔唱
                if mapped == .falsetto || (mapped == .strong && charCues[idx] != .falsetto) || (mapped == .soft && charCues[idx] == .normal) {
                    charCues[idx] = mapped
                }
            }
        }

        // 查找句中换气点（排除句首和句尾），优先吸附到附近空格处
        var breathInsertIndices = Set<Int>()
        for b in cueSheet.breathPoints {
            guard b.time > effStart + 0.35 && b.time < effEnd - 0.35 else { continue }
            let frac = (b.time - effStart) / span
            var idx = max(1, min(n - 1, Int((frac * Double(n)).rounded())))
            for offset in [-1, 0, 1, -2, 2] {
                let c = idx + offset
                if c > 0 && c < n && (chars[c] == " " || chars[c] == "，" || chars[c] == ",") {
                    idx = c
                    break
                }
            }
            breathInsertIndices.insert(idx)
        }

        var segments: [StyledLyricSegment] = []
        var curText = ""
        var curCue = charCues[0]
        for i in 0..<n {
            if breathInsertIndices.contains(i) {
                if !curText.isEmpty {
                    segments.append(StyledLyricSegment(text: curText, cue: curCue))
                    curText = ""
                }
                segments.append(StyledLyricSegment(text: " 💨 ", cue: .breath))
                if chars[i] == " " { continue }
                curCue = charCues[i]
            }
            if charCues[i] != curCue && !curText.isEmpty {
                segments.append(StyledLyricSegment(text: curText, cue: curCue))
                curText = ""
                curCue = charCues[i]
            }
            curText.append(chars[i])
        }
        if !curText.isEmpty {
            segments.append(StyledLyricSegment(text: curText, cue: curCue))
        }
        return segments
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = max(0, min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }
}
