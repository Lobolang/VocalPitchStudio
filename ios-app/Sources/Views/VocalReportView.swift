import AVFoundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

private enum ReviewAudioMode: String, CaseIterable, Identifiable {
    case mine = "听我的"
    case original = "听原唱"
    case both = "我+原唱"
    case generated = "生成版"

    var id: String { rawValue }
}

private enum ReportTab: String, CaseIterable {
    case phraseCompare = "音高对比复盘"
    case overview = "六维雷达与诊断"
}

/// 专业六维唱功诊断与全曲连续复盘页（v2.2）：
/// - 「音高对比复盘」：全曲连续可点可拖 + 听我的 / 听原唱 / 我+原唱合听（延迟自动对齐）三模式实时秒切，
///   点击曲线窗口或拖动窗口直接定位连续播放，下方逐句列表作为快捷书签联动高亮。
/// - 「六维雷达与诊断」：六维（音准/节奏/感情/气息/吐字/技巧）+ 公开评分公式弹窗
///   + 分音区实测音准热力卡 + 节奏/尾音指标卡 + 逐曲实测诊断（每条支持一键跳回合听校准）。
struct VocalReportView: View {
    let report: VocalReport
    let reference: ReferenceAnalysis?
    let tempUserAudioURL: URL?
    let userAudioOffsetSec: Double
    let isLiveSegmentReport: Bool

    @Environment(SongLibraryStore.self) private var library
    @State private var selectedTab: ReportTab = .phraseCompare
    @State private var showOriginalTrack: Bool = true
    @State private var showMyTrack: Bool = true
    @State private var showRulesSheet: Bool = false
    @State private var debugLogPayload: DebugLogPayload?
    @State private var showDeleteAudioAlert: Bool = false

    // 全曲连续双轨同步播放状态
    @State private var audioMode: ReviewAudioMode = .both
    @State private var minePlayer: AVAudioPlayer?
    @State private var origPlayer: AVAudioPlayer?
    @State private var isPlaying: Bool = false
    @State private var playbackTime: Double = 0.0
    @State private var focusedPhraseTime: Double?
    @State private var isScrubbingBar: Bool = false
    @State private var scrubBarTime: Double = 0.0
    @State private var wasPlayingBeforeScrub: Bool = false
    @State private var syncTimer: Timer?
    @State private var hasInitializedReport: Bool = false
    @State private var playbackNotice: String? = nil

    // v2.4.5 缓存切片后的参考谱、音符列表与磁盘音频状态（绝不在 body / 30Hz 刷新中重复切 24,000 帧或做 FileManager I/O）
    @State private var resolvedReference: ReferenceAnalysis?
    @State private var cachedReferenceNotes: [NoteBlock] = []
    @State private var cachedRawUserAudioURL: URL?
    @State private var cachedPurifiedAudioURL: URL?
    @State private var cachedOriginalVocalsURL: URL?
    @State private var cachedAccompanimentURL: URL?
    @State private var cachedAudioSizeLabel: String?

    // v2.4 可选扩展：外放干声 AI 提纯重算（非破坏式对比）与大模型 AI 声乐私教
    @State private var extSettings = AIExtensionSettings.shared
    @State private var purifiedResult: PurifiedReviewResult?
    @State private var usePurifiedView: Bool = false
    @State private var isPurifying: Bool = false
    @State private var purifyProgress: SeparationProgress = SeparationProgress(stage: "", fraction: 0)
    @State private var purifyError: String?

    @State private var showCoachSection: Bool = true
    @State private var coachMessages: [AICoachMessage] = []
    @State private var coachQuestionInput: String = ""
    @State private var isCoachLoading: Bool = false
    @State private var coachError: String?
    @State private var copiedCoachMsgId: UUID?

    // v2.0 低调试验区：我的音色满分示范版（含 BGM 回放，默认折叠在报告底部）
    @State private var showTimbreLab: Bool = false
    @State private var seedVCServerURL: String = VoiceDemoLabService.savedServerURL
    @State private var isGeneratingDemo: Bool = false
    @State private var labStatusText: String?
    @State private var generatedDemo: VoiceDemoLabService.GeneratedDemo?
    @State private var demoPlayer: AVAudioPlayer?
    @State private var isPlayingDemo: Bool = false
    @State private var demoPlayWithBgm: Bool = true

    private let warmOrange = Color(red: 0.99, green: 0.57, blue: 0.24)
    private let mixPurple = Color(red: 0.72, green: 0.45, blue: 0.98)

    init(
        report: VocalReport,
        reference: ReferenceAnalysis?,
        tempUserAudioURL: URL? = nil,
        userAudioOffsetSec: Double = 0.0,
        isLiveSegmentReport: Bool = false
    ) {
        self.report = report
        self.reference = reference
        self.tempUserAudioURL = tempUserAudioURL
        self.userAudioOffsetSec = userAudioOffsetSec
        self.isLiveSegmentReport = isLiveSegmentReport
        let sliced = Self.computeEffectiveReference(reference: reference, report: report)
        _resolvedReference = State(initialValue: sliced)
        _cachedReferenceNotes = State(initialValue: sliced?.phrases.flatMap(\.notes) ?? [])
    }

    private static func computeEffectiveReference(reference: ReferenceAnalysis?, report: VocalReport) -> ReferenceAnalysis? {
        guard let ref = reference else { return nil }
        if let segS = report.segmentStartTime, let segE = report.segmentEndTime {
            if ref.phrases.count > report.phrases.count + 2 || ref.duration > segE + 1.5 {
                return VocalScoringEngine.sliceReference(reference: ref, startTime: segS, endTime: segE, label: "")
            }
        }
        return ref
    }

    private func refreshAudioFileCache() {
        let persisted = library.existingReportAudioURL(for: report.id)
        if let persisted {
            cachedRawUserAudioURL = persisted
        } else if let url = tempUserAudioURL, FileManager.default.fileExists(atPath: url.path) {
            cachedRawUserAudioURL = url
        } else {
            cachedRawUserAudioURL = nil
        }
        cachedPurifiedAudioURL = VocalPurifyService.existingPurifiedAudioURL(for: report.id)
        let oURL = library.vocalsURL(for: report.songId)
        cachedOriginalVocalsURL = FileManager.default.fileExists(atPath: oURL.path) ? oURL : nil
        let aURL = library.accompanimentURL(for: report.songId)
        cachedAccompanimentURL = FileManager.default.fileExists(atPath: aURL.path) ? aURL : nil
        cachedAudioSizeLabel = library.reportAudioSizeLabel(for: report.id)
    }

    private var activeReport: VocalReport {
        usePurifiedView ? (purifiedResult?.refinedReport ?? report) : report
    }

    private var rawUserAudioURL: URL? {
        cachedRawUserAudioURL
    }

    private var resolvedUserAudioURL: URL? {
        if usePurifiedView, let purified = cachedPurifiedAudioURL {
            return purified
        }
        return cachedRawUserAudioURL
    }

    private var hasTempUserAudio: Bool {
        resolvedUserAudioURL != nil
    }

    private var originalVocalsURL: URL? {
        cachedOriginalVocalsURL
    }

    private var accompanimentAudioURL: URL? {
        cachedAccompanimentURL
    }

    private var effectiveReference: ReferenceAnalysis? {
        resolvedReference
    }

    private var effectiveAudioOffsetSec: Double {
        abs(userAudioOffsetSec) > 0.01 ? userAudioOffsetSec : (report.userAudioOffsetSec ?? 0.0)
    }

    private var effectiveAudioRate: Double {
        let r = report.recordedPlaybackRate ?? 1.0
        return (r >= 0.4 && r <= 1.6) ? r : 1.0
    }

    private var isSlowRecordedTake: Bool {
        abs(effectiveAudioRate - 1.0) > 0.02
    }

    private var isSegmentMode: Bool {
        isLiveSegmentReport || report.isSegmentReport || abs(effectiveAudioOffsetSec) > 0.5
    }

    private var minPlaybackTime: Double {
        guard isSegmentMode else { return 0.0 }
        let firstPhrase = report.segmentStartTime ?? report.phrases.first?.startTime ?? max(0.0, effectiveAudioOffsetSec)
        return max(0.0, firstPhrase - 0.6)
    }

