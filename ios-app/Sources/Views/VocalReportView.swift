import AVFoundation
import SwiftUI

private enum ReviewAudioSource: Equatable {
    case mine
    case original
}

private enum ReportTab: String, CaseIterable {
    case phraseCompare = "逐句音高复盘"
    case overview = "六维雷达与建议"
}

/// 魅 KTV 式多维唱功诊断报告页（v1.3 吸顶固定双轨曲线架构）：
/// - 「逐句音高复盘」页：顶部永久固定双轨音高对比曲线（全音名 CDEFGAB 双向可拖 + 原唱蓝带 vs 我的橙粉粗线 + 独立显隐开关），
///   下方逐句列表独立滚动，下拉到第 30 句也始终看得到上方曲线同步联动！
/// - 「六维雷达与建议」页：综合评级 (SSS~C)、声音画像标签、6 维雷达图、细项分与 AI 声乐教练建议。
/// - 个人干声仅放系统临时缓存，离开报告页立即自动物理删除。
struct VocalReportView: View {
    let report: VocalReport
    let reference: ReferenceAnalysis?
    let tempUserAudioURL: URL?

    @Environment(SongLibraryStore.self) private var library
    @State private var selectedTab: ReportTab = .phraseCompare
    @State private var showOriginalTrack: Bool = true
    @State private var showMyTrack: Bool = true

    @State private var reviewPlayer: AVAudioPlayer?
    @State private var activePhraseIndex: Int?
    @State private var activeSource: ReviewAudioSource?
    @State private var playbackTime: Double?
    @State private var focusedPhraseTime: Double?
    @State private var playbackEndTime: Double = 0
    @State private var syncTimer: Timer?

    init(report: VocalReport, reference: ReferenceAnalysis?, tempUserAudioURL: URL? = nil) {
        self.report = report
        self.reference = reference
        self.tempUserAudioURL = tempUserAudioURL
    }

