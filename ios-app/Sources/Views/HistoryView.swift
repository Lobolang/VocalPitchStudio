import SwiftUI

/// 历史演唱记录与唱功进步页（v1.3 支持左滑删除单条报告 & 一键清空全部历史）
struct HistoryView: View {
    @Environment(SongLibraryStore.self) private var library
    @State private var showClearAllConfirm = false

    var body: some View {
        NavigationStack {
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()

                if library.reports.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "chart.xyaxis.line")
                            .font(.system(size: 52))
                            .foregroundStyle(KTVTheme.accentGradient)
                        Text("暂无历史唱功报告")
                            .font(.title3.bold())
                        Text("去「曲库K歌」唱完一首歌后，\n这里会保存你的每一次 6 维雷达评分与逐句复盘。")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                } else {
                    List {
                        ForEach(library.reports) { report in
                            NavigationLink(value: report.id) {
                                reportCard(report)
                            }
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    library.deleteReport(report)
                                } label: {
                                    Label("删除报告", systemImage: "trash")
                                }
                                if library.hasReportAudio(for: report.id) {
                                    Button {
                                        library.deleteReportAudio(for: report.id)
                                    } label: {
                                        Label("仅删干声", systemImage: "waveform.slash")
                                    }
                                    .tint(.orange)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .navigationDestination(for: String.self) { reportId in
                        if let report = library.reports.first(where: { $0.id == reportId }) {
                            VocalReportView(
                                report: report,
                                reference: library.cachedAnalysis(for: report.songId),
                                tempUserAudioURL: library.existingReportAudioURL(for: report.id)
                            )
                        }
                    }
                }
            }
            .navigationTitle("历史唱功报告")
            .toolbar {
                if !library.reports.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("清空", role: .destructive) {
                            showClearAllConfirm = true
                        }
                        .foregroundStyle(KTVTheme.neonRed)
                    }
                }
            }
            .alert("确认清空全部历史报告？", isPresented: $showClearAllConfirm) {
                Button("取消", role: .cancel) {}
                Button("全部删除", role: .destructive) {
                    library.deleteAllReports()
                }
            } message: {
                Text("删除后将无法恢复已保存的评分报告（不会影响曲库歌曲）。")
            }
        }
    }

    private func reportCard(_ report: VocalReport) -> some View {
        let _ = library.audioStoreVersion
        let sizeLabel = library.reportAudioSizeLabel(for: report.id)
        return GlassCard {
            HStack(spacing: 14) {
                Text(report.grade)
                    .font(.system(size: 32, weight: .black, design: .rounded))
                    .foregroundStyle(KTVTheme.color(forGrade: report.grade))
                    .frame(width: 66)

                VStack(alignment: .leading, spacing: 4) {
                    Text(report.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("总分 \(report.totalScore1000) / 1000 · 音准 \(Int(report.dimensions.pitch.rounded())) · 节奏 \(Int(report.dimensions.rhythm.rounded())) · 吐字 \(Int(report.dimensions.articulation.rounded()))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Text(report.recordedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if report.isSegmentReport {
                            Text("🔁 片段")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(KTVTheme.neonCyan.opacity(0.18), in: Capsule())
                                .foregroundStyle(KTVTheme.neonCyan)
                        }
                        if let sz = sizeLabel {
                            Text("🎙 含干声 \(sz)")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(KTVTheme.neonGreen.opacity(0.18), in: Capsule())
                                .foregroundStyle(KTVTheme.neonGreen)
                        }
                    }
                }
                Spacer()
            }
        }
    }
}