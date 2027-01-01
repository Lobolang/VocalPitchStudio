import SwiftUI
import UniformTypeIdentifiers

/// 曲库与歌曲导入页：
/// - 支持从「文件 / iCloud / 隔空投送」导入任意 mp3 / m4a / wav / flac 歌曲，离线去伴奏并提取参考音高轨
/// - 支持为每首歌一键导入绑定 `.lrc` 歌词文件
/// - 点击已解析歌曲直接进入 KTV 跟唱工作台
struct SongLibraryView: View {
    @Environment(SongLibraryStore.self) private var library
    @State private var showAudioImporter = false
    @State private var showOnlineSearch = false
    @State private var lrcTargetSong: SongPackage?
    @State private var activeSingSong: SongPackage?

    var body: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()

                VStack(spacing: 12) {
                    // 免费离线 AI 人声分离引擎状态卡（Kim_Vocal_2 CoreML ANE）
                    aiEngineBanner
                        .padding(.horizontal)

                    if library.isImporting {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .tint(KTVTheme.neonCyan)
                                    Text(
                                        (library.importingTitle?.isEmpty == false)
                                            ? "🎵 正在解析：《\(library.importingTitle!)》"
                                            : "🎵 正在解析歌曲..."
                                    )
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    Spacer()
                                    Text("\(Int(library.importProgress.fraction * 100))%")
                                        .font(.caption.bold().monospacedDigit())
                                        .foregroundStyle(KTVTheme.neonCyan)
                                }
                                if !library.importProgress.stage.isEmpty {
                                    Text(library.importProgress.stage)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.white.opacity(0.82))
                                        .lineLimit(2)
                                }
                                ProgressView(value: library.importProgress.fraction)
                                    .tint(KTVTheme.neonPink)
                                HStack {
                                    Text("支持断点续传：切页或退出后已下载数据自动保留。")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if library.activeImportJobId != nil {
                                        Button(library.isPausingImport ? "暂停中..." : "暂停保留") {
                                            library.pauseCurrentImport()
                                        }
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(KTVTheme.neonAmber.opacity(0.22), in: Capsule())
                                        .foregroundStyle(KTVTheme.neonAmber)
                                        .buttonStyle(.plain)
                                        .disabled(library.isPausingImport)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal)
                    }

