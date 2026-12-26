import SwiftUI
import UniformTypeIdentifiers

/// KTV 实时跟唱工作台：
/// - 同步滚动歌词（支持自动读取 MP3 内嵌歌词 + 右上角随时一键导入/更换 `.lrc`）
/// - 60/120fps 带左侧 Y 轴音高刻度 (C1~C6) 的实时音高卷帘 + 单句 Combo 动效
/// - 独立调音台：「🎵 背景音乐：开/关」（+ 伴奏音量滑块）、「🎤 原唱引导：开/关」、升降调 (±6 半音)、语速
/// - 支持唱一半「⏸ 暂停 / ▶ 继续」与「✨ 完成打分」双按钮
struct SingStudioView: View {
    let song: SongPackage

    @Environment(\.dismiss) private var dismiss
    @Environment(AudioEngineManager.self) private var audio
    @Environment(SongLibraryStore.self) private var library

    @State private var analysis: ReferenceAnalysis?
    @State private var lyrics: LRCLyrics?
    @State private var allowOctaveShift: Bool = true
    @State private var showLRCImporter: Bool = false
    @State private var isSearchingLyrics: Bool = false
    @State private var lyricsNotice: String?

    // 实时单句反馈与 Combo 状态
    @State private var lastScoredPhraseIndex: Int = -1
    @State private var livePhraseRating: String?
    @State private var livePhraseScore: Double = 0
    @State private var comboCount: Int = 0
    @State private var tempReviewAudioURL: URL?
    @State private var finishedReport: VocalReport?
    @State private var isDraggingSlider: Bool = false
    @State private var sliderTime: Double = 0.0
    @State private var wasPlayingBeforeScrub: Bool = false
    @State private var showFullscreenRoll: Bool = false
    @State private var showLyricJumpSheet: Bool = false

    var body: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()

