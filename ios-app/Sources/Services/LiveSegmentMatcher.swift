import Foundation
#if canImport(Speech)
import Speech
#endif

/// Live 片段与曲库原曲的候选匹配段落
public struct LiveSegmentCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    public let startPhraseIdx: Int      // reference.phrases 数组下标
    public let endPhraseIdx: Int        // reference.phrases 数组下标（含）
    public let offsetSec: Double        // clipTime + offsetSec ≈ songTime
    public let keyShiftSemitones: Int   // 检出的相对移调（0 / ±12 / ±1..6）
    public let melodyScore: Double      // 0..100
    public let lyricScore: Double       // 0..100
    public let combinedScore: Double    // 0..100
    public let startTime: Double
    public let endTime: Double
    public let previewLyric: String
    public let matchReason: String

    public init(
        id: String,
        startPhraseIdx: Int,
        endPhraseIdx: Int,
        offsetSec: Double,
        keyShiftSemitones: Int,
        melodyScore: Double,
        lyricScore: Double,
        combinedScore: Double,
        startTime: Double,
        endTime: Double,
        previewLyric: String,
        matchReason: String
    ) {
        self.id = id
        self.startPhraseIdx = startPhraseIdx
        self.endPhraseIdx = endPhraseIdx
        self.offsetSec = offsetSec
        self.keyShiftSemitones = keyShiftSemitones
        self.melodyScore = melodyScore
        self.lyricScore = lyricScore
        self.combinedScore = combinedScore
        self.startTime = startTime
        self.endTime = endTime
        self.previewLyric = previewLyric
        self.matchReason = matchReason
    }
}

/// 片段自动匹配总结果
public struct LiveSegmentMatchResult: Sendable {
    public let recognizedLyrics: String?
    public let candidates: [LiveSegmentCandidate]
    public let isPartialClip: Bool
    public let clipActiveDuration: Double

    public init(
        recognizedLyrics: String?,
        candidates: [LiveSegmentCandidate],
        isPartialClip: Bool,
        clipActiveDuration: Double
    ) {
        self.recognizedLyrics = recognizedLyrics
        self.candidates = candidates
        self.isPartialClip = isPartialClip
        self.clipActiveDuration = clipActiveDuration
    }
}

/// 片段打分最终输出（含音频回放时间偏移，确保「听我的 / 听原唱 / 我+原唱」毫秒级对齐）
public struct LiveSegmentEvaluationOutput: Sendable {
    public let report: VocalReport
    public let reference: ReferenceAnalysis
    public let userAudioOffsetSec: Double
}

/// Live 视频 / 任意片段「歌词 + 旋律双重定位」与片段打分引擎（纯端侧离线运行）
public enum LiveSegmentMatcher {
    private static let gridDt: Double = 0.05 // 20Hz 旋律粗网格

    // MARK: - 1. 全自动匹配入口（iOS 端侧语音识词 + 旋律轮廓滑窗双路融合）

    public static func matchClipToSong(
        clipAnalysis: ReferenceAnalysis,
        clipVocalsURL: URL?,
        songReference: ReferenceAnalysis,
        enableSpeechRecognition: Bool = true
    ) async -> LiveSegmentMatchResult {
        let hasLyrics = songReference.phrases.contains { !normalizeLyricText($0.lyric).isEmpty }
        var recognized: String? = nil

        if enableSpeechRecognition && hasLyrics, let vocURL = clipVocalsURL, FileManager.default.fileExists(atPath: vocURL.path) {
            let preferEnglish = isSongMostlyEnglish(songReference)
            recognized = await recognizeLyricsOnDevice(vocalsURL: vocURL, preferEnglish: preferEnglish)
        }

        return matchClipSync(
            clipAnalysis: clipAnalysis,
            songReference: songReference,
            recognizedLyrics: recognized
        )
    }

