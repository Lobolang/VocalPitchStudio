import Accelerate
import Foundation

/// 端侧轻量神经音高识别引擎（SwiftF0 · MIT 开源权重 · 116KB 精装二进制 + Accelerate vDSP/AMX 矩阵加速）：
/// - 与 lars76/swift-f0 ONNX 逐层数学对齐（3 尺度 512/1024/2048 STFT + 6 级空洞残差卷积 + 95-bin 局部期望解码）
/// - 针对气声、嘶哑强混、和声次谐波具备远超纯自相关算法的抗干扰能力
/// - 完全离线内置，零额外下载，支持在「AI 扩展」中随时一键开关或切回 SWIPE+MPM
public final class SwiftF0Engine: @unchecked Sendable {
    public static let shared = SwiftF0Engine()

    public static let sampleRate: Double = 16_000.0
    public static let hopSamples: Int = 256          // 16ms/帧
    private static let leftFrames: Int = 11
    private static let lookaheadFrames: Int = 10
    private static let chunkFrames: Int = 450        // 每次推理 ~7.2 秒，峰值内存 < 8MB
    private static let silencePeak: Float = 1e-3

    private struct SparseEntry {
        let row: Int
        let col: Int
        let val: Float
    }

    private struct ConvLayer {
        let weight: [Float]
        let bias: [Float]
    }

    private struct ModelWeights {
        let win1024: [Float]
        let win2048: [Float]
        let win512: [Float]
        let fb1024: [SparseEntry]
        let fb2048: [SparseEntry]
        let fb512: [SparseEntry]
        let binFreqs: [Float]
        let binLogFreqs: [Float]
        let convs: [ConvLayer]
    }

    private let weights: ModelWeights?
    private let weightsByteCount: Int

    public var isAvailable: Bool { weights != nil }
    public var modelSizeKB: Int { max(0, (weightsByteCount + 512) / 1024) }

    public init(weightsURL: URL? = nil) {
        if let url = weightsURL ?? Self.locateBundledWeights(),
           let data = try? Data(contentsOf: url),
           let parsed = Self.parseWeights(data: data) {
            self.weights = parsed
            self.weightsByteCount = data.count
        } else {
            self.weights = nil
            self.weightsByteCount = 0
        }
    }

    private static func locateBundledWeights() -> URL? {
        let candidates: [Bundle] = [Bundle.main, Bundle(for: SwiftF0Engine.self)]
        for bundle in candidates {
            if let u = bundle.url(forResource: "swift_f0_weights", withExtension: "bin") {
                return u
            }
            if let u = bundle.url(forResource: "swift_f0_weights", withExtension: "bin", subdirectory: "Models") {
                return u
            }
            if let u = bundle.url(forResource: "swift_f0_weights", withExtension: "bin", subdirectory: "Resources/Models") {
                return u
            }
        }
        return nil
    }

