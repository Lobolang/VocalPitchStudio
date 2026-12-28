import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// 支持从系统相册直接选择视频文件（MP4 / MOV）的轻量 Transferable
private struct PickedVideoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { video in
            SentTransferredFile(video.url)
        } importing: { received in
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked_live_\(UUID().uuidString).\(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)")
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: received.file, to: dst)
            return PickedVideoFile(url: dst)
        }
    }
}

/// 第 4 个独立扩展 Tab：「✨ AI 扩展工坊」
/// - 集中管理 4 大可选 AI 扩展（SwiftF0 端侧神经音高 / Live 视频与录音扒唱 / 外放干声 AI 提纯 / 大模型声乐私教 API）
/// - 所有开关独立隔离，关闭后完全不影响原有练声仪、曲库 K 歌与唱功报告体验
struct AIExtensionsHubView: View {
    @Environment(SongLibraryStore.self) private var library
    @State private var settings = AIExtensionSettings.shared
    @State private var liveStore = LiveAnalysisStore.shared

    @State private var showFileImporter = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var activeLiveItem: LiveAnalysisItem?
    @State private var showCoachConfigSheet = false
    @State private var testStatusText: String?
    @State private var isTestingCoach = false

    var body: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 14) {
                        // 1. 端侧离线 AI 模型中心（Kim_Vocal_2 + SwiftF0 内置 116KB 神经音高）
                        onDeviceModelsCard

                        // 2. 任意录音 / Live 视频「AI 拆音高 + 扒唱分析」
                        liveAnalysisHubCard

                        // 3. 外放录歌「AI 提纯干声 + 高精复盘」开关
                        speakerPurifyCard

                        // 4. 大模型 API「AI 声乐私教 1 对 1 点评」配置
                        aiCoachCard
                    }
                    .padding()
                }
            }
            .navigationTitle("✨ AI 扩展工坊")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Text("原功能零侵入")
                        .font(.caption2.bold())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(KTVTheme.neonGreen.opacity(0.18), in: Capsule())
                        .foregroundStyle(KTVTheme.neonGreen)
                }
            }
            .navigationDestination(item: $activeLiveItem) { item in
                LiveAnalysisView(item: item)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [
                    .audio, .movie, .mpeg4Movie, .quickTimeMovie,
                    UTType(filenameExtension: "flac") ?? .audio,
                    UTType(filenameExtension: "mp3") ?? .audio,
                    UTType(filenameExtension: "m4a") ?? .audio,
                    UTType(filenameExtension: "wav") ?? .audio
                ],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    let ext = url.pathExtension.lowercased()
                    let isVid = ["mp4", "mov", "m4v", "3gp", "avi"].contains(ext)
                    Task {
                        if let item = await liveStore.analyzeMedia(
                            from: url,
                            isVideo: isVid,
                            aiModelURL: library.aiModelManager.activeModelURL()
                        ) {
                            activeLiveItem = item
                        }
                    }
                }
            }
            .onChange(of: selectedPhotoItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    defer { selectedPhotoItem = nil }
                    if let picked = try? await newItem.loadTransferable(type: PickedVideoFile.self) {
                        let stamp = Self.shortTimeTitle()
                        if let item = await liveStore.analyzeMedia(
                            from: picked.url,
                            suggestedTitle: "相册现场视频 \(stamp)",
                            isVideo: true,
                            aiModelURL: library.aiModelManager.activeModelURL()
                        ) {
                            activeLiveItem = item
                        }
                        try? FileManager.default.removeItem(at: picked.url)
                    } else {
                        liveStore.errorMessage = "无法读取所选相册视频，请重试或从「文件」导入"
                    }
                }
            }
            .sheet(isPresented: $showCoachConfigSheet) {
                coachConfigSheet
            }
        }
    }

    // MARK: - 1. 端侧离线 AI 模型中心
    private var onDeviceModelsCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Label("端侧离线 AI 模型", systemImage: "cpu")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Spacer()
                    Text("本地加速 · 零费用")
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(KTVTheme.neonCyan.opacity(0.2), in: Capsule())
                        .foregroundStyle(KTVTheme.neonCyan)
                }

                // Kim_Vocal_2 状态行
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Kim_Vocal_2 人声分离")
                            .font(.subheadline.weight(.semibold))
                        Text(library.aiModelManager.isModelReady
                             ? "已部署 CoreML ANE · 负责歌曲伴奏分离与外放干声提纯"
                             : "未下载（约 32MB），建议下载以解锁最高精度分离与提纯")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if library.aiModelManager.isModelReady {
                        Text("✓ 已就绪")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(KTVTheme.neonGreen.opacity(0.2), in: Capsule())
                            .foregroundStyle(KTVTheme.neonGreen)
                    } else if library.aiModelManager.isDownloading {
                        ProgressView(value: library.aiModelManager.downloadProgress)
                            .frame(width: 60)
                            .tint(KTVTheme.neonCyan)
                    } else {
                        Button("下载") {
                            Task { await library.aiModelManager.downloadModel() }
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(KTVTheme.accentGradient, in: Capsule())
                        .foregroundStyle(.white)
                        .buttonStyle(.plain)
                    }
                }

                Divider().overlay(Color.white.opacity(0.1))

                // SwiftF0 内置神经音高模型行
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("SwiftF0 轻量神经音高")
                                .font(.subheadline.weight(.semibold))
                            Text(SwiftF0Engine.shared.isAvailable ? "内置 \(SwiftF0Engine.shared.modelSizeKB)KB" : "未找到权重")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(KTVTheme.neonPink.opacity(0.22), in: Capsule())
                                .foregroundStyle(KTVTheme.neonPink)
                        }
                        Text("端侧神经 F0 网络 · 轻声气声、强混嘶吼与和声干扰下更稳，随时可关回 SWIPE+MPM")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $settings.enableNeuralF0)
                        .labelsHidden()
                        .tint(KTVTheme.neonGreen)
                }

                if settings.enableNeuralF0 {
                    HStack(spacing: 8) {
                        subToggleChip(
                            title: "用于离线精修制谱",
                            active: settings.useNeuralF0ForReference
                        ) { settings.useNeuralF0ForReference.toggle() }

                        subToggleChip(
                            title: "用于复盘高精重算",
                            active: settings.useNeuralF0ForReview
                        ) { settings.useNeuralF0ForReview.toggle() }
                    }
                }
            }
        }
    }

    // MARK: - 2. 任意录音 / Live 视频 AI 扒唱分析
    private var liveAnalysisHubCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Label("Live 视频 / 录音 AI 扒唱", systemImage: "film.stack")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Spacer()
                    Text("独立工具")
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(KTVTheme.neonPink.opacity(0.2), in: Capsule())
                        .foregroundStyle(KTVTheme.neonPink)
                }

                Text("导入相册里的演唱会/KTV 录像（MP4/MOV）或任意翻唱音频，自动用本地 AI 剥离乐队掌声、提取神经音高曲线、识别假声颤音与真实音域，并支持直接关联曲库原曲打 1000 分。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if liveStore.isAnalyzing {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            ProgressView().tint(KTVTheme.neonCyan).scaleEffect(0.85)
                            Text(liveStore.progress.stage)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(KTVTheme.neonCyan)
                            Spacer()
                            Text("\(Int(liveStore.progress.fraction * 100))%")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: liveStore.progress.fraction)
                            .tint(KTVTheme.neonPink)
                    }
                    .padding(10)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                } else {
                    HStack(spacing: 10) {
                        PhotosPicker(selection: $selectedPhotoItem, matching: .videos) {
                            Label("选相册视频", systemImage: "video.badge.plus")
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(KTVTheme.accentGradient, in: RoundedRectangle(cornerRadius: 11))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)

                        Button {
                            showFileImporter = true
                        } label: {
                            Label("导文件音/视频", systemImage: "folder.badge.plus")
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 11))
                                .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.white.opacity(0.18), lineWidth: 1))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if let err = liveStore.errorMessage {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(KTVTheme.neonRed)
                }

                if !liveStore.items.isEmpty {
                    Divider().overlay(Color.white.opacity(0.1))
                    Text("已扒唱记录（\(liveStore.items.count)）")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)

                    ForEach(liveStore.items) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.sourceType == "video" ? "video.fill" : "waveform")
                                .foregroundStyle(KTVTheme.neonCyan)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.caption.bold())
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text("\(item.profile.lowestNote)–\(item.profile.highestNote) · 假声 \(item.profile.falsettoRatioPercent)% · 颤音 \(item.profile.vibratoCount) 次 · \(item.profile.pitchEngine)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button {
                                activeLiveItem = item
                            } label: {
                                Text("查看")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(KTVTheme.neonCyan.opacity(0.22), in: Capsule())
                                    .foregroundStyle(KTVTheme.neonCyan)
                            }
                            .buttonStyle(.plain)

                            Button {
                                liveStore.deleteItem(item)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption2)
                                    .foregroundStyle(KTVTheme.neonRed.opacity(0.85))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(8)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
        }
    }

    // MARK: - 3. 外放录歌 AI 提纯干声与轻声门限
    private var speakerPurifyCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("外放录歌 AI 提纯干声", systemImage: "wand.and.stars")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Spacer()
                    Toggle("", isOn: $settings.enableSpeakerPurifyExtension)
                        .labelsHidden()
                        .tint(KTVTheme.neonGreen)
                }

                Text("开启后，在唱功复盘页顶部出现「✨ AI 提纯重算」按钮：用 Kim_Vocal_2 剥离外放伴奏串音、生成纯净干声并用神经 F0 重算高精分，与原始成绩自由切换对比，绝不覆盖原报告。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Divider().overlay(Color.white.opacity(0.1))

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("外放轻声 / 气声友好门限")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("默认关闭；开启后将外放收音门限放宽 10dB，轻声气声更容易录进（建议搭配唱后 AI 提纯使用）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $settings.enableSoftVoiceSpeakerGate)
                        .labelsHidden()
                        .tint(KTVTheme.neonAmber)
                }
            }
        }
    }

    // MARK: - 4. 大模型 API「AI 声乐私教」配置
    private var aiCoachCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("AI 声乐私教 API", systemImage: "graduationcap.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Spacer()
                    Text(settings.isCoachConfigured ? "● 已配置" : "未配置")
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (settings.isCoachConfigured ? KTVTheme.neonGreen : Color.white.opacity(0.14)).opacity(0.22),
                            in: Capsule()
                        )
                        .foregroundStyle(settings.isCoachConfigured ? KTVTheme.neonGreen : .secondary)
                }

                Text("兼容 OpenAI 协议（DeepSeek / 通义千问 / Gemini / OpenAI / 自定义），密钥仅存于本机。配置后在复盘页「六维雷达与诊断」底部即可一键生成 1 对 1 私教点评与多轮追问。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(settings.coachProvider.displayName) · \(settings.coachModelName)")
                            .font(.caption.bold())
                            .foregroundStyle(KTVTheme.neonCyan)
                        Text(settings.maskedAPIKey)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        showCoachConfigSheet = true
                    } label: {
                        Text("配置 API ›")
                            .font(.caption.bold())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.purple.opacity(0.28), in: Capsule())
                            .overlay(Capsule().stroke(Color.purple.opacity(0.6), lineWidth: 1))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var coachConfigSheet: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()
                Form {
                    Section("快捷选择模型服务商") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(AICoachProviderPreset.allCases) { preset in
                                    Button {
                                        settings.selectProviderPreset(preset)
                                        testStatusText = nil
                                    } label: {
                                        Text(preset.displayName)
                                            .font(.caption.bold())
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 6)
                                            .background(
                                                settings.coachProvider == preset ? KTVTheme.neonCyan.opacity(0.28) : Color.white.opacity(0.08),
                                                in: Capsule()
                                            )
                                            .foregroundStyle(settings.coachProvider == preset ? KTVTheme.neonCyan : .white)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .listRowBackground(KTVTheme.cardBg)

                    Section("接口参数（OpenAI 兼容格式）") {
                        TextField("Base URL（如 https://api.deepseek.com/v1）", text: $settings.coachBaseURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                        TextField("模型名称（如 deepseek-chat / qwen-plus）", text: $settings.coachModelName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                        SecureField("API Key（仅存本机钥匙串，不上传第三方）", text: $settings.coachAPIKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                    }
                    .listRowBackground(KTVTheme.cardBg)

                    Section("连通性测试") {
                        Button {
                            testStatusText = nil
                            isTestingCoach = true
                            let snap = AIExtensionSettings.currentSnapshot
                            Task {
                                do {
                                    let msg = try await AIVocalCoachService.testConnection(config: snap)
                                    await MainActor.run {
                                        testStatusText = msg
                                        isTestingCoach = false
                                    }
                                } catch {
                                    await MainActor.run {
                                        testStatusText = "✗ \(error.localizedDescription)"
                                        isTestingCoach = false
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                if isTestingCoach {
                                    ProgressView().tint(KTVTheme.neonCyan).scaleEffect(0.85)
                                } else {
                                    Image(systemName: "bolt.horizontal.circle.fill")
                                }
                                Text(isTestingCoach ? "正在测试连通性..." : "测试 API 连通性")
                                    .fontWeight(.bold)
                            }
                            .foregroundStyle(KTVTheme.neonCyan)
                        }
                        .disabled(isTestingCoach)

                        if let status = testStatusText {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(status.hasPrefix("✓") ? KTVTheme.neonGreen : KTVTheme.neonRed)
                        }
                    }
                    .listRowBackground(KTVTheme.cardBg)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("AI 声乐私教 API 配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showCoachConfigSheet = false }
                        .bold()
                }
            }
        }
    }

    private func subToggleChip(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: active ? "checkmark.circle.fill" : "circle")
                Text(title)
            }
            .font(.caption2.bold())
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(active ? KTVTheme.neonCyan.opacity(0.22) : Color.white.opacity(0.08), in: Capsule())
            .foregroundStyle(active ? KTVTheme.neonCyan : .secondary)
        }
        .buttonStyle(.plain)
    }

    private static func shortTimeTitle() -> String {
        let f = DateFormatter()
        f.dateFormat = "MMdd-HHmm"
        return f.string(from: Date())
    }
}
