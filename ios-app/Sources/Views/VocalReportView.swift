import SwiftUI

/// 魅 KTV 式多维唱功诊断报告页：
/// - 综合评级 (SSS~C) + 声音画像标签 + 6 维能力雷达图
/// - 双轨 X/Y 轴音高时间轴对比（支持左右拖动与点击乐句快速跳转，不保存任何用户录音）
/// - 音域跨度、颤音/滑音检出徽章、专业声乐改进建议与逐句问题定位
struct VocalReportView: View {
    let report: VocalReport
    let reference: ReferenceAnalysis?

    @State private var focusedPhraseTime: Double?
    @State private var selectedPhraseIndex: Int?

    var body: some View {
        ZStack {
            KTVTheme.backgroundGradient.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 16) {
                    // 1. 顶部评级英雄卡片
                    GlassCard {
                        VStack(spacing: 14) {
                            HStack(alignment: .center) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("魅KTV式多维唱功报告")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(report.title)
                                        .font(.title3.bold())
                                        .lineLimit(2)
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Text(report.grade)
                                            .font(.system(size: 56, weight: .black, design: .rounded))
                                            .foregroundStyle(KTVTheme.accentGradient)
                                        Text(String(format: "%.1f 分", report.totalScore))
                                            .font(.title2.bold().monospacedDigit())
                                            .foregroundStyle(.white)
                                    }
                                }
                                Spacer()
                            }

                            // 声音画像标签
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

                            // 关键声乐指标三联卡
                            HStack(spacing: 10) {
                                metricBox(title: "有效音域", value: "\(report.lowestNote ?? "--") ~ \(report.highestNote ?? "--")")
                                metricBox(title: "颤音 / 滑音", value: "\(report.vibratoCount)次 / \(report.glissandoCount)次")
                                metricBox(title: "对齐 / 八度", value: "\(Int(report.estimatedLatencyMs))ms / \(report.octaveShiftSemitones >= 0 ? "+\(report.octaveShiftSemitones)" : "\(report.octaveShiftSemitones)")")
                            }
                        }
                    }

                    // 2. 6 维能力雷达图 + 细项得分条
                    GlassCard {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("六维唱功能力雷达")
                                .font(.headline)

                            RadarChartView(dimensions: report.dimensions)
                                .frame(height: 250)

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

                    // 3. 声乐教练诊断建议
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

                    // 4. 检出的声乐技巧事件
                    if !report.techniques.isEmpty {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 8) {
                                Label("检出技巧高光", systemImage: "star.fill")
                                    .font(.headline)
                                    .foregroundStyle(KTVTheme.neonAmber)
                                ForEach(report.techniques.prefix(8)) { tech in
                                    HStack {
                                        Text(techBadgeTitle(tech.kind))
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(KTVTheme.neonCyan.opacity(0.2))
                                            .foregroundStyle(KTVTheme.neonCyan)
                                            .clipShape(Capsule())
                                        Text(tech.detail)
                                            .font(.caption)
                                        Spacer()
                                        if tech.kind != "high_note" {
                                            Text(String(format: "%.1fs", tech.startTime))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // 5. 双轨音高时间轴对比（不保存录音，可左右拖动查看任意时刻）
                    if !report.userFrames.isEmpty {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Label("双轨音高时间轴 (C1–C6)", systemImage: "waveform.path")
                                        .font(.headline)
                                    Spacer()
                                    Text("蓝=原唱 · 粉=你的音高")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                InteractivePitchTimelineView(
                                    frames: report.userFrames,
                                    referenceNotes: reference?.phrases.flatMap(\.notes) ?? [],
                                    isLive: false,
                                    octaveShiftSemitones: report.octaveShiftSemitones,
                                    focusTime: focusedPhraseTime
                                )
                                .frame(height: 210)
                            }
                        }
                    }

                    // 6. 逐句复盘与时间轴定位
                    GlassCard {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Label("逐句复盘与问题定位", systemImage: "list.bullet.rectangle")
                                    .font(.headline)
                                Spacer()
                                Text("点击乐句定位曲线")
                                    .font(.caption2)
                                    .foregroundStyle(KTVTheme.neonCyan)
                            }

                            ForEach(report.phrases) { phrase in
                                phraseRow(phrase)
                                Divider().overlay(Color.white.opacity(0.08))
                            }
                        }
                    }
                }
                .padding()
            }
        }
        .navigationTitle("唱功诊断")
        .navigationBarTitleDisplayMode(.inline)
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
        let isSelected = selectedPhraseIndex == phrase.phraseIndex
        Button {
            selectedPhraseIndex = phrase.phraseIndex
            focusedPhraseTime = phrase.startTime
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: isSelected ? "scope" : "waveform")
                        .foregroundStyle(isSelected ? KTVTheme.neonPink : KTVTheme.neonCyan)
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
                    .foregroundStyle(phrase.score < 75 ? KTVTheme.neonAmber : .white.opacity(0.78))
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }

    private func techBadgeTitle(_ kind: String) -> String {
        switch kind {
        case "vibrato": return "颤音"
        case "glissando": return "滑音"
        default: return "音域"
        }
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