    private static func parseWeights(data: Data) -> ModelWeights? {
        guard data.count >= 16 else { return nil }
        return data.withUnsafeBytes { raw -> ModelWeights? in
            guard let base = raw.baseAddress else { return nil }
            var pos = 0
            func readU32() -> UInt32? {
                guard pos + 4 <= data.count else { return nil }
                let v = raw.loadUnaligned(fromByteOffset: pos, as: UInt32.self).littleEndian
                pos += 4
                return v
            }
            func readU16() -> UInt16? {
                guard pos + 2 <= data.count else { return nil }
                let v = raw.loadUnaligned(fromByteOffset: pos, as: UInt16.self).littleEndian
                pos += 2
                return v
            }
            func readFloatArray(count: Int) -> [Float]? {
                let bytes = count * 4
                guard pos + bytes <= data.count else { return nil }
                var arr = [Float](repeating: 0, count: count)
                arr.withUnsafeMutableBytes { dst in
                    if let d = dst.baseAddress {
                        memcpy(d, base.advanced(by: pos), bytes)
                    }
                }
                pos += bytes
                return arr
            }
            func readSparseFB() -> [SparseEntry]? {
                guard let _ = readU32(), let _ = readU32(), let nnz = readU32() else { return nil }
                var entries: [SparseEntry] = []
                entries.reserveCapacity(Int(nnz))
                for _ in 0..<Int(nnz) {
                    guard let r = readU16(), let c = readU16() else { return nil }
                    guard pos + 4 <= data.count else { return nil }
                    let val = Float(bitPattern: raw.loadUnaligned(fromByteOffset: pos, as: UInt32.self).littleEndian)
                    pos += 4
                    entries.append(SparseEntry(row: Int(r), col: Int(c), val: val))
                }
                return entries
            }

            // Magic "SF0W"
            guard data[0] == 0x53, data[1] == 0x46, data[2] == 0x30, data[3] == 0x57 else { return nil }
            pos = 4
            guard let version = readU32(), version == 1 else { return nil }

            guard let n1 = readU32(), let w1024 = readFloatArray(count: Int(n1)), n1 == 1024,
                  let n2 = readU32(), let w2048 = readFloatArray(count: Int(n2)), n2 == 2048,
                  let n3 = readU32(), let w512 = readFloatArray(count: Int(n3)), n3 == 512 else { return nil }

            guard let fb1024 = readSparseFB(),
                  let fb2048 = readSparseFB(),
                  let fb512 = readSparseFB() else { return nil }

            guard let nf = readU32(), nf == 95,
                  let freqs = readFloatArray(count: 95),
                  let logFreqs = readFloatArray(count: 95) else { return nil }

            guard let nConv = readU32(), nConv == 18 else { return nil }
            var convs: [ConvLayer] = []
            convs.reserveCapacity(18)
            for _ in 0..<18 {
                guard let wn = readU32(), let bn = readU32(),
                      let w = readFloatArray(count: Int(wn)),
                      let b = readFloatArray(count: Int(bn)) else { return nil }
                convs.append(ConvLayer(weight: w, bias: b))
            }

            return ModelWeights(
                win1024: w1024,
                win2048: w2048,
                win512: w512,
                fb1024: fb1024,
                fb2048: fb2048,
                fb512: fb512,
                binFreqs: freqs,
                binLogFreqs: logFreqs,
                convs: convs
            )
        }
    }

    /// 对任意采样率单声道音频运行 SwiftF0 神经 F0 提取，并映射到标准 10ms PitchFrame 序列（含真实 RMS 与咬字明亮度）
    public func extractTrack(
        monoSamples: [Float],
        sampleRate: Double,
        hopSize: Int,
        minFrequency: Double = 72.0,
        maxFrequency: Double = 1200.0,
        rmsDbThreshold: Double = -50.0,
        confidenceThreshold: Double = 0.50,
        onProgress: ((Double) -> Void)? = nil
    ) -> [PitchFrame]? {
        guard let weights, !monoSamples.isEmpty, sampleRate > 1000, hopSize > 0 else { return nil }

        let sig16k = resampleTo16k(monoSamples, sourceSampleRate: sampleRate)
        guard !sig16k.isEmpty else { return nil }

        let (rawPitch, rawConf) = runFullSignal(
            sig16k,
            weights: weights,
            fmin: Float(minFrequency),
            fmax: Float(maxFrequency),
            onProgress: { frac in onProgress?(frac * 0.85) }
        )
        guard !rawPitch.isEmpty else { return nil }

        // 映射到标准 hopSize (10ms) PitchFrame，并计算每帧真实 RMS dB 与 2–6kHz 咬字清晰度
        let totalOutFrames = max(1, (monoSamples.count + hopSize - 1) / hopSize)
        let frameWin = min(2048, monoSamples.count)
        let halfWin = frameWin / 2
        let sfPeriod = Double(Self.hopSamples) / Self.sampleRate

        var frames: [PitchFrame] = []
        frames.reserveCapacity(totalOutFrames)

        for outIdx in 0..<totalOutFrames {
            let centerSample = outIdx * hopSize + halfWin
            let tSec = Double(outIdx * hopSize) / sampleRate
            let sfIdxF = tSec / sfPeriod
            let sfIdx = max(0, min(rawPitch.count - 1, Int(sfIdxF.rounded())))

            let winStart = max(0, min(monoSamples.count - frameWin, centerSample - halfWin))
            let rmsDb = computeRmsDb(monoSamples, start: winStart, count: min(frameWin, monoSamples.count - winStart))
            let clarity = computeArticulationClarity(monoSamples, start: winStart, count: min(frameWin, monoSamples.count - winStart), sampleRate: sampleRate)

            let conf = Double(rawConf[sfIdx])
            let hz = Double(rawPitch[sfIdx])
            let voiced = conf >= confidenceThreshold &&
                         rmsDb >= rmsDbThreshold &&
                         hz >= minFrequency &&
                         hz <= maxFrequency

            if voiced {
                let midi = PitchMath.freqToMidi(hz)
                frames.append(PitchFrame(
                    time: tSec,
                    frequency: hz,
                    midi: midi,
                    confidence: conf,
                    rmsDb: rmsDb,
                    isVoiced: true,
                    articulationClarity: clarity
                ))
            } else {
                frames.append(PitchFrame(
                    time: tSec,
                    frequency: 0,
                    midi: 0,
                    confidence: conf,
                    rmsDb: rmsDb,
                    isVoiced: false,
                    articulationClarity: clarity
                ))
            }
        }
        onProgress?(1.0)
        return frames
    }