    /// 纯同步核心匹配（便于单元测试与零异步调用）
    public static func matchClipSync(
        clipAnalysis: ReferenceAnalysis,
        songReference: ReferenceAnalysis,
        recognizedLyrics: String? = nil
    ) -> LiveSegmentMatchResult {
        let phrases = songReference.phrases
        let clipGrid = buildGrid(frames: clipAnalysis.frames, duration: max(clipAnalysis.duration, 0.5))
        let songGrid = buildGrid(frames: songReference.frames, duration: max(songReference.duration, 0.5))

        guard let activeRange = activeVoicedRange(in: clipGrid) else {
            let fallbackEnd = max(0, phrases.count - 1)
            let cand = makeCandidate(
                phrases: phrases,
                startIdx: 0,
                endIdx: fallbackEnd,
                offsetSec: 0,
                keyShift: 0,
                melodyScore: 0,
                lyricScore: 0,
                recognizedLyrics: recognizedLyrics,
                useLyricFusion: false,
                songDur: songReference.duration
            )
            return LiveSegmentMatchResult(
                recognizedLyrics: recognizedLyrics,
                candidates: phrases.isEmpty ? [] : [cand],
                isPartialClip: clipAnalysis.duration < songReference.duration * 0.80,
                clipActiveDuration: clipAnalysis.duration
            )
        }

        let clipActiveStart = Double(activeRange.lowerBound) * gridDt
        let clipActiveEnd = Double(activeRange.upperBound + 1) * gridDt
        let clipActiveDur = max(0.5, clipActiveEnd - clipActiveStart)
        let isPartial = clipAnalysis.duration < songReference.duration * 0.82 && phrases.count >= 3

        // Step A: 全曲旋律滑窗搜索 Top 5 候选峰（兼容原调、±12 八度、以及 ±6 半音升降调）
        var rawPeaks = searchMelodyPeaks(
            clipGrid: clipGrid,
            clipRange: activeRange,
            songGrid: songGrid,
            minOffsetSec: -min(2.0, clipActiveStart),
            maxOffsetSec: max(0.0, songReference.duration - clipActiveStart - max(1.0, clipActiveDur * 0.35)),
            maxPeaks: 5
        )

        // Step B: 若识别到歌词（且原曲有歌词），额外做全曲歌词滑窗检索，补全旋律差异大的候选段
        let normRec = normalizeLyricText(recognizedLyrics ?? "")
        if normRec.count >= 3 && phrases.contains(where: { !normalizeLyricText($0.lyric).isEmpty }) {
            let lyricWindows = searchLyricPhraseWindows(
                query: normRec,
                phrases: phrases,
                targetDuration: clipActiveDur,
                maxResults: 3
            )
            for lw in lyricWindows where lw.score >= 28.0 {
                let expectedOffset = phrases[lw.startIdx].startTime - clipActiveStart
                let localPeaks = searchMelodyPeaks(
                    clipGrid: clipGrid,
                    clipRange: activeRange,
                    songGrid: songGrid,
                    minOffsetSec: max(-clipActiveStart, expectedOffset - 5.0),
                    maxOffsetSec: min(songReference.duration, expectedOffset + 5.0),
                    maxPeaks: 1
                )
                if let bestLocal = localPeaks.first {
                    let alreadyNear = rawPeaks.contains { abs($0.offsetSec - bestLocal.offsetSec) < 4.5 }
                    if !alreadyNear {
                        rawPeaks.append(bestLocal)
                    }
                } else {
                    rawPeaks.append((offsetSec: expectedOffset, keyShift: 0, melodyScore: 25.0))
                }
            }
        }

        // Step C: 20ms 精对齐 + 映射到精确乐句范围 + 统一尺度的歌词/旋律融合计分
        struct RawCand {
            let sIdx: Int
            let eIdx: Int
            let offsetSec: Double
            let keyShift: Int
            let melodyScore: Double
            let lyricScore: Double
        }
        var rawCands: [RawCand] = []
        for peak in rawPeaks {
            let (fineOffset, fineKeyShift, fineMelody) = refineOffsetFine(
                clipFrames: clipAnalysis.frames,
                songFrames: songReference.frames,
                coarseOffset: peak.offsetSec,
                coarseKeyShift: peak.keyShift,
                fallbackScore: peak.melodyScore
            )
            let winStart = clipActiveStart + fineOffset
            let winEnd = clipActiveEnd + fineOffset
            let (pStart, pEnd) = mapWindowToPhraseIndices(phrases: phrases, startTime: winStart, endTime: winEnd)
            let sIdx = phrases.isEmpty ? 0 : max(0, min(phrases.count - 1, pStart))
            let eIdx = phrases.isEmpty ? 0 : max(sIdx, min(phrases.count - 1, pEnd))
            let lyricSc: Double
            if !normRec.isEmpty && !phrases.isEmpty {
                let rangeLyric = phrases[sIdx...eIdx].map(\.lyric).joined()
                lyricSc = computeLyricSimilarity(query: normRec, target: rangeLyric)
            } else {
                lyricSc = 0.0
            }
            if !rawCands.contains(where: { $0.sIdx == sIdx && $0.eIdx == eIdx && abs($0.offsetSec - fineOffset) < 3.0 }) {
                rawCands.append(RawCand(sIdx: sIdx, eIdx: eIdx, offsetSec: fineOffset, keyShift: fineKeyShift, melodyScore: fineMelody, lyricScore: lyricSc))
            }
        }

        // 若识别到有效歌词（至少有一个候选段落歌词匹配度 >= 25），所有候选统一按「55% 旋律 + 45% 歌词」排序，
        // 彻底拉开旋律完全相同但歌词不同的重复段（主歌一 vs 主歌二、副歌一 vs 副歌二）！
        let hasUsableLyricMatch = !normRec.isEmpty && rawCands.contains { $0.lyricScore >= 25.0 }
        var candidates: [LiveSegmentCandidate] = rawCands.map { rc in
            makeCandidate(
                phrases: phrases,
                startIdx: rc.sIdx,
                endIdx: rc.eIdx,
                offsetSec: rc.offsetSec,
                keyShift: rc.keyShift,
                melodyScore: rc.melodyScore,
                lyricScore: rc.lyricScore,
                recognizedLyrics: normRec.isEmpty ? nil : normRec,
                useLyricFusion: hasUsableLyricMatch,
                songDur: songReference.duration
            )
        }

        candidates.sort {
            if abs($0.combinedScore - $1.combinedScore) > 0.05 {
                return $0.combinedScore > $1.combinedScore
            }
            return $0.lyricScore > $1.lyricScore
        }
        if candidates.isEmpty && !phrases.isEmpty {
            let (_, pEnd) = mapWindowToPhraseIndices(phrases: phrases, startTime: 0, endTime: clipAnalysis.duration)
            candidates = [makeCandidate(
                phrases: phrases,
                startIdx: 0,
                endIdx: pEnd,
                offsetSec: 0,
                keyShift: 0,
                melodyScore: 0,
                lyricScore: 0,
                recognizedLyrics: nil,
                useLyricFusion: false,
                songDur: songReference.duration
            )]
        }

        return LiveSegmentMatchResult(
            recognizedLyrics: recognizedLyrics,
            candidates: Array(candidates.prefix(5)),
            isPartialClip: isPartial,
            clipActiveDuration: clipActiveDur
        )
    }

