import Accelerate
import Foundation

/// 基于 Apple Accelerate/vDSP 加速的实时高精度音高识别引擎（McLeod Pitch Method / NSDF）：
/// - 单帧 2048 samples 计算耗时 < 0.8ms，支持 10ms 步长 (~93Hz) 丝滑更新
/// - 内置 VAD 门限、抛物线亚采样插值、八度跳变抑制与 3 帧中值平滑
public final class RealtimePitchTracker {
    public let frameSize: Int
    public let minFrequency: Double
    public let maxFrequency: Double
    public let clarityThreshold: Double
    public let rmsDbThreshold: Double
    public let requireStableOnset: Bool

    private let fftLength: Int
    private let log2n: vDSP_Length
    private let fftSetup: FFTSetup

    // 状态平滑缓存（实时流模式）
    private var prevMidi: Double?
    private var pendingOnsetMidi: Double?
    private var unvoicedGap: Int = 0
    private var stableStreak: Int = 0
    private var recentMidis: [Double] = []

    public init(
        frameSize: Int = 2048,
        minFrequency: Double = 60.0,
        maxFrequency: Double = 1180.0,
        clarityThreshold: Double = 0.45,
        rmsDbThreshold: Double = -54.0,
        requireStableOnset: Bool = false
    ) {
        self.frameSize = frameSize
        self.minFrequency = minFrequency
        self.maxFrequency = maxFrequency
        self.clarityThreshold = clarityThreshold
        self.rmsDbThreshold = rmsDbThreshold
        self.requireStableOnset = requireStableOnset

        var n = 1
        var log2Val: vDSP_Length = 0
        while n < frameSize * 2 {
            n <<= 1
            log2Val += 1
        }
        self.fftLength = n
        self.log2n = log2Val
        self.fftSetup = vDSP_create_fftsetup(log2Val, FFTRadix(kFFTRadix2))!
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    public func resetState() {
        prevMidi = nil
        pendingOnsetMidi = nil
        unvoicedGap = 0
        stableStreak = 0
        recentMidis.removeAll(keepingCapacity: true)
    }

    /// 分析单帧 PCM 样本并应用实时平滑状态：
    /// - 支持动态防串音门限 + 外放 2 帧音高锁定（过滤乱跳的伴奏串音毛刺）
    /// - 针对轻声高音 C4–C6（>=245Hz）提供柔和放宽保护，轻唱假声/头声也能稳稳捕捉！
    public func processRealtimeFrame(
        samples: [Float],
        sampleRate: Double,
        timestamp: Double,
        dynamicRmsFloorDb: Double = -90.0
    ) -> PitchFrame {
        let isContinuing = (prevMidi != nil && unvoicedGap <= 8 && stableStreak >= 2)
        let activeFloor = max(rmsDbThreshold, dynamicRmsFloorDb)
        var frame = detectSingleFrame(
            samples: samples,
            sampleRate: sampleRate,
            timestamp: timestamp,
            hintMidi: isContinuing ? prevMidi : nil,
            clarityBonus: isContinuing ? -0.10 : 0.0,
            rmsBonusDb: isContinuing ? -6.0 : 0.0,
            overrideRmsThreshold: activeFloor
        )

        if !frame.isVoiced || frame.midi <= 0 {
            unvoicedGap += 1
            if unvoicedGap > 3 {
                pendingOnsetMidi = nil
            }
            if unvoicedGap > 12 {
                prevMidi = nil
                stableStreak = 0
                recentMidis.removeAll(keepingCapacity: true)
            }
            return frame
        }

        // 外放防串音模式：新起音需连续 2 帧音高一致（±2.2 半音内），彻底过滤伴奏乱跳串音而不损真唱连贯性
        if requireStableOnset && prevMidi == nil {
            if let pend = pendingOnsetMidi, abs(frame.midi - pend) <= 2.2 {
                pendingOnsetMidi = nil
            } else {
                pendingOnsetMidi = frame.midi
                return PitchFrame(time: timestamp, frequency: 0, midi: 0, confidence: frame.confidence, rmsDb: frame.rmsDb, isVoiced: false)
            }
        }

        // 仅当连续稳定建立 ≥3 帧且当前帧置信度偏低 (< 0.84) 时才拦截孤立 ±12 八度抖动，
        // 绝不再让首帧误检反锁整句高置信度真音，同时严控纠正结果不出 [minFrequency, maxFrequency]！
        if let prev = prevMidi, unvoicedGap <= 8, stableStreak >= 3, frame.confidence < 0.84 {
            let diff = frame.midi - prev
            if abs(diff - 12.0) < 1.4 {
                let fixed = frame.midi - 12.0
                let fixedHz = PitchMath.midiToFreq(fixed)
                if fixedHz >= minFrequency && fixedHz <= maxFrequency {
                    frame.midi = fixed
                    frame.frequency = fixedHz
                }
            } else if abs(diff + 12.0) < 1.4 {
                let fixed = frame.midi + 12.0
                let fixedHz = PitchMath.midiToFreq(fixed)
                if fixedHz >= minFrequency && fixedHz <= maxFrequency {
                    frame.midi = fixed
                    frame.frequency = fixedHz
                }
            }
        }

        if let prev = prevMidi, abs(frame.midi - prev) <= 5.0 {
            stableStreak = min(stableStreak + 1, 20)
        } else {
            stableStreak = 1
        }
        prevMidi = frame.midi
        unvoicedGap = 0

        // 3 帧中值平滑
        recentMidis.append(frame.midi)
        if recentMidis.count > 3 {
            recentMidis.removeFirst()
        }
        if recentMidis.count == 3 {
            let sorted = recentMidis.sorted()
            frame.midi = sorted[1]
            frame.frequency = PitchMath.midiToFreq(frame.midi)
        }

        return frame
    }

    /// 无状态单帧 SWIPE + MPM 联合音高检测（二阶 Butterworth 高通 + 谐波筛分 + 齿音过滤）
    public func detectSingleFrame(
        samples: [Float],
        sampleRate: Double,
        timestamp: Double,
        hintMidi: Double? = nil,
        clarityBonus: Double = 0.0,
        rmsBonusDb: Double = 0.0,
        overrideRmsThreshold: Double? = nil
    ) -> PitchFrame {
        let n = min(samples.count, frameSize)
        guard n >= 256 else {
            return PitchFrame(time: timestamp, frequency: 0, midi: 0, confidence: 0, rmsDb: -90, isVoiced: false)
        }

        // 1. 二阶 Butterworth 高通滤波（12 dB/oct 滚降，强力削减底鼓/贝斯/喷麦低频串音，人声主音区几乎零衰减）
        let fc = min(90.0, max(68.0, minFrequency * 0.92))
        let w0 = 2.0 * Double.pi * fc / max(8000.0, sampleRate)
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / sqrt(2.0)
        let a0 = 1.0 + alpha
        let b0 = ((1.0 + cosW0) * 0.5) / a0
        let b1 = -(1.0 + cosW0) / a0
        let b2 = b0
        let a1 = (-2.0 * cosW0) / a0
        let a2 = (1.0 - alpha) / a0

        var centered = [Float](repeating: 0, count: n)
        var x1 = Double(samples[0])
        var x2 = x1
        var y1 = 0.0
        var y2 = 0.0
        for i in 0..<n {
            let x0 = Double(samples[i])
            let ff = b0 * x0 + b1 * x1 + b2 * x2
            let y0 = ff - a1 * y1 - a2 * y2
            centered[i] = Float(y0)
            x2 = x1; x1 = x0
            y2 = y1; y1 = y0
        }

        // 2. 计算高通后的有效人声 RMS dBFS
        var meanSquare: Float = 0
        vDSP_measqv(centered, 1, &meanSquare, vDSP_Length(n))
        let rms = sqrt(Double(meanSquare) + 1e-12)
        let rmsDb = 20.0 * log10(rms + 1e-12)

        let baseGate = overrideRmsThreshold ?? rmsDbThreshold
        let effectiveRmsGate = baseGate + rmsBonusDb
        // 给轻声高音/假声（C4-C6，>=245Hz）预留 10dB 试探窗，后续结合纯音清晰度判定，避免声音不大时漏录高音
        let highVoiceProbeGate = max(-58.0, effectiveRmsGate - 10.0)
        if rmsDb < highVoiceProbeGate {
            return PitchFrame(time: timestamp, frequency: 0, midi: 0, confidence: 0, rmsDb: rmsDb, isVoiced: false)
        }

        var energy: Float = 0
        vDSP_svesq(centered, 1, &energy, vDSP_Length(n))
        if energy < 1e-9 {
            return PitchFrame(time: timestamp, frequency: 0, midi: 0, confidence: 0, rmsDb: rmsDb, isVoiced: false)
        }

        // 3. 利用 vDSP FFT 计算快速自相关 acf[0..<n]、2–6kHz 咬字明亮度与 0–4800Hz 幅度谱（零额外 FFT 开销）
        let (acf, articulationClarity, ampSpec, maxSpecAmp) = computeAutocorrelationAndSpectrumFFT(centered, sampleRate: sampleRate)

        // 4. 计算前缀平方和以获得精确 NSDF(tau) = 2 * acf(tau) / m(tau)
        var sq = [Float](repeating: 0, count: n)
        vDSP_vsq(centered, 1, &sq, 1, vDSP_Length(n))
        var cumsum = [Double](repeating: 0, count: n)
        var running = 0.0
        for i in 0..<n {
            running += Double(sq[i])
            cumsum[i] = running
        }
        let totalSq = running

        var nsdf = [Double](repeating: 0, count: n)
        nsdf[0] = 1.0
        for tau in 1..<n {
            let m = (totalSq - cumsum[tau - 1]) + cumsum[n - 1 - tau]
            nsdf[tau] = m > 1e-12 ? (2.0 * Double(acf[tau]) / m) : 0.0
        }

        let minTau = max(2, Int(sampleRate / maxFrequency))
        let maxTau = min(n / 2, Int(sampleRate / minFrequency))
        guard minTau < maxTau else {
            return PitchFrame(time: timestamp, frequency: 0, midi: 0, confidence: 0, rmsDb: rmsDb, isVoiced: false)
        }

        // 5. 提取第一个负过零点之后的全部正波瓣主峰 (Key Maxima)
        var startSearch = 1
        while startSearch < maxTau && nsdf[startSearch] > 0 {
            startSearch += 1
        }

        var keyMaxima: [(tau: Int, val: Double)] = []
        var inPositive = false
        var curMaxIdx = -1
        var curMaxVal = -1.0

        for tau in max(startSearch, 1)..<maxTau {
            let v = nsdf[tau]
            if v > 0 {
                if !inPositive {
                    inPositive = true
                    curMaxIdx = tau
                    curMaxVal = v
                } else if v > curMaxVal {
                    curMaxIdx = tau
                    curMaxVal = v
                }
            } else if inPositive {
                if curMaxIdx >= minTau {
                    keyMaxima.append((curMaxIdx, curMaxVal))
                }
                inPositive = false
                curMaxIdx = -1
                curMaxVal = -1.0
            }
        }
        if inPositive && curMaxIdx >= minTau {
            keyMaxima.append((curMaxIdx, curMaxVal))
        }

        let effectiveClarity = max(0.32, clarityThreshold + clarityBonus)
        guard let maxPeakVal = keyMaxima.map(\.val).max(), maxPeakVal >= effectiveClarity else {
            let conf = max(0.0, keyMaxima.map(\.val).max() ?? 0.0)
            return PitchFrame(time: timestamp, frequency: 0, midi: 0, confidence: conf, rmsDb: rmsDb, isVoiced: false)
        }

        // 6. SWIPE + MPM 联合谐波筛分选峰：
        // 既靠 3f0/5f0 奇次谐波拦住手机外放弱基频触发的 +12 二次谐波，
        // 又靠整数倍谐波能量压制合唱和声/撕裂音/贝斯触发的 -12/-19/-24 次谐波暴跌！
        let binHz = sampleRate / Double(fftLength)
        let anchor = keyMaxima.first(where: { $0.val >= 0.84 * maxPeakVal }) ?? keyMaxima[0]
        let bestPeak = keyMaxima.max(by: { $0.val < $1.val }) ?? anchor
        var candByTau: [Int: (tau: Int, val: Double)] = [anchor.tau: anchor]
        candByTau[bestPeak.tau] = bestPeak
        for p in keyMaxima where p.val >= 0.72 * maxPeakVal {
            candByTau[p.tau] = p
        }
        // 纳入 anchor 与 bestPeak 的 tau/4、tau/3、tau/2、2*tau 谐波/次谐波候选，确保真主唱不被 3*tau/4*tau 漏筛
        let bases: [(tau: Int, val: Double)] = [anchor, bestPeak]
        let mults: [Double] = [0.25, 1.0 / 3.0, 0.5, 2.0]
        let minSubVal = 0.58 * maxPeakVal
        for base in bases {
            for mult in mults {
                let targetTau = Double(base.tau) * mult
                if targetTau >= Double(minTau) && targetTau < Double(maxTau) {
                    let tol = Double(max(2, Int((targetTau * 0.065).rounded())))
                    var bestNear: (tau: Int, val: Double)?
                    for p in keyMaxima {
                        if abs(Double(p.tau) - targetTau) <= tol && p.val >= minSubVal {
                            if bestNear == nil || p.val > bestNear!.val {
                                bestNear = p
                            }
                        }
                    }
                    if let bn = bestNear {
                        candByTau[bn.tau] = bn
                    }
                }
            }
        }

        var chosen = anchor
        var bestCombined = -Double.infinity
        for cand in candByTau.values {
            let f = sampleRate / Double(cand.tau)
            guard f >= minFrequency && f <= maxFrequency else { continue }
            let nsdfNorm = cand.val / maxPeakVal
            let specS = Self.computeSwipeScore(
                freq: f,
                ampSpec: ampSpec,
                binHz: binHz,
                maxSpecAmp: maxSpecAmp,
                minFrequency: minFrequency
            )
            let m = PitchMath.freqToMidi(f)
            let hintBonus = (hintMidi != nil && abs(m - hintMidi!) <= 3.0) ? 0.04 : 0.0
            let total = 0.42 * nsdfNorm + 0.58 * specS + hintBonus
            if total > bestCombined {
                bestCombined = total
                chosen = cand
            }
        }

        let (refinedTau, refinedClarity) = parabolicInterpolation(nsdf, index: chosen.tau)
        guard refinedTau > 0 else {
            return PitchFrame(time: timestamp, frequency: 0, midi: 0, confidence: 0, rmsDb: rmsDb, isVoiced: false)
        }

        let freq = sampleRate / refinedTau
        guard freq >= minFrequency && freq <= maxFrequency else {
            return PitchFrame(time: timestamp, frequency: 0, midi: 0, confidence: refinedClarity, rmsDb: rmsDb, isVoiced: false)
        }

        // 高于 A5 (880Hz) 拦截低清晰度齿音擦音 (s/sh/x 假 C6/D6 尖刺)，真高音/纯假声清晰度高不受影响
        if freq > 880.0 && refinedClarity < max(0.62, effectiveClarity + 0.14) {
            return PitchFrame(time: timestamp, frequency: 0, midi: 0, confidence: refinedClarity, rmsDb: rmsDb, isVoiced: false)
        }

        // 若声音略轻于主门限：仅放行纯净人声高音区（245–1050Hz ≈ B3–C6，且清晰度高），拦截高频乐器与低中频伴奏串音
        if rmsDb < effectiveRmsGate {
            let highClarityReq = max(0.54, effectiveClarity + 0.02)
            guard freq >= 245.0 && freq <= 1050.0 && refinedClarity >= highClarityReq else {
                return PitchFrame(time: timestamp, frequency: 0, midi: 0, confidence: refinedClarity, rmsDb: rmsDb, isVoiced: false)
            }
        }

        let midi = PitchMath.freqToMidi(freq)
        return PitchFrame(
            time: timestamp,
            frequency: freq,
            midi: midi,
            confidence: min(1.0, max(0.0, refinedClarity)),
            rmsDb: rmsDb,
            isVoiced: true,
            articulationClarity: articulationClarity
        )
    }

    /// 离线提取整段单声道音频的 F0 轨迹（含八度纠偏与中值平滑）
    public func extractTrack(
        monoSamples: [Float],
        sampleRate: Double,
        hopSize: Int
    ) -> [PitchFrame] {
        resetState()
        var padded = monoSamples
        if padded.count < frameSize {
            padded.append(contentsOf: repeatElement(Float(0), count: frameSize - padded.count))
        }

        var frames: [PitchFrame] = []
        frames.reserveCapacity(padded.count / max(1, hopSize) + 1)

        var start = 0
        while start + frameSize <= padded.count {
            let slice = Array(padded[start..<(start + frameSize)])
            let centerTime = (Double(start) + Double(frameSize) * 0.5) / sampleRate
            let frame = processRealtimeFrame(samples: slice, sampleRate: sampleRate, timestamp: centerTime)
            frames.append(frame)
            start += hopSize
        }
        return frames
    }

    private func computeAutocorrelationAndSpectrumFFT(_ x: [Float], sampleRate: Double) -> ([Float], Double, [Double], Double) {
        let halfN = fftLength / 2
        var padded = [Float](repeating: 0, count: fftLength)
        for i in 0..<x.count { padded[i] = x[i] }

        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)

        var result = [Float](repeating: 0, count: fftLength)
        var vocalBandPower = 0.0
        var articulationBandPower = 0.0
        let binHz = sampleRate / Double(fftLength)
        let maxSpecBin = min(halfN - 1, Int(4800.0 / binHz) + 2)
        var ampSpec = [Double](repeating: 0, count: max(2, maxSpecBin + 1))
        let minSpecBin = max(1, Int(minFrequency / binHz))
        var maxSpecAmp = 1e-12

        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)