    // MARK: - Core Neural Inference

    private func runFullSignal(
        _ sig: [Float],
        weights: ModelWeights,
        fmin: Float,
        fmax: Float,
        onProgress: ((Double) -> Void)? = nil
    ) -> ([Float], [Float]) {
        let totalFrames = max(1, sig.count / Self.hopSamples)
        var allPitch = [Float](repeating: 0, count: totalFrames)
        var allConf = [Float](repeating: 0, count: totalFrames)

        guard let setup512 = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2)),
              let setup1024 = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2)),
              let setup2048 = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2)) else {
            return (allPitch, allConf)
        }
        defer {
            vDSP_destroy_fftsetup(setup512)
            vDSP_destroy_fftsetup(setup1024)
            vDSP_destroy_fftsetup(setup2048)
        }

        var start = 0
        while start < totalFrames {
            let end = min(start + Self.chunkFrames, totalFrames)
            let left = max(0, start - Self.leftFrames)
            let right = min(totalFrames, end + Self.lookaheadFrames)
            let chunkFrameCount = max(1, right - left)

            let sampleStart = left * Self.hopSamples
            let sampleEnd = min(sig.count, right * Self.hopSamples)
            var chunkAudio = Array(sig[sampleStart..<sampleEnd])
            if chunkAudio.count < chunkFrameCount * Self.hopSamples {
                chunkAudio.append(contentsOf: repeatElement(Float(0), count: chunkFrameCount * Self.hopSamples - chunkAudio.count))
            }

            let (cp, cc) = runChunk(
                audio: chunkAudio,
                numFrames: chunkFrameCount,
                weights: weights,
                fmin: fmin,
                fmax: fmax,
                setup512: setup512,
                setup1024: setup1024,
                setup2048: setup2048
            )

            let keepStart = start - left
            let keepEnd = end - left
            for k in keepStart..<keepEnd where k < cp.count {
                let dst = left + k
                if dst < totalFrames {
                    allPitch[dst] = cp[k]
                    allConf[dst] = cc[k]
                }
            }
            start = end
            onProgress?(min(1.0, Double(start) / Double(max(1, totalFrames))))
            if Task.isCancelled { break }
        }

        return (allPitch, allConf)
    }

    private func runChunk(
        audio: [Float],
        numFrames T: Int,
        weights: ModelWeights,
        fmin: Float,
        fmax: Float,
        setup512: FFTSetup,
        setup1024: FFTSetup,
        setup2048: FFTSetup
    ) -> ([Float], [Float]) {
        // 1. 3-scale log-spectrogram: [3, 128, T]
        let b1 = computeLogSpecBranch(audio: audio, numFrames: T, nfft: 1024, pad: 512, window: weights.win1024, fb: weights.fb1024, setup: setup1024)
        let b2 = computeLogSpecBranch(audio: audio, numFrames: T, nfft: 2048, pad: 1024, window: weights.win2048, fb: weights.fb2048, setup: setup2048)
        let b3 = computeLogSpecBranch(audio: audio, numFrames: T, nfft: 512, pad: 256, window: weights.win512, fb: weights.fb512, setup: setup512)

        let plane = 128 * T
        var x = [Float](repeating: 0, count: 3 * plane)
        x.replaceSubrange(0..<plane, with: b1)
        x.replaceSubrange(plane..<(2 * plane), with: b2)
        x.replaceSubrange((2 * plane)..<(3 * plane), with: b3)

        // spec_mean over (c=0..2, f=0..127) -> [T]
        var specMean = [Float](repeating: 0, count: T)
        let invCF = Float(1.0 / (3.0 * 128.0))
        for c in 0..<3 {
            let cBase = c * plane
            for f in 0..<128 {
                let rowBase = cBase + f * T
                for t in 0..<T {
                    specMean[t] += x[rowBase + t]
                }
            }
        }
        var scale = invCF
        vDSP_vsmul(specMean, 1, &scale, &specMean, 1, vDSP_Length(T))

        // 2. Stem Conv2d(3->12, k=3x3, pad=1,1) + ReLU
        var h = conv2d(x, cIn: 3, hIn: 128, tIn: T, layer: weights.convs[0], cOut: 12, kh: 3, kt: 3, pt: 1, pl: 1, pb: 1, pr: 1, dh: 1, dt: 1, applyReLU: true)

        // 3. Six residual blocks
        let resSpecs: [(Int, Int, Int, Int, Int, Int, Int)] = [
            (1, 2, 7, 3, 3, 1, 1),
            (3, 4, 7, 1, 51, 0, 17),
            (5, 6, 5, 1, 54, 0, 27),
            (7, 8, 3, 1, 40, 0, 40),
            (9, 10, 3, 1, 48, 0, 48),
            (11, 12, 7, 3, 6, 1, 2),
        ]
        for (i1, i2, kh, kt, ph, ptPad, dh) in resSpecs {
            let r1 = conv2d(h, cIn: 12, hIn: 128, tIn: T, layer: weights.convs[i1], cOut: 12, kh: kh, kt: kt, pt: ph, pl: ptPad, pb: ph, pr: ptPad, dh: dh, dt: 1, applyReLU: true)
            let r2 = conv2d(r1, cIn: 12, hIn: 128, tIn: T, layer: weights.convs[i2], cOut: 12, kh: kh, kt: kt, pt: ph, pl: ptPad, pb: ph, pr: ptPad, dh: dh, dt: 1, applyReLU: false)
            var nextH = [Float](repeating: 0, count: h.count)
            vDSP_vadd(h, 1, r2, 1, &nextH, 1, vDSP_Length(h.count))
            reluInPlace(&nextH)
            h = nextH
        }

        // 4. Slice freq 0..<96 -> [12, 96, T]
        var v412 = [Float](repeating: 0, count: 12 * 96 * T)
        for c in 0..<12 {
            let srcOff = c * 128 * T
            let dstOff = c * 96 * T
            v412.replaceSubrange(dstOff..<(dstOff + 96 * T), with: h[srcOff..<(srcOff + 96 * T)])
        }

        // 5. Head pre: Conv2d(12->4, k=3x3, pads=[top:1, left:1, bottom:0, right:1]) + ReLU -> [4, 95, T]
        let v416 = conv2d(v412, cIn: 12, hIn: 96, tIn: T, layer: weights.convs[13], cOut: 4, kh: 3, kt: 3, pt: 1, pl: 1, pb: 0, pr: 1, dh: 1, dt: 1, applyReLU: true)

        // 6. Pitch head: Conv2d(4->1, k=1x1) -> [1, 95, T]
        let pitchLogitsGrid = conv2d(v416, cIn: 4, hIn: 95, tIn: T, layer: weights.convs[15], cOut: 1, kh: 1, kt: 1, pt: 0, pl: 0, pb: 0, pr: 0, dh: 1, dt: 1, applyReLU: false)

        // 7. Voicing head: Conv2d(4->4, k=5x1, pad=2,0) -> max over freq -> concat specMean -> Conv1d(5->16, k=3) + ReLU -> Conv1d(16->1, k=1)
        let v419 = conv2d(v416, cIn: 4, hIn: 95, tIn: T, layer: weights.convs[14], cOut: 4, kh: 5, kt: 1, pt: 2, pl: 0, pb: 2, pr: 0, dh: 1, dt: 1, applyReLU: false)
        var v424 = [Float](repeating: 0, count: 5 * T)
        for c in 0..<4 {
            let cBase = c * 95 * T
            for t in 0..<T {
                var mx = -Float.greatestFiniteMagnitude
                for f in 0..<95 {
                    let val = v419[cBase + f * T + t]
                    if val > mx { mx = val }
                }
                v424[c * T + t] = mx
            }
        }
        v424.replaceSubrange((4 * T)..<(5 * T), with: specMean)

        let v433 = conv2d(v424, cIn: 5, hIn: 1, tIn: T, layer: weights.convs[16], cOut: 16, kh: 1, kt: 3, pt: 0, pl: 1, pb: 0, pr: 1, dh: 1, dt: 1, applyReLU: true)
        let voiceLogits = conv2d(v433, cIn: 16, hIn: 1, tIn: T, layer: weights.convs[17], cOut: 1, kh: 1, kt: 1, pt: 0, pl: 0, pb: 0, pr: 0, dh: 1, dt: 1, applyReLU: false)

        // 8. Decode exact pitch (Hz) & voicing confidence (with digital silence peak gate)
        var outPitch = [Float](repeating: 0, count: T)
        var outConf = [Float](repeating: 0, count: T)

        var validBin = [Bool](repeating: false, count: 95)
        for b in 0..<95 {
            let fq = weights.binFreqs[b]
            validBin[b] = (fq >= fmin && fq <= fmax)
        }

        for t in 0..<T {
            // Check hop peak amplitude against silence floor
            let hopStart = t * Self.hopSamples
            let hopEnd = min(audio.count, hopStart + Self.hopSamples)
            var peak: Float = 0
            if hopStart < hopEnd {
                for s in hopStart..<hopEnd {
                    let a = abs(audio[s])
                    if a > peak { peak = a }
                }
            }

            var rawBestIdx = 0
            var rawBestVal = -Float.greatestFiniteMagnitude
            var maskedBestIdx = 0
            var maskedBestVal = -Float.greatestFiniteMagnitude

            for f in 0..<95 {
                let lv = pitchLogitsGrid[f * T + t]
                if lv > rawBestVal {
                    rawBestVal = lv
                    rawBestIdx = f
                }
                if validBin[f] && lv > maskedBestVal {
                    maskedBestVal = lv
                    maskedBestIdx = f
                }
            }

            let lPrev: Double = (maskedBestIdx > 0 && validBin[maskedBestIdx - 1])
                ? Double(pitchLogitsGrid[(maskedBestIdx - 1) * T + t])
                : -Double.infinity
            let lMid: Double = Double(maskedBestVal)
            let lNext: Double = (maskedBestIdx < 94 && validBin[maskedBestIdx + 1])
                ? Double(pitchLogitsGrid[(maskedBestIdx + 1) * T + t])
                : -Double.infinity

            let mx = max(lPrev, max(lMid, lNext))
            let e0 = lPrev.isFinite ? exp(lPrev - mx) : 0.0
            let e1 = lMid.isFinite ? exp(lMid - mx) : 0.0
            let e2 = lNext.isFinite ? exp(lNext - mx) : 0.0
            let denom = max(1e-12, e0 + e1 + e2)

            let i0 = max(0, maskedBestIdx - 1)
            let i1 = maskedBestIdx
            let i2 = min(94, maskedBestIdx + 1)
            let logHz = (e0 * Double(weights.binLogFreqs[i0]) +
                         e1 * Double(weights.binLogFreqs[i1]) +
                         e2 * Double(weights.binLogFreqs[i2])) / denom
            outPitch[t] = Float(exp(logHz))

            if peak < Self.silencePeak || !validBin[rawBestIdx] {
                outConf[t] = 0.0
            } else {
                let vl = Double(voiceLogits[t])
                outConf[t] = Float(1.0 / (1.0 + exp(-vl)))
            }
        }

        return (outPitch, outConf)
    }

    private func computeLogSpecBranch(
        audio: [Float],
        numFrames T: Int,
        nfft: Int,
        pad: Int,
        window: [Float],
        fb: [SparseEntry],
        setup: FFTSetup
    ) -> [Float] {
        let half = nfft / 2
        let log2n = vDSP_Length(round(log2(Double(nfft))))
        var out = [Float](repeating: 0, count: 128 * T)

        var frame = [Float](repeating: 0, count: nfft)
        var realp = [Float](repeating: 0, count: half)
        var imagp = [Float](repeating: 0, count: half)
        var mag = [Float](repeating: 0, count: half + 1)
        var melCol = [Float](repeating: 0, count: 128)

        for t in 0..<T {
            let start = t * Self.hopSamples - pad
            for i in 0..<nfft {
                let idx = start + i
                frame[i] = (idx >= 0 && idx < audio.count) ? (audio[idx] * window[i]) : 0.0
            }
            for k in 0..<half {
                realp[k] = frame[2 * k]
                imagp[k] = frame[2 * k + 1]
            }
            realp.withUnsafeMutableBufferPointer { rBuf in
                imagp.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                }
            }
            // vDSP_fft_zrip scales forward DFT by 2.0
            mag[0] = abs(realp[0]) * 0.5
            mag[half] = abs(imagp[0]) * 0.5
            for k in 1..<half {
                mag[k] = hypot(realp[k], imagp[k]) * 0.5
            }

            for f in 0..<128 { melCol[f] = 0.0 }
            for e in fb {
                melCol[e.col] += mag[e.row] * e.val
            }
            for f in 0..<128 {
                out[f * T + t] = log(melCol[f] + 1e-8)
            }
        }
        return out
    }

    private func conv2d(
        _ input: [Float],
        cIn: Int,
        hIn: Int,
        tIn: Int,
        layer: ConvLayer,
        cOut: Int,
        kh: Int,
        kt: Int,
        pt: Int,
        pl: Int,
        pb: Int,
        pr: Int,
        dh: Int,
        dt: Int,
        applyReLU: Bool
    ) -> [Float] {
        let outH = hIn + pt + pb - (kh - 1) * dh
        let outT = tIn + pl + pr - (kt - 1) * dt
        let spatial = outH * outT
        let kDim = cIn * kh * kt

        var cols = [Float](repeating: 0, count: kDim * spatial)

        if kh == 1 && kt == 1 && pt == 0 && pl == 0 && pb == 0 && pr == 0 {
            cols = input
        } else {
            var rowIdx = 0
            let inPlane = hIn * tIn
            for c in 0..<cIn {
                let cOff = c * inPlane
                for ih in 0..<kh {
                    let hShift = ih * dh - pt
                    for it in 0..<kt {
                        let tShift = it * dt - pl
                        let colRowOff = rowIdx * spatial
                        for oh in 0..<outH {
                            let srcH = oh + hShift
                            guard srcH >= 0 && srcH < hIn else { continue }
                            let srcRowOff = cOff + srcH * tIn
                            let dstRowOff = colRowOff + oh * outT
                            let tStart = max(0, -tShift)
                            let tEnd = min(outT, tIn - tShift)
                            if tStart < tEnd {
                                for ot in tStart..<tEnd {
                                    cols[dstRowOff + ot] = input[srcRowOff + ot + tShift]
                                }
                            }
                        }
                        rowIdx += 1
                    }
                }
            }
        }

        var out = [Float](repeating: 0, count: cOut * spatial)
        vDSP_mmul(
            layer.weight, 1,
            cols, 1,
            &out, 1,
            vDSP_Length(cOut),
            vDSP_Length(spatial),
            vDSP_Length(kDim)
        )

        for c in 0..<cOut {
            var b = layer.bias[c]
            let off = c * spatial
            out.withUnsafeMutableBufferPointer { buf in
                let ptr = buf.baseAddress!.advanced(by: off)
                vDSP_vsadd(ptr, 1, &b, ptr, 1, vDSP_Length(spatial))
            }
        }
        if applyReLU {
            reluInPlace(&out)
        }
        return out
    }

    private func reluInPlace(_ a: inout [Float]) {
        var zero: Float = 0.0
        vDSP_vthres(a, 1, &zero, &a, 1, vDSP_Length(a.count))
    }

    // MARK: - Resampling & Audio Feature Helpers

    private func resampleTo16k(_ samples: [Float], sourceSampleRate: Double) -> [Float] {
        if abs(sourceSampleRate - Self.sampleRate) < 1.0 {
            return samples
        }
        // Simple anti-aliasing box/LPF when downsampling from 44.1/48kHz to 16kHz
        var filtered = samples
        if sourceSampleRate > Self.sampleRate * 1.25 {
            let ratio = sourceSampleRate / Self.sampleRate
            let radius = max(1, Int((ratio * 0.5).rounded()))
            let winLen = 2 * radius + 1
            var kernel = [Float](repeating: 0, count: winLen)
            var sum: Float = 0
            for i in 0..<winLen {
                let x = Float(i - radius) / Float(radius + 1)
                let w = 0.5 * (1.0 + cos(Float.pi * x))
                kernel[i] = w
                sum += w
            }
            for i in 0..<winLen { kernel[i] /= sum }
            var padded = [Float](repeating: 0, count: samples.count + 2 * radius)
            padded.replaceSubrange(radius..<(radius + samples.count), with: samples)
            filtered = [Float](repeating: 0, count: samples.count)
            vDSP_conv(padded, 1, kernel, 1, &filtered, 1, vDSP_Length(samples.count), vDSP_Length(winLen))
        }

        let outCount = max(1, Int((Double(filtered.count) * Self.sampleRate / sourceSampleRate).rounded()))
        var out = [Float](repeating: 0, count: outCount)
        let step = sourceSampleRate / Self.sampleRate
        let maxIdx = filtered.count - 1
        for i in 0..<outCount {
            let pos = Double(i) * step
            let idx = min(maxIdx, Int(pos))
            let frac = Float(pos - Double(idx))
            let s0 = filtered[idx]
            let s1 = filtered[min(maxIdx, idx + 1)]
            out[i] = s0 + (s1 - s0) * frac
        }
        return out
    }

    private func computeRmsDb(_ samples: [Float], start: Int, count: Int) -> Double {
        guard count > 0 else { return -90.0 }
        var sumSq: Double = 0
        for i in start..<(start + count) {
            let s = Double(samples[i])
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Double(count))
        return 20.0 * log10(rms + 1e-9)
    }

    private func computeArticulationClarity(_ samples: [Float], start: Int, count: Int, sampleRate: Double) -> Double {
        guard count >= 64 else { return 0.5 }
        let strideStep = max(1, count / 256)
        var totalE: Double = 1e-12
        var hfE: Double = 0
        var prev = Double(samples[start])
        var prev2 = prev
        let scale = 44_100.0 / max(8000.0, sampleRate)
        var i = start + strideStep
        let end = start + count
        while i < end {
            let cur = Double(samples[i])
            totalE += cur * cur
            let d2 = cur - 2.0 * prev + prev2
            hfE += d2 * d2
            prev2 = prev
            prev = cur
            i += strideStep
        }
        let ratio = (hfE / totalE) * scale
        return max(0.0, min(1.0, ratio * 2.2))
    }
}
