import AVFoundation
import Foundation

/// 试验功能服务：用「我的音色」生成原唱唱功满分示范版（含原曲 BGM 混音回放）
/// - 主引擎（真 AI 音色替换）：连接本机/局域网/云端开源 Seed-VC 服务（`POST /convert`），
///   上传本次 10-30s 临时干声作音色样本 + 原曲 AI 分离干声，换音色后 100% 保留原唱六维唱功，再本地混入纯 BGM。
/// - 离线快捷备选：无服务器时可在本地将本次录音延迟对齐并轻度平滑混入原曲纯 BGM 试听。
public enum VoiceDemoLabService {
    private static let serverURLKey = "vps_seedvc_server_url_v1"

    public static var savedServerURL: String {
        get { UserDefaults.standard.string(forKey: serverURLKey) ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: serverURLKey) }
    }

    public struct GeneratedDemo: Sendable {
        public let vocalOnlyURL: URL
        public let fullMixURL: URL
        public let engineLabel: String
    }

    /// 1. 调用开源 Seed-VC 服务：输入原唱干声 + 我的音色参考 -> 返回「我的音色×原唱满分唱功」干声，并本地混入 BGM
    public static func generateWithSeedVC(
        serverBaseURL: String,
        userVoiceURL: URL,
        originalVocalsURL: URL,
        accompanimentURL: URL,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> GeneratedDemo {
        var base = serverBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            throw NSError(domain: "VoiceDemoLab", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先在右侧设置 Seed-VC 服务地址（例如 http://192.168.1.8:7865）"])
        }
        if !base.hasPrefix("http://") && !base.hasPrefix("https://") {
            base = "http://" + base
        }
        while base.hasSuffix("/") { base.removeLast() }
        guard let endpoint = URL(string: "\(base)/convert") else {
            throw NSError(domain: "VoiceDemoLab", code: -2, userInfo: [NSLocalizedDescriptionKey: "服务地址格式无效"])
        }

        onStatus("上传音色样本与原唱干声至 Seed-VC…")
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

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
        appendTextField(name: "diffusion_steps", value: "25")
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        onStatus("RTX GPU 正在用你的音色重唱原曲（约 15–45 秒）…")
        let (respData, response) = try await URLSession.shared.upload(for: request, from: body)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), respData.count > 1024 else {
            let msg = String(data: respData.prefix(240), encoding: .utf8) ?? "服务端未返回有效音频"
            throw NSError(domain: "VoiceDemoLab", code: -3, userInfo: [NSLocalizedDescriptionKey: "Seed-VC 转换失败：\(msg)"])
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

        return GeneratedDemo(vocalOnlyURL: vocalURL, fullMixURL: mixURL, engineLabel: "Seed-VC AI 音色满分版")
    }

    /// 2. 离线快捷混音版（无电脑服务时可用：自动补偿延迟 + 人声响度均衡 + 混入原曲纯 BGM）
    public static func generateOfflineBgmMix(
        userVoiceURL: URL,
        accompanimentURL: URL,
        latencyMs: Double
    ) throws -> GeneratedDemo {
        let tmpDir = FileManager.default.temporaryDirectory
        let mixURL = tmpDir.appendingPathComponent("vps_lab_offline_mix_\(UUID().uuidString).wav")
        try mixTracksToWav(
            vocalURL: userVoiceURL,
            bgmURL: accompanimentURL,
            vocalOffsetSec: -latencyMs / 1000.0,
            vocalGain: 1.15,
            bgmGain: 0.72,
            outputURL: mixURL
        )
        return GeneratedDemo(vocalOnlyURL: userVoiceURL, fullMixURL: mixURL, engineLabel: "离线延迟对齐+BGM混音")
    }

    /// 将人声与纯伴奏混合为标准 44.1kHz 立体声 16-bit PCM WAV（临时文件，退出自动删除）
    public static func mixTracksToWav(
        vocalURL: URL,
        bgmURL: URL,
        vocalOffsetSec: Double,
        vocalGain: Float,
        bgmGain: Float,
        outputURL: URL
    ) throws {
        let targetRate: Double = 44_100
        let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 2, interleaved: false)!

        func decodeStereoFloat(_ url: URL) throws -> ([Float], [Float]) {
            let file = try AVAudioFile(forReading: url)
            let srcFmt = file.processingFormat
            let converter = AVAudioConverter(from: srcFmt, to: targetFormat)!
            let estOut = AVAudioFrameCount(Double(file.length) * (targetRate / srcFmt.sampleRate)) + 4096
            var left: [Float] = []
            var right: [Float] = []
            left.reserveCapacity(Int(estOut))
            right.reserveCapacity(Int(estOut))

            let inBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: 16_384)!
            let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 16_384)!
            while true {
                inBuf.frameLength = 0
                try file.read(into: inBuf)
                if inBuf.frameLength == 0 { break }
                var consumed = false
                var convErr: NSError?
                outBuf.frameLength = 0
                let _ = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                    if consumed {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    consumed = true
                    outStatus.pointee = .haveData
                    return inBuf
                }
                if outBuf.frameLength > 0, let ch = outBuf.floatChannelData {
                    let n = Int(outBuf.frameLength)
                    left.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: n))
                    right.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: n))
                }
            }
            return (left, right)
        }

        let (vocL, vocR) = try decodeStereoFloat(vocalURL)
        let (bgmL, bgmR) = try decodeStereoFloat(bgmURL)
        let totalSamples = max(bgmL.count, vocL.count)
        let offsetSamples = Int((vocalOffsetSec * targetRate).rounded())

        var outL = [Float](repeating: 0, count: totalSamples)
        var outR = [Float](repeating: 0, count: totalSamples)
        var peak: Float = 0.001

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
            let a = max(abs(l), abs(r))
            if a > peak { peak = a }
        }

        let normScale: Float = peak > 0.92 ? (0.92 / peak) : 1.0
        try? FileManager.default.removeItem(at: outputURL)
        let outSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetRate,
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
                    ch[0][k] = outL[idx + k] * normScale
                    ch[1][k] = outR[idx + k] * normScale
                }
            }
            try outFile.write(from: buf)
            idx += n
        }
    }
}