                VStack(spacing: 11) {
                    // 1. 顶部歌曲信息、导入 LRC 与收音模式
                    topBar

                    // 2. 同步歌词显示区（MP3 内嵌歌词 / .lrc / 乐句提示）
                    lyricsPanel

                    // 3. 60/120fps KTV 音高卷帘（高亮当前 Key + 自动追音 + 左右滑进度 + 一键全屏）
                    ZStack(alignment: .topLeading) {
                        let allNotes = analysis?.phrases.flatMap(\.notes) ?? []
                        let totalDur = audio.songDuration > 0 ? audio.songDuration : song.duration
                        PitchRollCanvasView(
                            notes: allNotes,
                            userFrames: audio.livePitchHistory,
                            currentTime: isDraggingSlider ? sliderTime : audio.currentTime,
                            duration: totalDur,
                            keyTransposeSemitones: Double(audio.pitchShiftSemitones),
                            allowOctaveShift: allowOctaveShift,
                            isFullscreen: false,
                            onScrubStart: { beginKtvScrub() },
                            onSeek: { target in finishKtvScrub(to: target) },
                            onToggleFullscreen: { showFullscreenRoll = true }
                        )
                        .frame(maxHeight: 225)

                        if audio.isPaused {
                            Text("已暂停 · 点击下方继续")
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(KTVTheme.neonAmber.opacity(0.9), in: Capsule())
                                .foregroundStyle(.black)
                                .padding(.leading, 50)
                                .padding(.top, 8)
                        } else if let rating = livePhraseRating {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rating)
                                    .font(.title3.weight(.black))
                                    .foregroundStyle(ratingColor(rating))
                                if comboCount >= 2 {
                                    Text("\(comboCount) COMBO")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(KTVTheme.neonAmber)
                                }
                                Text("\(Int(livePhraseScore)) 分")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.8))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .padding(.leading, 50)
                            .padding(.top, 8)
                            .transition(.scale.combined(with: .opacity))
                        }
                    }

                    // 4. 播放进度条
                    progressBar

                    // 5. 独立调音台（背景音乐开关 + 原唱引导开关 + 伴奏音量 + 升降调）
                    mixerConsole

                    if let err = audio.lastErrorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(KTVTheme.neonRed)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 2)

                    // 6. 底部主操作按钮（开始 / 暂停继续 + 完成打分）
                    actionButtons
                }
                .padding()
            }
            .onAppear {
                analysis = library.loadAnalysis(for: song.id)
                lyrics = library.loadLyrics(for: song.id)
                audio.refreshAutoRoutingMode()
                audio.pitchShiftSemitones = 0
                audio.playbackRate = 1.0
                audio.isAccompanimentEnabled = true
                audio.isGuideVocalEnabled = false
                audio.accompanimentVolume = 1.0
                audio.guideVocalVolume = 0.65
                audio.updateVolumes()
            }
            .onDisappear {
                if audio.isRunning {
                    audio.stop()
                }
                // 若未进入报告页直接退出，顺手清掉本次临时复盘录音
                if finishedReport == nil {
                    library.deleteTemporaryReviewFile(at: tempReviewAudioURL)
                    tempReviewAudioURL = nil
                }
            }
            .onChange(of: audio.currentTime) { _, newTime in
                if !isDraggingSlider {
                    sliderTime = newTime
                }
                guard !audio.isPaused else { return }
                checkPhraseCompletion(at: newTime)
                if audio.isPlayingSong && audio.songDuration > 1.0 && newTime >= audio.songDuration - 0.15 {
                    finishAndGenerateReport()
                }
            }
            .fullScreenCover(isPresented: $showFullscreenRoll) {
                fullscreenKTVView
            }
            .sheet(isPresented: $showLyricJumpSheet) {
                lyricJumpSheetView
            }
            .fileImporter(
                isPresented: $showLRCImporter,
                allowedContentTypes: [.plainText, UTType(filenameExtension: "lrc") ?? .text],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    library.attachLRC(from: url, to: song)
                    lyrics = library.loadLyrics(for: song.id)
                    analysis = library.loadAnalysis(for: song.id)
                }
            }
            .navigationDestination(item: $finishedReport) { report in
                VocalReportView(
                    report: report,
                    reference: analysis,
                    tempUserAudioURL: tempReviewAudioURL
                )
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                audio.stop()
                library.deleteTemporaryReviewFile(at: tempReviewAudioURL)
                tempReviewAudioURL = nil
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.75))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(.subheadline.bold())
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 5) {
                    Text(song.estimatedKey)
                    Text("·")
                    Text(audio.currentPitchFrame.isVoiced ? "当前 \(PitchMath.midiToNoteName(audio.currentPitchFrame.midi))" : "等待发声")
                        .foregroundStyle(Color(red: 0.98, green: 0.80, blue: 0.08))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .layoutPriority(1)

            Spacer(minLength: 4)

            // 紧凑单行「歌词」菜单：一键联网搜精准 LRC 或导入本地 .lrc，绝不换行
            Menu {
                Button {
                    Task {
                        isSearchingLyrics = true
                        lyricsNotice = nil
                        let ok = await library.searchOnlineLyrics(for: song)
                        if ok {
                            lyrics = library.loadLyrics(for: song.id)
                            analysis = library.loadAnalysis(for: song.id)
                            lyricsNotice = "✓ 已自动匹配精准同步歌词并过滤间奏"
                        } else {
                            lyricsNotice = "暂未搜到该歌曲歌词，可手动导入 .lrc"
                        }
                        isSearchingLyrics = false
                    }
                } label: {
                    Label("自动联网搜歌词", systemImage: "magnifyingglass")
                }

                Button {
                    showLRCImporter = true
                } label: {
                    Label("导入本地 .lrc 文件", systemImage: "doc.text")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isSearchingLyrics ? "hourglass" : "music.note.list")
                    Text(isSearchingLyrics ? "搜索中" : "歌词")
                }
                .font(.caption2.bold())
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(KTVTheme.neonCyan.opacity(0.20), in: Capsule())
                .overlay(Capsule().stroke(KTVTheme.neonCyan.opacity(0.35), lineWidth: 1))
                .foregroundStyle(KTVTheme.neonCyan)
            }

            // 紧凑单行收音模式切换胶囊（自动检测耳机/外放防串音，绝不换行）
            Button {
                audio.routingMode = (audio.routingMode == .speakerAEC) ? .headphoneMeasurement : .speakerAEC
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: audio.routingMode == .speakerAEC ? "speaker.wave.2.fill" : "headphones")
                    Text(audio.routingMode.rawValue)
                }
                .font(.caption2.bold())
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    (audio.routingMode == .speakerAEC ? KTVTheme.neonGreen : KTVTheme.neonPink).opacity(0.20),
                    in: Capsule()
                )
                .overlay(
                    Capsule().stroke(
                        (audio.routingMode == .speakerAEC ? KTVTheme.neonGreen : KTVTheme.neonPink).opacity(0.38),
                        lineWidth: 1
                    )
                )
                .foregroundStyle(audio.routingMode == .speakerAEC ? KTVTheme.neonGreen : KTVTheme.neonPink)
            }
            .disabled(audio.isRunning)
        }
    }

    private var lyricsPanel: some View {
        GlassCard {
            VStack(spacing: 5) {
                let phrases = analysis?.phrases ?? []
                let inVocalPhrase = phrases.contains { audio.currentTime >= $0.startTime - 0.5 && audio.currentTime <= $0.endTime + 0.4 }
                let nextPhrase = phrases.first { $0.startTime > audio.currentTime + 0.5 }

                if let lrc = lyrics, !lrc.lines.isEmpty {
                    let activeIdx = lrc.activeLineIndex(at: audio.currentTime)
                    let curLine = activeIdx.map { lrc.lines[$0].text } ?? ""
                    let nextLine = activeIdx.flatMap { idx in
                        (idx + 1 < lrc.lines.count) ? lrc.lines[idx + 1].text : ""
                    } ?? (lrc.lines.first?.text ?? "")

                    if !inVocalPhrase && audio.isRunning {
                        let waitSec = nextPhrase.map { max(1, Int(ceil($0.startTime - audio.currentTime))) }
                        Text(waitSec.map { "♪ 背景音乐间奏 · 无需跟唱 (\($0)s 后进唱) ♪" } ?? "♪ 间奏 / 尾奏 · 无需跟唱 ♪")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(KTVTheme.neonCyan)
                            .multilineTextAlignment(.center)
                    } else {
                        Text(curLine.isEmpty ? "♪ 准备进唱 ♪" : curLine)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(KTVTheme.accentGradient)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .animation(.easeInOut(duration: 0.2), value: curLine)
                    }

                    Text(nextLine.isEmpty ? "" : "下一句：\(nextLine)")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                } else if !phrases.isEmpty {
                    let activePhrase = phrases.first { audio.currentTime >= $0.startTime && audio.currentTime <= $0.endTime }
                    if let ap = activePhrase {
                        Text("第 \(ap.index + 1) / \(phrases.count) 乐句 · 跟随蓝条演唱")
                            .font(.headline)
                            .foregroundStyle(KTVTheme.neonCyan)
                    } else if let np = nextPhrase, audio.isRunning {
                        Text("♪ 背景音乐间奏 · 无需跟唱 (\(max(1, Int(ceil(np.startTime - audio.currentTime))))s 后进唱) ♪")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(KTVTheme.neonCyan)
                    } else {
                        Text("♪ 跟随下方蓝色音高条演唱 ♪")
                            .font(.headline)
                            .foregroundStyle(KTVTheme.neonCyan)
                    }
                    Text(lyricsNotice ?? "点右上角「歌词」可自动联网搜同步歌词或导入 .lrc")
                        .font(.caption2)
                        .foregroundStyle(lyricsNotice != nil ? KTVTheme.neonGreen : .secondary)
                } else {
                    Text("准备开始 K 歌跟唱")
                        .font(.headline)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if (lyrics?.lines.isEmpty == false) || (analysis?.phrases.isEmpty == false) {
                showLyricJumpSheet = true
            }
        }
    }

    private var progressBar: some View {
        let totalDur = max(1.0, audio.songDuration > 0 ? audio.songDuration : song.duration)
        let shownTime = isDraggingSlider ? sliderTime : audio.currentTime
        return VStack(spacing: 4) {
            HStack(spacing: 8) {
                Button {
                    performSeek(to: max(0.0, shownTime - 10.0))
                } label: {
                    Text("-10s")
                        .font(.caption2.bold().monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.10), in: Capsule())
                        .foregroundStyle(.white.opacity(0.85))
                }

                Slider(
                    value: Binding(
                        get: { min(totalDur, max(0, shownTime)) },
                        set: { newVal in
                            sliderTime = newVal
                        }
                    ),
                    in: 0...totalDur,
                    onEditingChanged: { editing in
                        if editing {
                            isDraggingSlider = true
                            beginKtvScrub()
                        } else {
                            isDraggingSlider = false
                            finishKtvScrub(to: sliderTime)
                        }
                    }
                )
                .tint(KTVTheme.neonPink)

                Button {
                    performSeek(to: min(totalDur - 0.2, shownTime + 10.0))
                } label: {
                    Text("+10s")
                        .font(.caption2.bold().monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.10), in: Capsule())
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            HStack {
                Text(formatTime(shownTime))
                Spacer()
                Text(isDraggingSlider ? "松手跳转到 \(formatTime(sliderTime))" : "拖动进度条 / 点歌词选句跳转")
                    .foregroundStyle(isDraggingSlider ? KTVTheme.neonAmber : .secondary)
                Spacer()
                Text(formatTime(totalDur))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var mixerConsole: some View {
        @Bindable var audioBinding = audio
        return GlassCard {
            VStack(spacing: 8) {
                // 背景音乐开关 + 原唱引导开关（完全独立可任意组合，并与下方双音量滑块联动）
                HStack(spacing: 8) {
                    Button {
                        audio.isAccompanimentEnabled.toggle()
                        if audio.isAccompanimentEnabled && audio.accompanimentVolume < 0.05 {
                            audio.accompanimentVolume = 0.85
                        }
                    } label: {
                        Label(
                            audio.isAccompanimentEnabled ? "背景音乐：开" : "背景音乐：关",
                            systemImage: audio.isAccompanimentEnabled ? "music.note" : "speaker.slash.fill"
                        )
                        .font(.caption.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(audio.isAccompanimentEnabled ? KTVTheme.neonGreen.opacity(0.24) : Color.white.opacity(0.08))
                        .foregroundStyle(audio.isAccompanimentEnabled ? KTVTheme.neonGreen : Color.white.opacity(0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    Button {
                        audio.isGuideVocalEnabled.toggle()
                        if audio.isGuideVocalEnabled && audio.guideVocalVolume < 0.05 {
                            audio.guideVocalVolume = 0.65
                        }
                    } label: {
                        Label(
                            audio.isGuideVocalEnabled ? "原唱引导：开" : "原唱引导：关",
                            systemImage: audio.isGuideVocalEnabled ? "person.wave.2.fill" : "person.slash"
                        )
                        .font(.caption.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(audio.isGuideVocalEnabled ? KTVTheme.neonPink.opacity(0.28) : Color.white.opacity(0.08))
                        .foregroundStyle(audio.isGuideVocalEnabled ? KTVTheme.neonPink : Color.white.opacity(0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }

                // 伴奏音量（拖动随时生效）
                HStack(spacing: 6) {
                    Text("伴奏量")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { audio.isAccompanimentEnabled ? audio.accompanimentVolume : 0 },
                            set: { val in
                                audio.accompanimentVolume = val
                                audio.isAccompanimentEnabled = val > 0.01
                            }
                        ),
                        in: 0...1,
                        step: 0.05
                    )
                    .tint(KTVTheme.neonGreen)
                    Text("\(Int((audio.isAccompanimentEnabled ? audio.accompanimentVolume : 0) * 100))%")
                        .font(.caption.monospacedDigit().bold())
                        .frame(width: 36, alignment: .trailing)
                }

                // 原唱音量（拖动随时实时生效，>0 自动开启原唱引导，0 自动关闭）
                HStack(spacing: 6) {
                    Text("原唱量")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { audio.isGuideVocalEnabled ? audio.guideVocalVolume : 0 },
                            set: { val in
                                audio.guideVocalVolume = val
                                audio.isGuideVocalEnabled = val > 0.01
                            }
                        ),
                        in: 0...1,
                        step: 0.05
                    )
                    .tint(KTVTheme.neonPink)
                    Text("\(Int((audio.isGuideVocalEnabled ? audio.guideVocalVolume : 0) * 100))%")
                        .font(.caption.monospacedDigit().bold())
                        .foregroundStyle(audio.isGuideVocalEnabled ? KTVTheme.neonPink : .secondary)
                        .frame(width: 36, alignment: .trailing)
                }

                // 升降调 (-6 ... +6 半音) + 八度容错开关
                HStack(spacing: 6) {
                    Text("升降调")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .leading)
                    Button { audio.pitchShiftSemitones = max(-6, audio.pitchShiftSemitones - 1) } label: {
                        Image(systemName: "minus.circle")
                    }
                    Slider(value: $audioBinding.pitchShiftSemitones, in: -6...6, step: 1)
                        .tint(KTVTheme.neonCyan)
                    Button { audio.pitchShiftSemitones = min(6, audio.pitchShiftSemitones + 1) } label: {
                        Image(systemName: "plus.circle")
                    }
                    Text(String(format: "%+.0f", audio.pitchShiftSemitones))
                        .font(.caption.monospacedDigit().bold())
                        .frame(width: 24, alignment: .trailing)
                }

                HStack {
                    Text("语速 \(String(format: "%.2fx", audio.playbackRate))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(value: $audioBinding.playbackRate, in: 0.75...1.25, step: 0.05)
                        .tint(KTVTheme.neonPink)
                    Button {
                        allowOctaveShift.toggle()
                    } label: {
                        Text(allowOctaveShift ? "八度适配:开" : "原调挑战")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(allowOctaveShift ? KTVTheme.neonCyan.opacity(0.22) : Color.white.opacity(0.08), in: Capsule())
                            .foregroundStyle(allowOctaveShift ? KTVTheme.neonCyan : Color.white)
                    }
                }
            }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            if !audio.isRunning {
                Button {
                    startSinging()
                } label: {
                    Label("开始跟唱打分", systemImage: "mic.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(KTVTheme.accentGradient)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            } else {
                // 唱一半可随时暂停 / 继续
                Button {
                    if audio.isPaused {
                        audio.resumeSingAlong()
                    } else {
                        audio.pauseSingAlong()
                    }
                } label: {
                    Label(audio.isPaused ? "继续" : "暂停", systemImage: audio.isPaused ? "play.fill" : "pause.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(audio.isPaused ? KTVTheme.neonGreen.opacity(0.28) : KTVTheme.neonAmber.opacity(0.24))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .stroke(audio.isPaused ? KTVTheme.neonGreen : KTVTheme.neonAmber, lineWidth: 1.2)
                                )
                        )
                        .foregroundStyle(audio.isPaused ? KTVTheme.neonGreen : KTVTheme.neonAmber)
                }
                .frame(maxWidth: 130)

                // 完成并生成 6 维唱功报告
                Button {
                    finishAndGenerateReport()
                } label: {
                    Label("完成打分", systemImage: "sparkles")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(KTVTheme.accentGradient)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
        }
    }

    private func startSinging() {
        lastScoredPhraseIndex = -1
        livePhraseRating = nil
        comboCount = 0

        // 清理旧临时缓存并准备本次临时复盘干声路径（退出报告即销毁，不永久保存）
        library.deleteTemporaryReviewFile(at: tempReviewAudioURL)
        let tmpURL = library.temporaryReviewURL(takeId: UUID().uuidString)
        tempReviewAudioURL = tmpURL

        let accURL = library.accompanimentURL(for: song.id)
        let vocURL = library.vocalsURL(for: song.id)

        Task {
            await audio.startSingAlong(
                accompanimentURL: accURL,
                vocalGuideURL: vocURL,
                tempRecordingURL: tmpURL
            )
        }
    }

    private func beginKtvScrub() {
        wasPlayingBeforeScrub = audio.isPlayingSong && !audio.isPaused
        if wasPlayingBeforeScrub {
            audio.pauseSingAlong()
        }
    }

    private func finishKtvScrub(to targetSeconds: Double) {
        performSeek(to: targetSeconds)
        if wasPlayingBeforeScrub && audio.isPlayingSong && audio.isPaused {
            audio.resumeSingAlong()
        }
        wasPlayingBeforeScrub = false
    }

    private func performSeek(to targetSeconds: Double) {
        let dur = max(1.0, audio.songDuration > 0 ? audio.songDuration : song.duration)
        let clamped = max(0.0, min(dur - 0.15, targetSeconds))
        sliderTime = clamped
        if audio.isPlayingSong {
            audio.seekSingAlong(to: clamped)
        } else {
            audio.currentTime = clamped
        }
        // 同步更新已评分乐句索引，避免快进触发漏唱 Miss、回退后可重新打分
        if let phrases = analysis?.phrases {
            lastScoredPhraseIndex = phrases.last(where: { $0.endTime <= clamped + 0.05 })?.index ?? -1
        }
        livePhraseRating = nil
    }

    private var fullscreenKTVView: some View {
        let allNotes = analysis?.phrases.flatMap(\.notes) ?? []
        let totalDur = max(1.0, audio.songDuration > 0 ? audio.songDuration : song.duration)
        return ZStack {
            KTVTheme.backgroundGradient.ignoresSafeArea()
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title)
                            .font(.headline)
                            .lineLimit(1)
                        Text(audio.currentPitchFrame.isVoiced
                             ? "当前 Key：\(PitchMath.midiToNoteName(audio.currentPitchFrame.midi)) (\(String(format: "%+.0f¢", PitchMath.centsFromNearestSemitone(audio.currentPitchFrame.midi))))"
                             : "全屏跟唱 · 唱高唱低自动追随 Key")
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(Color(red: 0.98, green: 0.80, blue: 0.08))
                    }
                    Spacer()
                    if let rating = livePhraseRating {
                        Text("\(rating) \(Int(livePhraseScore))")
                            .font(.subheadline.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(ratingColor(rating).opacity(0.22), in: Capsule())
                            .foregroundStyle(ratingColor(rating))
                    }
                    Button {
                        showFullscreenRoll = false
                    } label: {
                        Label("退出全屏", systemImage: "xmark.circle.fill")
                            .font(.subheadline.bold())
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.14), in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)

                if let lrc = lyrics, !lrc.lines.isEmpty {
                    let activeIdx = lrc.activeLineIndex(at: audio.currentTime)
                    let curLine = activeIdx.map { lrc.lines[$0].text } ?? "♪ 准备进唱 ♪"
                    Text(curLine)
                        .font(.title3.bold())
                        .foregroundStyle(KTVTheme.accentGradient)
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                }

                PitchRollCanvasView(
                    notes: allNotes,
                    userFrames: audio.livePitchHistory,
                    currentTime: isDraggingSlider ? sliderTime : audio.currentTime,
                    duration: totalDur,
                    keyTransposeSemitones: Double(audio.pitchShiftSemitones),
                    allowOctaveShift: allowOctaveShift,
                    isFullscreen: true,
                    onScrubStart: { beginKtvScrub() },
                    onSeek: { target in finishKtvScrub(to: target) },
                    onToggleFullscreen: { showFullscreenRoll = false }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                progressBar
                    .padding(.horizontal, 14)
                actionButtons
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }
        }
    }

    private var lyricJumpSheetView: some View {
        NavigationStack {
            List {
                if let lrc = lyrics, !lrc.lines.isEmpty {
                    ForEach(Array(lrc.lines.enumerated()), id: \.offset) { _, line in
                        if !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                performSeek(to: max(0.0, line.time - 0.3))
                                showLyricJumpSheet = false
                            } label: {
                                HStack {
                                    Text(formatTime(line.time))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(KTVTheme.neonCyan)
                                        .frame(width: 44, alignment: .leading)
                                    Text(line.text)
                                        .foregroundStyle(.primary)
                                }
                            }
                        }
                    }
                } else if let phrases = analysis?.phrases {
                    ForEach(phrases) { ph in
                        Button {
                            performSeek(to: max(0.0, ph.startTime - 0.3))
                            showLyricJumpSheet = false
                        } label: {
                            HStack {
                                Text(formatTime(ph.startTime))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(KTVTheme.neonCyan)
                                    .frame(width: 44, alignment: .leading)
                                Text("第 \(ph.index + 1) 乐句")
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("点击歌词跳转进度")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showLyricJumpSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func checkPhraseCompletion(at time: Double) {
        guard let phrases = analysis?.phrases else { return }
        if let completed = phrases.last(where: { $0.endTime <= time - 0.1 && $0.index > lastScoredPhraseIndex }) {
            lastScoredPhraseIndex = completed.index
            let res = VocalScoringEngine.evaluateRealtimePhrase(
                phrase: completed,
                userFrames: audio.livePitchHistory,
                keyTranspose: Double(audio.pitchShiftSemitones),
                allowOctaveShift: allowOctaveShift
            )
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                livePhraseScore = res.score
                livePhraseRating = res.rating
                if res.rating == "Perfect" || res.rating == "Great" || res.rating == "Good" {
                    comboCount += 1
                } else {
                    comboCount = 0
                }
            }
        }
    }

    private func finishAndGenerateReport() {
        let recordedFrames = audio.stop()
        guard let ref = analysis else { return }

        let config = ScoringConfig(
            allowOctaveShift: allowOctaveShift,
            keyTransposeSemitones: Double(audio.pitchShiftSemitones)
        )
        let report = VocalScoringEngine.evaluatePerformance(
            reference: ref,
            userFrames: recordedFrames,
            config: config,
            recordingFilename: nil
        )
        library.saveReport(report)
        finishedReport = report
    }

    private func ratingColor(_ rating: String) -> Color {
        switch rating {
        case "Perfect": return KTVTheme.neonGreen
        case "Great": return KTVTheme.neonCyan
        case "Good": return KTVTheme.neonAmber
        case "OK": return Color(red: 0.99, green: 0.57, blue: 0.24)
        default: return KTVTheme.neonRed
        }
    }

    private func formatTime(_ sec: Double) -> String {
        let s = max(0, Int(sec))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
