import SwiftUI

/// 在线搜歌与一键下载自动分离弹窗（默认 GD音乐台 网易云/JOOX 双源 + 支持自定义 Meting 音源 / 音频直链）
struct OnlineSongSearchView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(SongLibraryStore.self) private var library

    @State private var keyword: String = ""
    @State private var selectedSource: OnlineMusicSource = .netease
    @State private var results: [OnlineSongItem] = []
    @State private var isSearching: Bool = false
    @State private var searchError: String?
    @State private var lastSearchDate: Date = .distantPast

    // 自定义音源 & 直链设置区
    @State private var showSettings: Bool = false
    @State private var customApiText: String = OnlineMusicService.apiBaseURL
    @State private var directUrlText: String = ""
    @State private var directTitleText: String = ""
    @State private var settingsSavedHint: String?

    var body: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()

                VStack(spacing: 12) {
                    // 1. 搜索输入行 + 音源切换
                    VStack(spacing: 9) {
                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass")
                                    .foregroundStyle(.secondary)
                                TextField("输入歌名或歌手（如：王力宏 爱错）", text: $keyword)
                                    .submitLabel(.search)
                                    .onSubmit { triggerSearch() }
                                if !keyword.isEmpty {
                                    Button {
                                        keyword = ""
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))

                            Button {
                                triggerSearch()
                            } label: {
                                Text(isSearching ? "搜索中" : "搜索")
                                    .font(.subheadline.bold())
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(KTVTheme.accentGradient, in: RoundedRectangle(cornerRadius: 12))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                            .disabled(isSearching || keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        HStack(spacing: 8) {
                            ForEach(OnlineMusicSource.allCases) { src in
                                let active = (selectedSource == src)
                                Button {
                                    selectedSource = src
                                    if !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        triggerSearch()
                                    }
                                } label: {
                                    Text(src.displayName)
                                        .font(.caption.bold())
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(active ? KTVTheme.neonCyan.opacity(0.25) : Color.white.opacity(0.08), in: Capsule())
                                        .overlay(Capsule().stroke(active ? KTVTheme.neonCyan : Color.clear, lineWidth: 1))
                                        .foregroundStyle(active ? KTVTheme.neonCyan : .white.opacity(0.75))
                                }
                                .buttonStyle(.plain)
                            }
                            Spacer()
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) { showSettings.toggle() }
                            } label: {
                                Label(showSettings ? "收起设置" : "音源/直链", systemImage: "gearshape")
                                    .font(.caption.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.10), in: Capsule())
                                    .foregroundStyle(.white.opacity(0.88))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)

                    // 2. 可展开：音频直链导入 + 自定义音源配置
                    if showSettings {
                        settingsPanel
                            .padding(.horizontal)
                    }

                    if let err = searchError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(KTVTheme.neonAmber)
                            .padding(.horizontal)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    // 3. 搜索结果列表
                    if isSearching {
                        Spacer()
                        ProgressView("正在搜索在线曲库...")
                            .tint(KTVTheme.neonCyan)
                        Spacer()
                    } else if results.isEmpty {
                        Spacer()
                        VStack(spacing: 10) {
                            Image(systemName: "music.note.tv")
                                .font(.system(size: 44))
                                .foregroundStyle(KTVTheme.accentGradient)
                            Text("搜歌后一键下载 + 自动歌词 + AI 分离")
                                .font(.subheadline.bold())
                            Text("支持切换「网易云 / JOOX华语」双源，也可点右上角「音源/直链」直接粘贴 MP3/FLAC 网址或更换自定义 Meting 接口。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 28)
                        }
                        Spacer()
                    } else {
                        List {
                            ForEach(results) { item in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name)
                                            .font(.subheadline.bold())
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        Text("\(item.artist)\(item.album.isEmpty ? "" : " · \(item.album)")")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Button {
                                        let picked = item
                                        dismiss()
                                        Task { await library.importOnlineSong(picked) }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "arrow.down.circle.fill")
                                            Text("下载分离")
                                        }
                                        .font(.caption.bold())
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(KTVTheme.accentGradient, in: Capsule())
                                        .foregroundStyle(.white)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.vertical, 4)
                                .listRowBackground(Color.white.opacity(0.05))
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                    }
                }
                .padding(.top, 8)
            }
            .navigationTitle("在线搜歌导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private var settingsPanel: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("粘贴音频直链导入 (MP3 / FLAC / M4A)")
                    .font(.caption.bold())
                    .foregroundStyle(KTVTheme.neonCyan)
                TextField("https://.../song.mp3", text: $directUrlText)
                    .font(.caption)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(8)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                HStack(spacing: 8) {
                    TextField("歌曲名（可选）", text: $directTitleText)
                        .font(.caption)
                        .padding(8)
                        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    Button("下载导入") {
                        let u = directUrlText
                        let t = directTitleText
                        dismiss()
                        Task { await library.importFromDirectURL(u, customTitle: t) }
                    }
                    .font(.caption.bold())
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(KTVTheme.neonCyan, in: RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(.black)
                    .disabled(directUrlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Divider().background(Color.white.opacity(0.12))

                HStack {
                    Text("搜歌接口地址（默认 GD音乐台，兼容 Meting API）")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复默认") {
                        OnlineMusicService.resetDefaultApiURL()
                        customApiText = OnlineMusicService.apiBaseURL
                        settingsSavedHint = "已恢复默认接口"
                    }
                    .font(.caption2.bold())
                    .foregroundStyle(KTVTheme.neonPink)
                }
                HStack(spacing: 8) {
                    TextField(OnlineMusicService.defaultApiBaseURL, text: $customApiText)
                        .font(.caption2)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(8)
                        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    Button("保存") {
                        OnlineMusicService.apiBaseURL = customApiText
                        settingsSavedHint = "✓ 接口已保存"
                    }
                    .font(.caption2.bold())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(.white)
                }
                if let hint = settingsSavedHint {
                    Text(hint)
                        .font(.caption2)
                        .foregroundStyle(KTVTheme.neonGreen)
                }
            }
        }
    }

    private func triggerSearch() {
        let q = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        // 防抖：至少间隔 1 秒，防止触发公共 API 频率限制
        let now = Date()
        if now.timeIntervalSince(lastSearchDate) < 1.0 && isSearching { return }
        lastSearchDate = now

        isSearching = true
        searchError = nil
        Task {
            do {
                let items = try await OnlineMusicService.searchSongs(keyword: q, source: selectedSource)
                results = items
                if items.isEmpty {
                    searchError = "未找到「\(q)」，可尝试切换「网易云 / JOOX华语」音源重试。"
                }
            } catch {
                searchError = error.localizedDescription
            }
            isSearching = false
        }
    }
}
