import SwiftUI

/// KTV 实时跟唱工作台：
/// - 实时滚动 60/120fps 音高卷帘（原唱参考音高条 + 用户实时音高轨迹）
/// - 同步滚动 `.lrc` 歌词（未导入歌词时自动显示乐句编号与时间轴）
/// - 单句完成即时弹出 Perfect/Great/Good/Miss 与 Combo 连击
/// - 专业调音控制栏：原唱/伴奏切换、升降调 (±6 半音)、变速 (0.75x-1.25x)、耳机/外放 AEC 切换、跨八度自适应
struct SingStudioView: View {
    let song: SongPackage

    @Environment(\.dismiss) private var dismiss
    @Environment(AudioEngineManager.self) private var audio
    @Environment(SongLibraryStore.self) private var library

    @State private var analysis: ReferenceAnalysis?
    @State private var lyrics: LRCLyrics?
    @State private var allowOctaveShift: Bool = true
    @State private var isGuideVocalOn: Bool = false

    // 实时单句反馈与 Combo 状态
    @State private var lastScoredPhraseIndex: Int = -1
    @State private var livePhraseRating: String?
    @State private var livePhraseScore: Double = 0
    @State private var comboCount: Int = 0
    @State private var currentTakeId: String = UUID().uuidString
    @State private var finishedReport: VocalReport?

    var body: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()

