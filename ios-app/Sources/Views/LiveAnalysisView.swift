import AVFoundation
import SwiftUI

private enum LiveAudioTrackMode: String, CaseIterable, Identifiable {
    case vocals = "🎤 纯人声"
    case accompaniment = "🎹 纯伴奏"
    case original = "🎬 原混音"

    var id: String { rawValue }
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

    @State private var showMatchSongSheet: Bool = false
    @State private var matchedReportPayload: (report: VocalReport, ref: ReferenceAnalysis)?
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

                    // 4. 联动扩展：关联曲库原曲打 1000 分 + 导出纯人声/纯伴奏
                    GlassCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("一键联动扩展")
                                .font(.subheadline.bold())

                            Button {
                                showMatchSongSheet = true
                            } label: {
                                Label("关联曲库原曲生成六维唱功报告", systemImage: "target")
                                    .font(.subheadline.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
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
                    tempUserAudioURL: liveStore.vocalsURL(for: item.id)
                )
            }
        }
    }

    private var matchSongSheet: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()
                if library.songs.isEmpty {
                    VStack(spacing: 12) {
                        Text("离线曲库暂无原曲")
                            .font(.headline)
                        Text("请先在「曲库K歌」中导入原版歌曲，即可把这段现场/外录人声与原曲自动对齐打 1000 分。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                } else {
                    List(library.songs) { song in
                        Button {
                            if let ref = library.loadAnalysis(for: song.id),
                               let rep = liveStore.scoreAgainstSong(item: item, reference: ref) {
                                matchedReportPayload = (rep, ref)
                                showMatchSongSheet = false
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                    navigateToMatchedReport = true
                                }
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(song.title).font(.subheadline.bold()).foregroundStyle(.white)
                                    Text("\(song.artist) · \(formatClock(song.duration))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("对比打分 ›")
                                    .font(.caption.bold())
                                    .foregroundStyle(KTVTheme.neonCyan)
                            }
                        }
                        .listRowBackground(KTVTheme.cardBg)
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("选择曲库原曲对比打分")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showMatchSongSheet = false }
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
