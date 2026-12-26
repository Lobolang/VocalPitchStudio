import SwiftUI

/// 可左右自由拖动的 X/Y 轴音高时间轴视图：
/// - Y 轴：清晰显示 C1 / C2 / C3 / C4 / C5 / C6 标准八度音高刻度线
/// - X 轴：时间线（0s, 2s, 4s...），支持手指左右拖动回看本次练声/演唱的任意历史片段
/// - 实时收音时自动向右跟随；手指拖动查看历史时自动解锁跟随，并显示「回到实时」一键回跳按钮
struct InteractivePitchTimelineView: View {
    let frames: [PitchFrame]
    let referenceNotes: [NoteBlock]
    let isLive: Bool
    let octaveShiftSemitones: Int
    let focusTime: Double?

    /// 当前可视窗口右侧对应的时间点（秒）
    @State private var viewportEndTime: Double = 10.0
    @State private var isFollowingLive: Bool = true
    @State private var dragStartEndTime: Double?

    /// 一屏显示的时间跨度（秒）
    private let visibleWindowSec: Double = 10.0
    /// Y 轴固定显示 C1 (MIDI 24) 到 C6 (MIDI 84)，仅标注 C1~C6 干净刻度
    private let minMidi: Double = 24.0  // C1
    private let maxMidi: Double = 84.0  // C6
    private let yAxisLabels: [(midi: Double, name: String)] = [
        (24, "C1"), (36, "C2"), (48, "C3"), (60, "C4"), (72, "C5"), (84, "C6")
    ]

    private var totalDuration: Double {
        let maxFrameT = frames.last?.time ?? 0
        let maxNoteT = referenceNotes.map(\.endTime).max() ?? 0
        return max(maxFrameT, maxNoteT)
    }

    private var effectiveEndTime: Double {
        let minEnd = visibleWindowSec
        if isLive && isFollowingLive {
            return max(minEnd, totalDuration + 0.5)
        }
        let maxEnd = max(minEnd, totalDuration + 0.5)
        return max(minEnd, min(maxEnd, viewportEndTime))
    }