                    // v2.4.6 未完成下载/分离断点恢复卡（中途退出 App 或暂停后一键接着下/接着分离）
                    let resumableJobs = library.pendingImports.filter { $0.id != library.activeImportJobId }
                    if !resumableJobs.isEmpty {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.clockwise.circle.fill")
                                        .foregroundStyle(KTVTheme.neonAmber)
                                    Text("未完成的下载（已保留断点数据）")
                                        .font(.caption.bold())
                                        .foregroundStyle(KTVTheme.neonAmber)
                                    Spacer()
                                }
                                ForEach(resumableJobs) { job in
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(job.artist.isEmpty ? job.title : "\(job.artist) - \(job.title)")
                                                .font(.caption.bold())
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            Text(job.statusSummary)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Button {
                                            library.resumePendingImport(job)
                                        } label: {
                                            Text("▶ 继续")
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(KTVTheme.accentGradient, in: Capsule())
                                                .foregroundStyle(.white)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(library.isImporting)
                                        .opacity(library.isImporting ? 0.45 : 1.0)

                                        Button {
                                            library.discardPendingImport(job)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(8)
                                    .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))
                                }
                            }
                        }
                        .padding(.horizontal)
                    }

                    if let status = library.statusMessage {
                        HStack(spacing: 8) {
                            if library.refiningSongId != nil {
                                ProgressView()
                                    .scaleEffect(0.8)
                                    .tint(KTVTheme.neonCyan)
                            }
                            Text(status)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(library.refiningSongId != nil ? KTVTheme.neonCyan : KTVTheme.neonGreen)
                            Spacer()
                            if library.refiningSongId == nil {
                                Button {
                                    library.statusMessage = nil
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            (library.refiningSongId != nil ? KTVTheme.neonCyan : KTVTheme.neonGreen).opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .padding(.horizontal)
                    }

                    if let err = library.errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(KTVTheme.neonRed)
                            .padding(.horizontal)
                    }

                    if library.songs.isEmpty && !library.isImporting {
                        Spacer()
                        VStack(spacing: 16) {
                            Image(systemName: "waveform.badge.plus")
                                .font(.system(size: 56))
                                .foregroundStyle(KTVTheme.accentGradient)
                            Text("导入一首你喜欢的歌曲")
                                .font(.title3.bold())
                            Text("支持 MP3 / M4A / WAV / FLAC\n自动在手机本地过滤背景音乐、提取原唱音高线，并支持导入 .lrc 歌词同步跟唱。")
                                .font(.footnote)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 32)
                            HStack(spacing: 12) {
                                Button {
                                    showOnlineSearch = true
                                } label: {
                                    Label("在线搜歌", systemImage: "magnifyingglass")
                                        .fontWeight(.bold)
                                        .padding(.horizontal, 20)
                                        .padding(.vertical, 13)
                                        .background(KTVTheme.accentGradient)
                                        .foregroundStyle(.white)
                                        .clipShape(Capsule())
                                }
                                Button {
                                    showAudioImporter = true
                                } label: {
                                    Label("本地导入", systemImage: "square.and.arrow.down")
                                        .fontWeight(.bold)
                                        .padding(.horizontal, 20)
                                        .padding(.vertical, 13)
                                        .background(Color.white.opacity(0.14))
                                        .foregroundStyle(.white)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        Spacer()
                    } else {
                        List {
                            ForEach(library.songs) { song in
                                songRow(song)
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .swipeActions(edge: .trailing) {
                                        Button(role: .destructive) {
                                            library.deleteSong(song)
                                        } label: {
                                            Label("删除", systemImage: "trash")
                                        }
                                    }
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                    }
                }
            }
            .navigationTitle("离线曲库")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showOnlineSearch = true
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "magnifyingglass")
                            Text("搜歌")
                        }
                        .font(.caption.bold())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(KTVTheme.neonPink.opacity(0.24), in: Capsule())
                        .foregroundStyle(KTVTheme.neonPink)
                    }

                    Button {
                        showAudioImporter = true
                    } label: {
                        Label("导入歌曲", systemImage: "plus.circle.fill")
                            .foregroundStyle(KTVTheme.neonCyan)
                    }
                    .disabled(library.isImporting)
                }
            }
            .sheet(isPresented: $showOnlineSearch) {
                OnlineSongSearchView()
            }
            .fileImporter(
                isPresented: $showAudioImporter,
                allowedContentTypes: [
                    .audio,
                    .mp3,
                    .wav,
                    .mpeg4Audio,
                    .aiff,
                    UTType(filenameExtension: "flac") ?? .audio,
                    UTType("org.xiph.flac") ?? .audio
                ],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    Task { await library.importSong(from: url) }
                }
            }
            .fileImporter(
                isPresented: Binding(
                    get: { lrcTargetSong != nil },
                    set: { if !$0 { lrcTargetSong = nil } }
                ),
                allowedContentTypes: [.plainText, UTType(filenameExtension: "lrc") ?? .text],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first, let song = lrcTargetSong {
                    library.attachLRC(from: url, to: song)
                }
                lrcTargetSong = nil
            }
            .fullScreenCover(item: $activeSingSong) { song in
                SingStudioView(song: song)
            }
        }
    }

    @ViewBuilder
    private func songRow(_ song: SongPackage) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(song.title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        HStack(spacing: 8) {
                            Text(formatDuration(song.duration))
                            Text("·")
                            Text(song.estimatedKey)
                            Text("·")
                            Text("\(Int(song.estimatedBpm)) BPM")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()

                    Button {
                        activeSingSong = song
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "mic.fill")
                            Text("去唱")
                                .fontWeight(.bold)
                        }
                        .font(.subheadline)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(KTVTheme.accentGradient)
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 8) {
                    badge(
                        text: (song.separationMode == "ai_mdx" || song.separationMode == "coreml_mdx") ? "🧠 AI无痕伴奏" : "DSP伴奏",
                        color: (song.separationMode == "ai_mdx" || song.separationMode == "coreml_mdx") ? KTVTheme.neonGreen : KTVTheme.neonAmber
                    )
                    badge(
                        text: song.hasLyrics ? "✓ 同步歌词就绪" : "无内嵌歌词",
                        color: song.hasLyrics ? KTVTheme.neonCyan : .gray
                    )
                    Spacer()
                    if library.aiModelManager.isModelReady && song.separationMode != "ai_mdx" && !library.isImporting {
                        Button {
                            Task { await library.reseparateWithAi(song) }
                        } label: {
                            Text("AI重分离")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(KTVTheme.neonPink)
                        }
                        .buttonStyle(.plain)
                    } else if (song.separationMode == "ai_mdx" || song.separationMode == "coreml_mdx") && !library.isImporting {
                        let isRefiningThis = (library.refiningSongId == song.id)
                        Button {
                            guard library.refiningSongId == nil else { return }
                            Task { _ = await library.reanalyzeSongFromSeparatedStems(song, showUserFeedback: true) }
                        } label: {
                            HStack(spacing: 4) {
                                if isRefiningThis {
                                    ProgressView()
                                        .scaleEffect(0.65)
                                        .tint(KTVTheme.neonAmber)
                                }
                                Text(isRefiningThis ? "精修中…" : "精修制谱")
                            }
                            .font(.caption.weight(.bold))
                            .foregroundStyle(KTVTheme.neonAmber)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(KTVTheme.neonAmber.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(library.refiningSongId != nil)
                    }
                    if !song.hasLyrics {
                        Button {
                            Task { _ = await library.searchOnlineLyrics(for: song) }
                        } label: {
                            Label("搜歌词", systemImage: "magnifyingglass")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(KTVTheme.neonGreen)
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        lrcTargetSong = song
                    } label: {
                        Label(song.hasLyrics ? "更换 LRC" : "导入 LRC", systemImage: "text.quote")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(KTVTheme.neonCyan)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var aiEngineBanner: some View {
        let ai = library.aiModelManager
        return GlassCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ai.isModelReady ? "🧠 AI 人声分离引擎 · 已就绪" : "🧠 免费离线 AI 人声分离 (Kim_Vocal_2)")
                            .font(.subheadline.bold())
                            .foregroundStyle(ai.isModelReady ? KTVTheme.neonGreen : .white)
                        Text(ai.statusMessage ?? (ai.isModelReady ? "iPhone 神经网络引擎离线加速 · 99% 无痕消原声" : "免费下载一次 (~32MB) 永久离线使用，彻底消除背景原声"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if ai.isModelReady {
                        Button {
                            ai.useAiSeparation.toggle()
                        } label: {
                            Text(ai.useAiSeparation ? "AI已开启" : "快速DSP")
                                .font(.caption2.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(ai.useAiSeparation ? KTVTheme.neonGreen : Color.white.opacity(0.14), in: Capsule())
                                .foregroundStyle(ai.useAiSeparation ? .black : .white)
                        }
                        .buttonStyle(.plain)
                    } else if ai.isDownloading {
                        Button {
                            ai.pauseDownload()
                        } label: {
                            Text("暂停 \(Int(ai.downloadProgress * 100))%")
                                .font(.caption2.bold().monospacedDigit())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(KTVTheme.neonAmber.opacity(0.22), in: Capsule())
                                .foregroundStyle(KTVTheme.neonAmber)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            ai.startDownload()
                        } label: {
                            Text(ai.hasPartialDownload ? "继续下载" : "免费下载")
                                .font(.caption2.bold())
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(KTVTheme.accentGradient, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                if ai.isDownloading || ai.hasPartialDownload {
                    ProgressView(value: ai.downloadProgress)
                        .tint(ai.isDownloading ? KTVTheme.neonCyan : KTVTheme.neonAmber)
                }
            }
        }
    }

    private func badge(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.18))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    private func formatDuration(_ sec: Double) -> String {
        let total = max(0, Int(sec))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
