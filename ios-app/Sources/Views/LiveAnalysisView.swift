import AVFoundation
import SwiftUI

private enum LiveAudioTrackMode: String, CaseIterable, Identifiable {
    case vocals = "🎤 纯人声"
    case accompaniment = "🎹 纯伴奏"
    case original = "🎬 原混音"

    var id: String { rawValue }
}

private struct MatchedReportNavigationPayload {
    let report: VocalReport
    let ref: ReferenceAnalysis
    let userAudioOffsetSec: Double
}

/// 任意录音 / Live 视频「AI 拆音高 + 扒唱分析」详情页
struct LiveAnalysisView: View {
    let item: LiveAnalysisItem

    @Environment(SongLibraryStore.self) private var library
    @State private var liveStore = LiveAnalysisStore.shared
    @State private var analysis: ReferenceAnalysis?
    @State private var trackMode: LiveAudioTrackMode = .vocals
    @State private var player: AVAudioPlayer?
    @State private var isPlaying: Bool = false
    @State private var playbackTime: Double = 0.0
    @State private var isScrubbing: Bool = false
    @State private var scrubTime: Double = 0.0
    @State private var wasPlayingBeforeScrub: Bool = false
    @State private var timer: Timer?

    // 关联曲库原曲 + 歌词/旋律智能段落匹配状态
    @State private var showMatchSongSheet: Bool = false
    @State private var selectedSongForMatch: SongPackage?
    @State private var selectedSongRef: ReferenceAnalysis?
    @State private var isMatchingSegment: Bool = false
    @State private var matchResult: LiveSegmentMatchResult?
    @State private var activeCandidate: LiveSegmentCandidate?
    @State private var segmentOnlyMode: Bool = true
    @State private var applyDetectedKeyShift: Bool = false
    @State private var lyricSearchQuery: String = ""
    @State private var isEvaluatingMatch: Bool = false

    @State private var matchedReportPayload: MatchedReportNavigationPayload?
    @State private var navigateToMatchedReport: Bool = false

    private var totalDur: Double {
        max(1.0, analysis?.duration ?? item.duration)
    }

    private var activeURL: URL {
        switch trackMode {
        case .vocals: return liveStore.vocalsURL(for: item.id)
        case .accompaniment: return liveStore.accompanimentURL(for: item.id)
        case .original: return liveStore.originalURL(for: item.id)
        }
    }