    /// 当用户在歌词列表手动搜索/点选起始与结束乐句时，以该段落为锚点做局部精准时间对齐
    public static func alignClipToPhraseRange(
        clipAnalysis: ReferenceAnalysis,
        songReference: ReferenceAnalysis,
        startPhraseIdx: Int,
        endPhraseIdx: Int
    ) -> LiveSegmentCandidate {
        let phrases = songReference.phrases
        guard !phrases.isEmpty else {
            return LiveSegmentCandidate(
                id: "manual_0_0",
                startPhraseIdx: 0,
                endPhraseIdx: 0,
                offsetSec: 0,
                keyShiftSemitones: 0,
                melodyScore: 0,
                lyricScore: 0,
                combinedScore: 0,
                startTime: 0,
                endTime: songReference.duration,
                previewLyric: "",
                matchReason: "手动指定段落"
            )
        }
        let sIdx = max(0, min(phrases.count - 1, startPhraseIdx))
        let eIdx = max(sIdx, min(phrases.count - 1, endPhraseIdx))

        let clipGrid = buildGrid(frames: clipAnalysis.frames, duration: max(clipAnalysis.duration, 0.5))
        let songGrid = buildGrid(frames: songReference.frames, duration: max(songReference.duration, 0.5))
        let activeRange = activeVoicedRange(in: clipGrid)
        let clipActiveStart = activeRange.map { Double($0.lowerBound) * gridDt } ?? 0.0
        let anchorOffset = phrases[sIdx].startTime - clipActiveStart

        var bestOffset = anchorOffset
        var bestKey = 0
        var bestMelody = 0.0
        if let activeRange {
            let localPeaks = searchMelodyPeaks(
                clipGrid: clipGrid,
                clipRange: activeRange,
                songGrid: songGrid,
                minOffsetSec: anchorOffset - 3.5,
                maxOffsetSec: anchorOffset + 3.5,
                maxPeaks: 1
            )
            if let top = localPeaks.first {
                let refined = refineOffsetFine(
                    clipFrames: clipAnalysis.frames,
                    songFrames: songReference.frames,
                    coarseOffset: top.offsetSec,
                    coarseKeyShift: top.keyShift,
                    fallbackScore: top.melodyScore
                )
                bestOffset = refined.0
                bestKey = refined.1
                bestMelody = refined.2
            }
        }

        let preview = buildPreviewLyric(phrases: phrases, startIdx: sIdx, endIdx: eIdx)
        return LiveSegmentCandidate(
            id: "manual_\(sIdx)_\(eIdx)_\(Int((bestOffset * 10).rounded()))",
            startPhraseIdx: sIdx,
            endPhraseIdx: eIdx,
            offsetSec: bestOffset,
            keyShiftSemitones: bestKey,
            melodyScore: bestMelody,
            lyricScore: 0,
            combinedScore: bestMelody,
            startTime: phrases[sIdx].startTime,
            endTime: phrases[eIdx].endTime,
            previewLyric: preview,
            matchReason: "已按所选歌词段落精对齐"
        )
    }