    private var hasTempUserAudio: Bool {
        guard let url = tempUserAudioURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private var originalVocalsURL: URL? {
        let url = library.vocalsURL(for: report.songId)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var body: some View {
        ZStack {
            KTVTheme.backgroundGradient.ignoresSafeArea()

            VStack(spacing: 10) {
                // 顶部紧凑总分条 + 分段 Tab 切换
                compactHeaderBar
                    .padding(.horizontal)
                    .padding(.top, 6)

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
        .onDisappear {
            stopPlayback()
            library.deleteTemporaryReviewFile(at: tempUserAudioURL)
        }
    }

    private var compactHeaderBar: some View {
        HStack(spacing: 10) {
            Text(report.grade)
                .font(.system(size: 32, weight: .black, design: .rounded))
                .foregroundStyle(KTVTheme.accentGradient)
            VStack(alignment: .leading, spacing: 2) {
                Text(report.title)
                    .font(.subheadline.bold())
                    .lineLimit(1)
                Text(String(format: "总分 %.1f · 音准 %.0f · 节奏 %.0f · 气息 %.0f",
                            report.totalScore, report.dimensions.pitch, report.dimensions.rhythm, report.dimensions.breathStability))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(hasTempUserAudio ? "退出即删录音" : "仅原唱对比")
                .font(.caption2.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(KTVTheme.neonCyan.opacity(0.18), in: Capsule())
                .foregroundStyle(KTVTheme.neonCyan)
        }
    }

    // MARK: - Tab 1: 顶部永久吸顶双轨曲线 + 底部独立滚动逐句列表
    private var phraseCompareSplitView: some View {
        VStack(spacing: 10) {
            // 顶部固定不滚走的双轨音高对比卡片
            VStack(alignment: .leading, spacing: 8) {
                // 轨道显隐开关 + 停止按钮
                HStack(spacing: 8) {
                    Button {
                        showOriginalTrack.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showOriginalTrack ? "checkmark.circle.fill" : "circle")
                            Text("原唱(蓝带)")
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(showOriginalTrack ? KTVTheme.neonCyan.opacity(0.24) : Color.white.opacity(0.08), in: Capsule())
                        .foregroundStyle(showOriginalTrack ? KTVTheme.neonCyan : .secondary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        showMyTrack.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showMyTrack ? "checkmark.circle.fill" : "circle")
                            Text("我的(暖橙)")
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(showMyTrack ? Color(red: 0.99, green: 0.57, blue: 0.24).opacity(0.24) : Color.white.opacity(0.08), in: Capsule())
                        .foregroundStyle(showMyTrack ? Color(red: 0.99, green: 0.57, blue: 0.24) : .secondary)
                    }
                    .buttonStyle(.plain)

                    Spacer()
                    if activeSource != nil {
                        Button("■ 停止") {
                            stopPlayback()
                        }
                        .font(.caption.bold())
                        .foregroundStyle(KTVTheme.neonRed)
                    }
                }

                livePitchReadoutBar

                InteractivePitchTimelineView(
                    frames: report.userFrames,
                    referenceFrames: reference?.frames ?? [],
                    referenceNotes: reference?.phrases.flatMap(\.notes) ?? [],
                    isLive: false,
                    octaveShiftSemitones: report.octaveShiftSemitones,
                    focusTime: focusedPhraseTime,
                    playbackTime: playbackTime,
                    showOriginal: showOriginalTrack,
                    showMine: showMyTrack
                )
                .frame(height: 215)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(KTVTheme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(KTVTheme.cardBorder, lineWidth: 1))
            )
            .padding(.horizontal)

            // 底部独立滚动的逐句列表（无论下拉到第几句，上方曲线始终固定在视野内！）
            HStack {
                Text("逐句听音对比（下方独立滚动，上方曲线实时联动）")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("共 \(report.phrases.count) 句")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(KTVTheme.neonCyan)
            }
            .padding(.horizontal, 18)

            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(report.phrases) { phrase in
                        phraseCard(phrase)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 20)
            }
        }
    }

    // MARK: - Tab 2: 六维总览雷达与 AI 教练诊断
    private var overviewScrollView: some View {
        ScrollView {
            VStack(spacing: 16) {
                GlassCard {
                    VStack(spacing: 12) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(report.personaTags, id: \.self) { tag in
                                    Text(tag)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 5)
                                        .background(KTVTheme.neonPink.opacity(0.20))
                                        .overlay(Capsule().stroke(KTVTheme.neonPink.opacity(0.5), lineWidth: 1))
                                        .foregroundStyle(.white)
                                        .clipShape(Capsule())
                                }
                            }
                        }

                        HStack(spacing: 10) {
                            metricBox(title: "有效音域", value: "\(report.lowestNote ?? "--") ~ \(report.highestNote ?? "--")")
                            metricBox(title: "颤音 / 滑音", value: "\(report.vibratoCount)次 / \(report.glissandoCount)次")
                            metricBox(title: "对齐 / 八度", value: "\(Int(report.estimatedLatencyMs))ms / \(report.octaveShiftSemitones >= 0 ? "+\(report.octaveShiftSemitones)" : "\(report.octaveShiftSemitones)")")
                        }
                    }
                }

                GlassCard {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("六维唱功能力雷达")
                            .font(.headline)

                        RadarChartView(dimensions: report.dimensions)
                            .frame(height: 245)

                        VStack(spacing: 8) {
                            ForEach(report.dimensions.radarItems, id: \.label) { item in
                                HStack {
                                    Text(item.label)
                                        .font(.caption)
                                        .frame(width: 62, alignment: .leading)
                                    GeometryReader { geo in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Color.white.opacity(0.08))
                                            Capsule()
                                                .fill(KTVTheme.accentGradient)
                                                .frame(width: geo.size.width * CGFloat(max(0, min(1, item.score / 100.0))))
                                        }
                                    }
                                    .frame(height: 8)
                                    Text(String(format: "%.0f", item.score))
                                        .font(.caption.bold().monospacedDigit())
                                        .frame(width: 28, alignment: .trailing)
                                }
                            }
                        }
                    }
                }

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
            .padding()
        }
    }

    @ViewBuilder
    private var livePitchReadoutBar: some View {
        let curT = playbackTime ?? focusedPhraseTime ?? 0
        let refFrame = nearestVoiced(in: reference?.frames ?? [], at: curT)
        let usrFrame = nearestVoiced(in: report.userFrames, at: curT)
        let refName = refFrame.map { PitchMath.midiToNoteName($0.midi) } ?? "--"
        let usrName = usrFrame.map { PitchMath.midiToNoteName($0.midi) } ?? "--"
        let centText: String = {
            if let r = refFrame, let u = usrFrame {
                let diff = ((u.midi - Double(report.octaveShiftSemitones)) - r.midi) * 100.0
                return String(format: "%+.0f¢", diff)
            }
            return "--"
        }()

        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text("原唱").foregroundStyle(.secondary)
                Text(refName).fontWeight(.bold).foregroundStyle(KTVTheme.neonCyan)
            }
            Text("vs").foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Text("我").foregroundStyle(.secondary)
                Text(usrName).fontWeight(.bold).foregroundStyle(Color(red: 0.99, green: 0.57, blue: 0.24))
            }
            Spacer()
            Text("偏差 \(centText) · \(String(format: "%.1fs", curT))")
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(KTVTheme.neonAmber)
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(KTVTheme.neonCyan.opacity(0.32), lineWidth: 1))
    }

    private func metricBox(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.75)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func phraseCard(_ phrase: PhraseEvaluation) -> some View {
        let isMinePlaying = activePhraseIndex == phrase.phraseIndex && activeSource == .mine
        let isOrigPlaying = activePhraseIndex == phrase.phraseIndex && activeSource == .original
        let isActive = isMinePlaying || isOrigPlaying

        VStack(alignment: .leading, spacing: 7) {
            HStack {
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
                    .background(ratingColor(phrase.rating).opacity(0.22))
                    .foregroundStyle(ratingColor(phrase.rating))
                    .clipShape(Capsule())
            }

            HStack(spacing: 10) {
                Text(String(format: "%.1fs–%.1fs", phrase.startTime, phrase.endTime))
                Text(String(format: "音准 %+.0f¢", phrase.signedCentBias))
                Text(String(format: "进唱 %+.0fms", phrase.onsetOffsetMs))
                Text(phrase.feedback)
                    .lineLimit(1)
                    .foregroundStyle(phrase.score < 75 ? KTVTheme.neonAmber : Color.white.opacity(0.72))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                if hasTempUserAudio {
                    Button {
                        togglePlayback(phrase: phrase, source: .mine)
                    } label: {
                        Label(isMinePlaying ? "停止(我的)" : "听我的", systemImage: isMinePlaying ? "stop.fill" : "play.fill")
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(isMinePlaying ? Color(red: 0.99, green: 0.57, blue: 0.24) : Color(red: 0.99, green: 0.57, blue: 0.24).opacity(0.22))
                            .foregroundStyle(isMinePlaying ? Color.black : Color(red: 0.99, green: 0.57, blue: 0.24))
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                }

                if originalVocalsURL != nil {
                    Button {
                        togglePlayback(phrase: phrase, source: .original)
                    } label: {
                        Label(isOrigPlaying ? "停止(原唱)" : "听原唱", systemImage: isOrigPlaying ? "stop.fill" : "music.mic")
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(isOrigPlaying ? KTVTheme.neonCyan : KTVTheme.neonCyan.opacity(0.22))
                            .foregroundStyle(isOrigPlaying ? Color.black : KTVTheme.neonCyan)
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    focusedPhraseTime = phrase.startTime
                    if activeSource == nil { playbackTime = phrase.startTime }
                } label: {
                    Text("定位")
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.09))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(isActive ? KTVTheme.neonAmber.opacity(0.10) : KTVTheme.cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(isActive ? KTVTheme.neonAmber.opacity(0.6) : KTVTheme.cardBorder, lineWidth: 1)
                )
        )
    }

    private func togglePlayback(phrase: PhraseEvaluation, source: ReviewAudioSource) {
        if activePhraseIndex == phrase.phraseIndex && activeSource == source {
            stopPlayback()
            return
        }
        stopPlayback()

        let targetURL: URL?
        switch source {
        case .mine: targetURL = tempUserAudioURL
        case .original: targetURL = originalVocalsURL
        }
        guard let fileURL = targetURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }

        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
            try AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(contentsOf: fileURL)
            player.volume = 1.0
            let startSec = max(0, phrase.startTime)
            let endSec = min(player.duration, phrase.endTime + 0.35)
            guard startSec < player.duration else { return }

            player.currentTime = startSec
            player.prepareToPlay()
            player.play()

            reviewPlayer = player
            activePhraseIndex = phrase.phraseIndex
            activeSource = source
            playbackEndTime = endSec
            focusedPhraseTime = startSec
            playbackTime = startSec

            syncTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { _ in
                Task { @MainActor in
                    guard let p = reviewPlayer, p.isPlaying else {
                        stopPlayback()
                        return
                    }
                    let t = p.currentTime
                    playbackTime = t
                    if t >= playbackEndTime {
                        stopPlayback()
                    }
                }
            }
        } catch {
            stopPlayback()
        }
    }

    private func stopPlayback() {
        syncTimer?.invalidate()
        syncTimer = nil
        reviewPlayer?.stop()
        reviewPlayer = nil
        activePhraseIndex = nil
        activeSource = nil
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
        case "OK": return Color(red: 0.99, green: 0.57, blue: 0.24)
        default: return KTVTheme.neonRed
        }
    }
}