    var body: some View {
        let endT = effectiveEndTime
        let startT = max(0.0, endT - visibleWindowSec)

        ZStack(alignment: .topTrailing) {
            GeometryReader { geo in
                let yAxisWidth: CGFloat = 34
                let xAxisHeight: CGFloat = 24
                let topPad: CGFloat = 12
                let plotWidth = max(1, geo.size.width - yAxisWidth - 8)
                let plotHeight = max(1, geo.size.height - xAxisHeight - topPad)

                Canvas { context, _ in
                    func xForTime(_ t: Double) -> CGFloat {
                        yAxisWidth + CGFloat((t - startT) / visibleWindowSec) * plotWidth
                    }
                    func yForMidi(_ m: Double) -> CGFloat {
                        let clamped = max(minMidi, min(maxMidi, m))
                        let norm = (clamped - minMidi) / (maxMidi - minMidi)
                        return topPad + plotHeight * (1.0 - CGFloat(norm))
                    }

                    // 1. 绘制 Y 轴 C1 ~ C6 水平网格线与左侧音高刻度标签
                    for item in yAxisLabels {
                        let y = yForMidi(item.midi)
                        var hLine = Path()
                        hLine.move(to: CGPoint(x: yAxisWidth, y: y))
                        hLine.addLine(to: CGPoint(x: yAxisWidth + plotWidth, y: y))
                        let isC4 = (item.midi == 60)
                        context.stroke(
                            hLine,
                            with: .color(.white.opacity(isC4 ? 0.24 : 0.10)),
                            style: StrokeStyle(lineWidth: isC4 ? 1.0 : 0.7, dash: isC4 ? [] : [4, 4])
                        )

                        let label = Text(item.name)
                            .font(.system(size: 11, weight: isC4 ? .bold : .medium, design: .monospaced))
                            .foregroundColor(isC4 ? KTVTheme.neonCyan : Color.white.opacity(0.65))
                        context.draw(label, at: CGPoint(x: yAxisWidth - 16, y: y), anchor: .center)
                    }

                    // 2. 绘制 X 轴时间刻度（每 2 秒一格）与垂直网格线
                    let firstTick = Int(floor(startT / 2.0)) * 2
                    let lastTick = Int(ceil(endT / 2.0)) * 2
                    for sec in stride(from: max(0, firstTick), through: lastTick, by: 2) {
                        let t = Double(sec)
                        guard t >= startT - 0.01 && t <= endT + 0.01 else { continue }
                        let x = xForTime(t)

                        var vLine = Path()
                        vLine.move(to: CGPoint(x: x, y: topPad))
                        vLine.addLine(to: CGPoint(x: x, y: topPad + plotHeight))
                        context.stroke(
                            vLine,
                            with: .color(.white.opacity(0.08)),
                            style: StrokeStyle(lineWidth: 0.7, dash: [3, 4])
                        )

                        let timeStr = formatAxisTime(sec)
                        let tLabel = Text(timeStr)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundColor(.white.opacity(0.55))
                        context.draw(tLabel, at: CGPoint(x: x, y: topPad + plotHeight + 12), anchor: .center)
                    }

                    // 坐标轴边框线（左 Y 轴线 + 底 X 轴线）
                    var axes = Path()
                    axes.move(to: CGPoint(x: yAxisWidth, y: topPad))
                    axes.addLine(to: CGPoint(x: yAxisWidth, y: topPad + plotHeight))
                    axes.addLine(to: CGPoint(x: yAxisWidth + plotWidth, y: topPad + plotHeight))
                    context.stroke(axes, with: .color(.white.opacity(0.26)), lineWidth: 1)

                    // 裁切绘图区，防止曲线越过 Y 轴和 X 轴
                    let clipRect = CGRect(x: yAxisWidth, y: topPad - 4, width: plotWidth, height: plotHeight + 8)
                    context.clip(to: Path(clipRect))

                    // 3. 可选：绘制参考原唱音符块（用于唱功报告双轨对比）
                    if !referenceNotes.isEmpty {
                        for nb in referenceNotes where nb.endTime >= startT && nb.startTime <= endT {
                            let x1 = xForTime(nb.startTime)
                            let x2 = xForTime(nb.endTime)
                            let y = yForMidi(nb.midiPitch)
                            let rect = CGRect(x: x1, y: y - 4, width: max(3, x2 - x1), height: 8)
                            context.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(KTVTheme.neonCyan.opacity(0.45)))
                        }
                    }

                    // 4. 二分定位可视时间段内的用户音高帧并绘制霓虹折线（支持万帧 120fps 流畅拖动）
                    if !frames.isEmpty {
                        let startIdx = lowerBound(time: startT - 0.15)
                        let endIdx = upperBound(time: endT + 0.15)
                        var prevPt: CGPoint?
                        var prevTime: Double = -10

                        if startIdx < endIdx {
                            for i in startIdx..<endIdx {
                                let fr = frames[i]
                                guard fr.isVoiced && fr.midi > 0 else {
                                    prevPt = nil
                                    continue
                                }
                                let displayMidi = fr.midi - Double(octaveShiftSemitones)
                                let pt = CGPoint(x: xForTime(fr.time), y: yForMidi(displayMidi))
                                if let p0 = prevPt, (fr.time - prevTime) < 0.09 {
                                    var seg = Path()
                                    seg.move(to: p0)
                                    seg.addLine(to: pt)
                                    context.stroke(
                                        seg,
                                        with: .color(KTVTheme.neonPink),
                                        style: StrokeStyle(lineWidth: 2.8, lineCap: .round)
                                    )
                                }
                                prevPt = pt
                                prevTime = fr.time
                            }
                        }

                        // 最新实时发声发光点
                        if let last = frames.last, last.isVoiced && last.midi > 0,
                           last.time >= startT && last.time <= endT {
                            let lx = xForTime(last.time)
                            let ly = yForMidi(last.midi - Double(octaveShiftSemitones))
                            context.fill(
                                Path(ellipseIn: CGRect(x: lx - 7, y: ly - 7, width: 14, height: 14)),
                                with: .color(KTVTheme.neonPink.opacity(0.35))
                            )
                            context.fill(
                                Path(ellipseIn: CGRect(x: lx - 3.5, y: ly - 3.5, width: 7, height: 7)),
                                with: .color(.white)
                            )
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { value in
                            if dragStartEndTime == nil {
                                dragStartEndTime = effectiveEndTime
                                isFollowingLive = false
                            }
                            let secPerPixel = visibleWindowSec / Double(plotWidth)
                            // 向右拖 -> 往过去看（endTime 减小）；向左拖 -> 往后看（endTime 增大）
                            let deltaSec = -Double(value.translation.width) * secPerPixel
                            let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                            let candidate = (dragStartEndTime ?? visibleWindowSec) + deltaSec
                            viewportEndTime = max(visibleWindowSec, min(maxEnd, candidate))
                        }
                        .onEnded { _ in
                            dragStartEndTime = nil
                            let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                            if isLive && abs(viewportEndTime - maxEnd) < 0.4 {
                                isFollowingLive = true
                            }
                        }
                )
            }

            // 顶部提示条（拖动查看历史时一键回到实时）
            HStack(spacing: 6) {
                if totalDuration > visibleWindowSec && isFollowingLive && !isLive {
                    Text("左右拖动查看全段")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.65))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.45), in: Capsule())
                }
                if isLive && !isFollowingLive {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) {
                            isFollowingLive = true
                            viewportEndTime = max(visibleWindowSec, totalDuration + 0.5)
                        }
                    } label: {
                        Label("回到实时", systemImage: "forward.end.fill")
                            .font(.caption2.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(KTVTheme.neonCyan.opacity(0.85), in: Capsule())
                            .foregroundStyle(.black)
                    }
                }
            }
            .padding(8)
        }
        .background(Color.black.opacity(0.36))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(KTVTheme.cardBorder, lineWidth: 1)
        )
        .onChange(of: isLive) { _, nowLive in
            if nowLive {
                isFollowingLive = true
            } else {
                viewportEndTime = max(visibleWindowSec, totalDuration + 0.5)
                isFollowingLive = false
            }
        }
        .onChange(of: focusTime) { _, target in
            guard let t = target else { return }
            isFollowingLive = false
            let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
            // 把目标时间置于窗口偏左侧 1/3 处，方便完整观察该乐句
            viewportEndTime = max(visibleWindowSec, min(maxEnd, t + visibleWindowSec * 0.72))
        }
    }

    private func lowerBound(time: Double) -> Int {
        var lo = 0, hi = frames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].time < time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private func upperBound(time: Double) -> Int {
        var lo = 0, hi = frames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].time <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private func formatAxisTime(_ sec: Int) -> String {
        if sec < 60 { return "\(sec)s" }
        return String(format: "%d:%02d", sec / 60, sec % 60)
    }
}