                VStack(spacing: 12) {
                    // 1. 顶部歌曲信息与实时评级
                    topBar

                    // 2. 同步 LRC 歌词显示区（或乐句进度条）
                    lyricsPanel

                    // 3. 60/120fps KTV 音高卷帘主画布 + 单句评级悬浮徽章
                    ZStack(alignment: .topTrailing) {
                        let allNotes = analysis?.phrases.flatMap(\.notes) ?? []
                        PitchRollCanvasView(
                            notes: allNotes,
                            userFrames: audio.livePitchHistory,
                            currentTime: audio.currentTime,
                            keyTransposeSemitones: Double(audio.pitchShiftSemitones),
                            allowOctaveShift: allowOctaveShift
                        )
                        .frame(maxHeight: 240)

                        if let rating = livePhraseRating {
                            VStack(alignment: .trailing, spacing: 2) {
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
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .padding(10)
                            .transition(.scale.combined(with: .opacity))
                        }
                    }

                    // 4. 播放进度条
                    progressBar

                    // 5. 调音台（原伴唱 / 升降调 / 变速 / 防串音 / 跨八度）
                    mixerConsole

                    Spacer(minLength: 4)

                    // 6. 底部主操作按钮
                    actionButtons
                }
                .padding()
            }
            .onAppear {
                analysis = library.loadAnalysis(for: song.id)
                lyrics = library.loadLyrics(for: song.id)
                audio.pitchShiftSemitones = 0
                audio.playbackRate = 1.0
                audio.guideVocalVolume = 0
                audio.accompanimentVolume = 0.85
            }
            .onDisappear {
                if audio.isRunning {
                    audio.stop()
                }
            }
            .onChange(of: audio.currentTime) { _, newTime in
                checkPhraseCompletion(at: newTime)
                // 曲终自动结算生成报告
                if audio.isPlayingSong && audio.songDuration > 1.0 && newTime >= audio.songDuration - 0.15 {
                    finishAndGenerateReport()
                }
            }
            .navigationDestination(item: $finishedReport) { report in
                VocalReportView(report: report, reference: analysis)
            }
        }
    }

    private var topBar: some View {
        @Bindable var audioBinding = audio
        return HStack {
            Button {
                audio.stop()
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.7))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(song.estimatedKey)
                    Text("·")
                    Text(audio.currentPitchFrame.isVoiced ? "当前音高 \(PitchMath.midiToNoteName(audio.currentPitchFrame.midi))" : "等待发声")
                        .foregroundStyle(KTVTheme.neonCyan)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()

            Picker("收音模式", selection: $audioBinding.routingMode) {
                ForEach(AudioRoutingMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .tint(KTVTheme.neonCyan)
            .disabled(audio.isRunning)
        }
    }

    private var lyricsPanel: some View {
        GlassCard {
            VStack(spacing: 6) {
                if let lrc = lyrics, !lrc.lines.isEmpty {
                    let activeIdx = lrc.activeLineIndex(at: audio.currentTime)
                    let curLine = activeIdx.map { lrc.lines[$0].text } ?? "准备进唱..."
                    let nextLine = activeIdx.flatMap { idx in
                        (idx + 1 < lrc.lines.count) ? lrc.lines[idx + 1].text : ""
                    } ?? (lrc.lines.first?.text ?? "")

                    Text(curLine.isEmpty ? "♪ 间奏 ♪" : curLine)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(KTVTheme.accentGradient)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .animation(.easeInOut(duration: 0.2), value: curLine)

                    Text(nextLine)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                } else if let phrases = analysis?.phrases, !phrases.isEmpty {
                    let activePhrase = phrases.first { audio.currentTime >= $0.startTime && audio.currentTime <= $0.endTime }
                    Text(activePhrase.map { "第 \($0.index + 1) / \(phrases.count) 乐句" } ?? "♪ 跟随下方蓝色音高条演唱 ♪")
                        .font(.headline)
                        .foregroundStyle(KTVTheme.neonCyan)
                    Text("可在曲库页为本歌导入 .lrc 文件开启同步歌词")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("准备开始 K 歌跟唱")
                        .font(.headline)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var progressBar: some View {
        VStack(spacing: 4) {
            ProgressView(value: audio.songDuration > 0 ? audio.currentTime / audio.songDuration : 0)
                .tint(KTVTheme.neonPink)
            HStack {
                Text(formatTime(audio.currentTime))
                Spacer()
                Text(formatTime(audio.songDuration > 0 ? audio.songDuration : song.duration))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var mixerConsole: some View {
        @Bindable var audioBinding = audio
        return GlassCard {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    // 原唱/伴奏切换
                    Button {
                        isGuideVocalOn.toggle()
                        audio.guideVocalVolume = isGuideVocalOn ? 0.65 : 0.0
                        audio.updateVolumes()
                    } label: {
                        Label(isGuideVocalOn ? "原唱: 开" : "纯伴奏", systemImage: isGuideVocalOn ? "person.wave.2.fill" : "music.note")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(isGuideVocalOn ? KTVTheme.neonPink.opacity(0.28) : Color.white.opacity(0.08))
                            .foregroundStyle(isGuideVocalOn ? KTVTheme.neonPink : .white)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    // 跨八度容错开关
                    Button {
                        allowOctaveShift.toggle()
                    } label: {
                        Label(allowOctaveShift ? "八度适配: 开" : "原调挑战", systemImage: "arrow.up.arrow.down")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(allowOctaveShift ? KTVTheme.neonCyan.opacity(0.24) : Color.white.opacity(0.08))
                            .foregroundStyle(allowOctaveShift ? KTVTheme.neonCyan : .white)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }

                // 升降调 (-6 ... +6 半音)
                HStack {
                    Text("升降调")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .leading)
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
                        .frame(width: 28, alignment: .trailing)
                }

                // 变速 (0.75x ... 1.25x)
                HStack {
                    Text("语速")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .leading)
                    Slider(value: $audioBinding.playbackRate, in: 0.75...1.25, step: 0.05)
                        .tint(KTVTheme.neonPink)
                    Text(String(format: "%.2fx", audio.playbackRate))
                        .font(.caption.monospacedDigit().bold())
                        .frame(width: 42, alignment: .trailing)
                }
            }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 12) {
            if !audio.isRunning {
                Button {
                    startSinging()
                } label: {
                    Label("开始跟唱打分", systemImage: "mic.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .background(KTVTheme.accentGradient)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            } else {
                Button {
                    finishAndGenerateReport()
                } label: {
                    Label("完成并生成 6 维唱功报告", systemImage: "sparkles")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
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
        currentTakeId = UUID().uuidString

        let accURL = library.accompanimentURL(for: song.id)
        let vocURL = library.vocalsURL(for: song.id)
        let recURL = library.newRecordingURL(for: song.id, takeId: currentTakeId)

        Task {
            await audio.startSingAlong(
                accompanimentURL: accURL,
                vocalGuideURL: vocURL,
                recordingOutputURL: recURL
            )
        }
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
                if res.rating == "Perfect" || res.rating == "Great" {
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
            recordingFilename: "\(currentTakeId).m4a"
        )
        library.saveReport(report)
        finishedReport = report
    }

    private func ratingColor(_ rating: String) -> Color {
        switch rating {
        case "Perfect": return KTVTheme.neonGreen
        case "Great": return KTVTheme.neonCyan
        case "Good": return KTVTheme.neonAmber
        default: return KTVTheme.neonRed
        }
    }

    private func formatTime(_ sec: Double) -> String {
        let s = max(0, Int(sec))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
