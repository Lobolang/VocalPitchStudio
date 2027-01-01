import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// 免费开源离线 AI 人声分离模型管理器（iOS CoreML ANE FP16 · Kim_Vocal_2，约 32MB）：
/// - 支持 HTTP Range 断点续传与持久化 `.part` 缓存（退出 App / 切后台 / 断网后已下载字节完整保留，重新打开一键接着下）
/// - 下载一次永久离线使用，调用 iPhone 神经网络引擎 (ANE) 本地加速，零 API 费用
@MainActor
@Observable
public final class AIModelManager {
    public var isModelReady: Bool = false
    public var useAiSeparation: Bool = true
    public var isDownloading: Bool = false
    public var downloadProgress: Double = 0.0
    public var partialDownloadedBytes: Int64 = 0
    public var expectedTotalBytes: Int64 = 33_500_000
    public var statusMessage: String?

    public var hasPartialDownload: Bool {
        !isModelReady && partialDownloadedBytes > 0
    }

    private let fm = FileManager.default
    private let downloadURL = URL(string: "https://github.com/Lobolang/VocalPitchStudio/releases/download/ai-models-v1/Kim_Vocal_2.mlmodelc.zip")!
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    public var modelsDir: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("Models", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public var compiledModelURL: URL {
        modelsDir.appendingPathComponent("Kim_Vocal_2.mlmodelc", isDirectory: true)
    }

    /// 持久化在 Documents/Models/ 下的断点缓存文件（绝不放 temporaryDirectory，避免退出 App 被清）
    public var partialZipURL: URL {
        modelsDir.appendingPathComponent("kim_vocal_2_coreml.zip.part")
    }

    public init() {
        isModelReady = checkModelExists()
        refreshPartialState()
    }

    public func refreshPartialState() {
        guard !isModelReady else {
            partialDownloadedBytes = 0
            return
        }
        let existing = currentPartialSize()
        partialDownloadedBytes = existing
        if existing > 0 {
            downloadProgress = min(0.92, Double(existing) / Double(max(1, expectedTotalBytes)) * 0.92)
            statusMessage = "已断点缓存 \(Self.formatMB(existing))，点「继续下载」接着下"
        }
    }

    private func currentPartialSize() -> Int64 {
        guard let attrs = try? fm.attributesOfItem(atPath: partialZipURL.path),
              let bytes = (attrs[.size] as? NSNumber)?.int64Value, bytes > 0 else {
            return 0
        }
        return bytes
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

    /// 在应用级 Task 中启动/续传下载（切换页面不取消，并申请 iOS 后台保活任务）
    public func startDownload() {
        guard !isDownloading else { return }
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.downloadModel()
        }
    }

    /// 手动暂停下载（完整保留已下载的 `.part` 字节，随时可断点续传）
    public func pauseDownload() {
        guard isDownloading else { return }
        activeTask?.cancel()
    }

    public func downloadModel() async {
        guard !isDownloading else { return }
        isDownloading = true

        #if canImport(UIKit)
        var bgTaskId: UIBackgroundTaskIdentifier = .invalid
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "KimVocal2Download") {
            if bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskId)
                bgTaskId = .invalid
            }
        }
        defer {
            if bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskId)
                bgTaskId = .invalid
            }
        }
        #endif

        let partURL = partialZipURL
        var existing = currentPartialSize()
        partialDownloadedBytes = existing
        downloadProgress = existing > 0 ? min(0.92, Double(existing) / Double(max(1, expectedTotalBytes)) * 0.92) : 0.0
        statusMessage = existing > 0
            ? "正在从 \(Self.formatMB(existing)) 处断点续传 CoreML AI 模型..."
            : "正在连接免费开源 AI 模型源..."

        do {
            var req = URLRequest(url: downloadURL)
            req.timeoutInterval = 45
            req.setValue("VocalAssistant/2.4", forHTTPHeaderField: "User-Agent")
            if existing > 0 {
                req.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range")
            }

            let (asyncBytes, response) = try await URLSession.shared.bytes(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw NSError(domain: "AIModelManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "模型源响应异常"])
            }

            let alreadyComplete = (http.statusCode == 416 && existing >= 25_000_000)
            if !alreadyComplete {
                guard http.statusCode == 200 || http.statusCode == 206 else {
                    throw NSError(domain: "AIModelManager", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "模型源暂未就绪 (HTTP \(http.statusCode))，请稍后重试"])
                }

                var totalExpected: Int64 = max(Int64(30_000_000), response.expectedContentLength)
                var downloaded: Int64 = 0
                if http.statusCode == 206 {
                    if let cr = http.value(forHTTPHeaderField: "Content-Range"),
                       let slash = cr.lastIndex(of: "/"),
                       let parsedTotal = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)),
                       parsedTotal > 0 {
                        totalExpected = parsedTotal
                    } else if response.expectedContentLength > 0 {
                        totalExpected = existing + response.expectedContentLength
                    }
                    downloaded = existing
                } else {
                    // 服务器返回 200（忽略 Range），从头写入
                    existing = 0
                    downloaded = 0
                    fm.createFile(atPath: partURL.path, contents: nil)
                }
                expectedTotalBytes = totalExpected

                if !fm.fileExists(atPath: partURL.path) {
                    fm.createFile(atPath: partURL.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: partURL)
                defer { try? handle.close() }
                if http.statusCode == 206 && downloaded > 0 {
                    try handle.seekToEnd()
                } else {
                    try handle.truncate(atOffset: 0)
                }

                statusMessage = "正在下载 CoreML AI 模型 (\(Self.formatMB(downloaded)) / \(Self.formatMB(totalExpected)))..."
                var buffer = Data()
                buffer.reserveCapacity(65536)

                for try await byte in asyncBytes {
                    try Task.checkCancellation()
                    buffer.append(byte)
                    if buffer.count >= 65536 {
                        try handle.write(contentsOf: buffer)
                        downloaded += Int64(buffer.count)
                        partialDownloadedBytes = downloaded
                        buffer.removeAll(keepingCapacity: true)
                        downloadProgress = min(0.92, Double(downloaded) / Double(max(1, totalExpected)) * 0.92)
                        statusMessage = "正在下载 CoreML AI 模型 (\(Self.formatMB(downloaded)) / \(Self.formatMB(totalExpected)))..."
                    }
                }
                if !buffer.isEmpty {
                    try handle.write(contentsOf: buffer)
                    downloaded += Int64(buffer.count)
                    partialDownloadedBytes = downloaded
                }
                try handle.close()
            }

            statusMessage = "正在部署本地神经网络引擎模型..."
            downloadProgress = 0.95

            let destModelsDir = modelsDir
            let targetModelDir = compiledModelURL
            do {
                try await Task.detached(priority: .userInitiated) {
                    try? FileManager.default.removeItem(at: targetModelDir)
                    try Self.extractStoredZip(zipURL: partURL, to: destModelsDir)
                }.value
            } catch {
                // 仅当完整压缩包校验损坏无法解压时才清理残损缓存，网络中断绝不清
                try? fm.removeItem(at: partURL)
                partialDownloadedBytes = 0
                throw error
            }

            try? fm.removeItem(at: partURL)
            partialDownloadedBytes = 0

            if checkModelExists() {
                isModelReady = true
                useAiSeparation = true
                downloadProgress = 1.0
                statusMessage = "✓ AI 人声分离引擎已就绪（iPhone 神经网络引擎离线加速）"
            } else {
                throw NSError(domain: "AIModelManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "模型解压不完整，请重试"])
            }
        } catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled || Task.isCancelled {
            let saved = currentPartialSize()
            partialDownloadedBytes = saved
            downloadProgress = saved > 0 ? min(0.92, Double(saved) / Double(max(1, expectedTotalBytes)) * 0.92) : 0
            statusMessage = saved > 0 ? "已暂停（已保留 \(Self.formatMB(saved))，点「继续下载」接着下）" : "已暂停下载"
        } catch {
            // 保留已下载的 .part 数据以便断点续传！
            let saved = currentPartialSize()
            partialDownloadedBytes = saved
            downloadProgress = saved > 0 ? min(0.92, Double(saved) / Double(max(1, expectedTotalBytes)) * 0.92) : 0
            isModelReady = checkModelExists()
            if saved > 0 {
                statusMessage = "下载中断（已保留 \(Self.formatMB(saved))，点「继续下载」续传）：\(error.localizedDescription)"
            } else {
                statusMessage = "下载失败：\(error.localizedDescription)"
            }
        }

        isDownloading = false
        activeTask = nil
    }

    public func deleteModel() {
        activeTask?.cancel()
        try? fm.removeItem(at: compiledModelURL)
        try? fm.removeItem(at: partialZipURL)
        partialDownloadedBytes = 0
        downloadProgress = 0
        isModelReady = false
        statusMessage = "已清理本地 AI 模型缓存"
    }

    public nonisolated static func formatMB(_ bytes: Int64) -> String {
        let mb = Double(max(0, bytes)) / 1_048_576.0
        return mb >= 0.1 ? String(format: "%.1fMB", mb) : "\(max(1, bytes / 1024))KB"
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