    private var totalDuration: Double {
        let refDur = effectiveReference?.duration ?? 0
        let phraseDur = report.phrases.map(\.endTime).max() ?? 0
        let userDur = report.userFrames.last?.time ?? 0
        if isSegmentMode {
            let segEnd = report.segmentEndTime ?? max(phraseDur, userDur)
            return max(minPlaybackTime + 1.0, max(refDur, max(segEnd + 0.4, phraseDur + 0.4)))
        }
        let playerDur = max(origPlayer?.duration ?? 0, minePlayer?.duration ?? 0)
        return max(1.0, max(max(refDur, phraseDur), max(userDur, playerDur)))
    }

    private var canPlayAnyAudio: Bool {
        hasTempUserAudio || originalVocalsURL != nil || generatedDemo != nil
    }

    var body: some View {
        ZStack {
            KTVTheme.backgroundGradient.ignoresSafeArea()

            VStack(spacing: 10) {
                compactHeaderBar
                    .padding(.horizontal)
                    .padding(.top, 6)

                if !isLiveSegmentReport && !isSlowRecordedTake && extSettings.enableSpeakerPurifyExtension && rawUserAudioURL != nil && effectiveReference != nil {
                    purifyExtensionBanner
                        .padding(.horizontal)
                }

                Picker("报告视图", selection: $selectedTab) {
                    ForEach(ReportTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                if selectedTab == .phraseCompare {
                    phraseCompareSplitView
                } else {
                    overviewScrollView
                }
            }
        }
        .navigationTitle("唱功复盘")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshAudioFileCache()
            if !hasInitializedReport {
                hasInitializedReport = true
                if let cached = VocalPurifyService.loadCachedResult(for: report.id) {
                    purifiedResult = cached
                }
                if hasTempUserAudio && originalVocalsURL != nil && !isSlowRecordedTake {
                    audioMode = .both
                } else if hasTempUserAudio {
                    audioMode = .mine
                } else {
                    audioMode = .original
                }
                if let firstStart = report.segmentStartTime ?? report.phrases.first?.startTime {
                    playbackTime = max(minPlaybackTime, firstStart - 0.2)
                    focusedPhraseTime = playbackTime
                }
            }
            if minePlayer == nil && origPlayer == nil && demoPlayer == nil {
                prepareReviewPlayers()
            }
        }
        .task(id: report.id) {
            if resolvedReference == nil {
                let loaded = await library.loadAnalysisAsync(for: report.songId)
                let sliced = Self.computeEffectiveReference(reference: loaded, report: report)
                resolvedReference = sliced
                cachedReferenceNotes = sliced?.phrases.flatMap(\.notes) ?? []
                refreshAudioFileCache()
                if minePlayer == nil && origPlayer == nil && demoPlayer == nil {
                    prepareReviewPlayers()
                }
            }
        }
        .onChange(of: library.audioStoreVersion) { _, _ in
            refreshAudioFileCache()
        }
        .onChange(of: usePurifiedView) { _, _ in
            refreshAudioFileCache()
            let wasPlaying = isPlaying
            let curT = playbackTime
            prepareReviewPlayers()
            if wasPlaying {
                startPlayback(from: curT)
            } else {
                syncPlayersPosition(to: curT, keepPlaying: false)
            }
        }
        .onDisappear {
            ScreenAwakeKeeper.setActive(false, reason: "report_playback")
            tearDownPlayers()
            cleanUpDemoLab()
        }
        .onChange(of: isPlaying) { _, _ in
            ScreenAwakeKeeper.setActive(isPlaying || isPlayingDemo, reason: "report_playback")
        }
        .onChange(of: isPlayingDemo) { _, _ in
            ScreenAwakeKeeper.setActive(isPlaying || isPlayingDemo, reason: "report_playback")
        }
        .sheet(isPresented: $showRulesSheet) {
            scoringFormulaSheet
        }
        .sheet(item: $debugLogPayload) { payload in
            DebugLogSheetView(logText: payload.text)
        }
        .alert("删除本场干声录音？", isPresented: $showDeleteAudioAlert) {
            Button("取消", role: .cancel) {}
            Button("删除干声", role: .destructive) {
                deleteCurrentReportAudio()
            }
        } message: {
            Text("仅删除你的本场干声音频以释放空间（评分报告与双轨曲线仍会保留）。删除后将无法再回放「听我的」或重新生成音色版。")
        }
    }

    private var compactHeaderBar: some View {
        let cur = activeReport
        let delta = cur.totalScore1000 - report.totalScore1000
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("\(cur.totalScore1000)")
                        .font(.system(size: 30, weight: .black, design: .rounded))
                        .foregroundStyle(KTVTheme.accentGradient)
                        .monospacedDigit()
                    Text("/1000")
                        .font(.caption2.bold().monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(cur.grade)
                        .font(.caption.weight(.black))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(KTVTheme.neonPink.opacity(0.24), in: Capsule())
                        .foregroundStyle(KTVTheme.neonPink)
                    if usePurifiedView && delta != 0 {
                        Text(delta > 0 ? "+\(delta) ↑" : "\(delta)")
                            .font(.caption2.bold().monospacedDigit())
                            .foregroundStyle(delta > 0 ? KTVTheme.neonGreen : KTVTheme.neonAmber)
                    }
                }
                Text("\(cur.title) · 完整度 \(Int(cur.dimensions.completeness))%\(usePurifiedView ? " · AI提纯高精版" : "")")
                    .font(.caption2)
                    .foregroundStyle(usePurifiedView ? KTVTheme.neonGreen : .secondary)
                    .lineLimit(1)
            }
            Spacer()
            HStack(spacing: 6) {
                Button {
                    let text = VocalScoringEngine.buildDebugDiagnosticLog(report: cur, reference: effectiveReference)
                    debugLogPayload = DebugLogPayload(text: text)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.text.magnifyingglass")
                        Text("日志")
                    }
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(KTVTheme.neonAmber.opacity(0.18), in: Capsule())
                    .foregroundStyle(KTVTheme.neonAmber)
                }
                Button {
                    showRulesSheet = true
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "info.circle")
                        Text("规则")
                    }
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(KTVTheme.neonCyan.opacity(0.18), in: Capsule())
                    .foregroundStyle(KTVTheme.neonCyan)
                }
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Tab 1: 全曲连续播放 + 三模式秒切 + 可点可拖吸顶双轨曲线
    private var phraseCompareSplitView: some View {
        let cur = activeReport
        let shownT = isScrubbingBar ? scrubBarTime : playbackTime
        let activePhraseIdx = cur.phrases.first(where: { shownT >= $0.startTime && shownT <= $0.endTime })?.phraseIndex

        return VStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 8) {
                // 1. 三模式秒切（听我的 / 听原唱 / 我+原唱合听，生成完成后自动多出「✨ 生成版」）
                if canPlayAnyAudio {
                    HStack(spacing: 6) {
                        modeChip(.mine, icon: "person.fill", tint: warmOrange, enabled: hasTempUserAudio)
                        modeChip(.original, icon: "music.mic", tint: KTVTheme.neonCyan, enabled: originalVocalsURL != nil)
                        modeChip(.both, icon: "person.2.wave.2.fill", tint: mixPurple, enabled: hasTempUserAudio && originalVocalsURL != nil && !isSlowRecordedTake)
                        if generatedDemo != nil {
                            modeChip(.generated, icon: "sparkles", tint: KTVTheme.neonGreen, enabled: true)
                        }
                    }
                    if isSlowRecordedTake && hasTempUserAudio {
                        Text("慢速 (\(String(format: "%.2gx", effectiveAudioRate))) 扒唱录音：支持分别回放「听我的」与「听原唱」")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    // 2. 全曲连续播放控制条
                    HStack(spacing: 8) {
                        Button {
                            togglePlayPause()
                        } label: {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.caption.bold())
                                .frame(width: 30, height: 30)
                                .background(KTVTheme.accentGradient, in: Circle())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)

                        Text(formatTime(shownT))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 34, alignment: .leading)

                        Slider(
                            value: Binding(
                                get: { min(totalDuration, max(minPlaybackTime, shownT)) },
                                set: { val in scrubBarTime = val }
                            ),
                            in: minPlaybackTime...max(minPlaybackTime + 0.5, totalDuration),
                            onEditingChanged: { editing in
                                if editing {
                                    wasPlayingBeforeScrub = isPlaying
                                    isScrubbingBar = true
                                    pausePlayback()
                                } else {
                                    isScrubbingBar = false
                                    seekTo(scrubBarTime, autoPlay: wasPlayingBeforeScrub)
                                }
                            }
                        )
                        .tint(modeColor(audioMode))

                        Text(formatTime(totalDuration))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }

                    if let notice = playbackNotice {
                        Text(notice)
                            .font(.caption2)
                            .foregroundStyle(KTVTheme.neonAmber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // 3. 双轨曲线显隐开关 + 实时音高偏差读数条
                HStack(spacing: 6) {
                    Button { showOriginalTrack.toggle() } label: {
                        HStack(spacing: 3) {
                            Image(systemName: showOriginalTrack ? "checkmark.circle.fill" : "circle")
                            Text("原唱")
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(showOriginalTrack ? KTVTheme.neonCyan.opacity(0.22) : Color.white.opacity(0.08), in: Capsule())
                        .foregroundStyle(showOriginalTrack ? KTVTheme.neonCyan : .secondary)
                    }
                    .buttonStyle(.plain)

                    Button { showMyTrack.toggle() } label: {
                        HStack(spacing: 3) {
                            Image(systemName: showMyTrack ? "checkmark.circle.fill" : "circle")
                            Text("我的")
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(showMyTrack ? warmOrange.opacity(0.22) : Color.white.opacity(0.08), in: Capsule())
                        .foregroundStyle(showMyTrack ? warmOrange : .secondary)
                    }
                    .buttonStyle(.plain)

                    Spacer()
                    livePitchReadoutCompact(at: shownT)
                }

                // 4. 可点击/可拖动连续定位的双轨曲线时间轴
                InteractivePitchTimelineView(
                    frames: cur.userFrames,
                    referenceFrames: effectiveReference?.frames ?? [],
                    referenceNotes: cachedReferenceNotes,
                    isLive: false,
                    octaveShiftSemitones: cur.octaveShiftSemitones,
                    focusTime: focusedPhraseTime,
                    playbackTime: shownT,
                    showOriginal: showOriginalTrack,
                    showMine: showMyTrack,
                    onScrubStart: {
                        wasPlayingBeforeScrub = isPlaying
                        pausePlayback()
                    },
                    onScrubChange: { targetT in
                        playbackTime = targetT
                        scrubBarTime = targetT
                    },
                    onScrubEnd: { targetT in
                        seekTo(targetT, autoPlay: wasPlayingBeforeScrub)
                    },
                    onTapSeek: { targetT in
                        seekTo(targetT, autoPlay: canPlayAnyAudio)
                    }
                )
                .frame(height: 205)
            }
            .padding(11)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(KTVTheme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(KTVTheme.cardBorder, lineWidth: 1))
            )
            .padding(.horizontal)

            // 5. 底部独立滚动逐句快捷书签列表（点哪句直接跳到哪句连续往后播）
            HStack(spacing: 8) {
                Text("点任意乐句跳转连续播 · 共 \(cur.phrases.count) 句")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if hasTempUserAudio && !isLiveSegmentReport {
                    let sz = cachedAudioSizeLabel.map { " (\($0))" } ?? ""
                    Button {
                        showDeleteAudioAlert = true
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "trash")
                            Text("删干声\(sz)")
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(KTVTheme.neonRed.opacity(0.16), in: Capsule())
                        .foregroundStyle(KTVTheme.neonRed)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("仅原唱")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(KTVTheme.neonCyan)
                }
            }
            .padding(.horizontal, 18)

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(cur.phrases) { phrase in
                        phraseBookmarkRow(phrase, isCurrent: activePhraseIdx == phrase.phraseIndex)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 20)
            }
        }
    }

    @ViewBuilder
    private func modeChip(_ mode: ReviewAudioMode, icon: String, tint: Color, enabled: Bool) -> some View {
        let selected = (audioMode == mode)
        Button {
            guard enabled else { return }
            selectAudioMode(mode)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(mode.rawValue)
            }
            .font(.caption2.bold())
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(selected ? tint.opacity(0.28) : Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(selected ? tint : Color.white.opacity(0.10), lineWidth: selected ? 1.2 : 0.8)
            )
            .foregroundStyle(enabled ? (selected ? tint : Color.white.opacity(0.85)) : Color.white.opacity(0.30))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    @ViewBuilder
    private func livePitchReadoutCompact(at curT: Double) -> some View {
        let cur = activeReport
        let refFrame = nearestVoiced(in: effectiveReference?.frames ?? [], at: curT)
        let usrFrame = nearestVoiced(in: cur.userFrames, at: curT)
        let refName = refFrame.map { PitchMath.midiToNoteName($0.midi) } ?? "--"
        let usrName = usrFrame.map { PitchMath.midiToNoteName($0.midi) } ?? "--"
        let centText: String = {
            if let r = refFrame, let u = usrFrame {
                let diff = ((u.midi - Double(cur.octaveShiftSemitones)) - r.midi) * 100.0
                return String(format: "%+.0f¢", diff)
            }
            return "--"
        }()

        HStack(spacing: 5) {
            Text("原 \(refName)").foregroundStyle(KTVTheme.neonCyan)
            Text("我 \(usrName)").foregroundStyle(warmOrange)
            Text(centText).foregroundStyle(KTVTheme.neonAmber)
        }
        .font(.caption2.bold().monospacedDigit())
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.black.opacity(0.45), in: Capsule())
    }

    private func phraseBookmarkRow(_ phrase: PhraseEvaluation, isCurrent: Bool) -> some View {
        Button {
            focusedPhraseTime = max(0, phrase.startTime - 0.15)
            seekTo(max(0, phrase.startTime - 0.15), autoPlay: canPlayAnyAudio)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: isCurrent && isPlaying ? "waveform" : "play.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(isCurrent ? KTVTheme.neonAmber : KTVTheme.neonCyan)
                    Text(phrase.lyric.isEmpty ? "第 \(phrase.phraseIndex + 1) 乐句" : "\(phrase.phraseIndex + 1). \(phrase.lyric)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    Text("\(Int(phrase.score.rounded()))")
                        .font(.subheadline.bold().monospacedDigit())
                        .foregroundStyle(.white)
                    Text(phrase.rating)
                        .font(.caption2.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(ratingColor(phrase.rating).opacity(0.22), in: Capsule())
                        .foregroundStyle(ratingColor(phrase.rating))
                }

                HStack(spacing: 10) {
                    Text("\(formatTime(phrase.startTime))–\(formatTime(phrase.endTime))")
                    Text(String(format: "音准 %+.0f¢", phrase.signedCentBias))
                    Text(String(format: "进唱 %+.0fms", phrase.onsetOffsetMs))
                    Text(phrase.feedback)
                        .lineLimit(1)
                        .foregroundStyle(phrase.score < 75 ? KTVTheme.neonAmber : Color.white.opacity(0.72))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(isCurrent ? KTVTheme.neonAmber.opacity(0.12) : KTVTheme.cardBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(isCurrent ? KTVTheme.neonAmber.opacity(0.65) : KTVTheme.cardBorder, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Tab 2: 1000分制总分 + 六维雷达 + 逐曲实测数据驱动诊断（每条支持一键跳回合听！）
    private var overviewScrollView: some View {
        let cur = activeReport
        let diag = cur.diagnostics
        let breakdown = cur.dimensions.scoreBreakdown1000

        return ScrollView {
            LazyVStack(spacing: 14) {
                // 1. 1000分制大总分卡 + 声音画像 + 核心指标
                GlassCard {
                    VStack(spacing: 12) {
                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(usePurifiedView ? "综合唱功总分（AI 提纯高精版）" : "综合唱功总分")
                                    .font(.caption.bold())
                                    .foregroundStyle(usePurifiedView ? KTVTheme.neonGreen : .secondary)
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text("\(cur.totalScore1000)")
                                        .font(.system(size: 46, weight: .black, design: .rounded))
                                        .foregroundStyle(KTVTheme.accentGradient)
                                        .monospacedDigit()
                                    Text("/ 1000 分")
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.white.opacity(0.72))
                                }
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 4) {
                                Text(cur.grade)
                                    .font(.system(size: 32, weight: .black, design: .rounded))
                                    .foregroundStyle(KTVTheme.color(forGrade: cur.grade))
                                Text("六维实得分直加")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(cur.personaTags, id: \.self) { tag in
                                    Text(tag)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 5)
                                        .background(KTVTheme.neonPink.opacity(0.20), in: Capsule())
                                        .overlay(Capsule().stroke(KTVTheme.neonPink.opacity(0.5), lineWidth: 1))
                                        .foregroundStyle(.white)
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            metricBox(title: "有效音域", value: "\(cur.lowestNote ?? "--")–\(cur.highestNote ?? "--")")
                            metricBox(title: "颤音 / 滑音", value: "\(cur.vibratoCount)次 / \(cur.glissandoCount)次")
                            metricBox(title: "对齐 / 八度", value: "\(Int(cur.estimatedLatencyMs))ms / \(cur.octaveShiftSemitones >= 0 ? "+\(cur.octaveShiftSemitones)" : "\(cur.octaveShiftSemitones)")")
                        }
                    }
                }

                // 2. 六维雷达图 + 1000分制分项实得分条（各项相加直接等于总分）
                GlassCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("六维唱功能力雷达（满分 1000 分）")
                            .font(.headline)

                        RadarChartView(dimensions: cur.dimensions)
                            .frame(height: 235)

                        VStack(spacing: 8) {
                            ForEach(breakdown, id: \.label) { item in
                                HStack(spacing: 8) {
                                    Text(item.label)
                                        .font(.caption.bold())
                                        .frame(width: 38, alignment: .leading)
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.white.opacity(0.08))
                                        HorizontalCapsuleFill(fraction: max(0, min(1, item.score100 / 100.0)))
                                            .fill(KTVTheme.accentGradient)
                                    }
                                    .frame(height: 8)
                                    Text("\(item.points)/\(item.maxPoints)")
                                        .font(.caption.bold().monospacedDigit())
                                        .foregroundStyle(KTVTheme.neonCyan)
                                        .frame(width: 62, alignment: .trailing)
                                }
                            }
                        }
                    }
                }

                // 3. 分音区实测音准热力卡 + 节奏/尾音/吐字双指标胶囊
                if let d = diag {
                    GlassCard {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("分音区实测音准", systemImage: "target")
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.white)
                                Spacer()
                                Text("均差 \(Int(d.meanAbsCentError))¢")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            if !d.registers.isEmpty {
                                HStack(spacing: 8) {
                                    ForEach(d.registers) { reg in
                                        let absBias = abs(reg.signedCentBias)
                                        let accent: Color = absBias >= 30 ? warmOrange : (absBias >= 18 ? KTVTheme.neonAmber : KTVTheme.neonGreen)
                                        VStack(spacing: 3) {
                                            Text(reg.label)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                            Text(reg.noteRange)
                                                .font(.caption2.bold().monospacedDigit())
                                                .foregroundStyle(.white.opacity(0.85))
                                            Text(String(format: "%+.0f¢", reg.signedCentBias))
                                                .font(.headline.weight(.black).monospacedDigit())
                                                .foregroundStyle(accent)
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(accent.opacity(0.42), lineWidth: 1))
                                    }
                                }
                            }

                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("🥁 节奏分布")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text("准 \(d.onBeatCount) · 抢 \(d.earlyCount) · 拖 \(d.lateCount)")
                                        .font(.caption.bold().monospacedDigit())
                                        .foregroundStyle(.white)
                                    Text(d.worstRhythmDetail)
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.72))
                                        .lineLimit(2)
                                }
                                .padding(9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))

                                VStack(alignment: .leading, spacing: 3) {
                                    Text("🫁 尾音与吐字")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text(d.tailPitchDropCents < -18
                                         ? "尾音掉 \(Int(abs(d.tailPitchDropCents)))¢"
                                         : "咬字明亮 \(Int(d.articulationBrightness))%")
                                        .font(.caption.bold().monospacedDigit())
                                        .foregroundStyle(d.tailPitchDropCents < -18 ? warmOrange : KTVTheme.neonCyan)
                                    Text(d.tailPitchDropCents < -18 ? d.tailDropSummary : d.articulationSummary)
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.72))
                                        .lineLimit(2)
                                }
                                .padding(9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
                            }
                        }
                    }

                    // 4. 逐曲实测数据驱动专属诊断（每条都能一键跳转合听校准！）
                    GlassCard {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("本场专属实测诊断", systemImage: "sparkles")
                                    .font(.headline)
                                    .foregroundStyle(KTVTheme.neonCyan)
                                Spacer()
                                Text("基于 \(report.phrases.count) 句实测")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            ForEach(d.items) { item in
                                diagnosisCard(item)
                            }
                        }
                    }
                } else {
                    // 兼容旧版历史报告
                    GlassCard {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("声乐诊断与提升建议", systemImage: "sparkles")
                                .font(.headline)
                                .foregroundStyle(KTVTheme.neonCyan)
                            ForEach(report.summaryAdvice, id: \.self) { tip in
                                HStack(alignment: .top, spacing: 8) {
                                    Text("•").foregroundStyle(KTVTheme.neonPink)
                                    Text(tip)
                                        .font(.subheadline)
                                        .foregroundStyle(.white.opacity(0.9))
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                // 4.5 大模型 API：AI 声乐私教 1 对 1 点评（可选扩展，不配置密钥自动收纳）
                aiVocalCoachSection

                // 5. 低调折叠的实验室入口（仅本次有临时干声时可生成，不喧宾夺主）
                discreetTimbreLabSection

                Spacer(minLength: 28)
            }
            .padding()
        }
    }

    // MARK: - v2.4 扩展 1：外放干声 AI 提纯重算与原版对比横幅
    private var purifyExtensionBanner: some View {
        VStack(alignment: .leading, spacing: 7) {
            if isPurifying {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.75).tint(KTVTheme.neonCyan)
                    Text(purifyProgress.stage)
                        .font(.caption2.bold())
                        .foregroundStyle(KTVTheme.neonCyan)
                    Spacer()
                    Text("\(Int(purifyProgress.fraction * 100))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: purifyProgress.fraction)
                    .tint(KTVTheme.neonPink)
            } else if let res = purifiedResult {
                HStack(spacing: 6) {
                    Text("✨ 伴奏串音 -\(String(format: "%.0f", res.bleedReductionDb))dB · \(res.pitchEngine)")
                        .font(.caption2.bold())
                        .foregroundStyle(KTVTheme.neonGreen)
                        .lineLimit(1)
                    Spacer()
                    Button("重新提纯") {
                        runPurifyAndReevaluate()
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }

                HStack(spacing: 6) {
                    Button {
                        usePurifiedView = false
                    } label: {
                        Text("原始实时版 (\(report.totalScore1000))")
                            .font(.caption2.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(!usePurifiedView ? KTVTheme.neonCyan.opacity(0.24) : Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                            .foregroundStyle(!usePurifiedView ? KTVTheme.neonCyan : .secondary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        usePurifiedView = true
                    } label: {
                        Text("✨ AI高精版 (\(res.refinedReport.totalScore1000))")
                            .font(.caption2.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(usePurifiedView ? AnyShapeStyle(KTVTheme.accentGradient) : AnyShapeStyle(Color.white.opacity(0.06)), in: RoundedRectangle(cornerRadius: 8))
                            .foregroundStyle(usePurifiedView ? .white : .secondary)
                    }
                    .buttonStyle(.plain)
                }

                let p0 = Int(report.dimensions.pitch), p1 = Int(res.refinedReport.dimensions.pitch)
                let b0 = Int(report.dimensions.breathStability), b1 = Int(res.refinedReport.dimensions.breathStability)
                let c0 = Int(report.dimensions.completeness), c1 = Int(res.refinedReport.dimensions.completeness)
                Text("音准 \(p0)→\(p1) · 气息 \(b0)→\(b1) · 覆盖 \(c0)%→\(c1)%（切至 AI高精版时「听我的」自动播放提纯纯干声）")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("✨ 外放干声 AI 提纯重算（可选扩展）")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                        Text("用 Kim_Vocal_2 抠掉外放伴奏串音并重算高精分，保留原分随时对比")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        runPurifyAndReevaluate()
                    } label: {
                        Text("AI 提纯")
                            .font(.caption2.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(KTVTheme.accentGradient, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            }

            if let err = purifyError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(KTVTheme.neonRed)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(KTVTheme.neonCyan.opacity(0.32), lineWidth: 0.9))
        )
    }

    private func runPurifyAndReevaluate() {
        guard !isPurifying, let rawURL = rawUserAudioURL, let ref = effectiveReference else { return }
        isPurifying = true
        purifyError = nil
        purifyProgress = SeparationProgress(stage: "正在准备 AI 干声提纯...", fraction: 0.05)
        let aiURL = library.aiModelManager.activeModelURL()
        let snap = AIExtensionSettings.currentSnapshot
        let origRep = report
        Task {
            do {
                let res = try await VocalPurifyService.purifyAndReevaluate(
                    originalReport: origRep,
                    reference: ref,
                    rawUserAudioURL: rawURL,
                    aiModelURL: aiURL,
                    settings: snap,
                    onProgress: { p in
                        Task { @MainActor in purifyProgress = p }
                    }
                )
                await MainActor.run {
                    purifiedResult = res
                    refreshAudioFileCache()
                    usePurifiedView = true
                    isPurifying = false
                }
            } catch {
                await MainActor.run {
                    purifyError = "提纯失败：\(error.localizedDescription)"
                    isPurifying = false
                }
            }
        }
    }

    // MARK: - v2.4 扩展 2：大模型 API「AI 声乐私教 1 对 1 点评」
    private var aiVocalCoachSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            coachHeaderButton
            if showCoachSection {
                coachExpandedContent
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(mixPurple.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(mixPurple.opacity(0.34), lineWidth: 1))
        )
    }

    private var coachHeaderButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { showCoachSection.toggle() }
        } label: {
            HStack(spacing: 8) {
                Text("🎓 AI 声乐私教 1 对 1 点评")
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                Spacer()
                Text(extSettings.isCoachConfigured ? extSettings.coachProvider.displayName : "未配置 API")
                    .font(.caption2.bold())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(mixPurple.opacity(0.24), in: Capsule())
                    .foregroundStyle(mixPurple)
                Image(systemName: showCoachSection ? "chevron.up" : "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var coachExpandedContent: some View {
        if !extSettings.isCoachConfigured {
            Text("在底部「✨ AI 扩展」中填入任意 OpenAI 兼容 API Key（DeepSeek / 通义千问 / Gemini / OpenAI）即可一键基于本场实测数据生成专属声乐私教复盘与多轮问答。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } else {
            if coachMessages.isEmpty && !isCoachLoading {
                coachStartReviewButton
            } else {
                ForEach(coachMessages) { msg in
                    coachMessageCard(msg)
                }

                if isCoachLoading {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.8).tint(mixPurple)
                        Text("私教正在结合你的音高与气息数据思考中…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                coachFollowUpBar

                HStack {
                    Spacer()
                    Button("重新生成点评") {
                        requestInitialCoachReview()
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                    .disabled(isCoachLoading)
                }
            }

            if let err = coachError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(KTVTheme.neonRed)
            }
        }
    }

    private var coachStartReviewButton: some View {
        Button {
            requestInitialCoachReview()
        } label: {
            Label("✨ 生成本场 AI 声乐私教点评", systemImage: "sparkles")
                .font(.caption.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(
                    LinearGradient(colors: [mixPurple, KTVTheme.neonCyan], startPoint: .leading, endPoint: .trailing),
                    in: RoundedRectangle(cornerRadius: 11)
                )
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private func coachMessageCard(_ msg: AICoachMessage) -> some View {
        let isAssistant = (msg.role == "assistant")
        let cardBg: Color = isAssistant ? Color.black.opacity(0.36) : KTVTheme.neonCyan.opacity(0.12)
        let strokeColor: Color = isAssistant ? mixPurple.opacity(0.22) : KTVTheme.neonCyan.opacity(0.25)
        let links: [AICoachTimestampLink] = isAssistant ? AIVocalCoachService.extractTimestampLinks(from: msg.content) : []

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(isAssistant ? "🎓 声乐私教" : "我")
                    .font(.caption.bold())
                    .foregroundStyle(isAssistant ? mixPurple : KTVTheme.neonCyan)
                Spacer()
                if isAssistant {
                    coachCopyButton(for: msg)
                }
            }

            if isAssistant {
                AICoachMarkdownView(markdown: msg.content)
                    .equatable()
            } else {
                Text(msg.content)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineSpacing(3)
                    .textSelection(.enabled)
            }

            if !links.isEmpty {
                coachTimestampStrip(links)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(strokeColor, lineWidth: 0.8)
        )
    }

    private func coachCopyButton(for msg: AICoachMessage) -> some View {
        let isCopied = (copiedCoachMsgId == msg.id)
        return Button {
            #if canImport(UIKit)
            UIPasteboard.general.string = msg.content
            #endif
            copiedCoachMsgId = msg.id
        } label: {
            HStack(spacing: 3) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                Text(isCopied ? "已复制" : "复制")
            }
            .font(.caption2.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.08), in: Capsule())
            .foregroundStyle(isCopied ? KTVTheme.neonGreen : .secondary)
        }
        .buttonStyle(.plain)
    }

    private func coachTimestampStrip(_ links: [AICoachTimestampLink]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().overlay(Color.white.opacity(0.10))
            Text("🎯 点击跳回音高对比回听")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(links) { link in
                        Button {
                            jumpToCompareAndPlay(at: link.seconds)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 9))
                                Text(link.label)
                            }
                            .font(.caption2.bold().monospacedDigit())
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(KTVTheme.neonCyan.opacity(0.18), in: Capsule())
                            .overlay(Capsule().stroke(KTVTheme.neonCyan.opacity(0.45), lineWidth: 0.8))
                            .foregroundStyle(KTVTheme.neonCyan)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    private var coachFollowUpBar: some View {
        HStack(spacing: 6) {
            TextField("继续追问私教：如“高潮 A4 怎么不挤卡？”", text: $coachQuestionInput)
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.34), in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.9))

            Button {
                sendCoachFollowUp()
            } label: {
                Text("发送")
                    .font(.caption.bold())
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        LinearGradient(colors: [mixPurple, KTVTheme.neonCyan], startPoint: .leading, endPoint: .trailing),
                        in: Capsule()
                    )
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(isCoachLoading || coachQuestionInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func requestInitialCoachReview() {
        guard !isCoachLoading else { return }
        isCoachLoading = true
        coachError = nil
        coachMessages = []
        let cur = activeReport
        let ref = effectiveReference
        let snap = AIExtensionSettings.currentSnapshot
        Task {
            do {
                let text = try await AIVocalCoachService.generateInitialReview(report: cur, reference: ref, config: snap)
                await MainActor.run {
                    coachMessages = [AICoachMessage(role: "assistant", content: text)]
                    isCoachLoading = false
                }
            } catch {
                await MainActor.run {
                    coachError = error.localizedDescription
                    isCoachLoading = false
                }
            }
        }
    }

    private func sendCoachFollowUp() {
        let q = coachQuestionInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isCoachLoading else { return }
        let prior = coachMessages
        coachMessages.append(AICoachMessage(role: "user", content: q))
        coachQuestionInput = ""
        isCoachLoading = true
        coachError = nil
        let cur = activeReport
        let ref = effectiveReference
        let snap = AIExtensionSettings.currentSnapshot
        Task {
            do {
                let reply = try await AIVocalCoachService.sendFollowUp(
                    report: cur,
                    reference: ref,
                    history: prior,
                    question: q,
                    config: snap
                )
                await MainActor.run {
                    coachMessages.append(AICoachMessage(role: "assistant", content: reply))
                    isCoachLoading = false
                }
            } catch {
                await MainActor.run {
                    coachError = error.localizedDescription
                    isCoachLoading = false
                }
            }
        }
    }

    private var discreetTimbreLabSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showTimbreLab.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text("🧪 实验室 · 我的音色满分版（含BGM）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.62))
                    Spacer()
                    Text(showTimbreLab ? "收起 ▾" : "试验 ▸")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.white.opacity(0.08), lineWidth: 0.8))
            }
            .buttonStyle(.plain)

            if showTimbreLab {
                VStack(alignment: .leading, spacing: 8) {
                    Text("双引擎试验：点「离线修音+BGM」直接在手机本地按原唱音准/强弱自动修音并混入伴奏；填电脑 Seed-VC 地址可解锁 100% 还原原唱六维的 AI 音色替换。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 6) {
                        TextField("Seed-VC 地址，如 http://192.168.1.8:7865", text: $seedVCServerURL)
                            .font(.caption2.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.14), lineWidth: 0.8))
                        Button("保存") {
                            VoiceDemoLabService.savedServerURL = seedVCServerURL
                            labStatusText = "✓ 已保存服务地址"
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.bold())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(KTVTheme.neonCyan.opacity(0.22), in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(KTVTheme.neonCyan)

                        Button("测试") {
                            VoiceDemoLabService.savedServerURL = seedVCServerURL
                            labStatusText = "正在探测电脑服务…"
                            let addr = seedVCServerURL
                            Task {
                                labStatusText = await VoiceDemoLabService.pingServer(serverBaseURL: addr)
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.bold())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(KTVTheme.neonGreen.opacity(0.20), in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(KTVTheme.neonGreen)
                    }

                    if let status = labStatusText {
                        Text(status)
                            .font(.caption2.bold())
                            .foregroundStyle(status.hasPrefix("✓") ? KTVTheme.neonGreen : KTVTheme.neonAmber)
                    }

                    HStack(spacing: 8) {
                        Button {
                            runSeedVCDemo()
                        } label: {
                            HStack(spacing: 5) {
                                if isGeneratingDemo { ProgressView().scaleEffect(0.7).tint(KTVTheme.neonPink) }
                                Text(isGeneratingDemo ? "处理中…" : "✨ AI音色替换+BGM")
                            }
                            .font(.caption2.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(KTVTheme.neonPink.opacity(0.24), in: RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(KTVTheme.neonPink.opacity(0.55), lineWidth: 0.9))
                            .foregroundStyle(KTVTheme.neonPink)
                            .opacity(hasTempUserAudio ? 1.0 : 0.45)
                        }
                        .buttonStyle(.plain)
                        .disabled(isGeneratingDemo)

                        Button {
                            runOfflineMixDemo()
                        } label: {
                            HStack(spacing: 5) {
                                if isGeneratingDemo { ProgressView().scaleEffect(0.7).tint(KTVTheme.neonCyan) }
                                Text(isGeneratingDemo ? "修音中…" : "🎛 离线修音+BGM")
                            }
                            .font(.caption2.bold())
                            .padding(.horizontal, 11)
                            .padding(.vertical, 9)
                            .background(KTVTheme.neonCyan.opacity(0.20), in: RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(KTVTheme.neonCyan.opacity(0.45), lineWidth: 0.9))
                            .foregroundStyle(KTVTheme.neonCyan)
                            .opacity(hasTempUserAudio ? 1.0 : 0.45)
                        }
                        .buttonStyle(.plain)
                        .disabled(isGeneratingDemo)
                    }

                    if !hasTempUserAudio {
                        Text("本场干声已删除或为旧版未保存记录，新唱一曲后将自动保留干声（可随时删除）。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("✓ 本场干声已保留，历史报告也可随时回放/生成")
                                .font(.caption2)
                                .foregroundStyle(KTVTheme.neonGreen.opacity(0.85))
                            Spacer()
                            Button("删除干声") {
                                showDeleteAudioAlert = true
                            }
                            .buttonStyle(.plain)
                            .font(.caption2.bold())
                            .foregroundStyle(KTVTheme.neonRed)
                        }
                    }

                    if let demo = generatedDemo {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack(spacing: 7) {
                                Button {
                                    toggleDemoPlayback(demo)
                                } label: {
                                    Label(isPlayingDemo ? "暂停" : "播放 \(demo.engineLabel)", systemImage: isPlayingDemo ? "pause.fill" : "play.fill")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(KTVTheme.neonGreen.opacity(0.24), in: Capsule())
                                        .foregroundStyle(KTVTheme.neonGreen)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    demoPlayWithBgm.toggle()
                                    if isPlayingDemo {
                                        stopDemoPlayback()
                                        toggleDemoPlayback(demo)
                                    } else if audioMode == .generated && isPlaying {
                                        reloadDemoPlayerForTimeline(demo, startAt: playbackTime, keepPlaying: true)
                                    }
                                } label: {
                                    Text(demoPlayWithBgm ? "🎵 含BGM" : "🎙 纯人声")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 6)
                                        .background(Color.white.opacity(0.10), in: Capsule())
                                        .foregroundStyle(.white.opacity(0.85))
                                }
                                .buttonStyle(.plain)
                            }

                            HStack(spacing: 7) {
                                Button {
                                    jumpToPitchGraphWithDemo(demo)
                                } label: {
                                    Label("看音高图", systemImage: "waveform.path.ecg")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(KTVTheme.neonCyan.opacity(0.22), in: Capsule())
                                        .overlay(Capsule().stroke(KTVTheme.neonCyan.opacity(0.45), lineWidth: 0.8))
                                        .foregroundStyle(KTVTheme.neonCyan)
                                }
                                .buttonStyle(.plain)

                                if let exportURL = preparedExportURL(for: demo) {
                                    ShareLink(item: exportURL) {
                                        Label("保存到本地", systemImage: "square.and.arrow.down")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(KTVTheme.neonPink.opacity(0.22), in: Capsule())
                                            .overlay(Capsule().stroke(KTVTheme.neonPink.opacity(0.45), lineWidth: 0.8))
                                            .foregroundStyle(KTVTheme.neonPink)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(11)
                .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.white.opacity(0.08), lineWidth: 0.8))
            }
        }
    }

    private func deleteCurrentReportAudio() {
        pausePlayback()
        minePlayer?.stop()
        minePlayer = nil
        library.deleteReportAudio(for: report.id)
        purifiedResult = nil
        usePurifiedView = false
        if audioMode == .mine || audioMode == .both {
            audioMode = .original
        }
        applyMixVolumes()
    }

    private func runSeedVCDemo() {
        guard let uURL = resolvedUserAudioURL else {
            labStatusText = "本场干声已删除或为旧版记录，新唱一曲后将自动保留干声。"
            return
        }
        guard let vURL = originalVocalsURL, let bURL = accompanimentAudioURL else {
            labStatusText = "该歌曲缺少分离后的原唱/伴奏文件，请在曲库重新分离。"
            return
        }
        VoiceDemoLabService.savedServerURL = seedVCServerURL
        pausePlayback()
        stopDemoPlayback()
        isGeneratingDemo = true
        labStatusText = "准备上传至 Seed-VC 服务…"
        let addr = seedVCServerURL
        Task {
            do {
                let res = try await VoiceDemoLabService.generateWithSeedVC(
                    serverBaseURL: addr,
                    userVoiceURL: uURL,
                    originalVocalsURL: vURL,
                    accompanimentURL: bURL
                ) { msg in
                    Task { @MainActor in labStatusText = msg }
                }
                generatedDemo = res
                labStatusText = "✓ 生成完成，已自动开始播放（点「保存到本地」可导出）"
                toggleDemoPlayback(res)
            } catch {
                labStatusText = error.localizedDescription
            }
            isGeneratingDemo = false
        }
    }

    private func runOfflineMixDemo() {
        guard let uURL = resolvedUserAudioURL else {
            labStatusText = "本场干声已删除或为旧版记录，新唱一曲后将自动保留干声。"
            return
        }
        guard let bURL = accompanimentAudioURL else {
            labStatusText = "该歌曲缺少伴奏文件，无法离线混音。"
            return
        }
        pausePlayback()
        stopDemoPlayback()
        isGeneratingDemo = true
        labStatusText = "手机离线正在按原唱音准与强弱修音 + 混入 BGM…"
        let lag = report.estimatedLatencyMs
        let uFrames = report.userFrames
        let rFrames = reference?.frames ?? []
        let oct = report.octaveShiftSemitones
        Task.detached {
            do {
                let res = try VoiceDemoLabService.generateOfflineAutoTuneMix(
                    userVoiceURL: uURL,
                    accompanimentURL: bURL,
                    userFrames: uFrames,
                    referenceFrames: rFrames,
                    latencyMs: lag,
                    octaveShiftSemitones: oct
                )
                await MainActor.run {
                    generatedDemo = res
                    labStatusText = "✓ 已生成并自动开始播放：离线修音版（含BGM）"
                    isGeneratingDemo = false
                    toggleDemoPlayback(res)
                }
            } catch {
                await MainActor.run {
                    labStatusText = "离线修音失败：\(error.localizedDescription)"
                    isGeneratingDemo = false
                }
            }
        }
    }

    private func preparedExportURL(for demo: VoiceDemoLabService.GeneratedDemo) -> URL? {
        let src = demoPlayWithBgm ? demo.fullMixURL : demo.vocalOnlyURL
        guard FileManager.default.fileExists(atPath: src.path) else { return nil }
        let safeTitle = report.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let suffix = demoPlayWithBgm ? "含BGM" : "纯人声"
        let dst = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeTitle)_\(demo.engineLabel)_\(suffix).wav")
        try? FileManager.default.removeItem(at: dst)
        do {
            try FileManager.default.copyItem(at: src, to: dst)
            return dst
        } catch {
            return src
        }
    }

    private func jumpToPitchGraphWithDemo(_ demo: VoiceDemoLabService.GeneratedDemo) {
        stopDemoPlayback()
        selectedTab = .phraseCompare
        audioMode = .generated
        let startT = max(0.0, (report.phrases.first?.startTime ?? 0.0) - 0.25)
        focusedPhraseTime = startT
        playbackTime = startT
        scrubBarTime = startT
        reloadDemoPlayerForTimeline(demo, startAt: startT, keepPlaying: true)
    }

    private func reloadDemoPlayerForTimeline(_ demo: VoiceDemoLabService.GeneratedDemo, startAt: Double, keepPlaying: Bool) {
        let url = demoPlayWithBgm ? demo.fullMixURL : demo.vocalOnlyURL
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.prepareToPlay()
            demoPlayer = p
            startPlayback(from: startAt)
            if !keepPlaying { pausePlayback() }
        } catch {
            labStatusText = "加载音高图回放失败：\(error.localizedDescription)"
        }
    }

    private func toggleDemoPlayback(_ demo: VoiceDemoLabService.GeneratedDemo) {
        if isPlayingDemo {
            stopDemoPlayback()
            return
        }
        pausePlayback()
        let url = demoPlayWithBgm ? demo.fullMixURL : demo.vocalOnlyURL
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.prepareToPlay()
            p.play()
            demoPlayer = p
            isPlayingDemo = true
        } catch {
            labStatusText = "播放失败：\(error.localizedDescription)"
            stopDemoPlayback()
        }
    }

    private func stopDemoPlayback() {
        demoPlayer?.stop()
        demoPlayer = nil
        isPlayingDemo = false
    }

    private func cleanUpDemoLab() {
        stopDemoPlayback()
        if let d = generatedDemo {
            if d.vocalOnlyURL != tempUserAudioURL {
                try? FileManager.default.removeItem(at: d.vocalOnlyURL)
            }
            try? FileManager.default.removeItem(at: d.fullMixURL)
            generatedDemo = nil
        }
    }

    private func diagnosisCard(_ item: DiagnosisItem) -> some View {
        let accent: Color = {
            switch item.severity {
            case "warn": return warmOrange
            case "amber": return KTVTheme.neonAmber
            case "good": return KTVTheme.neonGreen
            default: return KTVTheme.neonCyan
            }
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(item.badge)
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(accent.opacity(0.22), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(accent)

                Spacer()

                if let jt = item.jumpTime, let label = item.jumpLabel, canPlayAnyAudio {
                    Button {
                        jumpToCompareAndPlay(at: jt)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "play.fill")
                            Text(label)
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(KTVTheme.neonCyan.opacity(0.18), in: Capsule())
                        .overlay(Capsule().stroke(KTVTheme.neonCyan.opacity(0.45), lineWidth: 0.9))
                        .foregroundStyle(KTVTheme.neonCyan)
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(item.body)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)

            if let tip = item.actionTip, !tip.isEmpty {
                HStack(alignment: .top, spacing: 4) {
                    Text("练法：")
                        .font(.caption2.bold())
                        .foregroundStyle(KTVTheme.neonCyan)
                    Text(tip)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
            }
        }
        .padding(10)
        .background(Color.black.opacity(0.34), in: RoundedRectangle(cornerRadius: 11))
        .overlay(
            HStack {
                Rectangle().fill(accent).frame(width: 3)
                Spacer()
            }
            .clipShape(RoundedRectangle(cornerRadius: 11))
        )
    }

    private var scoringFormulaSheet: some View {
        NavigationStack {
            List {
                Section("1000 分制六维评分构成（六项实得分直加 = 总分）") {
                    formulaRow("音准", "满分 300 分", "全局延迟对齐 + 跨八度适配 + ±18¢ 自然微颤容差，50¢ 半音中点 84 分、100¢ 整半音 52 分，结合单句覆盖门控按句长加权。")
                    formulaRow("节奏", "满分 200 分", "70% 整句进拍毫秒差（±50ms 满分，区分抢拍与拖拍）+ 30% 句内音符发声/气口时值贴合度。")
                    formulaRow("感情", "满分 150 分", "30% 整曲动态跨度 (dB) + 25% 句内/句间强弱起伏塑造 + 45% 原唱情感走势贴合度（兼容短段与主歌）。")
                    formulaRow("气息", "满分 150 分", "针对 ≥0.30s 长音抵消自然颤音后，综合 45% 中段稳音趋势 + 30% 尾音撑住度 + 25% 声压平稳与不断气表现。")
                    formulaRow("吐字", "满分 100 分", "40% 字头起音与音节分离度 + 35% 对数标定 2–6kHz 唇齿明亮度（兼顾原唱参考）+ 25% 快词/句尾防吞字率。")
                    formulaRow("技巧", "满分 100 分", "基础分 + 人声乐句内自然颤音 (4.6–7.4Hz) + 丝滑滑音/转音 + 有效音域跨度加分。")
                }
                Section("评级标准与完整度说明") {
                    Text("SSS ≥ 950分 · SS ≥ 900分 · S ≥ 850分 · A ≥ 750分 · B ≥ 650分 · C < 650分。若有效开口率低于 30%，总分会自动按完成比例封顶防虚高。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("六维评分规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") { showRulesSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func formulaRow(_ name: String, _ weight: String, _ desc: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(name).font(.subheadline.bold())
                Spacer()
                Text(weight).font(.caption.bold()).foregroundStyle(KTVTheme.neonCyan)
            }
            Text(desc).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func metricBox(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.75)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
    }

    // MARK: - 全曲连续双轨同步播放引擎（听我的 / 听原唱 / 我+原唱合听，自动对齐延迟）
    private func prepareReviewPlayers() {
        tearDownPlayers()
        guard canPlayAnyAudio else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
        if let uURL = resolvedUserAudioURL, let mp = try? AVAudioPlayer(contentsOf: uURL) {
            mp.prepareToPlay()
            minePlayer = mp
        }
        if let oURL = originalVocalsURL, FileManager.default.fileExists(atPath: oURL.path),
           let op = try? AVAudioPlayer(contentsOf: oURL) {
            op.prepareToPlay()
            origPlayer = op
        }
        applyMixVolumes()
    }

    private func applyMixVolumes() {
        switch audioMode {
        case .mine:
            minePlayer?.volume = 1.0
            origPlayer?.volume = 0.0
            demoPlayer?.volume = 0.0
        case .original:
            minePlayer?.volume = 0.0
            origPlayer?.volume = 1.0
            demoPlayer?.volume = 0.0
        case .both:
            minePlayer?.volume = 1.0
            origPlayer?.volume = 0.62
            demoPlayer?.volume = 0.0
        case .generated:
            minePlayer?.volume = 0.0
            origPlayer?.volume = 0.0
            demoPlayer?.volume = 1.0
        }
    }

    private func mineSongRange() -> (minSong: Double, maxSong: Double)? {
        guard let mp = minePlayer, mp.duration > 0.05 else { return nil }
        let lagSec = report.estimatedLatencyMs / 1000.0
        let minSong = effectiveAudioOffsetSec - lagSec
        let maxSong = minSong + mp.duration * effectiveAudioRate
        return (minSong, maxSong)
    }

    private func isTimeInsideMineRange(_ refTime: Double) -> Bool {
        guard let range = mineSongRange() else { return false }
        return refTime >= range.minSong - 0.5 && refTime < range.maxSong - 0.06
    }

    private func selectAudioMode(_ mode: ReviewAudioMode) {
        audioMode = mode
        playbackNotice = nil
        if isPlaying {
            let canSeamlessSwitch: Bool
            switch mode {
            case .mine:
                canSeamlessSwitch = (minePlayer?.isPlaying == true) && isTimeInsideMineRange(playbackTime)
            case .original:
                canSeamlessSwitch = (origPlayer?.isPlaying == true)
            case .both:
                let origOk = (origPlayer?.isPlaying == true)
                let mineNeeded = (minePlayer != nil) && isTimeInsideMineRange(playbackTime)
                canSeamlessSwitch = origOk && (!mineNeeded || minePlayer?.isPlaying == true)
            case .generated:
                canSeamlessSwitch = (demoPlayer?.isPlaying == true)
            }
            if canSeamlessSwitch {
                applyMixVolumes()
                return
            }
        }
        startPlayback(from: playbackTime, fallbackToMineStartIfOutOfRange: false)
    }

    private func togglePlayPause() {
        if isPlaying {
            pausePlayback()
        } else {
            let startT = (playbackTime >= totalDuration - 0.25) ? minPlaybackTime : max(minPlaybackTime, playbackTime)
            startPlayback(from: startT, fallbackToMineStartIfOutOfRange: true)
        }
    }

    private func jumpToCompareAndPlay(at targetTime: Double) {
        selectedTab = .phraseCompare
        playbackNotice = nil
        if hasTempUserAudio && originalVocalsURL != nil && !isSlowRecordedTake {
            audioMode = .both
        } else if hasTempUserAudio {
            audioMode = .mine
        } else {
            audioMode = .original
        }
        applyMixVolumes()
        let startT = max(minPlaybackTime, targetTime - 0.25)
        focusedPhraseTime = startT
        seekTo(startT, autoPlay: canPlayAnyAudio)
    }

    private func seekTo(_ targetTime: Double, autoPlay: Bool) {
        let clamped = max(minPlaybackTime, min(max(minPlaybackTime, totalDuration - 0.1), targetTime))
        playbackNotice = nil
        playbackTime = clamped
        scrubBarTime = clamped
        if autoPlay && canPlayAnyAudio {
            startPlayback(from: clamped, fallbackToMineStartIfOutOfRange: false)
        } else {
            _ = syncPlayersPosition(to: clamped, keepPlaying: false)
        }
    }

    private func startPlayback(from targetTime: Double, fallbackToMineStartIfOutOfRange: Bool = false) {
        if audioMode == .generated {
            if demoPlayer == nil, let demo = generatedDemo {
                let url = demoPlayWithBgm ? demo.fullMixURL : demo.vocalOnlyURL
                demoPlayer = try? AVAudioPlayer(contentsOf: url)
                demoPlayer?.prepareToPlay()
            }
        } else if (hasTempUserAudio && minePlayer == nil) || (originalVocalsURL != nil && origPlayer == nil) {
            prepareReviewPlayers()
        }
        guard minePlayer != nil || origPlayer != nil || demoPlayer != nil else { return }

        var effectiveTarget = targetTime
        playbackNotice = nil

        if audioMode == .mine {
            guard let range = mineSongRange() else {
                pausePlayback()
                playbackNotice = "未找到可播放的干声录音，可切换「听原唱」"
                return
            }
            if !isTimeInsideMineRange(effectiveTarget) {
                if fallbackToMineStartIfOutOfRange {
                    let jumpT = max(minPlaybackTime, max(0.0, range.minSong))
                    effectiveTarget = jumpT
                    playbackTime = jumpT
                    scrubBarTime = jumpT
                    focusedPhraseTime = jumpT
                    playbackNotice = "原位置（\(formatTime(targetTime))）未录到干声（已录 \(formatTime(max(0, range.minSong)))–\(formatTime(range.maxSong))），已从干声起点播放"
                } else {
                    pausePlayback()
                    playbackNotice = "当前位置（\(formatTime(targetTime))）超出你的干声范围（已录 \(formatTime(max(0, range.minSong)))–\(formatTime(range.maxSong))），点 ▶ 从干声起点播放或切「听原唱」"
                    return
                }
            }
        }

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)

        applyMixVolumes()
        let started = syncPlayersPosition(to: effectiveTarget, keepPlaying: true)
        guard started else {
            pausePlayback()
            return
        }
        isPlaying = true

        syncTimer?.invalidate()
        syncTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { _ in
            Task { @MainActor in
                guard isPlaying else { return }
                let lagSec = report.estimatedLatencyMs / 1000.0
                let activePlayer: AVAudioPlayer? = {
                    if audioMode == .generated { return demoPlayer }
                    if audioMode == .mine { return minePlayer }
                    return origPlayer ?? minePlayer
                }()
                guard let p = activePlayer else {
                    pausePlayback()
                    return
                }
                if !p.isPlaying {
                    if playbackTime >= totalDuration - 0.35 {
                        playbackTime = totalDuration
                    }
                    pausePlayback()
                    return
                }
                let rawT = p.currentTime
                let refT = (p === minePlayer) ? (rawT * effectiveAudioRate + effectiveAudioOffsetSec - lagSec) : rawT
                if !isScrubbingBar {
                    playbackTime = max(minPlaybackTime, min(totalDuration, refT))
                }
                if isSegmentMode && playbackTime >= totalDuration - 0.08 {
                    pausePlayback()
                }
            }
        }
    }

    @discardableResult
    private func syncPlayersPosition(to refTime: Double, keepPlaying: Bool) -> Bool {
        let lagSec = report.estimatedLatencyMs / 1000.0
        minePlayer?.pause()
        origPlayer?.pause()
        demoPlayer?.pause()

        if audioMode == .generated, let dp = demoPlayer {
            dp.currentTime = max(0, min(max(0, dp.duration - 0.05), refTime))
            return keepPlaying ? dp.play() : false
        }

        if let op = origPlayer {
            op.currentTime = max(0, min(max(0, op.duration - 0.05), refTime))
        }
        var mineExtraDelay = 0.0
        var minePlayable = false
        if let mp = minePlayer, mp.duration > 0.05 {
            let rawMineT = (refTime - effectiveAudioOffsetSec) / effectiveAudioRate + lagSec
            if rawMineT < 0 {
                mp.currentTime = 0
                mineExtraDelay = -rawMineT
                minePlayable = true
            } else if rawMineT < max(0, mp.duration - 0.05) {
                mp.currentTime = rawMineT
                minePlayable = true
            } else {
                mp.currentTime = max(0, mp.duration - 0.05)
                minePlayable = false
            }
        }

        if keepPlaying {
            let lead = 0.035
            if audioMode == .both, let op = origPlayer, let mp = minePlayer, minePlayable {
                let startAt = op.deviceCurrentTime + lead
                let ok1 = op.play(atTime: startAt)
                _ = mp.play(atTime: startAt + mineExtraDelay)
                return ok1
            } else if audioMode == .mine {
                if minePlayable, let mp = minePlayer {
                    return mp.play()
                }
                return false
            } else if let op = origPlayer {
                return op.play()
            } else if minePlayable, let mp = minePlayer {
                return mp.play()
            }
        }
        return false
    }

    private func pausePlayback() {
        syncTimer?.invalidate()
        syncTimer = nil
        minePlayer?.pause()
        origPlayer?.pause()
        demoPlayer?.pause()
        isPlaying = false
    }

    private func tearDownPlayers() {
        pausePlayback()
        minePlayer?.stop()
        origPlayer?.stop()
        minePlayer = nil
        origPlayer = nil
    }

    private func modeColor(_ mode: ReviewAudioMode) -> Color {
        switch mode {
        case .mine: return warmOrange
        case .original: return KTVTheme.neonCyan
        case .both: return mixPurple
        case .generated: return KTVTheme.neonGreen
        }
    }

    private func nearestVoiced(in frames: [PitchFrame], at time: Double) -> PitchFrame? {
        guard !frames.isEmpty else { return nil }
        var lo = 0, hi = frames.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].time < time { lo = mid + 1 } else { hi = mid }
        }
        let indices = [max(0, lo - 1), lo, min(frames.count - 1, lo + 1)]
        var best: PitchFrame?
        var bestDist = 0.14
        for idx in indices {
            let fr = frames[idx]
            let d = abs(fr.time - time)
            if fr.isVoiced && fr.midi > 0 && d < bestDist {
                bestDist = d
                best = fr
            }
        }
        return best
    }

    private func ratingColor(_ rating: String) -> Color {
        switch rating {
        case "Perfect": return KTVTheme.neonGreen
        case "Great": return KTVTheme.neonCyan
        case "Good": return KTVTheme.neonAmber
        case "OK": return warmOrange
        default: return KTVTheme.neonRed
        }
    }

    private func formatTime(_ sec: Double) -> String {
        let s = max(0, Int(sec))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

private struct DebugLogPayload: Identifiable {
    let id = UUID()
    let text: String
}

/// 零 GeometryReader 的纯矢量比例条（避免滚动六维雷达页时触发多余布局重算）
private struct HorizontalCapsuleFill: Shape {
    let fraction: Double
    func path(in rect: CGRect) -> Path {
        let w = max(rect.height, rect.width * CGFloat(max(0.0, min(1.0, fraction))))
        return Path(roundedRect: CGRect(x: 0, y: 0, width: min(rect.width, w), height: rect.height), cornerRadius: rect.height / 2)
    }
}

/// 独立实测诊断日志弹窗：通过 `.sheet(item:)` 直接传入不可变文本，点开首帧立即展示完整日志，彻底避免 SwiftUI `.sheet(isPresented:)` 旧状态空屏问题
private struct DebugLogSheetView: View {
    let logText: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied: Bool = false

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                Text(logText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color(red: 0.86, green: 0.94, blue: 1.0))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
            }
            .background(Color(red: 0.04, green: 0.06, blue: 0.12))
            .navigationTitle("实测诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = logText
                        #endif
                        copied = true
                    } label: {
                        Text(copied ? "✓ 已复制" : "一键复制")
                            .fontWeight(.semibold)
                            .foregroundStyle(copied ? KTVTheme.neonGreen : KTVTheme.neonCyan)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.large, .medium])
    }
}