    /// 用户手动输入歌词关键字，实时按相似度搜索原曲对应起始乐句下标列表
    public static func searchPhrasesByKeyword(
        query: String,
        phrases: [VocalPhrase]
    ) -> [(phraseIdx: Int, score: Double)] {
        let normQ = normalizeLyricText(query)
        guard !normQ.isEmpty else { return [] }
        var hits: [(Int, Double)] = []
        for (idx, p) in phrases.enumerated() {
            let normL = normalizeLyricText(p.lyric)
            guard !normL.isEmpty else { continue }
            // 同时支持单句与相邻两句拼接匹配（解决用户跨句输入歌词）
            var sim = computeLyricSimilarity(query: normQ, target: normL)
            if idx + 1 < phrases.count {
                let twoLine = normL + normalizeLyricText(phrases[idx + 1].lyric)
                sim = max(sim, computeLyricSimilarity(query: normQ, target: twoLine) * 0.96)
            }
            if normL.contains(normQ) {
                sim = max(sim, 95.0)
            }
            if sim >= 22.0 {
                hits.append((idx, sim))
            }
        }
        hits.sort { $0.1 > $1.1 }
        return Array(hits.prefix(8))
    }

    /// 根据起始乐句与片段时长自动推算结束乐句下标
    public static func estimateEndPhraseIdx(
        phrases: [VocalPhrase],
        startPhraseIdx: Int,
        clipActiveDuration: Double
    ) -> Int {
        guard !phrases.isEmpty else { return 0 }
        let sIdx = max(0, min(phrases.count - 1, startPhraseIdx))
        let targetEnd = phrases[sIdx].startTime + max(2.0, clipActiveDuration) + 1.2
        var bestEnd = sIdx
        for idx in sIdx..<phrases.count {
            if phrases[idx].startTime <= targetEnd {
                bestEnd = idx
            } else {
                break
            }
        }
        return bestEnd
    }

    // MARK: - 2. 片段切片与六维打分（不扣未唱完分 + 原曲时间轴毫秒对齐）

    public static func evaluateSegment(
        clipAnalysis: ReferenceAnalysis,
        songReference: ReferenceAnalysis,
        candidate: LiveSegmentCandidate?,
        segmentOnlyMode: Bool,
        applyDetectedKeyShift: Bool = false
    ) -> LiveSegmentEvaluationOutput {
        let phrases = songReference.phrases
        let offsetSec = candidate?.offsetSec ?? 0.0
        let transpose: Double = {
            guard applyDetectedKeyShift, let ks = candidate?.keyShiftSemitones else { return 0.0 }
            // ±12 八度由 allowOctaveShift 原生处理，这里仅应用非八度移调（如 -2 Key）
            if ks == 0 || abs(ks) == 12 { return 0.0 }
            return Double(ks)
        }()

        // 将片段用户音高帧平移到原曲时间轴坐标
        let shiftedUserFrames: [PitchFrame] = clipAnalysis.frames.compactMap { fr in
            let nt = fr.time + offsetSec
            guard nt >= 0 else { return nil }
            return PitchFrame(
                time: nt,
                frequency: fr.frequency,
                midi: fr.midi,
                confidence: fr.confidence,
                rmsDb: fr.rmsDb,
                isVoiced: fr.isVoiced,
                articulationClarity: fr.articulationClarity
            )
        }

        let targetRef: ReferenceAnalysis
        if segmentOnlyMode, let cand = candidate, !phrases.isEmpty {
            let sIdx = max(0, min(phrases.count - 1, cand.startPhraseIdx))
            let eIdx = max(sIdx, min(phrases.count - 1, cand.endPhraseIdx))
            let selectedPhrases = Array(phrases[sIdx...eIdx])
            let segStart = selectedPhrases.first!.startTime
            let segEnd = selectedPhrases.last!.endTime
            let padStart = max(0.0, segStart - 1.0)
            let padEnd = min(songReference.duration, segEnd + 0.8)
            let slicedFrames = songReference.frames.filter { $0.time >= padStart && $0.time <= padEnd }
            let rangeTag = "\(AIVocalCoachService.formatClock(segStart))–\(AIVocalCoachService.formatClock(segEnd))"

            targetRef = ReferenceAnalysis(
                songId: songReference.songId,
                title: "\(songReference.title) (片段 \(rangeTag))",
                duration: max(padEnd, segEnd + 0.4),
                sampleRate: songReference.sampleRate,
                hopSeconds: songReference.hopSeconds,
                estimatedBpm: songReference.estimatedBpm,
                estimatedKey: songReference.estimatedKey,
                separationMode: songReference.separationMode,
                frames: slicedFrames,
                phrases: selectedPhrases,
                analysisVersion: songReference.analysisVersion
            )
        } else {
            targetRef = songReference
        }

        let report = VocalScoringEngine.evaluatePerformance(
            reference: targetRef,
            userFrames: shiftedUserFrames,
            config: ScoringConfig(
                allowOctaveShift: true,
                keyTransposeSemitones: transpose
            )
        )
        return LiveSegmentEvaluationOutput(
            report: report,
            reference: targetRef,
            userAudioOffsetSec: offsetSec
        )
    }

    // MARK: - 3. 歌词归一化与模糊相似度（抗唱歌语音识别单字误差）

