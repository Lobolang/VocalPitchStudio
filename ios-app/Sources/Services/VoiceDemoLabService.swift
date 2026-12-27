import AVFoundation
import Foundation

/// 试验功能服务（双引擎）：用「我的音色」生成原唱唱功满分示范版（含原曲 BGM 混音回放）
/// 1. 100%还原（AI 音色替换 + BGM）：连接你电脑 RTX 显卡免费跑的开源 Seed-VC（POST /convert），
///    100% 保留原唱六维唱功并替换为你的音色，再本地混入原曲纯 BGM。
/// 2. 手机离线百万修音 + BGM（0 依赖纯端侧）：延迟对齐 + 逐帧对照原唱音高曲线平滑自动修音
///    + 原唱强弱动态包络贴合 + 轻量录音棚立体声混响 + 混入原曲纯 BGM。
public enum VoiceDemoLabService {
    private static let serverURLKey = "vps_seedvc_server_url_v1"

    /// 独立高超时 URLSession（摆脱 URLSession.shared 默认 60 秒请求超时限制）
    private static let labURLSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 600
        cfg.timeoutIntervalForResource = 900
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg)
    }()

    public static var savedServerURL: String {
        get { UserDefaults.standard.string(forKey: serverURLKey) ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: serverURLKey) }
    }

    public struct GeneratedDemo: Sendable {
        public let vocalOnlyURL: URL
        public let fullMixURL: URL
        public let engineLabel: String
    }

    /// 0. 测试电脑端 Seed-VC 服务连通性（GET /health，同时会触发 iOS 局域网授权弹窗）
    public static func pingServer(serverBaseURL: String) async -> String {
        var base = serverBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { return "请先填写电脑局域网地址（如 http://192.168.0.47:7865）" }
        if !base.hasPrefix("http://") && !base.hasPrefix("https://") { base = "http://" + base }
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: "\(base)/health") else { return "地址格式无效" }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "GET"
        do {
            let (data, resp) = try await labURLSession.data(for: req)
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let gpu = (obj["gpu"] as? String) ?? "GPU"
                let ready = (obj["seed_vc_ready"] as? Bool) ?? true
                if !ready { return "⚠ 已连上服务，但 Seed-VC 权重未初始化" }
                if let loaded = obj["models_loaded"] as? Bool {
                    let stateStr = loaded ? "显存已就绪" : "正在预加载模型…"
                    return "✓ 已连通电脑服务（\(gpu) · \(stateStr)）"
                }
                return "✓ 已连通电脑服务（\(gpu)）"
            }
            return "服务已响应但状态异常，请检查端口 7865"
        } catch {
            return "未连上电脑：请确认已运行 start_seedvc_windows.bat 且手机与电脑在同一 Wi-Fi（\(error.localizedDescription)）"
        }
    }

    /// 1. 真·100%原唱六维还原（Seed-VC AI 音色替换 + 原曲 BGM，优先异步进度轮询彻底防超时）
    public static func generateWithSeedVC(
        serverBaseURL: String,
        userVoiceURL: URL,
        originalVocalsURL: URL,
        accompanimentURL: URL,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> GeneratedDemo {
        var base = serverBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            throw NSError(domain: "VoiceDemoLab", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先填入电脑 Seed-VC 地址（如 http://192.168.0.47:7865），或直接点右侧「离线修音+BGM」"])
        }
        if !base.hasPrefix("http://") && !base.hasPrefix("https://") {
            base = "http://" + base
        }
        while base.hasSuffix("/") { base.removeLast() }
        guard let asyncEndpoint = URL(string: "\(base)/convert_async"),
              let legacyEndpoint = URL(string: "\(base)/convert") else {
            throw NSError(domain: "VoiceDemoLab", code: -2, userInfo: [NSLocalizedDescriptionKey: "服务地址格式无效"])
        }

        onStatus("上传音色样本与原唱干声至电脑 Seed-VC…")
        let boundary = "Boundary-\(UUID().uuidString)"
        let refData = try Data(contentsOf: userVoiceURL)
        let srcData = try Data(contentsOf: originalVocalsURL)

        var body = Data()
        func appendFileField(name: String, filename: String, mime: String, data: Data) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
            body.append(data)
            body.append("\r\n".data(using: .utf8)!)
        }
        func appendTextField(name: String, value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }

        appendFileField(name: "ref_audio", filename: userVoiceURL.lastPathComponent, mime: "audio/mp4", data: refData)
        appendFileField(name: "source_audio", filename: originalVocalsURL.lastPathComponent, mime: "audio/wav", data: srcData)
        appendTextField(name: "f0_condition", value: "true")
        appendTextField(name: "auto_f0_adjust", value: "false")
        appendTextField(name: "diffusion_steps", value: "20")
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        var asyncReq = URLRequest(url: asyncEndpoint)
        asyncReq.httpMethod = "POST"
        asyncReq.timeoutInterval = 120
        asyncReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let respData: Data
        let (submitData, submitResp) = try await labURLSession.upload(for: asyncReq, from: body)
        let submitStatus = (submitResp as? HTTPURLResponse)?.statusCode ?? 0

        if (200..<300).contains(submitStatus),
           let obj = try? JSONSerialization.jsonObject(with: submitData) as? [String: Any],
           let jobId = obj["job_id"] as? String {
            // 新版异步轮询模式：每 1.2s 拉一次实时进度，彻底告别 HTTP 超时！
            guard let statusURL = URL(string: "\(base)/jobs/\(jobId)"),
                  let resultURL = URL(string: "\(base)/jobs/\(jobId)/result") else {
                throw NSError(domain: "VoiceDemoLab", code: -2, userInfo: [NSLocalizedDescriptionKey: "任务地址无效"])
            }
            onStatus("已提交 RTX GPU，正在实时跟踪进度…")
            var pollErrors = 0
            let deadline = Date().addingTimeInterval(600)
            while true {
                if Date() > deadline {
                    throw NSError(domain: "VoiceDemoLab", code: -4, userInfo: [NSLocalizedDescriptionKey: "GPU 转换超过 10 分钟仍未结束，请查看电脑终端日志"])
                }
                try await Task.sleep(nanoseconds: 1_200_000_000)
                var pollReq = URLRequest(url: statusURL, timeoutInterval: 10)
                pollReq.httpMethod = "GET"
                do {
                    let (pData, pResp) = try await labURLSession.data(for: pollReq)
                    guard let pHttp = pResp as? HTTPURLResponse, (200..<300).contains(pHttp.statusCode),
                          let pObj = try? JSONSerialization.jsonObject(with: pData) as? [String: Any] else {
                        pollErrors += 1
                        if pollErrors >= 6 {
                            throw NSError(domain: "VoiceDemoLab", code: -5, userInfo: [NSLocalizedDescriptionKey: "查询电脑进度失败，请确认 Seed-VC 服务仍在运行"])
                        }
                        continue
                    }
                    pollErrors = 0
                    let st = (pObj["status"] as? String) ?? "running"
                    let msg = (pObj["message"] as? String) ?? "RTX GPU 正在处理中…"
                    onStatus(msg)
                    if st == "done" {
                        break
                    } else if st == "error" {
                        let errDetail = (pObj["error"] as? String) ?? msg
                        throw NSError(domain: "VoiceDemoLab", code: -6, userInfo: [NSLocalizedDescriptionKey: "Seed-VC 转换失败：\(errDetail)"])
                    }
                } catch let e as NSError where e.domain == "VoiceDemoLab" {
                    throw e
                } catch {
                    pollErrors += 1
                    if pollErrors >= 6 { throw error }
                }
            }

            onStatus("GPU 已算完，正在拉取成品人声 WAV…")
            var resReq = URLRequest(url: resultURL, timeoutInterval: 120)
            resReq.httpMethod = "GET"
            let (wavData, wavResp) = try await labURLSession.data(for: resReq)
            guard let wHttp = wavResp as? HTTPURLResponse, (200..<300).contains(wHttp.statusCode), wavData.count > 1024 else {
                throw NSError(domain: "VoiceDemoLab", code: -7, userInfo: [NSLocalizedDescriptionKey: "下载成品 WAV 失败"])
            }
            respData = wavData
        } else if submitStatus == 404 {
            // 兼容旧版未重启的 server.py：回退同步 /convert（使用 600s 高超时 Session）
            onStatus("RTX GPU 正在用你的音色重唱原曲（约 25–60 秒）…")
            var legacyReq = URLRequest(url: legacyEndpoint)
            legacyReq.httpMethod = "POST"
            legacyReq.timeoutInterval = 600
            legacyReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let (d, r) = try await labURLSession.upload(for: legacyReq, from: body)
            guard let http = r as? HTTPURLResponse, (200..<300).contains(http.statusCode), d.count > 1024 else {
                let msg = String(data: d.prefix(240), encoding: .utf8) ?? "服务端未返回有效音频"
                throw NSError(domain: "VoiceDemoLab", code: -3, userInfo: [NSLocalizedDescriptionKey: "Seed-VC 转换失败：\(msg)"])
            }
            respData = d
        } else {
            let msg = String(data: submitData.prefix(240), encoding: .utf8) ?? "HTTP \(submitStatus)"
            throw NSError(domain: "VoiceDemoLab", code: -3, userInfo: [NSLocalizedDescriptionKey: "Seed-VC 提交失败：\(msg)"])
        }

        let tmpDir = FileManager.default.temporaryDirectory
        let vocalURL = tmpDir.appendingPathComponent("vps_lab_svc_vocal_\(UUID().uuidString).wav")
        try respData.write(to: vocalURL, options: .atomic)

        onStatus("正在将你的 AI 满分人声与原曲 BGM 混音…")
        let mixURL = tmpDir.appendingPathComponent("vps_lab_svc_mix_\(UUID().uuidString).wav")
        try mixTracksToWav(
            vocalURL: vocalURL,
            bgmURL: accompanimentURL,
            vocalOffsetSec: 0.0,
            vocalGain: 1.05,
            bgmGain: 0.78,
            outputURL: mixURL
        )

        return GeneratedDemo(vocalOnlyURL: vocalURL, fullMixURL: mixURL, engineLabel: "100%还原(AI音色)")
    }

    /// 2. 手机纯离线百万修音版（内存直混不二次解码、按实唱时长裁剪，0.5 秒出声 + 立体声混响 + 混入原曲 BGM）
    public static func generateOfflineAutoTuneMix(
        userVoiceURL: URL,
        accompanimentURL: URL,
        userFrames: [PitchFrame],
        referenceFrames: [PitchFrame],
        latencyMs: Double,
        octaveShiftSemitones: Int
    ) throws -> GeneratedDemo {
        let targetRate = 44_100.0
        let (rawL, rawR) = try decodeStereoFloat(userVoiceURL, targetRate: targetRate)
        let monoCount = rawL.count
        guard monoCount > 1000 else {
            throw NSError(domain: "VoiceDemoLab", code: -11, userInfo: [NSLocalizedDescriptionKey: "未检测到有效录音内容，请唱完几句后再点击离线修音"])
        }
        var mono = [Float](repeating: 0, count: monoCount)
        for i in 0..<monoCount {
            mono[i] = 0.5 * (rawL[i] + rawR[i])
        }

        let (tunedL, tunedR) = processOfflineAutoTuneVocal(
            mono: mono,
            sampleRate: targetRate,
            userFrames: userFrames,
            referenceFrames: referenceFrames,
            latencySec: latencyMs / 1000.0,
            octaveShiftSemitones: octaveShiftSemitones
        )

        let tmpDir = FileManager.default.temporaryDirectory
        let vocalURL = tmpDir.appendingPathComponent("vps_lab_tuned_vocal_\(UUID().uuidString).wav")
        try writeStereoFloatWav(left: tunedL, right: tunedR, sampleRate: targetRate, outputURL: vocalURL)

        // 只解码与实唱等长（+2s尾音）的伴奏并直接在内存混音，彻底告别 4 分钟全曲卡顿与二次解码！
        let maxBgmSamples = monoCount + Int(targetRate * 2.0)
        let (bgmL, bgmR) = try decodeStereoFloat(accompanimentURL, targetRate: targetRate, maxOutputSamples: maxBgmSamples)
        let totalSamples = max(tunedL.count, bgmL.count)
        let offsetSamples = Int(((-latencyMs / 1000.0) * targetRate).rounded())
        var outL = [Float](repeating: 0, count: totalSamples)
        var outR = [Float](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples {
            var l: Float = i < bgmL.count ? bgmL[i] * 0.76 : 0
            var r: Float = i < bgmR.count ? bgmR[i] * 0.76 : 0
            let vi = i - offsetSamples
            if vi >= 0 && vi < tunedL.count {
                l += tunedL[vi] * 1.15
                r += tunedR[vi] * 1.15
            }
            outL[i] = l
            outR[i] = r
        }

        let mixURL = tmpDir.appendingPathComponent("vps_lab_tuned_mix_\(UUID().uuidString).wav")
        try writeStereoFloatWav(left: outL, right: outR, sampleRate: targetRate, outputURL: mixURL)
        return GeneratedDemo(vocalOnlyURL: vocalURL, fullMixURL: mixURL, engineLabel: "离线修音版")
    }

    /// 核心纯 DSP 百万修音处理（时间域双抽头平滑变调 + 原唱响度包络贴合 + 柔和压缩 + 录音棚立体声混响）
    public static func processOfflineAutoTuneVocal(
        mono: [Float],
        sampleRate: Double,
        userFrames: [PitchFrame],
        referenceFrames: [PitchFrame],
        latencySec: Double,
        octaveShiftSemitones: Int
    ) -> ([Float], [Float]) {
        let n = mono.count
        guard n > 0 else { return ([], []) }

        // 统计原唱与用户的响度中位数（用于相对强弱起伏对齐）
        let refVoiced = referenceFrames.filter { $0.isVoiced && $0.midi > 0 }
        let usrVoiced = userFrames.filter { $0.isVoiced && $0.midi > 0 }
        let refMedDb = median(refVoiced.map(\.rmsDb))
        let usrMedDb = median(usrVoiced.map(\.rmsDb))

        // 1. 双抽头 Hann 窗延迟线平滑实时修音（O(N) 极速、零金属电音伪影、严格保持时长不变）
        let winLen = 1024 // ~23ms，最适合人声基频
        let delayBufSize = 4096
        let delayMask = delayBufSize - 1
        var delayBuf = [Float](repeating: 0, count: delayBufSize)
        var writeIdx = 0
        var phase: Double = 0.0
        var smoothRatio: Double = 1.0
        var smoothGain: Double = 1.0

        var tuned = [Float](repeating: 0, count: n)
        let ctrlHop = 256 // 每 ~5.8ms 更新一次目标音高与动态包络
        var targetRatio: Double = 1.0
        var targetGain: Double = 1.0

        for i in 0..<n {
            if i % ctrlHop == 0 {
                let usrTime = Double(i) / sampleRate
                let refTime = usrTime - latencySec
                let uFr = nearestVoicedFrame(in: userFrames, at: usrTime)
                let rFr = nearestVoicedFrame(in: referenceFrames, at: refTime)

                if let u = uFr, let r = rFr {
                    let targetMidi = r.midi + Double(octaveShiftSemitones)
                    let rawDelta = targetMidi - u.midi
                    // 只修正合理歌唱误差（±4.5 半音内），保留 18% 自然微颤避免机器人感
                    if abs(rawDelta) <= 4.5 {
                        let corrected = rawDelta * 0.82
                        targetRatio = pow(2.0, corrected / 12.0)
                    } else {
                        targetRatio = 1.0
                    }
                    // 强弱动态向原唱起伏温和贴合（限制在 ±4.5 dB 内避免破音）
                    let refRel = r.rmsDb - refMedDb
                    let usrRel = u.rmsDb - usrMedDb
                    let dbDiff = max(-4.5, min(4.5, (refRel - usrRel) * 0.45))
                    targetGain = pow(10.0, dbDiff / 20.0)
                } else {
                    // 辅音/气口/无声段自动回正 1.0，保持咬字清晰自然
                    targetRatio = 1.0
                    targetGain = 1.0
                }
            }

            smoothRatio += (targetRatio - smoothRatio) * 0.0045
            smoothGain += (targetGain - smoothGain) * 0.0012

            let x = mono[i]
            delayBuf[writeIdx] = x

            let rate = 1.0 - smoothRatio
            phase += rate / Double(winLen)
            if phase >= 1.0 { phase -= floor(phase) }
            else if phase < 0.0 { phase += ceil(-phase) }

            let ph1 = phase
            let ph2 = ph1 >= 0.5 ? (ph1 - 0.5) : (ph1 + 0.5)
            let d1 = ph1 * Double(winLen)
            let d2 = ph2 * Double(winLen)
            let w1 = Float(0.5 - 0.5 * cos(2.0 * .pi * ph1))
            let w2 = Float(0.5 - 0.5 * cos(2.0 * .pi * ph2))

            let s1 = readDelayLinear(delayBuf, writeIdx: writeIdx, delay: d1, mask: delayMask)
            let s2 = readDelayLinear(delayBuf, writeIdx: writeIdx, delay: d2, mask: delayMask)

            // 仅在确实有音高修正时混入变调信号，已唱准时直通原声零损耗
            let wetAmt = Float(min(1.0, abs(smoothRatio - 1.0) / 0.012))
            let pitched = s1 * w1 + s2 * w2
            let blended = x * (1.0 - wetAmt) + pitched * wetAmt

            // 轻柔压缩 + 软限幅防削波
            let gained = blended * Float(smoothGain)
            tuned[i] = tanh(gained * 1.15) / 1.15

            writeIdx = (writeIdx + 1) & delayMask
        }

        // 2. 轻量录音棚立体声混响（4 并联梳状滤波 + 轻度左右错相，wet=13% 融进伴奏不干涩）
        let combDelaysL = [1116, 1188, 1277, 1356]
        let combDelaysR = [1139, 1211, 1300, 1379]
        let combFb: Float = 0.72
        var combsL = combDelaysL.map { [Float](repeating: 0, count: $0) }
        var combsR = combDelaysR.map { [Float](repeating: 0, count: $0) }
        var idxL = [Int](repeating: 0, count: 4)
        var idxR = [Int](repeating: 0, count: 4)
        var dampL = [Float](repeating: 0, count: 4)
        var dampR = [Float](repeating: 0, count: 4)

        var outL = [Float](repeating: 0, count: n)
        var outR = [Float](repeating: 0, count: n)
        var hpPrevX: Float = 0
        var hpPrevY: Float = 0

        for i in 0..<n {
            let dry = tuned[i]
            // 轻微高通去浑浊 + 空气感提亮
            let hp = 0.965 * (hpPrevY + dry - hpPrevX)
            hpPrevX = dry
            hpPrevY = hp
            let bright = dry + 0.14 * hp

            var revL: Float = 0
            var revR: Float = 0
            for c in 0..<4 {
                let yL = combsL[c][idxL[c]]
                dampL[c] = yL * 0.78 + dampL[c] * 0.22
                combsL[c][idxL[c]] = bright + dampL[c] * combFb
                idxL[c] = (idxL[c] + 1) % combDelaysL[c]
                revL += yL

                let yR = combsR[c][idxR[c]]
                dampR[c] = yR * 0.78 + dampR[c] * 0.22
                combsR[c][idxR[c]] = bright + dampR[c] * combFb
                idxR[c] = (idxR[c] + 1) % combDelaysR[c]
                revR += yR
            }
            outL[i] = bright * 0.88 + (revL * 0.25) * 0.14
            outR[i] = bright * 0.88 + (revR * 0.25) * 0.14
        }

        return (outL, outR)
    }

    @inline(__always)
    private static func readDelayLinear(_ buf: [Float], writeIdx: Int, delay: Double, mask: Int) -> Float {
        let dInt = Int(floor(delay))
        let frac = Float(delay - Double(dInt))
        let i0 = (writeIdx - dInt) & mask
        let i1 = (i0 - 1) & mask
        return buf[i0] * (1.0 - frac) + buf[i1] * frac
    }

    private static func nearestVoicedFrame(in frames: [PitchFrame], at time: Double) -> PitchFrame? {
        guard !frames.isEmpty else { return nil }
        var lo = 0, hi = frames.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].time < time { lo = mid + 1 } else { hi = mid }
        }
        let candidates = [max(0, lo - 1), lo, min(frames.count - 1, lo + 1)]
        var best: PitchFrame?
        var bestDist = 0.08
        for idx in candidates {
            let fr = frames[idx]
            let d = abs(fr.time - time)
            if fr.isVoiced && fr.midi > 0 && d < bestDist {
                bestDist = d
                best = fr
            }
        }
        return best
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return -24.0 }
        let s = values.sorted()
        return s[s.count / 2]
    }

    public static func mixTracksToWav(
        vocalURL: URL,
        bgmURL: URL,
        vocalOffsetSec: Double,
        vocalGain: Float,
        bgmGain: Float,
        outputURL: URL
    ) throws {
        let targetRate: Double = 44_100
        let (vocL, vocR) = try decodeStereoFloat(vocalURL, targetRate: targetRate)
        let (bgmL, bgmR) = try decodeStereoFloat(bgmURL, targetRate: targetRate)
        let totalSamples = max(bgmL.count, vocL.count)
        let offsetSamples = Int((vocalOffsetSec * targetRate).rounded())

        var outL = [Float](repeating: 0, count: totalSamples)
        var outR = [Float](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples {
            var l: Float = i < bgmL.count ? bgmL[i] * bgmGain : 0
            var r: Float = i < bgmR.count ? bgmR[i] * bgmGain : 0
            let vi = i - offsetSamples
            if vi >= 0 && vi < vocL.count {
                l += vocL[vi] * vocalGain
                r += vocR[vi] * vocalGain
            }
            outL[i] = l
            outR[i] = r
        }
        try writeStereoFloatWav(left: outL, right: outR, sampleRate: targetRate, outputURL: outputURL)
    }

    /// 安全读取任意声道/采样率音频（M4A AAC / WAV / MP3）为 44.1kHz 立体声 Float：
    /// 按剩余帧精确边界读取 + 纯 Swift 声道展开与线性重采样，彻底根治 AVAudioFile EOF / AVAudioConverter error 0！
    private static func decodeStereoFloat(_ url: URL, targetRate: Double, maxOutputSamples: Int? = nil) throws -> ([Float], [Float]) {
        let file = try AVAudioFile(forReading: url)
        let srcFmt = file.processingFormat
        let srcRate = srcFmt.sampleRate > 0 ? srcFmt.sampleRate : targetRate
        let channels = Int(srcFmt.channelCount)
        let maxSrcFrames: Int64
        if let maxOut = maxOutputSamples {
            let needSrc = Int64(ceil(Double(maxOut) * srcRate / targetRate)) + 1024
            maxSrcFrames = min(file.length, needSrc)
        } else {
            maxSrcFrames = file.length
        }
        guard maxSrcFrames > 0, channels > 0 else { return ([], []) }

        var rawL: [Float] = []
        var rawR: [Float] = []
        rawL.reserveCapacity(Int(maxSrcFrames))
        rawR.reserveCapacity(Int(maxSrcFrames))

        let chunkCap: AVAudioFrameCount = 16_384
        guard let buf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: chunkCap) else {
            throw NSError(domain: "VoiceDemoLab", code: -10, userInfo: [NSLocalizedDescriptionKey: "无法分配音频解码缓冲"])
        }

        while file.framePosition < maxSrcFrames {
            let remaining = maxSrcFrames - file.framePosition
            let toRead = AVAudioFrameCount(min(Int64(chunkCap), remaining))
            if toRead == 0 { break }
            buf.frameLength = 0
            do {
                try file.read(into: buf, frameCount: toRead)
            } catch {
                // AAC 文件末尾最后几帧偶发 EOF 异常时保留已解码的全部有效音频
                if !rawL.isEmpty { break }
                throw error
            }
            let got = Int(buf.frameLength)
            if got == 0 { break }
            if let ch = buf.floatChannelData {
                let leftPtr = ch[0]
                let rightPtr = channels >= 2 ? ch[1] : ch[0]
                rawL.append(contentsOf: UnsafeBufferPointer(start: leftPtr, count: got))
                rawR.append(contentsOf: UnsafeBufferPointer(start: rightPtr, count: got))
            } else {
                break
            }
        }

        if abs(srcRate - targetRate) < 1.0 || rawL.isEmpty {
            return (rawL, rawR)
        }

        let srcCount = rawL.count
        let dstCount = max(1, Int((Double(srcCount) * targetRate / srcRate).rounded()))
        var outL = [Float](repeating: 0, count: dstCount)
        var outR = [Float](repeating: 0, count: dstCount)
        let ratio = srcRate / targetRate
        for i in 0..<dstCount {
            let sp = Double(i) * ratio
            let i0 = min(srcCount - 1, max(0, Int(sp)))
            let i1 = min(srcCount - 1, i0 + 1)
            let frac = Float(sp - Double(i0))
            outL[i] = rawL[i0] * (1.0 - frac) + rawL[i1] * frac
            outR[i] = rawR[i0] * (1.0 - frac) + rawR[i1] * frac
        }
        return (outL, outR)
    }

    private static func writeStereoFloatWav(left: [Float], right: [Float], sampleRate: Double, outputURL: URL) throws {
        let totalSamples = min(left.count, right.count)
        var peak: Float = 0.001
        for i in 0..<totalSamples {
            let a = max(abs(left[i]), abs(right[i]))
            if a > peak { peak = a }
        }
        let normScale: Float = peak > 0.92 ? (0.92 / peak) : 1.0
        try? FileManager.default.removeItem(at: outputURL)
        let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        let outSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let outFile = try AVAudioFile(forWriting: outputURL, settings: outSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunkSize = 32_768
        let buf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(chunkSize))!
        var idx = 0
        while idx < totalSamples {
            let n = min(chunkSize, totalSamples - idx)
            buf.frameLength = AVAudioFrameCount(n)
            if let ch = buf.floatChannelData {
                for k in 0..<n {
                    ch[0][k] = left[idx + k] * normScale
                    ch[1][k] = right[idx + k] * normScale
                }
            }
            try outFile.write(from: buf)
            idx += n
        }
    }
}
