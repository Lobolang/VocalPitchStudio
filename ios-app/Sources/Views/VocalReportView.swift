import AVFoundation
import SwiftUI

/// 回放对比声源类型
private enum ReviewAudioSource: Equatable {
    case mine
    case original
}

/// 魅 KTV 式多维唱功诊断报告页：
/// - 综合评级 (SSS~C) + 声音画像标签 + 6 维能力雷达图
/// - 双轨 X/Y 轴音高时间轴实时联动（支持边听「我的声音 / 原唱」边看双轨曲线同步滚动，并实时标出原唱音高 vs 我的音高及音分差）
/// - 个人干声仅放临时缓存供本次复盘对比，离开报告页立即自动物理删除，绝不永久保存
struct VocalReportView: View {
    let report: VocalReport
    let reference: ReferenceAnalysis?
    let tempUserAudioURL: URL?

    @Environment(SongLibraryStore.self) private var library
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

            ScrollView {
                VStack(spacing: 16) {
                    // 1. 顶部评级英雄卡片
                    GlassCard {
                        VStack(spacing: 12) {
                            HStack(alignment: .center) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("声乐小助手 · 多维唱功报告")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(report.title)
                                        .font(.title3.bold())
                                        .lineLimit(2)
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Text(report.grade)
                                            .font(.system(size: 52, weight: .black, design: .rounded))
                                            .foregroundStyle(KTVTheme.accentGradient)
                                        Text(String(format: "%.1f 分", report.totalScore))
                                            .font(.title2.bold().monospacedDigit())
                                            .foregroundStyle(.white)
                                    }
                                }
                                Spacer()
                            }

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

                    // 2. 边听边看双轨音高对比曲线（原唱曲线 + 我的曲线 + 实时音高读数标牌）
                    if !report.userFrames.isEmpty || !(reference?.frames.isEmpty ?? true) {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Label("双轨音高对比 (C1–C6)", systemImage: "waveform.path")
                                        .font(.headline)
                                    Spacer()
                                    if activeSource != nil {
                                        Button("停止") {
                                            stopPlayback()
                                        }
                                        .font(.caption.bold())
                                        .foregroundStyle(KTVTheme.neonRed)
                                    }
                                }

                                // 实时音高读数条（显示当前播放头处的 原唱音高 vs 我的音高 与 音分差）
                                livePitchReadoutBar

                                InteractivePitchTimelineView(
                                    frames: report.userFrames,
                                    referenceFrames: reference?.frames ?? [],
                                    referenceNotes: reference?.phrases.flatMap(\.notes) ?? [],
                                    isLive: false,
                                    octaveShiftSemitones: report.octaveShiftSemitones,
                                    focusTime: focusedPhraseTime,
                                    playbackTime: playbackTime
                                )
                                .frame(height: 230)

                                HStack {
                                    Text("━ 蓝：原唱曲线   ━ 粉：我的曲线   ┃ 黄：播放进度")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                            }
                        }
                    }

                    // 3. 逐句听音对比复盘（支持「▶ 听我的」与「▶ 听原唱」边听边看上方曲线同步走）
                    GlassCard {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Label("逐句对比复盘", systemImage: "headphones")
                                    .font(.headline)
                                Spacer()
                                Text(hasTempUserAudio ? "退出即删临时录音" : "仅支持听原唱对比")
                                    .font(.caption2)
                                    .foregroundStyle(KTVTheme.neonCyan)
                            }

                            ForEach(report.phrases) { phrase in
                                phraseRow(phrase)
                                Divider().overlay(Color.white.opacity(0.08))
                            }
                        }
                    }

                    // 4. 6 维能力雷达图 + 细项得分条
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

                    // 5. 声乐教练诊断建议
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
        .navigationTitle("唱功复盘")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            stopPlayback()
            // 严格隐私保护：退出报告页立即物理删除临时个人干声文件
            library.deleteTemporaryReviewFile(at: tempUserAudioURL)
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
                Text("原唱")
                    .foregroundStyle(.secondary)
                Text(refName)
                    .fontWeight(.bold)
                    .foregroundStyle(KTVTheme.neonCyan)
            }
            Text("vs").foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Text("我")
                    .foregroundStyle(.secondary)
                Text(usrName)
                    .fontWeight(.bold)
                    .foregroundStyle(KTVTheme.neonPink)
            }
            Spacer()
            Text("\(centText) · \(String(format: "%.1fs", curT))")
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(KTVTheme.neonAmber)
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.38), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(KTVTheme.neonCyan.opacity(0.3), lineWidth: 1))
    }

    private func metricBox(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func phraseRow(_ phrase: PhraseEvaluation) -> some View {
        let isMinePlaying = activePhraseIndex == phrase.phraseIndex && activeSource == .mine
        let isOrigPlaying = activePhraseIndex == phrase.phraseIndex && activeSource == .original

        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(phrase.lyric.isEmpty ? "第 \(phrase.phraseIndex + 1) 乐句" : phrase.lyric)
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

            HStack(spacing: 12) {
                Text(String(format: "%.1fs–%.1fs", phrase.startTime, phrase.endTime))
                Text(String(format: "音准 %+.0f¢", phrase.signedCentBias))
                Text(String(format: "进唱 %+.0fms", phrase.onsetOffsetMs))
                Text(String(format: "稳音 %.0f", phrase.stabilityScore))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)

            Text(phrase.feedback)
                .font(.caption)
                .foregroundStyle(phrase.score < 75 ? KTVTheme.neonAmber : Color.white.opacity(0.78))

            // 听我的 / 听原唱 / 定位曲线 对比操作栏
            HStack(spacing: 8) {
                if hasTempUserAudio {
                    Button {
                        togglePlayback(phrase: phrase, source: .mine)
                    } label: {
                        Label(isMinePlaying ? "停止(我的)" : "听我的", systemImage: isMinePlaying ? "stop.fill" : "play.fill")
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(isMinePlaying ? KTVTheme.neonPink : KTVTheme.neonPink.opacity(0.22))
                            .foregroundStyle(isMinePlaying ? Color.white : KTVTheme.neonPink)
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
                    Text("看曲线")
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
        .padding(.vertical, 4)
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
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(contentsOf: fileURL)
            let startSec = max(0, phrase.startTime)
            let endSec = min(player.duration, phrase.endTime + 0.35)
            guard startSec < player.duration else { return }

            player.currentTime = startSec
            player.play()

            reviewPlayer = player
            activePhraseIndex = phrase.phraseIndex
            activeSource = source
            playbackEndTime = endSec
            focusedPhraseTime = startSec
            playbackTime = startSec

            // 30fps 同步驱动上方双轨曲线黄色播放头与音高标牌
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
        default: return KTVTheme.neonRed
        }
    }
}