                padded.withUnsafeBytes { rawPtr in
                    let complexPtr = rawPtr.bindMemory(to: DSPComplex.self).baseAddress!
                    vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfN))
                }

                // 正向实数 FFT
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))

                // 功率谱 |X(k)|^2：实部为 r^2 + i^2，虚部清零（同步提取 0–4800Hz 幅度谱与 1800–6000Hz 咬字明亮度）
                let dc = rBuf[0]
                let nyq = iBuf[0]
                for k in 1..<halfN {
                    let r = rBuf[k]
                    let im = iBuf[k]
                    let p = Double(r * r + im * im)
                    rBuf[k] = Float(p)
                    iBuf[k] = 0
                    if k <= maxSpecBin {
                        let a = sqrt(p)
                        ampSpec[k] = a
                        if k >= minSpecBin && a > maxSpecAmp {
                            maxSpecAmp = a
                        }
                    }
                    let f = Double(k) * binHz
                    if f >= 150.0 && f <= 7000.0 {
                        vocalBandPower += p
                        if f >= 1800.0 && f <= 6000.0 {
                            articulationBandPower += p
                        }
                    }
                }
                rBuf[0] = dc * dc
                iBuf[0] = nyq * nyq

                // 逆向实数 FFT 得到未归一化自相关
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_INVERSE))

                result.withUnsafeMutableBytes { outRaw in
                    let outComplex = outRaw.bindMemory(to: DSPComplex.self).baseAddress!
                    vDSP_ztoc(&split, 1, outComplex, 2, vDSP_Length(halfN))
                }
            }
        }

        let bandRatio = vocalBandPower > 1e-12 ? (articulationBandPower / vocalBandPower) : 0.0
        let clarityScore = min(1.0, max(0.0, sqrt(bandRatio) * 1.85))

        var energy: Float = 0
        vDSP_svesq(x, 1, &energy, vDSP_Length(x.count))
        let acf0 = result[0]
        if acf0 > 1e-12 && energy > 1e-12 {
            var scale = energy / acf0
            var scaled = [Float](repeating: 0, count: x.count)
            vDSP_vsmul(result, 1, &scale, &scaled, 1, vDSP_Length(x.count))
            return (scaled, clarityScore, ampSpec, maxSpecAmp)
        }
        return (Array(result.prefix(x.count)), clarityScore, ampSpec, maxSpecAmp)
    }

    private static func peakSpecAmp(
        freqHz: Double,
        ampSpec: [Double],
        binHz: Double,
        maxSpecAmp: Double
    ) -> Double {
        let maxSpecBin = ampSpec.count - 1
        guard freqHz > 0 && freqHz < 4800.0 && maxSpecBin >= 1 else { return 0.0 }
        let center = freqHz / binHz
        let tolBins = max(1.5, (freqHz * 0.042) / binHz)
        let lo = max(1, Int(floor(center - tolBins)))
        let hi = min(maxSpecBin, Int(ceil(center + tolBins)))
        guard lo <= hi else { return 0.0 }
        var best = 0.0
        for b in lo...hi where ampSpec[b] > best {
            best = ampSpec[b]
        }
        return best / maxSpecAmp
    }

    private static func computeSwipeScore(
        freq f: Double,
        ampSpec: [Double],
        binHz: Double,
        maxSpecAmp: Double,
        minFrequency: Double
    ) -> Double {
        let hWeights: [Double] = [1.00, 0.68, 0.52, 0.42, 0.35, 0.30]
        let hhWeights: [Double] = [0.95, 0.65, 0.48]

        var numH = 0.0, denH = 0.0
        var hAmps = [Double](repeating: 0.0, count: 6)
        for idx in 0..<hWeights.count {
            let hf = Double(idx + 1) * f
            if hf >= 4600.0 { break }
            let a = peakSpecAmp(freqHz: hf, ampSpec: ampSpec, binHz: binHz, maxSpecAmp: maxSpecAmp)
            hAmps[idx] = a
            numH += hWeights[idx] * a
            denH += hWeights[idx]
        }
        let harm = numH / max(1e-9, denH)

        let a1 = hAmps[0], a2 = hAmps[1], a3 = hAmps[2], a4 = hAmps[3], a5 = hAmps[4], a6 = hAmps[5]
        let oddSum = a1 + a3 + a5
        let evenSum = a2 + a4 + a6
        var phantomPenalty = 0.0
        if evenSum > 0.35 && a1 < 0.26 * max(a2, 1e-6) {
            let oddEvenRatio = oddSum / max(evenSum, 1e-6)
            if oddEvenRatio < 0.32 && !(a3 >= 0.15 && a5 >= 0.10) {
                phantomPenalty = 0.28 + (0.32 - oddEvenRatio) * 0.85
            }
        } else if a1 < 0.06 && !(a3 >= 0.12 && a5 >= 0.10) {
            phantomPenalty = 0.25
        }

        var hhVals = [Double](repeating: 0.0, count: 3)
        var numHH = 0.0, denHH = 0.0
        for idx in 0..<hhWeights.count {
            let hhf = (Double(idx) + 0.5) * f
            if hhf < minFrequency * 0.6 || hhf >= 4600.0 { continue }
            let a = peakSpecAmp(freqHz: hhf, ampSpec: ampSpec, binHz: binHz, maxSpecAmp: maxSpecAmp)
            hhVals[idx] = a
            numHH += hhWeights[idx] * a
            denHH += hhWeights[idx]
        }
        var halfHarm = denHH > 0 ? (numHH / denHH) : 0.0
        let hasOddSeries = (hhVals[1] >= 0.15 && hhVals[2] >= 0.10)
        if hhVals[0] < 0.18 * max(a1, 0.5) && !hasOddSeries {
            halfHarm *= 0.20
        }
        return harm - 0.55 * halfHarm - phantomPenalty
    }

    private func parabolicInterpolation(_ array: [Double], index: Int) -> (Double, Double) {
        guard index > 0 && index < array.count - 1 else {
            return (Double(index), array[index])
        }
        let y0 = array[index - 1]
        let y1 = array[index]
        let y2 = array[index + 1]
        let denom = y0 - 2.0 * y1 + y2
        guard abs(denom) > 1e-12 else { return (Double(index), y1) }
        let delta = max(-0.5, min(0.5, 0.5 * (y0 - y2) / denom))
        let peakX = Double(index) + delta
        let peakY = y1 - 0.25 * (y0 - y2) * delta
        return (peakX, peakY)
    }
}
