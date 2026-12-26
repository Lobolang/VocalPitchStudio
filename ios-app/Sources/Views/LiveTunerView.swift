import SwiftUI

/// 首页：实时音高练声仪（即开即唱，实时显示音名、Hz、音分仪表盘、滚动音高曲线与本次音域统计）
struct LiveTunerView: View {
    @Environment(AudioEngineManager.self) private var audio
    @State private var sessionMinMidi: Double?
    @State private var sessionMaxMidi: Double?

    var body: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 18) {
                        // 1. 顶部实时音高仪表盘
                        GlassCard {
                            VStack(spacing: 12) {
                                HStack {
                                    Label(
                                        audio.isRunning ? "实时监听中 · 10ms 低延迟" : "点击下方按钮开始识别音高",
                                        systemImage: audio.isRunning ? "mic.fill" : "mic.slash"
                                    )
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(audio.isRunning ? KTVTheme.neonGreen : Color.secondary)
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
                                    .font(.system(size: 74, weight: .black, design: .rounded))
                                    .foregroundStyle(
                                        frame.isVoiced
                                            ? AnyShapeStyle(KTVTheme.accentGradient)
                                            : AnyShapeStyle(Color.white.opacity(0.25))
                                    )

                                // 音分偏高/偏低指针条 (-50¢ ... 0 ... +50¢)
                                VStack(spacing: 6) {
                                    GeometryReader { geo in
                                        let w = geo.size.width
                                        let center = w / 2
                                        let clamped = max(-50, min(50, cents))
                                        let indicatorX = center + CGFloat(clamped / 50.0) * (w * 0.44)

                                        ZStack {
                                            Capsule()
                                                .fill(Color.white.opacity(0.1))
                                                .frame(height: 8)
                                            // 绿色标准区 (±15 音分)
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

                        // 2. 可左右拖动的 X/Y 轴历史音高曲线（X轴时间线，Y轴 C1~C6）
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("音高时间轴 (C1–C6)")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.9))
                                    Text("不保存录音 · 仅内存分析 · 可左右拖动查看本次任意音高")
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
                                    .foregroundStyle(KTVTheme.neonCyan)
                                }
                            }

                            InteractivePitchTimelineView(
                                frames: audio.livePitchHistory,
                                referenceNotes: [],
                                isLive: audio.isRunning,
                                octaveShiftSemitones: 0,
                                focusTime: nil
                            )
                            .frame(height: 240)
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

                        // 4. 启动 / 停止按钮
                        Button {
                            if audio.isRunning {
                                audio.stop()
                            } else {
                                sessionMinMidi = nil
                                sessionMaxMidi = nil
                                Task { await audio.startLiveTuner() }
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: audio.isRunning ? "stop.fill" : "mic.fill")
                                Text(audio.isRunning ? "停止收音" : "开始实时识音")
                                    .fontWeight(.bold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(audio.isRunning ? AnyShapeStyle(KTVTheme.neonRed) : AnyShapeStyle(KTVTheme.accentGradient))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("实时音高练声仪")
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
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
        }
    }
}