    var body: some View {
        let shownT = isScrubbing ? scrubTime : playbackTime
        ZStack {
            KTVTheme.backgroundGradient.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 12) {
                    // 1. 顶部媒体信息 + 三轨秒切播放器
                    GlassCard {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.headline)
                                        .lineLimit(1)
                                    Text("\(formatClock(totalDur)) · \(item.profile.separationEngine) + \(item.profile.pitchEngine)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(item.sourceType == "video" ? "Live 视频" : "音频扒唱")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.purple.opacity(0.28), in: Capsule())
                                    .foregroundStyle(.purple.opacity(0.95))
                            }

                            Picker("试听音轨", selection: $trackMode) {
                                ForEach(LiveAudioTrackMode.allCases) { m in
                                    Text(m.rawValue).tag(m)
                                }
                            }
                            .pickerStyle(.segmented)
                            .onChange(of: trackMode) { _, _ in
                                switchTrackPreservingPosition()
                            }

                            HStack(spacing: 10) {
                                Button {
                                    togglePlay()
                                } label: {
                                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                        .font(.subheadline.bold())
                                        .frame(width: 34, height: 34)
                                        .background(KTVTheme.accentGradient, in: Circle())
                                        .foregroundStyle(.white)
                                }
                                .buttonStyle(.plain)

                                Text(formatClock(shownT))
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 38, alignment: .leading)

                                Slider(
                                    value: Binding(
                                        get: { min(totalDur, max(0, shownT)) },
                                        set: { scrubTime = $0 }
                                    ),
                                    in: 0...totalDur,
                                    onEditingChanged: { editing in
                                        if editing {
                                            wasPlayingBeforeScrub = isPlaying
                                            isScrubbing = true
                                            pauseAudio()
                                        } else {
                                            isScrubbing = false
                                            seek(to: scrubTime, autoPlay: wasPlayingBeforeScrub)
                                        }
                                    }
                                )
                                .tint(KTVTheme.neonCyan)

                                Text(formatClock(totalDur))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 38, alignment: .trailing)
                            }
                        }
                    }

                    // 2. 可全屏双向拖动音高轨迹时间轴（复用现有全屏视口保持组件！）
                    GlassCard {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("\(item.profile.pitchEngine) 音高轨迹")
                                    .font(.caption.bold())
                                    .foregroundStyle(KTVTheme.neonCyan)
                                Spacer()
                                Text("点击/拖动可自由定位 · 支持全屏")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            InteractivePitchTimelineView(
                                frames: analysis?.frames ?? [],
                                referenceFrames: [],
                                referenceNotes: analysis?.phrases.flatMap(\.notes) ?? [],
                                isLive: false,
                                octaveShiftSemitones: 0,
                                focusTime: nil,
                                playbackTime: shownT,
                                showOriginal: true,
                                showMine: true,
                                onScrubStart: {
                                    wasPlayingBeforeScrub = isPlaying
                                    pauseAudio()
                                },
                                onScrubChange: { t in
                                    playbackTime = t
                                    scrubTime = t
                                },
                                onScrubEnd: { t in
                                    seek(to: t, autoPlay: wasPlayingBeforeScrub)
                                },
                                onTapSeek: { t in
                                    seek(to: t, autoPlay: true)
                                }
                            )
                            .frame(height: 235)
                        }
                    }

                    // 3. 现场演唱画像 4 格指标卡
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        profileBox(title: "真实人声音域", value: "\(item.profile.lowestNote)–\(item.profile.highestNote)", sub: "跨度 \(String(format: "%.1f", item.profile.spanSemitones)) 半音", tint: KTVTheme.neonPink)
                        profileBox(title: "假声 / 轻混占比", value: "\(item.profile.falsettoRatioPercent)%", sub: "基于高音明亮度与响度识别", tint: .purple)
                        profileBox(title: "颤音 / 滑音技巧", value: "颤 \(item.profile.vibratoCount) · 滑 \(item.profile.glissandoCount)", sub: "人声乐句内纯净技巧统计", tint: KTVTheme.neonAmber)
                        profileBox(title: "动态表现张力", value: String(format: "%.1f dB", item.profile.dynamicRangeDb), sub: "强弱声压跨度 (p95-p10)", tint: KTVTheme.neonGreen)
                    }

                    // 4. 联动扩展：关联曲库原曲打 1000 分（支持片段自动歌词/旋律匹配）+ 导出纯人声/纯伴奏
                    GlassCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("一键联动扩展")
                                .font(.subheadline.bold())

                            Button {
                                resetMatchSheetState()
                                showMatchSongSheet = true
                            } label: {
                                VStack(spacing: 2) {
                                    Label("关联曲库原曲生成六维唱功报告", systemImage: "target")
                                        .font(.subheadline.bold())
                                    Text("支持片段视频自动识词 + 旋律定位对应歌词段落打分")
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.85))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(KTVTheme.accentGradient, in: RoundedRectangle(cornerRadius: 12))
                                .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)

                            HStack(spacing: 10) {
                                ShareLink(item: liveStore.vocalsURL(for: item.id)) {
                                    Label("导出纯人声", systemImage: "square.and.arrow.up")
                                        .font(.caption.bold())
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                        .background(KTVTheme.neonCyan.opacity(0.18), in: RoundedRectangle(cornerRadius: 11))
                                        .foregroundStyle(KTVTheme.neonCyan)
                                }

                                ShareLink(item: liveStore.accompanimentURL(for: item.id)) {
                                    Label("导出纯伴奏", systemImage: "music.note")
                                        .font(.caption.bold())
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
                                        .foregroundStyle(.white)
                                }
                            }
                        }
                    }
                }
                .padding()
            }
        }
        .navigationTitle("AI 扒唱分析")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if analysis == nil {
                analysis = liveStore.loadAnalysis(for: item.id)
                if let firstStart = analysis?.phrases.first?.startTime {
                    playbackTime = max(0, firstStart - 0.2)
                }
            }
            preparePlayer(url: activeURL)
        }
        .onDisappear {
            ScreenAwakeKeeper.setActive(false, reason: "live_analysis_playback")
            stopAudio()
        }
        .onChange(of: isPlaying) { _, playing in
            ScreenAwakeKeeper.setActive(playing, reason: "live_analysis_playback")
        }
        .sheet(isPresented: $showMatchSongSheet) {
            matchSongSheet
        }
        .navigationDestination(isPresented: $navigateToMatchedReport) {
            if let payload = matchedReportPayload {
                VocalReportView(
                    report: payload.report,
                    reference: payload.ref,
                    tempUserAudioURL: liveStore.vocalsURL(for: item.id),
                    userAudioOffsetSec: payload.userAudioOffsetSec,
                    isLiveSegmentReport: true
                )
            }
        }
    }

    // MARK: - 2 步智能关联曲库原曲 & 歌词段落匹配弹窗

    private var matchSongSheet: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()
                if let song = selectedSongForMatch, let songRef = selectedSongRef {
                    segmentConfirmView(song: song, songRef: songRef)
                } else {
                    songPickerListView
                }
            }
            .navigationTitle(selectedSongForMatch == nil ? "选择曲库原曲" : "确认对应歌词段落")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if selectedSongForMatch != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("‹ 换歌") {
                            resetMatchSheetState()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showMatchSongSheet = false }
                }
            }
        }
    }

    private var songPickerListView: some View {
        Group {
            if library.songs.isEmpty {
                VStack(spacing: 12) {
                    Text("离线曲库暂无原曲")
                        .font(.headline)
                    Text("请先在「曲库K歌」中导入原版歌曲，即可自动把这段现场/片段视频关联到对应歌词段落打 1000 分。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            } else {
                List(library.songs) { song in
                    Button {
                        beginMatchingSong(song)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(song.title).font(.subheadline.bold()).foregroundStyle(.white)
                                Text("\(song.artist) · \(formatClock(song.duration))\(song.hasLyrics ? " · 含歌词" : "")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("智能匹配段落 ›")
                                .font(.caption.bold())
                                .foregroundStyle(KTVTheme.neonCyan)
                        }
                    }
                    .listRowBackground(KTVTheme.cardBg)
                }
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func segmentConfirmView(song: SongPackage, songRef: ReferenceAnalysis) -> some View {
        VStack(spacing: 0) {
            if isMatchingSegment {
                VStack(spacing: 14) {
                    Spacer()
                    ProgressView()
                        .scaleEffect(1.2)
                        .tint(KTVTheme.neonCyan)
                    Text("正在识别演唱歌词并匹配《\(song.title)》对应段落...")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Text("端侧自动结合语音识词 + 旋律轮廓精对齐（约 1~3 秒）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 11) {
                        // 1. AI 匹配结果卡片
                        if let cand = activeCandidate {
                            GlassCard {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text("✨ \(cand.matchReason)")
                                            .font(.caption.bold())
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(KTVTheme.neonCyan.opacity(0.22), in: Capsule())
                                            .foregroundStyle(KTVTheme.neonCyan)
                                        Spacer()
                                        if cand.combinedScore > 0 {
                                            Text("匹配度 \(Int(cand.combinedScore.rounded()))%")
                                                .font(.caption.bold().monospacedDigit())
                                                .foregroundStyle(cand.combinedScore >= 65 ? KTVTheme.neonGreen : KTVTheme.neonAmber)
                                        }
                                    }

                                    Text("《\(song.title)》第 \(cand.startPhraseIdx + 1)–\(cand.endPhraseIdx + 1) 句 · \(formatClock(cand.startTime))–\(formatClock(cand.endTime))")
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.white)

                                    if !cand.previewLyric.isEmpty {
                                        Text("「\(cand.previewLyric)」")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.85))
                                            .lineLimit(2)
                                    }

                                    if let rec = matchResult?.recognizedLyrics, !rec.isEmpty {
                                        Text("🎤 识别到片段歌词：\(String(rec.prefix(48)))")
                                            .font(.caption2)
                                            .foregroundStyle(Color(red: 0.78, green: 0.65, blue: 1.0))
                                            .lineLimit(2)
                                    }

                                    // 多候选段落快切（例如主歌一 vs 主歌二、副歌一 vs 副歌二）
                                    if let cands = matchResult?.candidates, cands.count > 1 {
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text("相似重复段落候选（点击切换）")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                            ScrollView(.horizontal, showsIndicators: false) {
                                                HStack(spacing: 7) {
                                                    ForEach(Array(cands.enumerated()), id: \.element.id) { idx, c in
                                                        let selected = (c.id == cand.id)
                                                        Button {
                                                            activeCandidate = c
                                                        } label: {
                                                            VStack(alignment: .leading, spacing: 1) {
                                                                Text("候选\(idx + 1) · \(formatClock(c.startTime)) (\(Int(c.combinedScore.rounded()))%)")
                                                                    .font(.caption2.bold().monospacedDigit())
                                                                Text(c.previewLyric.prefix(10))
                                                                    .font(.system(size: 10))
                                                                    .lineLimit(1)
                                                            }
                                                            .padding(.horizontal, 9)
                                                            .padding(.vertical, 5)
                                                            .background(selected ? KTVTheme.neonCyan.opacity(0.26) : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                                                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(selected ? KTVTheme.neonCyan : Color.clear, lineWidth: 1))
                                                            .foregroundStyle(selected ? KTVTheme.neonCyan : .white.opacity(0.85))
                                                        }
                                                        .buttonStyle(.plain)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        // 2. 片段模式 & 移调适配开关
                        GlassCard {
                            VStack(alignment: .leading, spacing: 8) {
                                Toggle(isOn: $segmentOnlyMode) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("片段打分模式（推荐）")
                                            .font(.caption.bold())
                                        Text("仅按所选歌词段落计算六维分，不因未唱全曲而扣完整度分")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .tint(KTVTheme.neonGreen)

                                if let ks = activeCandidate?.keyShiftSemitones, abs(ks) >= 2 && abs(ks) <= 6 {
                                    Divider().overlay(Color.white.opacity(0.1))
                                    Toggle(isOn: $applyDetectedKeyShift) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("检测到相对原曲移调 \(ks > 0 ? "+\(ks)" : "\(ks)") Key")
                                                .font(.caption.bold())
                                                .foregroundStyle(KTVTheme.neonAmber)
                                            Text("开启后按移调后的调性评估音准")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .tint(KTVTheme.neonAmber)
                                }
                            }
                        }

                        // 3. 歌词关键字快搜 + 逐句微调起止段落
                        if !songRef.phrases.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("按歌词搜索或手动微调段落（点任意句设为起点）")
                                    .font(.caption.bold())
                                    .foregroundStyle(.secondary)

                                HStack(spacing: 6) {
                                    Image(systemName: "magnifyingglass")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField("输入唱到的歌词（如“爱错”“重来”）快速定位", text: $lyricSearchQuery)
                                        .font(.caption)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                    if !lyricSearchQuery.isEmpty {
                                        Button {
                                            lyricSearchQuery = ""
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.16), lineWidth: 0.9))

                                let searchHits = lyricSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? []
                                    : LiveSegmentMatcher.searchPhrasesByKeyword(query: lyricSearchQuery, phrases: songRef.phrases)

                                let displayIndices: [Int] = searchHits.isEmpty
                                    ? Array(songRef.phrases.indices)
                                    : searchHits.map(\.phraseIdx)

                                if !lyricSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && searchHits.isEmpty {
                                    Text("未搜到包含该歌词的段落，以下展示全部乐句")
                                        .font(.caption2)
                                        .foregroundStyle(KTVTheme.neonAmber)
                                }

                                LazyVStack(spacing: 6) {
                                    ForEach(displayIndices, id: \.self) { idx in
                                        let ph = songRef.phrases[idx]
                                        let sIdx = activeCandidate?.startPhraseIdx ?? 0
                                        let eIdx = activeCandidate?.endPhraseIdx ?? 0
                                        let inRange = (idx >= sIdx && idx <= eIdx)
                                        let isStart = (idx == sIdx)
                                        let isEnd = (idx == eIdx)

                                        HStack(spacing: 8) {
                                            Button {
                                                selectManualStartPhrase(idx, songRef: songRef)
                                            } label: {
                                                HStack(spacing: 7) {
                                                    Text(formatClock(ph.startTime))
                                                        .font(.caption2.monospacedDigit())
                                                        .foregroundStyle(inRange ? KTVTheme.neonCyan : .secondary)
                                                        .frame(width: 36, alignment: .leading)
                                                    Text(ph.lyric.isEmpty ? "第 \(ph.index + 1) 乐句" : "\(ph.index + 1). \(ph.lyric)")
                                                        .font(.caption.weight(inRange ? .semibold : .regular))
                                                        .foregroundStyle(inRange ? .white : .white.opacity(0.75))
                                                        .lineLimit(1)
                                                    Spacer()
                                                    if isStart {
                                                        Text("起")
                                                            .font(.system(size: 10, weight: .bold))
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 2)
                                                            .background(KTVTheme.neonCyan.opacity(0.28), in: Capsule())
                                                            .foregroundStyle(KTVTheme.neonCyan)
                                                    }
                                                    if isEnd {
                                                        Text("止")
                                                            .font(.system(size: 10, weight: .bold))
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 2)
                                                            .background(KTVTheme.neonPink.opacity(0.28), in: Capsule())
                                                            .foregroundStyle(KTVTheme.neonPink)
                                                    }
                                                }
                                            }
                                            .buttonStyle(.plain)

                                            if idx >= sIdx && !isEnd {
                                                Button("设为止") {
                                                    selectManualEndPhrase(idx, songRef: songRef)
                                                }
                                                .font(.system(size: 10, weight: .bold))
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 3)
                                                .background(Color.white.opacity(0.10), in: Capsule())
                                                .foregroundStyle(.white.opacity(0.8))
                                                .buttonStyle(.plain)
                                            }
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .background(
                                            inRange ? KTVTheme.neonCyan.opacity(0.14) : Color.white.opacity(0.04),
                                            in: RoundedRectangle(cornerRadius: 10)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10)
                                                .stroke(inRange ? KTVTheme.neonCyan.opacity(0.55) : Color.white.opacity(0.07), lineWidth: 0.9)
                                        )
                                    }
                                }
                            }
                        }
                    }
                    .padding()
                }

                // 底部固定确认打分按钮
                VStack(spacing: 0) {
                    Divider().overlay(Color.white.opacity(0.12))
                    Button {
                        confirmAndScoreSegment(songRef: songRef)
                    } label: {
                        HStack(spacing: 6) {
                            if isEvaluatingMatch {
                                ProgressView().scaleEffect(0.8).tint(.white)
                            }
                            let countStr = activeCandidate.map { "第 \($0.startPhraseIdx + 1)–\($0.endPhraseIdx + 1) 句" } ?? ""
                            Text(segmentOnlyMode
                                 ? "🎯 按此段落 (\(countStr)) 生成六维唱功报告"
                                 : "🎯 按全曲生成六维唱功报告")
                                .font(.subheadline.bold())
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(KTVTheme.accentGradient, in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(isEvaluatingMatch)
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                    .background(Color(red: 0.06, green: 0.08, blue: 0.16))
                }
            }
        }
    }

    private func resetMatchSheetState() {
        selectedSongForMatch = nil
        selectedSongRef = nil
        isMatchingSegment = false
        matchResult = nil
        activeCandidate = nil
        segmentOnlyMode = true
        applyDetectedKeyShift = false
        lyricSearchQuery = ""
        isEvaluatingMatch = false
    }

    private func beginMatchingSong(_ song: SongPackage) {
        guard let songRef = library.loadAnalysis(for: song.id),
              let clipAna = analysis ?? liveStore.loadAnalysis(for: item.id) else { return }
        selectedSongForMatch = song
        selectedSongRef = songRef
        isMatchingSegment = true
        matchResult = nil
        activeCandidate = nil
        lyricSearchQuery = ""

        let vocURL = liveStore.vocalsURL(for: item.id)
        Task {
            let res = await LiveSegmentMatcher.matchClipToSong(
                clipAnalysis: clipAna,
                clipVocalsURL: vocURL,
                songReference: songRef,
                enableSpeechRecognition: true
            )
            await MainActor.run {
                matchResult = res
                activeCandidate = res.candidates.first
                segmentOnlyMode = res.isPartialClip
                applyDetectedKeyShift = false
                isMatchingSegment = false
            }
        }
    }

    private func selectManualStartPhrase(_ startIdx: Int, songRef: ReferenceAnalysis) {
        guard let clipAna = analysis ?? liveStore.loadAnalysis(for: item.id) else { return }
        let dur = matchResult?.clipActiveDuration ?? clipAna.duration
        let estEnd = LiveSegmentMatcher.estimateEndPhraseIdx(
            phrases: songRef.phrases,
            startPhraseIdx: startIdx,
            clipActiveDuration: dur
        )
        let aligned = LiveSegmentMatcher.alignClipToPhraseRange(
            clipAnalysis: clipAna,
            songReference: songRef,
            startPhraseIdx: startIdx,
            endPhraseIdx: estEnd
        )
        activeCandidate = aligned
    }

    private func selectManualEndPhrase(_ endIdx: Int, songRef: ReferenceAnalysis) {
        guard let clipAna = analysis ?? liveStore.loadAnalysis(for: item.id),
              let cur = activeCandidate else { return }
        let aligned = LiveSegmentMatcher.alignClipToPhraseRange(
            clipAnalysis: clipAna,
            songReference: songRef,
            startPhraseIdx: cur.startPhraseIdx,
            endPhraseIdx: max(cur.startPhraseIdx, endIdx)
        )
        activeCandidate = aligned
    }

    private func confirmAndScoreSegment(songRef: ReferenceAnalysis) {
        guard !isEvaluatingMatch,
              let clipAna = analysis ?? liveStore.loadAnalysis(for: item.id) else { return }
        isEvaluatingMatch = true
        let cand = activeCandidate
        let segOnly = segmentOnlyMode
        let applyShift = applyDetectedKeyShift
        Task.detached(priority: .userInitiated) {
            let out = LiveSegmentMatcher.evaluateSegment(
                clipAnalysis: clipAna,
                songReference: songRef,
                candidate: cand,
                segmentOnlyMode: segOnly,
                applyDetectedKeyShift: applyShift
            )
            await MainActor.run {
                isEvaluatingMatch = false
                matchedReportPayload = MatchedReportNavigationPayload(
                    report: out.report,
                    ref: out.reference,
                    userAudioOffsetSec: out.userAudioOffsetSec
                )
                showMatchSongSheet = false
                stopAudio()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    navigateToMatchedReport = true
                }
            }
        }
    }

    private func profileBox(title: String, value: String, sub: String, tint: Color) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption2).foregroundStyle(.secondary)
                Text(value).font(.headline.bold().monospacedDigit()).foregroundStyle(tint).lineLimit(1).minimumScaleFactor(0.75)
                Text(sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func preparePlayer(url: URL) {
        stopAudio()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.prepareToPlay()
            p.currentTime = min(max(0, playbackTime), max(0, p.duration - 0.05))
            player = p
        } catch {
            player = nil
        }
    }

    private func switchTrackPreservingPosition() {
        let wasPlaying = isPlaying
        let t = playbackTime
        preparePlayer(url: activeURL)
        seek(to: t, autoPlay: wasPlaying)
    }

    private func togglePlay() {
        if isPlaying {
            pauseAudio()
        } else {
            let startT = playbackTime >= totalDur - 0.25 ? 0.0 : playbackTime
            seek(to: startT, autoPlay: true)
        }
    }

    private func seek(to sec: Double, autoPlay: Bool) {
        let clamped = max(0, min(max(0, totalDur - 0.05), sec))
        playbackTime = clamped
        scrubTime = clamped
        if player == nil { preparePlayer(url: activeURL) }
        player?.currentTime = clamped
        if autoPlay {
            player?.play()
            isPlaying = true
            startTimer()
        } else {
            pauseAudio()
        }
    }

    private func pauseAudio() {
        player?.pause()
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    private func stopAudio() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        isPlaying = false
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { _ in
            Task { @MainActor in
                guard let p = player else { return }
                if p.isPlaying {
                    playbackTime = p.currentTime
                } else {
                    isPlaying = false
                    timer?.invalidate()
                    timer = nil
                }
            }
        }
    }

    private func formatClock(_ sec: Double) -> String {
        let s = max(0, Int(sec))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
