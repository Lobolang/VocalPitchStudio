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
    @State private var cueSheet: VocalCueSheet = .empty
    @State private var lyrics: LRCLyrics?
    @State private var allowOctaveShift: Bool = true
    @State private var showLRCImporter: Bool = false
    @State private var isSearchingLyrics: Bool = false
    @State private var lyricsNotice: String?

    // v2.0 扒唱精练（A–B 循环）与原唱唱法标注状态
    @State private var isStudyMode: Bool = false
    @State private var showBreathCues: Bool = true
    @State private var showExpressionCues: Bool = true
    @State private var studyAudioPreset: String = "vocal" // "vocal" | "mix" | "bgm"
    @State private var pointA: Double = 0.0
    @State private var pointB: Double = 8.0

    // 实时单句反馈与 Combo 状态
    @State private var lastScoredPhraseIndex: Int = -1
    @State private var livePhraseRating: String?
    @State private var livePhraseScore: Double = 0
    @State private var comboCount: Int = 0
    @State private var tempReviewAudioURL: URL?
    @State private var finishedReport: VocalReport?
    @State private var finishedReference: ReferenceAnalysis?
    @State private var showPartialChoiceAlert: Bool = false
    @State private var pendingSungRange: (startTime: Double, endTime: Double, firstPhraseNumber: Int, lastPhraseNumber: Int, sungPhraseCount: Int, totalPhraseCount: Int)?
    @State private var isDraggingSlider: Bool = false
    @State private var sliderTime: Double = 0.0
    @State private var wasPlayingBeforeScrub: Bool = false
    @State private var showFullscreenRoll: Bool = false
    @State private var showLyricJumpSheet: Bool = false

    var body: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()

                VStack(spacing: 9) {
                    // 1. 顶部歌曲信息、导入 LRC 与收音模式
                    topBar

                    // 1.5 模式切换：正常跟唱 / 扒唱精练 (A-B)
                    modeSwitcherBar

                    // 2. 同步歌词显示区（MP3 内嵌歌词 / .lrc / 乐句提示）
                    lyricsPanel

                    // 3. 60/120fps KTV 音高卷帘（原唱气口/假声/强弱/颤音/滑音标注 + A–B 幕布 + 全屏）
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
                            cueSheet: cueSheet,
                            showBreathCues: showBreathCues,
                            showExpressionCues: showExpressionCues,
                            abLoopRange: isStudyMode ? (pointA, pointB) : nil,
                            onToggleBreathCues: { showBreathCues.toggle() },
                            onToggleExpressionCues: { showExpressionCues.toggle() },
                            onScrubStart: { beginKtvScrub() },
                            onSeek: { target in finishKtvScrub(to: target) },
                            onToggleFullscreen: { showFullscreenRoll = true }
                        )
                        .frame(maxHeight: 220)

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

                    // 5. 正常模式显示调音台 / 扒唱模式显示 A–B 精练控制台
                    if isStudyMode {
                        abStudyConsole
                    } else {
                        mixerConsole
                    }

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
                cueSheet = VocalCueAnalyzer.analyze(reference: analysis)
                lyrics = library.loadLyrics(for: song.id)
                audio.clearABLoop()
                audio.resetForModeSwitch(toTime: 0.0)
                audio.refreshAutoRoutingMode()
                audio.pitchShiftSemitones = 0
                audio.playbackRate = 1.0
                audio.isAccompanimentEnabled = true
                audio.isGuideVocalEnabled = false
                audio.accompanimentVolume = 1.0
                audio.guideVocalVolume = 0.65
                audio.updateVolumes()
                sliderTime = 0.0
                initDefaultABRange()

                // 旧版导入的歌曲自动用已分离的 AI 音轨在 1.5s 内静默升级为 v2.1 AI-VAD + 多段转音精修谱！
                if let cur = analysis, cur.analysisVersion < CoreMLSeparationService.currentAnalysisVersion {
                    lyricsNotice = "✨ 正在用 AI-VAD 精修乐句与多段转音音符…"
                    Task {
                        if let upgraded = await library.reanalyzeSongFromSeparatedStems(song) {
                            analysis = upgraded
                            cueSheet = VocalCueAnalyzer.analyze(reference: upgraded)
                            initDefaultABRange()
                            lyricsNotice = "✓ 已自动升级 AI-VAD 与多段转音乐谱"
                        } else {
                            lyricsNotice = nil
                        }
                    }
                }
            }
            .onDisappear {
                audio.clearABLoop()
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
                guard audio.isRunning && audio.isPlayingSong && !audio.isPaused else { return }
                if !isStudyMode {
                    checkPhraseCompletion(at: newTime)
                }
                if !isStudyMode && !audio.isABLoopEnabled && audio.songDuration > 1.0 && newTime >= audio.songDuration - 0.15 {
                    finishAndGenerateFullReport()
                }
            }
            .alert("未唱完全曲，选择分析范围", isPresented: $showPartialChoiceAlert) {
                if let range = pendingSungRange {
                    Button("🎯 仅分析已唱段落（推荐）") {
                        finishAndGenerateSegmentReport(startTime: range.startTime, endTime: range.endTime, label: "片段", preferABRange: nil)
                    }
                }
                Button("📊 按整首歌结算") {
                    finishAndGenerateFullReport()
                }
                Button("继续唱", role: .cancel) {
                    if audio.isPlayingSong && audio.isPaused {
                        audio.resumeSingAlong()
                    }
                }
            } message: {
                if let range = pendingSungRange {
                    Text("检测到你已唱第 \(range.firstPhraseNumber)–\(range.lastPhraseNumber) 句（\(formatTime(range.startTime))–\(formatTime(range.endTime))，共 \(range.sungPhraseCount)/\(range.totalPhraseCount) 句）。选择「仅分析已唱段落」将不扣未唱完的完整度分。")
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
                    Task {
                        if let upgraded = await library.reanalyzeSongFromSeparatedStems(song) {
                            analysis = upgraded
                        } else {
                            analysis = library.loadAnalysis(for: song.id)
                        }
                        cueSheet = VocalCueAnalyzer.analyze(reference: analysis)
                    }
                }
            }
            .navigationDestination(item: $finishedReport) { report in
                VocalReportView(
                    report: report,
                    reference: finishedReference ?? analysis,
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
                            cueSheet = VocalCueAnalyzer.analyze(reference: analysis)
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
            compactCenteredLyricsContent(isFullscreen: false)
                .frame(maxWidth: .infinity)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if (lyrics?.lines.isEmpty == false) || (analysis?.phrases.isEmpty == false) {
                showLyricJumpSheet = true
            }
        }
    }

    @ViewBuilder
    private func compactCenteredLyricsContent(isFullscreen: Bool) -> some View {
        let now = isDraggingSlider ? sliderTime : audio.currentTime
        let phrases = analysis?.phrases ?? []
        let allNotes = phrases.flatMap(\.notes)
        let inVocalPhrase = phrases.contains { now >= $0.startTime - 0.25 && now <= $0.endTime + 0.25 }
        let nextPhrase = phrases.first { $0.startTime > now + 0.25 }

        VStack(spacing: 4) {
            if let lrc = lyrics, !lrc.singingLines.isEmpty {
                let displayLines = lrc.singingLines
                // 正常 KTV 0.25s 视觉提前切行 + 严格单调递增，绝不回跳上一句、绝不晚一秒！
                let switchTime = now + 0.25
                let activeIdx = displayLines.lastIndex(where: { $0.time <= switchTime })

                // 判断是否处于前奏（首句尚未开始）或长间奏即将进唱（上一句已唱完且下一句 <=3.5s 内进唱）
                let upcomingCountdownIdx: Int? = {
                    guard audio.isRunning else { return nil }
                    if activeIdx == nil {
                        return 0
                    }
                    if let cur = activeIdx, cur + 1 < displayLines.count {
                        let curLine = displayLines[cur]
                        let nextLine = displayLines[cur + 1]
                        let gapToNext = nextLine.time - now
                        let finishedCurrent = !inVocalPhrase && (now - curLine.time) > 2.2
                        if finishedCurrent && gapToNext > 0.25 && gapToNext <= 3.5 {
                            return cur + 1
                        }
                    }
                    return nil
                }()

                if let upIdx = upcomingCountdownIdx {
                    let upLine = displayLines[upIdx]
                    let afterLine = (upIdx + 1 < displayLines.count) ? displayLines[upIdx + 1].text : ""
                    let rem = max(0.0, upLine.time - now)
                    HStack(spacing: 6) {
                        if rem <= 3.2 {
                            let lit = max(1, min(3, Int(ceil(rem))))
                            HStack(spacing: 3) {
                                ForEach(0..<3, id: \.self) { i in
                                    Circle()
                                        .fill((3 - i) <= lit ? Color(red: 0.98, green: 0.80, blue: 0.08) : Color.white.opacity(0.22))
                                        .frame(width: 6, height: 6)
                                }
                            }
                        }
                        Text(upLine.text)
                            .font(.system(size: isFullscreen ? 18 : 16, weight: .bold))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                    }
                    if !afterLine.isEmpty {
                        Text(afterLine)
                            .font(.system(size: isFullscreen ? 14 : 12.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.38))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                } else {
                    let idx = activeIdx ?? 0
                    let line = displayLines[idx]
                    let lineStart = line.time
                    let lineEnd = line.endTime ?? (idx + 1 < displayLines.count ? displayLines[idx + 1].time : (lineStart + 4.0))
                    let nextLine = (idx + 1 < displayLines.count) ? displayLines[idx + 1].text : ""

                    styledLyricText(
                        text: line.text.isEmpty ? "♪" : line.text,
                        lineStart: lineStart,
                        lineEnd: lineEnd,
                        notes: allNotes,
                        fontSize: isFullscreen ? 19 : 17
                    )
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                    .minimumScaleFactor(0.68)

                    if !nextLine.isEmpty {
                        Text(nextLine)
                            .font(.system(size: isFullscreen ? 14 : 12.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.38))
                            .multilineTextAlignment(.center)
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                    }
                }
            } else if !phrases.isEmpty {
                let activePhrase = phrases.first { now >= $0.startTime && now <= $0.endTime }
                if let ap = activePhrase {
                    Text("第 \(ap.index + 1) / \(phrases.count) 乐句")
                        .font(.subheadline.bold())
                        .foregroundStyle(KTVTheme.neonCyan)
                } else if let np = nextPhrase, audio.isRunning {
                    Text("♪ 间奏 · \(max(1, Int(ceil(np.startTime - now))))s 后进唱 ♪")
                        .font(.subheadline.bold())
                        .foregroundStyle(KTVTheme.neonCyan)
                } else {
                    Text("♪ 跟随音高条演唱 ♪")
                        .font(.subheadline.bold())
                        .foregroundStyle(KTVTheme.neonCyan)
                }
                if let notice = lyricsNotice {
                    Text(notice)
                        .font(.caption2)
                        .foregroundStyle(KTVTheme.neonGreen)
                        .lineLimit(1)
                }
            } else {
                Text("准备开始 K 歌跟唱")
                    .font(.subheadline.bold())
            }
        }
    }

    private func styledLyricText(
        text: String,
        lineStart: Double,
        lineEnd: Double,
        notes: [NoteBlock],
        fontSize: CGFloat
    ) -> Text {
        guard showExpressionCues || showBreathCues else {
            return Text(text)
                .font(.system(size: fontSize, weight: .bold))
                .foregroundColor(.white)
        }
        let segments = VocalCueAnalyzer.buildStyledLyricSegments(
            text: text,
            lineStart: lineStart,
            lineEnd: lineEnd,
            notes: notes,
            cueSheet: cueSheet
        )
        guard !segments.isEmpty else {
            return Text(text).font(.system(size: fontSize, weight: .bold)).foregroundColor(.white)
        }
        var combined = Text("")
        let purple = Color(red: 0.85, green: 0.71, blue: 1.0)
        let warmOrange = Color(red: 0.99, green: 0.73, blue: 0.45)
        let softCyan = Color(red: 0.73, green: 0.90, blue: 0.99)
        for seg in segments {
            switch seg.cue {
            case .breath:
                if showBreathCues {
                    combined = combined + Text("💨")
                        .font(.system(size: fontSize - 4, weight: .bold))
                        .foregroundColor(KTVTheme.neonCyan)
                } else {
                    combined = combined + Text(" ")
                }
            case .falsetto:
                if showExpressionCues {
                    combined = combined + Text("\(seg.text)☁️")
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundColor(purple)
                        .underline(true, color: purple.opacity(0.85))
                } else {
                    combined = combined + Text(seg.text).font(.system(size: fontSize, weight: .bold)).foregroundColor(.white)
                }
            case .strong:
                if showExpressionCues {
                    combined = combined + Text(seg.text)
                        .font(.system(size: fontSize, weight: .black))
                        .foregroundColor(warmOrange)
                } else {
                    combined = combined + Text(seg.text).font(.system(size: fontSize, weight: .bold)).foregroundColor(.white)
                }
            case .soft:
                if showExpressionCues {
                    combined = combined + Text("\(seg.text)💧")
                        .font(.system(size: fontSize, weight: .semibold))
                        .foregroundColor(softCyan)
                } else {
                    combined = combined + Text(seg.text).font(.system(size: fontSize, weight: .bold)).foregroundColor(.white)
                }
            case .normal:
                combined = combined + Text(seg.text)
                    .font(.system(size: fontSize, weight: .bold))
                    .foregroundColor(.white)
            }
        }
        return combined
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
                if isDraggingSlider {
                    Text(formatTime(sliderTime))
                        .foregroundStyle(KTVTheme.neonAmber)
                }
                Spacer()
                Text(formatTime(totalDur))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var modeSwitcherBar: some View {
        HStack(spacing: 4) {
            Button {
                switchToNormalMode()
            } label: {
                Text("🎤 正常跟唱")
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(!isStudyMode ? KTVTheme.accentGradient : LinearGradient(colors: [.clear], startPoint: .leading, endPoint: .trailing))
                    .foregroundStyle(!isStudyMode ? .white : .white.opacity(0.65))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)

            Button {
                switchToStudyMode()
            } label: {
                Text("🔁 扒唱精练 (A-B)")
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(isStudyMode ? KTVTheme.accentGradient : LinearGradient(colors: [.clear], startPoint: .leading, endPoint: .trailing))
                    .foregroundStyle(isStudyMode ? .white : .white.opacity(0.65))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
        }
        .padding(3)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.white.opacity(0.10), lineWidth: 0.8))
    }

    private var abStudyConsole: some View {
        let totalDur = max(2.0, audio.songDuration > 0 ? audio.songDuration : song.duration)
        let emerald = Color(red: 0.20, green: 0.83, blue: 0.60)
        return GlassCard {
            VStack(spacing: 8) {
                HStack {
                    Text("🔁 A–B 区间 \(formatTimeDeci(pointA)) → \(formatTimeDeci(pointB))")
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(.white)
                    Spacer()
                    Text("第 \(audio.loopIterationCount) 遍")
                        .font(.caption2.bold().monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(emerald.opacity(0.20), in: Capsule())
                        .foregroundStyle(emerald)
                }

                // 1. 听音三选一：纯原唱清唱 / 原唱+轻伴奏 / 纯伴奏跟唱
                HStack(spacing: 6) {
                    studyPill("🎙 纯原唱", active: studyAudioPreset == "vocal", tint: KTVTheme.neonPink) {
                        applyStudyAudioPreset("vocal")
                    }
                    studyPill("🎵 原唱+轻伴", active: studyAudioPreset == "mix", tint: KTVTheme.neonPink) {
                        applyStudyAudioPreset("mix")
                    }
                    studyPill("🎹 纯伴奏", active: studyAudioPreset == "bgm", tint: KTVTheme.neonPink) {
                        applyStudyAudioPreset("bgm")
                    }
                }

                // 2. 变速不变调四档速选
                HStack(spacing: 6) {
                    ForEach([Float(0.65), Float(0.75), Float(0.85), Float(1.0)], id: \.self) { sp in
                        let active = abs(audio.playbackRate - sp) < 0.02
                        studyPill(String(format: "%.2gx", sp), active: active, tint: KTVTheme.neonCyan) {
                            audio.playbackRate = sp
                        }
                    }
                }

                // 3. 设 A / 设 B / 锁当前句 / 重听 A
                HStack(spacing: 6) {
                    studyPill("📍 设A", active: false, tint: emerald) {
                        let cur = audio.currentTime
                        pointA = max(0, min(cur, pointB - 0.8))
                        syncABLoopToEngine()
                    }
                    studyPill("📍 设B", active: false, tint: KTVTheme.neonPink) {
                        let cur = audio.currentTime
                        pointB = min(totalDur, max(cur, pointA + 0.8))
                        syncABLoopToEngine()
                    }
                    studyPill("🎯 锁当前句", active: false, tint: KTVTheme.neonCyan) {
                        lockCurrentPhraseForAB()
                    }
                    studyPill("↺ 重听A", active: false, tint: KTVTheme.neonAmber) {
                        performSeek(to: pointA, resetAudioTake: true)
                    }
                }

                // 4. A / B 微调滑块
                HStack(spacing: 6) {
                    Text("A").font(.caption2.bold()).foregroundStyle(emerald)
                    Slider(
                        value: Binding(
                            get: { min(pointA, max(0, totalDur - 0.8)) },
                            set: { v in
                                pointA = min(v, pointB - 0.8)
                                syncABLoopToEngine()
                            }
                        ),
                        in: 0...max(0.8, totalDur - 0.8)
                    )
                    .tint(emerald)

                    Text("B").font(.caption2.bold()).foregroundStyle(KTVTheme.neonPink)
                    Slider(
                        value: Binding(
                            get: { max(pointB, pointA + 0.8) },
                            set: { v in
                                pointB = max(v, pointA + 0.8)
                                syncABLoopToEngine()
                            }
                        ),
                        in: 0.8...totalDur
                    )
                    .tint(KTVTheme.neonPink)
                }
            }
        }
    }

    private func studyPill(_ title: String, active: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(active ? tint.opacity(0.32) : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(active ? tint : tint.opacity(0.32), lineWidth: active ? 1.2 : 0.8))
                .foregroundStyle(active ? .white : tint)
        }
        .buttonStyle(.plain)
    }

    private func initDefaultABRange() {
        let totalDur = max(2.0, audio.songDuration > 0 ? audio.songDuration : song.duration)
        if let first = analysis?.phrases.first {
            pointA = max(0, first.startTime - 0.25)
            pointB = min(totalDur, max(pointA + 2.0, first.endTime + 0.25))
        } else {
            pointA = 0.0
            pointB = min(totalDur, 8.0)
        }
    }

    private func switchToNormalMode() {
        guard isStudyMode else { return }
        // 彻底隔离扒唱与正常跟唱：先切标记并停止/清空扒唱会话、音高轨与临时干声，归零到 0:00 绝不带入扒唱进度或误触发打分
        isStudyMode = false
        showPartialChoiceAlert = false
        pendingSungRange = nil
        audio.clearABLoop()
        audio.resetForModeSwitch(toTime: 0.0)
        library.deleteTemporaryReviewFile(at: tempReviewAudioURL)
        tempReviewAudioURL = nil
        lastScoredPhraseIndex = -1
        livePhraseRating = nil
        livePhraseScore = 0
        comboCount = 0
        isDraggingSlider = false
        sliderTime = 0.0

        audio.playbackRate = 1.0
        audio.isAccompanimentEnabled = true
        audio.accompanimentVolume = 1.0
        audio.isGuideVocalEnabled = false
        audio.updateVolumes()
    }

    private func switchToStudyMode() {
        guard !isStudyMode else { return }
        // 切入扒唱精练前先按当前游标锁定目标句，再彻底隔离并清空正常跟唱会话与音高轨
        let hintTime = audio.currentTime
        if hintTime > 0.2 {
            lockCurrentPhraseForAB(autoSeek: false, anchorTime: hintTime)
        } else {
            initDefaultABRange()
        }
        isStudyMode = true
        showPartialChoiceAlert = false
        pendingSungRange = nil
        audio.resetForModeSwitch(toTime: pointA)
        library.deleteTemporaryReviewFile(at: tempReviewAudioURL)
        tempReviewAudioURL = nil
        lastScoredPhraseIndex = -1
        livePhraseRating = nil
        livePhraseScore = 0
        comboCount = 0
        isDraggingSlider = false
        sliderTime = pointA

        applyStudyAudioPreset(studyAudioPreset)
        if abs(audio.playbackRate - 1.0) < 0.02 {
            audio.playbackRate = 0.75
        }
        syncABLoopToEngine()
    }

    private func applyStudyAudioPreset(_ preset: String) {
        studyAudioPreset = preset
        switch preset {
        case "vocal":
            audio.isAccompanimentEnabled = false
            audio.isGuideVocalEnabled = true
            audio.guideVocalVolume = 1.0
        case "mix":
            audio.isAccompanimentEnabled = true
            audio.accompanimentVolume = 0.30
            audio.isGuideVocalEnabled = true
            audio.guideVocalVolume = 1.0
        default:
            audio.isAccompanimentEnabled = true
            audio.accompanimentVolume = 0.95
            audio.isGuideVocalEnabled = false
        }
        audio.updateVolumes()
    }

    private func lockCurrentPhraseForAB(autoSeek: Bool = true, anchorTime: Double? = nil) {
        let totalDur = max(2.0, audio.songDuration > 0 ? audio.songDuration : song.duration)
        let cur = anchorTime ?? audio.currentTime
        if let phrases = analysis?.phrases, !phrases.isEmpty {
            let target = phrases.first(where: { cur >= $0.startTime - 0.4 && cur <= $0.endTime + 0.4 })
                ?? phrases.first(where: { $0.startTime >= cur })
                ?? phrases.last!
            pointA = max(0.0, target.startTime - 0.25)
            pointB = min(totalDur, max(pointA + 1.5, target.endTime + 0.3))
        } else {
            pointA = max(0.0, cur)
            pointB = min(totalDur, pointA + 6.0)
        }
        syncABLoopToEngine()
        if autoSeek {
            if audio.isPlayingSong {
                performSeek(to: pointA, resetAudioTake: true)
            } else {
                sliderTime = pointA
                audio.currentTime = pointA
            }
        }
    }

    private func syncABLoopToEngine() {
        audio.setABLoop(a: pointA, b: pointB, enabled: isStudyMode)
    }

    private func formatTimeDeci(_ sec: Double) -> String {
        let clamped = max(0, sec)
        let m = Int(clamped) / 60
        let s = Int(clamped) % 60
        let d = Int((clamped - floor(clamped)) * 10)
        return String(format: "%d:%02d.%d", m, s, d)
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
                    Label(isStudyMode ? "开始扒唱 A-B 段" : "开始跟唱打分", systemImage: isStudyMode ? "repeat.circle.fill" : "mic.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(KTVTheme.accentGradient)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            } else {
                // 唱一半可一键原位重唱（无需退出重进，保留当前升降调/音量/A-B区间）
                Button {
                    restartSinging()
                } label: {
                    Label("重唱", systemImage: "arrow.counterclockwise")
                        .font(.subheadline.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(KTVTheme.neonCyan.opacity(0.18))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .stroke(KTVTheme.neonCyan.opacity(0.75), lineWidth: 1.2)
                                )
                        )
                        .foregroundStyle(KTVTheme.neonCyan)
                }
                .frame(maxWidth: 88)

                // 唱一半可随时暂停 / 继续
                Button {
                    if audio.isPaused {
                        audio.resumeSingAlong()
                    } else {
                        audio.pauseSingAlong()
                    }
                } label: {
                    Label(audio.isPaused ? "继续" : "暂停", systemImage: audio.isPaused ? "play.fill" : "pause.fill")
                        .font(.subheadline.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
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
                .frame(maxWidth: 96)

                // 完成并生成 6 维唱功报告（扒唱模式直接单独分析 A-B 段；正常模式未唱完可自选仅分析已唱段落）
                Button {
                    handleFinishButtonTap()
                } label: {
                    Label(isStudyMode ? "分析 A-B 段" : "完成打分", systemImage: "sparkles")
                        .font(.subheadline.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(KTVTheme.accentGradient)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
        }
    }

    private func startSinging(forceFromStart: Bool = false) {
        lastScoredPhraseIndex = -1
        livePhraseRating = nil
        livePhraseScore = 0
        comboCount = 0
        isDraggingSlider = false
        showPartialChoiceAlert = false
        pendingSungRange = nil

        // 清理旧临时缓存并准备本次临时复盘干声路径
        library.deleteTemporaryReviewFile(at: tempReviewAudioURL)
        let tmpURL = library.temporaryReviewURL(takeId: UUID().uuidString)
        tempReviewAudioURL = tmpURL

        let accURL = library.accompanimentURL(for: song.id)
        let vocURL = library.vocalsURL(for: song.id)
        let totalDur = max(1.0, audio.songDuration > 0 ? audio.songDuration : song.duration)
        let startAt: Double
        if isStudyMode {
            startAt = pointA
            syncABLoopToEngine()
            audio.loopIterationCount = 1
        } else if !forceFromStart && audio.currentTime > 0.5 && audio.currentTime < totalDur - 2.0 {
            startAt = audio.currentTime
        } else {
            startAt = 0.0
        }
        sliderTime = startAt

        Task {
            await audio.startSingAlong(
                accompanimentURL: accURL,
                vocalGuideURL: vocURL,
                tempRecordingURL: tmpURL,
                initialStartTime: startAt
            )
        }
    }

    private func restartSinging() {
        startSinging(forceFromStart: true)
    }

    private func beginKtvScrub() {
        wasPlayingBeforeScrub = audio.isPlayingSong && !audio.isPaused
        if wasPlayingBeforeScrub {
            audio.pauseSingAlong()
        }
    }

    private func finishKtvScrub(to targetSeconds: Double) {
        performSeek(to: targetSeconds, resetAudioTake: isStudyMode)
        if wasPlayingBeforeScrub && audio.isPlayingSong && audio.isPaused {
            audio.resumeSingAlong()
        }
        wasPlayingBeforeScrub = false
    }

    private func performSeek(to targetSeconds: Double, resetAudioTake: Bool = false) {
        let dur = max(1.0, audio.songDuration > 0 ? audio.songDuration : song.duration)
        let clamped = max(0.0, min(dur - 0.15, targetSeconds))
        sliderTime = clamped
        if audio.isPlayingSong {
            audio.seekSingAlong(to: clamped, resetAudioTake: resetAudioTake)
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

                if lyrics?.lines.isEmpty == false {
                    compactCenteredLyricsContent(isFullscreen: true)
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
                    cueSheet: cueSheet,
                    showBreathCues: showBreathCues,
                    showExpressionCues: showExpressionCues,
                    abLoopRange: isStudyMode ? (pointA, pointB) : nil,
                    onToggleBreathCues: { showBreathCues.toggle() },
                    onToggleExpressionCues: { showExpressionCues.toggle() },
                    onScrubStart: { beginKtvScrub() },
                    onSeek: { target in finishKtvScrub(to: target) },
                    onToggleFullscreen: { showFullscreenRoll = false }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isStudyMode {
                    HStack(spacing: 6) {
                        studyPill(String(format: "%.2gx", audio.playbackRate), active: true, tint: KTVTheme.neonCyan) {
                            let next: Float = audio.playbackRate < 0.7 ? 0.75 : (audio.playbackRate < 0.8 ? 0.85 : (audio.playbackRate < 0.95 ? 1.0 : 0.65))
                            audio.playbackRate = next
                        }
                        studyPill("🎯 锁当前句", active: false, tint: KTVTheme.neonCyan) { lockCurrentPhraseForAB() }
                        studyPill("↺ 重听A", active: false, tint: KTVTheme.neonAmber) { performSeek(to: pointA, resetAudioTake: true) }
                    }
                    .padding(.horizontal, 14)
                }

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
                                let target = max(0.0, line.time - 0.3)
                                if isStudyMode {
                                    let totalDur = max(2.0, audio.songDuration > 0 ? audio.songDuration : song.duration)
                                    pointA = target
                                    if let ph = analysis?.phrases.first(where: { $0.endTime > line.time + 0.3 }) {
                                        pointB = min(totalDur, max(pointA + 2.0, ph.endTime + 0.3))
                                    } else {
                                        pointB = min(totalDur, pointA + 8.0)
                                    }
                                    syncABLoopToEngine()
                                }
                                performSeek(to: target, resetAudioTake: isStudyMode)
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
                            let target = max(0.0, ph.startTime - 0.3)
                            if isStudyMode {
                                let totalDur = max(2.0, audio.songDuration > 0 ? audio.songDuration : song.duration)
                                pointA = target
                                pointB = min(totalDur, max(pointA + 1.5, ph.endTime + 0.3))
                                syncABLoopToEngine()
                            }
                            performSeek(to: target, resetAudioTake: isStudyMode)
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

    private func handleFinishButtonTap() {
        showFullscreenRoll = false
        guard let ref = analysis else { return }
        if isStudyMode {
            // 扒唱精练模式：直接独立分析当前 A–B 区间（不扣曲外完整度分）
            finishAndGenerateSegmentReport(startTime: pointA, endTime: pointB, label: "A-B", preferABRange: (pointA, pointB))
            return
        }
        // 正常跟唱模式：若提前点结束且仅唱了部分乐句（<82%），弹出自选「仅分析已唱段落」或「按整首结算」
        let curFrames = audio.currentRecordedFramesSnapshot()
        if let sung = VocalScoringEngine.detectSungRange(reference: ref, userFrames: curFrames),
           sung.totalPhraseCount >= 3,
           Double(sung.sungPhraseCount) / Double(sung.totalPhraseCount) < 0.82 {
            audio.pauseSingAlong()
            pendingSungRange = sung
            showPartialChoiceAlert = true
            return
        }
        finishAndGenerateFullReport()
    }

    private func finishAndGenerateSegmentReport(
        startTime: Double,
        endTime: Double,
        label: String,
        preferABRange: (Double, Double)?
    ) {
        let take = audio.stopAndCollectTake(preferABRange: preferABRange)
        guard let ref = analysis else { return }

        let config = ScoringConfig(
            allowOctaveShift: allowOctaveShift,
            keyTransposeSemitones: Double(audio.pitchShiftSemitones)
        )
        let segOut = VocalScoringEngine.evaluateSegmentPerformance(
            reference: ref,
            userFrames: take.frames,
            startTime: startTime,
            endTime: endTime,
            label: label,
            config: config,
            userAudioOffsetSec: take.startTimeSec,
            recordedPlaybackRate: take.playbackRate,
            recordingFilename: nil
        )
        var report = segOut.report
        let slicedRef = segOut.slicedReference
        if let audioFile = take.audioURL,
           let savedURL = library.saveReportAudio(from: audioFile, for: report.id) {
            report.userRecordingFilename = savedURL.lastPathComponent
            tempReviewAudioURL = savedURL
        }
        library.saveReport(report)
        finishedReference = slicedRef
        finishedReport = report
    }

    private func finishAndGenerateFullReport() {
        let take = audio.stopAndCollectTake(preferABRange: nil)
        guard let ref = analysis else { return }

        let config = ScoringConfig(
            allowOctaveShift: allowOctaveShift,
            keyTransposeSemitones: Double(audio.pitchShiftSemitones)
        )
        var report = VocalScoringEngine.evaluatePerformance(
            reference: ref,
            userFrames: take.frames,
            config: config,
            recordingFilename: nil
        )
        if abs(take.startTimeSec) > 0.1 {
            report.userAudioOffsetSec = take.startTimeSec
        }
        if abs(take.playbackRate - 1.0) > 0.02 {
            report.recordedPlaybackRate = take.playbackRate
        }
        // 持久化保存本场干声至 Reports/<report.id>.m4a，历史报告也能随时回放与 AI 生成（可随时删除）
        if let audioFile = take.audioURL,
           let savedURL = library.saveReportAudio(from: audioFile, for: report.id) {
            report.userRecordingFilename = savedURL.lastPathComponent
            tempReviewAudioURL = savedURL
        }
        library.saveReport(report)
        finishedReference = ref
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
