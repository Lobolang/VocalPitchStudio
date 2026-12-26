import Foundation
import Observation

/// 免费开源离线 AI 人声分离模型管理器（iOS CoreML ANE FP16 · Kim_Vocal_2，约 32MB）：
/// - 从 GitHub Release 一键免费下载并纯 Swift 解压到 Documents/Models/Kim_Vocal_2.mlmodelc
/// - 下载一次永久离线使用，调用 iPhone 神经网络引擎 (ANE) 本地加速，零 API 费用
@MainActor
@Observable
public final class AIModelManager {
    public var isModelReady: Bool = false
    public var useAiSeparation: Bool = true
    public var isDownloading: Bool = false
    public var downloadProgress: Double = 0.0
    public var statusMessage: String?

    private let fm = FileManager.default
    private let downloadURL = URL(string: "https://github.com/Lobolang/VocalPitchStudio/releases/download/ai-models-v1/Kim_Vocal_2.mlmodelc.zip")!

    public var modelsDir: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("Models", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public var compiledModelURL: URL {
        modelsDir.appendingPathComponent("Kim_Vocal_2.mlmodelc", isDirectory: true)
    }

    public init() {
        isModelReady = checkModelExists()
    }

    public func checkModelExists() -> Bool {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: compiledModelURL.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let contents = (try? fm.contentsOfDirectory(atPath: compiledModelURL.path)) ?? []
        return !contents.isEmpty
    }

    public func activeModelURL() -> URL? {
        guard useAiSeparation && checkModelExists() else { return nil }
        return compiledModelURL
    }

    public func downloadModel() async {
        guard !isDownloading else { return }
        isDownloading = true
        downloadProgress = 0.0
        statusMessage = "正在连接免费开源 AI 模型源..."

        let tempZip = fm.temporaryDirectory.appendingPathComponent("kim_vocal_2_coreml.zip")
        try? fm.removeItem(at: tempZip)

        do {
            var req = URLRequest(url: downloadURL)
            req.timeoutInterval = 45
            req.setValue("VocalAssistant/1.5", forHTTPHeaderField: "User-Agent")

            let (asyncBytes, response) = try await URLSession.shared.bytes(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw NSError(domain: "AIModelManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "模型源暂未就绪，请稍后重试"])
            }

            let expected = max(Int64(30_000_000), response.expectedContentLength)
            fm.createFile(atPath: tempZip.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tempZip)
            defer { try? handle.close() }

            statusMessage = "正在下载 CoreML AI 模型 (约 32MB)..."
            var downloaded: Int64 = 0
            var buffer = Data()
            buffer.reserveCapacity(65536)

            for try await byte in asyncBytes {
                buffer.append(byte)
                if buffer.count >= 65536 {
                    try handle.write(contentsOf: buffer)
                    downloaded += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    downloadProgress = min(0.92, Double(downloaded) / Double(expected) * 0.92)
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
                downloaded += Int64(buffer.count)
            }
            try handle.close()

            statusMessage = "正在部署本地神经网络引擎模型..."
            downloadProgress = 0.95

            let destModelsDir = modelsDir
            let targetModelDir = compiledModelURL
            try await Task.detached(priority: .userInitiated) {
                try? FileManager.default.removeItem(at: targetModelDir)
                try Self.extractStoredZip(zipURL: tempZip, to: destModelsDir)
            }.value

            try? fm.removeItem(at: tempZip)

            if checkModelExists() {
                isModelReady = true
                useAiSeparation = true
                downloadProgress = 1.0
                statusMessage = "✓ AI 人声分离引擎已就绪（iPhone 神经网络引擎离线加速）"
            } else {
                throw NSError(domain: "AIModelManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "模型解压不完整，请重试"])
            }
        } catch {
            try? fm.removeItem(at: tempZip)
            isModelReady = checkModelExists()
            statusMessage = "下载失败：\(error.localizedDescription)"
        }

        isDownloading = false
    }

    public func deleteModel() {
        try? fm.removeItem(at: compiledModelURL)
        isModelReady = false
        statusMessage = "已清理本地 AI 模型缓存"
    }

    /// 零依赖纯 Swift 解压 ZIP_STORED（无压缩直存）模型包
    private nonisolated static func extractStoredZip(zipURL: URL, to destinationDir: URL) throws {
        let data = try Data(contentsOf: zipURL, options: .mappedIfSafe)
        let count = data.count
        var offset = 0
        let fm = FileManager.default

        func readUInt16LE(_ pos: Int) -> Int {
            Int(data[pos]) | (Int(data[pos + 1]) << 8)
        }
        func readUInt32LE(_ pos: Int) -> Int {
            Int(data[pos]) | (Int(data[pos + 1]) << 8) | (Int(data[pos + 2]) << 16) | (Int(data[pos + 3]) << 24)
        }

        while offset + 30 <= count {
            // Local file header signature: 0x04034b50 ("PK\x03\x04")
            let sig = readUInt32LE(offset)
            if sig != 0x04034B50 { break }

            let compression = readUInt16LE(offset + 8)
            let compSize = readUInt32LE(offset + 18)
            let nameLen = readUInt16LE(offset + 26)
            let extraLen = readUInt16LE(offset + 28)

            let nameStart = offset + 30
            let nameEnd = nameStart + nameLen
            guard nameEnd + extraLen <= count else { break }

            let relPath = String(data: data.subdata(in: nameStart..<nameEnd), encoding: .utf8) ?? ""
            let dataStart = nameEnd + extraLen
            let dataEnd = dataStart + compSize
            guard dataEnd <= count else { break }

            // 防路径穿越
            if !relPath.isEmpty && !relPath.contains("..") {
                let outURL = destinationDir.appendingPathComponent(relPath)
                if relPath.hasSuffix("/") {
                    try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
                } else {
                    guard compression == 0 else {
                        throw NSError(domain: "AIModelManager", code: -3, userInfo: [NSLocalizedDescriptionKey: "不支持压缩方式 \(compression)"])
                    }
                    try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let fileSlice = data.subdata(in: dataStart..<dataEnd)
                    try fileSlice.write(to: outURL, options: .atomic)
                }
            }
            offset = dataEnd
        }
    }
}