import SwiftUI

/// 首页：实时音高练声仪（v1.3）
/// - 全音名 C/D/E/F/G/A/B 双向拖动音高时间轴
/// - 支持当次临时录音即时回放（边听自己唱的边看黄色播放头沿曲线移动）
/// - 绝不永久保存录音：点击「清空」、重新开始收音或离开页面时自动物理删除临时音频
struct LiveTunerView: View {
    @Environment(AudioEngineManager.self) private var audio
    @State private var sessionMinMidi: Double?
    @State private var sessionMaxMidi: Double?
    @State private var wasPlayingLiveBeforeScrub: Bool = false
    @State private var isScrubbingLiveSlider: Bool = false
    @State private var liveSliderTime: Double = 0.0

    var body: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 16) {
                        // 1. 顶部实时音高仪表盘
                        GlassCard {
                            VStack(spacing: 10) {
                                HStack {
                                    Label(
                                        audio.isRunning
                                            ? "实时监听中 · 10ms 低延迟"
                                            : (audio.isPlayingLiveRecording ? "正在回放本次录音 · 同步追踪音高" : "点击下方按钮开始识别音高"),
                                        systemImage: audio.isRunning
                                            ? "mic.fill"
                                            : (audio.isPlayingLiveRecording ? "waveform" : "mic.slash")
                                    )
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(
                                        audio.isRunning
                                            ? KTVTheme.neonGreen
                                            : (audio.isPlayingLiveRecording ? KTVTheme.neonAmber : Color.secondary)
                                    )
                                    Spacer()
                                    if audio.currentPitchFrame.isVoiced {
                                        Text(String(format: "%.1f Hz", audio.currentPitchFrame.frequency))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(KTVTheme.neonCyan)
                                    }
                                }

                                let frame = audio.currentPitchFrame
                                let noteName = frame.isVoiced ? PitchMath.midiToNoteName(frame.midi) : "--"
                                let cents = frame.isVoiced ? PitchMath.centsFromNearestSemitone(frame.midi) : 0.0

                                Text(noteName)
                                    .font(.system(size: 68, weight: .black, design: .rounded))
                                    .foregroundStyle(
                                        frame.isVoiced
                                            ? AnyShapeStyle(KTVTheme.accentGradient)
                                            : AnyShapeStyle(Color.white.opacity(0.25))
                                    )

                                // 音分偏高/偏低指针条 (-50¢ ... 0 ... +50¢)
                                VStack(spacing: 5) {
                                    GeometryReader { geo in
                                        let w = geo.size.width
                                        let center = w / 2
                                        let clamped = max(-50, min(50, cents))
                                        let indicatorX = center + CGFloat(clamped / 50.0) * (w * 0.44)

                                        ZStack {
                                            Capsule()
                                                .fill(Color.white.opacity(0.1))
                                                .frame(height: 8)
                                            Capsule()
                                                .fill(KTVTheme.neonGreen.opacity(0.45))
                                                .frame(width: w * 0.26, height: 8)
                                            Rectangle()
                                                .fill(Color.white.opacity(0.7))
                                                .frame(width: 2, height: 16)
                                            if frame.isVoiced {
                                                Circle()
                                                    .fill(KTVTheme.color(forCentError: abs(cents)))
                                                    .frame(width: 14, height: 14)
                                                    .shadow(color: KTVTheme.color(forCentError: abs(cents)), radius: 6)
                                                    .position(x: indicatorX, y: geo.size.height / 2)
                                            }
                                        }
                                    }
                                    .frame(height: 22)

                                    HStack {
                                        Text("-50¢ 偏低").font(.caption2).foregroundStyle(.secondary)
                                        Spacer()
                                        Text(frame.isVoiced ? String(format: "%+.0f 音分", cents) : "标准 0¢")
                                            .font(.caption.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(frame.isVoiced ? KTVTheme.color(forCentError: abs(cents)) : Color.secondary)
                                        Spacer()
                                        Text("偏高 +50¢").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }

                        // 2. 全音名 (C D E F G A B) 双向可拖动历史音高曲线 + 回放同步播放头
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("音高时间轴 (C–D–E–F–G–A–B)")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.92))
                                    Text("临时回放离开即删，不永久留存录音")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !audio.isRunning && !audio.livePitchHistory.isEmpty {
                                    Button("清空") {
                                        audio.clearPitchHistory()
                                        sessionMinMidi = nil
                                        sessionMaxMidi = nil
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(KTVTheme.neonRed)
                                }
                            }

                            InteractivePitchTimelineView(
                                frames: audio.livePitchHistory,
                                referenceNotes: [],
                                isLive: audio.isRunning,
                                octaveShiftSemitones: 0,
                                focusTime: nil,
                                playbackTime: audio.isRunning ? nil : (isScrubbingLiveSlider ? liveSliderTime : audio.livePlaybackTime),
                                onScrubStart: {
                                    guard !audio.isRunning && audio.hasLiveRecording else { return }
                                    wasPlayingLiveBeforeScrub = audio.isPlayingLiveRecording
                                    audio.pauseLiveRecordingPlayback()
                                },
                                onScrubChange: { t in
                                    audio.livePlaybackTime = t
                                    liveSliderTime = t
                                },
                                onScrubEnd: { t in
                                    audio.seekLiveRecording(to: t, resume: wasPlayingLiveBeforeScrub)
                                },
                                onTapSeek: { t in
                                    guard !audio.isRunning && audio.hasLiveRecording else { return }
                                    audio.seekLiveRecording(to: t, resume: audio.isPlayingLiveRecording)
                                }
                            )
                            .frame(height: 255)

                            // 练声仪临时录音紧凑回放进度条（拖动即自动暂停，松手精准定位）
                            if !audio.isRunning && audio.hasLiveRecording {
                                let totalDur = max(0.5, max(audio.liveRecordingDuration, audio.livePitchHistory.last?.time ?? 0.5))
                                let shownT = isScrubbingLiveSlider ? liveSliderTime : (audio.livePlaybackTime ?? 0.0)
                                HStack(spacing: 8) {
                                    Button {
                                        audio.toggleLiveRecordingPlayback()
                                    } label: {
                                        Image(systemName: audio.isPlayingLiveRecording ? "pause.fill" : "play.fill")
                                            .font(.caption.bold())
                                            .frame(width: 28, height: 28)
                                            .background(KTVTheme.neonAmber.opacity(0.24), in: Circle())
                                            .foregroundStyle(KTVTheme.neonAmber)
                                    }
                                    .buttonStyle(.plain)

                                    Text(formatTunerClock(shownT))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.85))
                                        .frame(width: 34, alignment: .leading)

                                    Slider(
                                        value: Binding(
                                            get: { min(totalDur, max(0, shownT)) },
                                            set: { val in
                                                liveSliderTime = val
                                                audio.livePlaybackTime = val
                                            }
                                        ),
                                        in: 0...totalDur,
                                        onEditingChanged: { editing in
                                            if editing {
                                                wasPlayingLiveBeforeScrub = audio.isPlayingLiveRecording
                                                isScrubbingLiveSlider = true
                                                audio.pauseLiveRecordingPlayback()
                                            } else {
                                                isScrubbingLiveSlider = false
                                                audio.seekLiveRecording(to: liveSliderTime, resume: wasPlayingLiveBeforeScrub)
                                            }
                                        }
                                    )
                                    .tint(KTVTheme.neonAmber)

                                    Text(formatTunerClock(totalDur))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 34, alignment: .trailing)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                            }
                        }

                        // 3. 本次练声音域统计（统一等高、防换行）
                        HStack(spacing: 10) {
                            statCard(
                                title: "本次最低音",
                                value: sessionMinMidi.map(PitchMath.midiToNoteName) ?? "--",
                                valueColor: KTVTheme.neonCyan
                            )
                            statCard(
                                title: "本次最高音",
                                value: sessionMaxMidi.map(PitchMath.midiToNoteName) ?? "--",
                                valueColor: KTVTheme.neonPink
                            )
                            statCard(
                                title: "音量 dBFS",
                                value: String(format: "%.0f dB", audio.currentPitchFrame.rmsDb),
                                valueColor: .white
                            )
                        }

                        if let err = audio.lastErrorMessage {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(KTVTheme.neonRed)
                        }

                        // 4. 底部操作区：开始/停止 + 当次录音即时回放
                        HStack(spacing: 10) {
                            if !audio.isRunning && audio.hasLiveRecording {
                                Button {
                                    audio.toggleLiveRecordingPlayback()
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: audio.isPlayingLiveRecording ? "pause.fill" : "play.fill")
                                        Text(audio.isPlayingLiveRecording ? "暂停回放" : "回放本次")
                                            .fontWeight(.bold)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 15)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .fill(audio.isPlayingLiveRecording ? KTVTheme.neonAmber.opacity(0.28) : KTVTheme.neonCyan.opacity(0.22))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                                    .stroke(audio.isPlayingLiveRecording ? KTVTheme.neonAmber : KTVTheme.neonCyan, lineWidth: 1.2)
                                            )
                                    )
                                    .foregroundStyle(audio.isPlayingLiveRecording ? KTVTheme.neonAmber : KTVTheme.neonCyan)
                                }
                            }

                            Button {
                                if audio.isRunning {
                                    audio.stop()
                                } else {
                                    sessionMinMidi = nil
                                    sessionMaxMidi = nil
                                    Task { await audio.startLiveTuner() }
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: audio.isRunning ? "stop.fill" : "mic.fill")
                                    Text(audio.isRunning ? "停止收音" : "开始实时识音")
                                        .fontWeight(.bold)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .background(audio.isRunning ? AnyShapeStyle(KTVTheme.neonRed) : AnyShapeStyle(KTVTheme.accentGradient))
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("声乐小助手")
            .onChange(of: audio.currentPitchFrame) { _, newFrame in
                guard newFrame.isVoiced && newFrame.midi > 0 else { return }
                if let minM = sessionMinMidi { sessionMinMidi = min(minM, newFrame.midi) }
                else { sessionMinMidi = newFrame.midi }
                if let maxM = sessionMaxMidi { sessionMaxMidi = max(maxM, newFrame.midi) }
                else { sessionMaxMidi = newFrame.midi }
            }
            .onDisappear {
                if audio.isRunning && !audio.isPlayingSong {
                    audio.stop()
                }
                audio.stopLiveRecordingPlayback()
            }
        }
    }

    private func statCard(title: String, value: String, valueColor: Color) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(value)
                    .font(.title3.bold().monospacedDigit())
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        }
    }

    private func formatTunerClock(_ sec: Double) -> String {
        let s = max(0, Int(sec))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}