    public static func normalizeLyricText(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF) {
                out.unicodeScalars.append(scalar)
            } else if (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x7A) {
                out.unicodeScalars.append(scalar)
            } else if v >= 0x41 && v <= 0x5A {
                out.unicodeScalars.append(UnicodeScalar(v + 32)!)
            }
        }
        return out
    }

    public static func computeLyricSimilarity(query: String, target: String) -> Double {
        let q = Array(normalizeLyricText(query))
        let t = Array(normalizeLyricText(target))
        guard !q.isEmpty, !t.isEmpty else { return 0.0 }

        // 1. 字符级多重集交集
        var tCounts: [Character: Int] = [:]
        for ch in t { tCounts[ch, default: 0] += 1 }
        var uniHit = 0
        for ch in q {
            if let c = tCounts[ch], c > 0 {
                uniHit += 1
                tCounts[ch] = c - 1
            }
        }
        let uniRecall = Double(uniHit) / Double(min(q.count, t.count))
        let uniDice = (2.0 * Double(uniHit)) / Double(q.count + t.count)

        // 2. 二元组 Bigram 交集（抓连续词组，强力区分真歌词与碰巧重合的常用单字）
        let biScore: Double
        if q.count >= 2 && t.count >= 2 {
            var tBi: [String: Int] = [:]
            for i in 0..<(t.count - 1) {
                let k = "\(t[i])\(t[i + 1])"
                tBi[k, default: 0] += 1
            }
            var biHit = 0
            for i in 0..<(q.count - 1) {
                let k = "\(q[i])\(q[i + 1])"
                if let c = tBi[k], c > 0 {
                    biHit += 1
                    tBi[k] = c - 1
                }
            }
            let minBi = min(q.count - 1, t.count - 1)
            let biRec = Double(biHit) / Double(max(1, minBi))
            let biDice = (2.0 * Double(biHit)) / Double(q.count + t.count - 2)
            biScore = 0.65 * biRec + 0.35 * biDice
        } else {
            biScore = uniRecall
        }

        // 3. 最长公共连续子串加分（例如连续命中 4 个字直接大幅提分）
        var maxRun = 0
        var prev = [Int](repeating: 0, count: t.count + 1)
        var cur = [Int](repeating: 0, count: t.count + 1)
        for i in 1...q.count {
            for j in 1...t.count {
                if q[i - 1] == t[j - 1] {
                    let v = prev[j - 1] + 1
                    cur[j] = v
                    if v > maxRun { maxRun = v }
                } else {
                    cur[j] = 0
                }
            }
            swap(&prev, &cur)
        }
        let lcsBonus = maxRun >= 3 ? min(22.0, Double(maxRun - 2) * 5.5) : 0.0

        let base = (0.35 * (0.65 * uniRecall + 0.35 * uniDice) + 0.65 * biScore) * 100.0
        return min(100.0, base + lcsBonus)
    }

    // MARK: - 4. 旋律轮廓滑窗 + 20ms 精对齐内部实现

    private struct PitchGrid {
        let midi: [Double]
        let voiced: [Bool]
    }

    private static func buildGrid(frames: [PitchFrame], duration: Double) -> PitchGrid {
        let n = max(1, Int((duration / gridDt).rounded(.up)))
        var midi = [Double](repeating: 0, count: n)
        var voiced = [Bool](repeating: false, count: n)
        var counts = [Int](repeating: 0, count: n)

        for fr in frames where fr.isVoiced && fr.midi > 0 && fr.time >= 0 {
            let idx = Int(fr.time / gridDt)
            guard idx >= 0 && idx < n else { continue }
            midi[idx] += fr.midi
            counts[idx] += 1
        }
        for i in 0..<n where counts[i] > 0 {
            midi[i] /= Double(counts[i])
            voiced[i] = true
        }
        return PitchGrid(midi: midi, voiced: voiced)
    }

    private static func activeVoicedRange(in grid: PitchGrid) -> ClosedRange<Int>? {
        guard let first = grid.voiced.firstIndex(of: true),
              let last = grid.voiced.lastIndex(of: true),
              last >= first else { return nil }
        return first...last
    }

    private static func searchMelodyPeaks(
        clipGrid: PitchGrid,
        clipRange: ClosedRange<Int>,
        songGrid: PitchGrid,
        minOffsetSec: Double,
        maxOffsetSec: Double,
        maxPeaks: Int
    ) -> [(offsetSec: Double, keyShift: Int, melodyScore: Double)] {
        let clipS = clipRange.lowerBound
        let clipE = clipRange.upperBound
        let L = clipE - clipS + 1
        let nSong = songGrid.midi.count
        guard L >= 6, nSong >= 6 else { return [] }

        let clipVoicedCount = (clipS...clipE).reduce(0) { $0 + (clipGrid.voiced[$1] ? 1 : 0) }
        guard clipVoicedCount >= 6 else { return [] }

        let minSongStart = Int(((minOffsetSec + Double(clipS) * gridDt) / gridDt).rounded(.down))
        let maxSongStart = Int(((maxOffsetSec + Double(clipS) * gridDt) / gridDt).rounded(.up))
        let step = 4 // 0.20s 粗步进

        var scored: [(offsetSec: Double, keyShift: Int, score: Double)] = []
        var diffs: [Double] = []
        diffs.reserveCapacity(clipVoicedCount)

        var songStart = minSongStart
        while songStart <= maxSongStart {
            diffs.removeAll(keepingCapacity: true)
            var bothV = 0
            var songV = 0
            var deltaHits = 0.0
            var deltaTotal = 0

            for k in 0..<L {
                let cIdx = clipS + k
                let sIdx = songStart + k
                guard sIdx >= 0 && sIdx < nSong else { continue }
                let sv = songGrid.voiced[sIdx]
                let cv = clipGrid.voiced[cIdx]
                if sv { songV += 1 }
                if sv && cv {
                    bothV += 1
                    diffs.append(clipGrid.midi[cIdx] - songGrid.midi[sIdx])
                    if k >= 2 && clipGrid.voiced[cIdx - 2] && sIdx >= 2 && songGrid.voiced[sIdx - 2] {
                        let cd = clipGrid.midi[cIdx] - clipGrid.midi[cIdx - 2]
                        let sd = songGrid.midi[sIdx] - songGrid.midi[sIdx - 2]
                        let err = abs(cd - sd)
                        deltaHits += max(0.0, 1.0 - err / 2.2)
                        deltaTotal += 1
                    }
                }
            }

            if bothV >= max(6, clipVoicedCount / 4) {
                diffs.sort()
                let med = diffs[diffs.count / 2]
                let medInt = max(-12, min(12, Int(med.rounded())))
                var shiftCandidates = [0, 12, -12]
                if !shiftCandidates.contains(medInt) { shiftCandidates.append(medInt) }

                var bestS = 0
                var bestPitchObj = -1.0
                for s in shiftCandidates {
                    let sd = Double(s)
                    var sumSim = 0.0
                    for d in diffs {
                        let ad = abs(d - sd)
                        if ad <= 0.55 { sumSim += 1.0 }
                        else if ad <= 1.10 { sumSim += 0.72 }
                        else if ad <= 1.90 { sumSim += 0.30 }
                    }
                    let pitchSim = sumSim / Double(diffs.count)
                    let prior = (s == 0) ? 0.04 : (abs(s) == 12 ? 0.02 : 0.0)
                    if pitchSim + prior > bestPitchObj {
                        bestPitchObj = pitchSim + prior
                        bestS = s
                    }
                }
                let pitchScore = max(0.0, min(1.0, bestPitchObj - (bestS == 0 ? 0.04 : (abs(bestS) == 12 ? 0.02 : 0.0))))
                let deltaScore = deltaTotal >= 4 ? (deltaHits / Double(deltaTotal)) : pitchScore
                let voicedF1 = (2.0 * Double(bothV)) / Double(max(1, clipVoicedCount + songV))
                let combined = (0.60 * pitchScore + 0.22 * deltaScore + 0.18 * voicedF1) * 100.0
                let offsetSec = Double(songStart - clipS) * gridDt
                scored.append((offsetSec: offsetSec, keyShift: bestS, score: combined))
            }
            songStart += step
        }

        scored.sort { $0.score > $1.score }
        let minGapSec = max(6.0, Double(L) * gridDt * 0.45)
        var picked: [(offsetSec: Double, keyShift: Int, melodyScore: Double)] = []
        for cand in scored {
            if picked.allSatisfy({ abs($0.offsetSec - cand.offsetSec) >= minGapSec }) {
                picked.append((cand.offsetSec, cand.keyShift, cand.score))
                if picked.count >= maxPeaks { break }
            }
        }
        return picked
    }

    private static func refineOffsetFine(
        clipFrames: [PitchFrame],
        songFrames: [PitchFrame],
        coarseOffset: Double,
        coarseKeyShift: Int,
        fallbackScore: Double
    ) -> (Double, Int, Double) {
        let clipVoiced = clipFrames.filter { $0.isVoiced && $0.midi > 0 }
        guard clipVoiced.count >= 8, !songFrames.isEmpty else {
            return (coarseOffset, coarseKeyShift, fallbackScore)
        }
        // 以 20ms 间隔抽样片段有声帧加速精对齐
        let stepSample = max(1, clipVoiced.count / 260)
        var sampledClip: [PitchFrame] = []
        sampledClip.reserveCapacity(min(260, clipVoiced.count))
        var idx = 0
        while idx < clipVoiced.count {
            sampledClip.append(clipVoiced[idx])
            idx += stepSample
        }

        let sortedSong = songFrames.sorted { $0.time < $1.time }
        func lookupSong(at t: Double) -> PitchFrame? {
            var lo = 0, hi = sortedSong.count - 1
            while lo < hi {
                let mid = (lo + hi) / 2
                if sortedSong[mid].time < t { lo = mid + 1 } else { hi = mid }
            }
            let cand = sortedSong[lo]
            if abs(cand.time - t) <= 0.035 && cand.isVoiced && cand.midi > 0 { return cand }
            if lo > 0 {
                let prev = sortedSong[lo - 1]
                if abs(prev.time - t) <= 0.035 && prev.isVoiced && prev.midi > 0 { return prev }
            }
            return nil
        }

        var bestOffset = coarseOffset
        var bestScore = -1.0
        let shiftD = Double(coarseKeyShift)

        for stepIdx in -22...22 {
            let candidateOffset = coarseOffset + Double(stepIdx) * 0.02
            var sum = 0.0
            var hits = 0
            for fr in sampledClip {
                if let sf = lookupSong(at: fr.time + candidateOffset) {
                    hits += 1
                    let err = abs((fr.midi - shiftD) - sf.midi)
                    if err <= 0.45 { sum += 1.0 }
                    else if err <= 0.95 { sum += 0.75 }
                    else if err <= 1.75 { sum += 0.30 }
                }
            }
            if hits < 4 { continue }
            let cov = Double(hits) / Double(sampledClip.count)
            let pitchSim = sum / Double(hits)
            let sc = (0.72 * pitchSim + 0.28 * cov) * 100.0
            if sc > bestScore {
                bestScore = sc
                bestOffset = candidateOffset
            }
        }
        let finalMelody = bestScore > 0 ? max(fallbackScore * 0.85, min(99.0, bestScore)) : fallbackScore
        return ((bestOffset * 100.0).rounded() / 100.0, coarseKeyShift, (finalMelody * 10.0).rounded() / 10.0)
    }

    private static func searchLyricPhraseWindows(
        query: String,
        phrases: [VocalPhrase],
        targetDuration: Double,
        maxResults: Int
    ) -> [(startIdx: Int, endIdx: Int, score: Double)] {
        guard !phrases.isEmpty, !query.isEmpty else { return [] }
        let minDur = max(2.5, targetDuration * 0.55)
        let maxDur = max(6.0, targetDuration * 1.45 + 3.0)
        var results: [(Int, Int, Double)] = []

        for s in 0..<phrases.count {
            var combined = ""
            var bestE = s
            var bestS = 0.0
            for e in s..<phrases.count {
                let dur = phrases[e].endTime - phrases[s].startTime
                if dur > maxDur && e > s { break }
                combined += normalizeLyricText(phrases[e].lyric)
                if dur >= minDur || e == phrases.count - 1 || combined.count >= query.count {
                    let sim = computeLyricSimilarity(query: query, target: combined)
                    if sim > bestS {
                        bestS = sim
                        bestE = e
                    }
                }
            }
            if bestS >= 22.0 {
                results.append((s, bestE, bestS))
            }
        }
        results.sort { $0.2 > $1.2 }
        var picked: [(Int, Int, Double)] = []
        for r in results {
            if picked.allSatisfy({ abs($0.0 - r.0) >= 3 }) {
                picked.append(r)
                if picked.count >= maxResults { break }
            }
        }
        return picked
    }

    private static func mapWindowToPhraseIndices(
        phrases: [VocalPhrase],
        startTime: Double,
        endTime: Double
    ) -> (Int, Int) {
        guard !phrases.isEmpty else { return (0, 0) }
        var matched: [Int] = []
        for (idx, p) in phrases.enumerated() {
            let overlap = min(endTime, p.endTime) - max(startTime, p.startTime)
            let pDur = max(0.2, p.endTime - p.startTime)
            if overlap >= min(0.55, pDur * 0.35) {
                matched.append(idx)
            }
        }
        if let first = matched.first, let last = matched.last {
            return (first, last)
        }
        // 回退：按中心时刻找最近乐句
        let mid = 0.5 * (startTime + endTime)
        let nearest = phrases.enumerated().min {
            abs(0.5 * ($0.element.startTime + $0.element.endTime) - mid) <
            abs(0.5 * ($1.element.startTime + $1.element.endTime) - mid)
        }?.offset ?? 0
        return (nearest, nearest)
    }

    private static func buildPreviewLyric(phrases: [VocalPhrase], startIdx: Int, endIdx: Int) -> String {
        guard !phrases.isEmpty else { return "" }
        let s = max(0, min(phrases.count - 1, startIdx))
        let e = max(s, min(phrases.count - 1, endIdx))
        let nonEmpty = phrases[s...e].map { $0.lyric.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if nonEmpty.isEmpty {
            return "第 \(phrases[s].index + 1)–\(phrases[e].index + 1) 乐句"
        }
        return nonEmpty.prefix(2).joined(separator: " / ")
    }

    private static func makeCandidate(
        phrases: [VocalPhrase],
        startIdx: Int,
        endIdx: Int,
        offsetSec: Double,
        keyShift: Int,
        melodyScore: Double,
        lyricScore explicitLyric: Double?,
        recognizedLyrics: String?,
        useLyricFusion: Bool,
        songDur: Double
    ) -> LiveSegmentCandidate {
        let sIdx = phrases.isEmpty ? 0 : max(0, min(phrases.count - 1, startIdx))
        let eIdx = phrases.isEmpty ? 0 : max(sIdx, min(phrases.count - 1, endIdx))
        let startT = phrases.isEmpty ? 0.0 : phrases[sIdx].startTime
        let endT = phrases.isEmpty ? songDur : phrases[eIdx].endTime
        let preview = buildPreviewLyric(phrases: phrases, startIdx: sIdx, endIdx: eIdx)

        let lyricSc: Double
        if let exp = explicitLyric {
            lyricSc = exp
        } else if let rec = recognizedLyrics, !rec.isEmpty, !phrases.isEmpty {
            let rangeLyric = phrases[sIdx...eIdx].map(\.lyric).joined()
            lyricSc = computeLyricSimilarity(query: rec, target: rangeLyric)
        } else {
            lyricSc = 0.0
        }

        let combined: Double
        let reason: String
        if useLyricFusion {
            combined = min(99.0, 0.55 * melodyScore + 0.45 * lyricSc)
            if lyricSc >= 25.0 && melodyScore >= 25.0 {
                reason = "歌词 + 旋律双重定位"
            } else if lyricSc >= 38.0 {
                reason = "歌词匹配定位"
            } else {
                reason = "旋律轮廓定位"
            }
        } else {
            combined = melodyScore
            reason = "旋律轮廓定位"
        }

        return LiveSegmentCandidate(
            id: "cand_\(sIdx)_\(eIdx)_\(Int((offsetSec * 10).rounded()))",
            startPhraseIdx: sIdx,
            endPhraseIdx: eIdx,
            offsetSec: offsetSec,
            keyShiftSemitones: keyShift,
            melodyScore: (melodyScore * 10).rounded() / 10,
            lyricScore: (lyricSc * 10).rounded() / 10,
            combinedScore: (combined * 10).rounded() / 10,
            startTime: startT,
            endTime: endT,
            previewLyric: preview,
            matchReason: reason
        )
    }

    private static func isSongMostlyEnglish(_ ref: ReferenceAnalysis) -> Bool {
        let joined = ref.phrases.map(\.lyric).joined()
        var cjk = 0
        var latin = 0
        for s in joined.unicodeScalars {
            let v = s.value
            if (v >= 0x4E00 && v <= 0x9FFF) { cjk += 1 }
            else if (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) { latin += 1 }
        }
        return latin > 20 && cjk * 3 < latin
    }

    // MARK: - 5. iOS 端侧可选语音识词（5.5 秒硬超时，无权限或离线不可用时无感回退纯旋律匹配）

    private static func recognizeLyricsOnDevice(vocalsURL: URL, preferEnglish: Bool) async -> String? {
        #if canImport(Speech)
        let status: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { cont in
            let current = SFSpeechRecognizer.authorizationStatus()
            if current != .notDetermined {
                cont.resume(returning: current)
            } else {
                SFSpeechRecognizer.requestAuthorization { st in
                    cont.resume(returning: st)
                }
            }
        }
        guard status == .authorized else { return nil }

        let locale = Locale(identifier: preferEnglish ? "en-US" : "zh-CN")
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else { return nil }

        let request = SFSpeechURLRecognitionRequest(url: vocalsURL)
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        final class ASRBox: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            var latestText: String = ""
            var task: SFSpeechRecognitionTask?

            func update(_ t: String) {
                lock.lock()
                if !t.isEmpty { latestText = t }
                lock.unlock()
            }

            func claimResult() -> (Bool, String) {
                lock.lock()
                defer { lock.unlock() }
                if resumed { return (false, "") }
                resumed = true
                return (true, latestText)
            }
        }

        let box = ASRBox()
        return await withCheckedContinuation { continuation in
            box.task = recognizer.recognitionTask(with: request) { result, error in
                if let r = result {
                    box.update(r.bestTranscription.formattedString)
                    if r.isFinal {
                        let (ok, text) = box.claimResult()
                        if ok { continuation.resume(returning: text.isEmpty ? nil : text) }
                    }
                }
                if error != nil {
                    let (ok, text) = box.claimResult()
                    if ok { continuation.resume(returning: text.isEmpty ? nil : text) }
                }
            }

            // 5.5 秒硬超时，避免大段演唱音频卡住匹配界面
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5.5) {
                let (ok, text) = box.claimResult()
                if ok {
                    box.task?.cancel()
                    continuation.resume(returning: text.isEmpty ? nil : text)
                }
            }
        }
        #else
        return nil
        #endif
    }
}
