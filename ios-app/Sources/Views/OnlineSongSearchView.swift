import SwiftUI

/// 在线搜歌与一键下载自动分离弹窗（默认 GD音乐台 网易云/JOOX 双源 + 支持自定义 Meting 音源 / 音频直链）
struct OnlineSongSearchView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(SongLibraryStore.self) private var library

    @State private var isSearching: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var lastSearchDate: Date = .distantPast

    // 自定义音源 & 直链设置区
    @State private var showSettings: Bool = false
    @State private var customApiText: String = OnlineMusicService.apiBaseURL
    @State private var directUrlText: String = ""
    @State private var directTitleText: String = ""
    @State private var settingsSavedHint: String?

    private var keywordBinding: Binding<String> {
        Binding(
            get: { library.onlineSearchKeyword },
            set: { library.onlineSearchKeyword = $0 }
        )
    }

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
                                TextField("输入歌名或歌手（如：周杰伦 晴天）", text: keywordBinding)
                                    .submitLabel(.search)
                                    .onSubmit { triggerSearch() }
                                if !library.onlineSearchKeyword.isEmpty {
                                    Button {
                                        library.onlineSearchKeyword = ""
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
                            .disabled(isSearching || library.onlineSearchKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        HStack(spacing: 8) {
                            ForEach(OnlineMusicSource.allCases) { src in
                                let active = (library.onlineSearchSource == src)
                                Button {
                                    library.onlineSearchSource = src
                                    if !library.onlineSearchKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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

                    if let err = library.onlineSearchError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(KTVTheme.neonAmber)
                            .padding(.horizontal)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if library.isImporting {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.75).tint(KTVTheme.neonCyan)
                            Text(library.importProgress.stage)
                                .font(.caption2.bold())
                                .foregroundStyle(KTVTheme.neonCyan)
                                .lineLimit(1)
                            Spacer()
                            Text("\(Int(library.importProgress.fraction * 100))%")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(KTVTheme.neonCyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal)
                    }

                    // 3. 搜索结果列表（持久化在 SongLibraryStore，下拉返回/重新打开仍完整保留！）
                    if isSearching {
                        Spacer()
                        ProgressView("正在搜索在线曲库...")
                            .tint(KTVTheme.neonCyan)
                        Spacer()
                    } else if library.onlineSearchResults.isEmpty {
                        Spacer()
                        VStack(spacing: 10) {
                            Image(systemName: "music.note.tv")
                                .font(.system(size: 44))
                                .foregroundStyle(KTVTheme.accentGradient)
                            Text("搜歌后一键下载 + 自动歌词 + AI 分离")
                                .font(.subheadline.bold())
                            Text("支持切换「网易云 / 酷我 / JOOX」三源，也可点右上角「音源/直链」粘贴音频网址。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 28)
                        }
                        Spacer()
                    } else {
                        HStack {
                            Text("已保留 \(library.onlineSearchResults.count) 条搜索结果（下拉返回不丢失）")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("清空结果") {
                                library.clearOnlineSearch()
                            }
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 18)

                        List {
                            ForEach(library.onlineSearchResults) { item in
                                let jobId = PendingImportJob.makeJobId(source: item.source, urlId: item.urlId)
                                let pendingMatch = library.pendingImports.first(where: { $0.id == jobId })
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
                                        library.startImportOnlineSong(picked)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: pendingMatch != nil ? "play.circle.fill" : "arrow.down.circle.fill")
                                            Text(pendingMatch != nil ? "续传分离" : "下载分离")
                                        }
                                        .font(.caption.bold())
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(KTVTheme.accentGradient, in: Capsule())
                                        .foregroundStyle(.white)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(library.isImporting)
                                    .opacity(library.isImporting ? 0.5 : 1.0)
                                }
                                .padding(.vertical, 4)
                                .listRowBackground(Color.white.opacity(0.05))
                            }

                            // 底部自动翻页 / 点击加载更多
                            HStack {
                                Spacer()
                                if isLoadingMore {
                                    HStack(spacing: 8) {
                                        ProgressView().tint(KTVTheme.neonCyan)
                                        Text("正在加载第 \(library.onlineSearchPage + 1) 页…")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 10)
                                } else if library.onlineSearchHasMore {
                                    Button {
                                        loadNextPage()
                                    } label: {
                                        Text("加载更多（已显示 \(library.onlineSearchResults.count) 首）")
                                            .font(.caption.bold())
                                            .padding(.horizontal, 16)
                                            .padding(.vertical, 8)
                                            .background(KTVTheme.neonCyan.opacity(0.18), in: Capsule())
                                            .overlay(Capsule().stroke(KTVTheme.neonCyan.opacity(0.45), lineWidth: 0.9))
                                            .foregroundStyle(KTVTheme.neonCyan)
                                    }
                                    .buttonStyle(.plain)
                                    .padding(.vertical, 8)
                                    .onAppear { loadNextPage() }
                                } else {
                                    Text("已显示全部搜索结果（共 \(library.onlineSearchResults.count) 首）")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.vertical, 10)
                                }
                                Spacer()
                            }
                            .listRowBackground(Color.clear)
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
                        library.startImportDirectURL(u, customTitle: t)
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
        let q = library.onlineSearchKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let now = Date()
        if now.timeIntervalSince(lastSearchDate) < 0.8 && isSearching { return }
        lastSearchDate = now

        isSearching = true
        isLoadingMore = false
        library.onlineSearchPage = 1
        library.onlineSearchHasMore = false
        library.onlineSearchError = nil
        let src = library.onlineSearchSource
        Task {
            do {
                let items = try await OnlineMusicService.searchSongs(keyword: q, source: src, count: 25, page: 1)
                var seen = Set<String>()
                let unique = items.filter { seen.insert("\($0.source)-\($0.urlId)").inserted }
                library.onlineSearchResults = unique
                library.onlineSearchHasMore = items.count >= 15
                if unique.isEmpty {
                    library.onlineSearchError = "未找到「\(q)」，可尝试切换「网易云 / 酷我」音源重试。"
                }
            } catch {
                library.onlineSearchError = error.localizedDescription
            }
            isSearching = false
        }
    }

    private func loadNextPage() {
        let q = library.onlineSearchKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, library.onlineSearchHasMore, !isSearching, !isLoadingMore else { return }
        isLoadingMore = true
        let nextPage = library.onlineSearchPage + 1
        let src = library.onlineSearchSource
        Task {
            do {
                let more = try await OnlineMusicService.searchSongs(keyword: q, source: src, count: 25, page: nextPage)
                var seen = Set(library.onlineSearchResults.map { "\($0.source)-\($0.urlId)" })
                let fresh = more.enumerated().compactMap { idx, item -> OnlineSongItem? in
                    guard seen.insert("\(item.source)-\(item.urlId)").inserted else { return nil }
                    return OnlineSongItem(
                        id: "\(item.source)-\(item.urlId)-p\(nextPage)-\(idx)",
                        name: item.name,
                        artist: item.artist,
                        album: item.album,
                        urlId: item.urlId,
                        lyricId: item.lyricId,
                        source: item.source,
                        directAudioURL: item.directAudioURL
                    )
                }
                if fresh.isEmpty {
                    library.onlineSearchHasMore = false
                } else {
                    library.onlineSearchResults.append(contentsOf: fresh)
                    library.onlineSearchPage = nextPage
                    library.onlineSearchHasMore = more.count >= 12
                }
            } catch {
                library.onlineSearchHasMore = false
            }
            isLoadingMore = false
        }
    }
}
