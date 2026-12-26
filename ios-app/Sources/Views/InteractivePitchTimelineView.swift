import SwiftUI

/// 可左右自由拖动的 X/Y 轴双轨音高时间轴视图：
/// - Y 轴：清晰显示 C1 / C2 / C3 / C4 / C5 / C6 标准八度音高刻度线
/// - X 轴：时间线（0s, 2s, 4s...），支持手指左右拖动回看任意历史片段
/// - 支持同时叠加「蓝色原唱参考曲线/音符块」与「粉色我的音高曲线」
/// - 支持外部播放时间 `playbackTime` 实时联动：黄色竖线播放头随声音同步移动，并在曲线上实时标注「原唱音高」与「我的音高」
struct InteractivePitchTimelineView: View {
    let frames: [PitchFrame]
    let referenceFrames: [PitchFrame]
    let referenceNotes: [NoteBlock]
    let isLive: Bool
    let octaveShiftSemitones: Int
    let focusTime: Double?
    let playbackTime: Double?

    /// 当前可视窗口右侧对应的时间点（秒）
    @State private var viewportEndTime: Double = 10.0
    @State private var isFollowingLive: Bool = true
    @State private var dragStartEndTime: Double?

    private let visibleWindowSec: Double = 10.0
    private let minMidi: Double = 24.0  // C1
    private let maxMidi: Double = 84.0  // C6
    private let yAxisLabels: [(midi: Double, name: String)] = [
        (24, "C1"), (36, "C2"), (48, "C3"), (60, "C4"), (72, "C5"), (84, "C6")
    ]

    init(
        frames: [PitchFrame],
        referenceFrames: [PitchFrame] = [],
        referenceNotes: [NoteBlock] = [],
        isLive: Bool,
        octaveShiftSemitones: Int = 0,
        focusTime: Double? = nil,
        playbackTime: Double? = nil
    ) {
        self.frames = frames
        self.referenceFrames = referenceFrames
        self.referenceNotes = referenceNotes
        self.isLive = isLive
        self.octaveShiftSemitones = octaveShiftSemitones
        self.focusTime = focusTime
        self.playbackTime = playbackTime
    }

    private var totalDuration: Double {
        let maxFrameT = frames.last?.time ?? 0
        let maxRefFrameT = referenceFrames.last?.time ?? 0
        let maxNoteT = referenceNotes.map(\.endTime).max() ?? 0
        return max(maxFrameT, max(maxRefFrameT, maxNoteT))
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
                let topPad: CGFloat = 14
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

                        let tLabel = Text(formatAxisTime(sec))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundColor(Color.white.opacity(0.55))
                        context.draw(tLabel, at: CGPoint(x: x, y: topPad + plotHeight + 12), anchor: .center)
                    }

                    // 坐标轴边框线
                    var axes = Path()
                    axes.move(to: CGPoint(x: yAxisWidth, y: topPad))
                    axes.addLine(to: CGPoint(x: yAxisWidth, y: topPad + plotHeight))
                    axes.addLine(to: CGPoint(x: yAxisWidth + plotWidth, y: topPad + plotHeight))
                    context.stroke(axes, with: .color(.white.opacity(0.26)), lineWidth: 1)

                    // 裁切绘图区
                    let clipRect = CGRect(x: yAxisWidth, y: topPad - 8, width: plotWidth, height: plotHeight + 16)
                    context.clip(to: Path(clipRect))

                    // 3. 绘制参考原唱音符块（淡蓝背景条）
                    if !referenceNotes.isEmpty {
                        for nb in referenceNotes where nb.endTime >= startT && nb.startTime <= endT {
                            let x1 = xForTime(nb.startTime)
                            let x2 = xForTime(nb.endTime)
                            let y = yForMidi(nb.midiPitch)
                            let rect = CGRect(x: x1, y: y - 4, width: max(3, x2 - x1), height: 8)
                            context.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(KTVTheme.neonCyan.opacity(0.24)))
                        }
                    }

                    // 4. 绘制原唱连续音高曲线（霓虹蓝）
                    if !referenceFrames.isEmpty {
                        drawCurve(
                            in: &context,
                            source: referenceFrames,
                            startT: startT,
                            endT: endT,
                            shiftSemitones: 0,
                            color: KTVTheme.neonCyan,
                            lineWidth: 2.3,
                            xForTime: xForTime,
                            yForMidi: yForMidi
                        )
                    }

                    // 5. 绘制用户音高曲线（霓虹粉）
                    if !frames.isEmpty {
                        drawCurve(
                            in: &context,
                            source: frames,
                            startT: startT,
                            endT: endT,
                            shiftSemitones: Double(octaveShiftSemitones),
                            color: KTVTheme.neonPink,
                            lineWidth: 2.8,
                            xForTime: xForTime,
                            yForMidi: yForMidi
                        )

                        // 实时模式最新发声发光点
                        if isLive, let last = frames.last, last.isVoiced && last.midi > 0,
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

                    // 6. 复盘同步播放头竖线（黄色）+ 原唱/我的实时音高点标牌
                    if let pt = playbackTime, pt >= startT && pt <= endT {
                        let px = xForTime(pt)
                        var pLine = Path()
                        pLine.move(to: CGPoint(x: px, y: topPad))
                        pLine.addLine(to: CGPoint(x: px, y: topPad + plotHeight))
                        context.stroke(pLine, with: .color(KTVTheme.neonAmber), lineWidth: 1.8)

                        // 标出该时刻原唱音高
                        if let refFr = nearestVoicedFrame(in: referenceFrames, around: pt) {
                            let ry = yForMidi(refFr.midi)
                            context.fill(Path(ellipseIn: CGRect(x: px - 4, y: ry - 4, width: 8, height: 8)), with: .color(KTVTheme.neonCyan))
                            context.stroke(Path(ellipseIn: CGRect(x: px - 4, y: ry - 4, width: 8, height: 8)), with: .color(.white), lineWidth: 1)
                            let tag = Text(PitchMath.midiToNoteName(refFr.midi))
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(KTVTheme.neonCyan)
                            context.draw(tag, at: CGPoint(x: min(yAxisWidth + plotWidth - 18, px + 18), y: max(topPad + 8, ry - 9)), anchor: .center)
                        }

                        // 标出该时刻我的音高
                        if let usrFr = nearestVoicedFrame(in: frames, around: pt) {
                            let displayMidi = usrFr.midi - Double(octaveShiftSemitones)
                            let uy = yForMidi(displayMidi)
                            context.fill(Path(ellipseIn: CGRect(x: px - 4, y: uy - 4, width: 8, height: 8)), with: .color(KTVTheme.neonPink))
                            context.stroke(Path(ellipseIn: CGRect(x: px - 4, y: uy - 4, width: 8, height: 8)), with: .color(.white), lineWidth: 1)
                            let tag = Text(PitchMath.midiToNoteName(usrFr.midi))
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(KTVTheme.neonPink)
                            context.draw(tag, at: CGPoint(x: min(yAxisWidth + plotWidth - 18, px + 18), y: min(topPad + plotHeight - 8, uy + 11)), anchor: .center)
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

            // 顶部交互提示与回到实时按钮
            HStack(spacing: 6) {
                if totalDuration > visibleWindowSec && isFollowingLive && !isLive && playbackTime == nil {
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
            viewportEndTime = max(visibleWindowSec, min(maxEnd, t + visibleWindowSec * 0.72))
        }
        .onChange(of: playbackTime) { _, pt in
            guard let t = pt, dragStartEndTime == nil else { return }
            let curStart = max(0.0, effectiveEndTime - visibleWindowSec)
            // 当播放头接近窗口边缘时平滑自动翻页跟随
            if t < curStart + 0.6 || t > effectiveEndTime - 1.2 {
                let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                viewportEndTime = max(visibleWindowSec, min(maxEnd, t + visibleWindowSec * 0.72))
            }
        }
    }

    private func drawCurve(
        in context: inout GraphicsContext,
        source: [PitchFrame],
        startT: Double,
        endT: Double,
        shiftSemitones: Double,
        color: Color,
        lineWidth: CGFloat,
        xForTime: (Double) -> CGFloat,
        yForMidi: (Double) -> CGFloat
    ) {
        let startIdx = lowerBound(in: source, time: startT - 0.15)
        let endIdx = upperBound(in: source, time: endT + 0.15)
        var prevPt: CGPoint?
        var prevTime: Double = -10

        guard startIdx < endIdx else { return }
        for i in startIdx..<endIdx {
            let fr = source[i]
            guard fr.isVoiced && fr.midi > 0 else {
                prevPt = nil
                continue
            }
            let pt = CGPoint(x: xForTime(fr.time), y: yForMidi(fr.midi - shiftSemitones))
            if let p0 = prevPt, (fr.time - prevTime) < 0.09 {
                var seg = Path()
                seg.move(to: p0)
                seg.addLine(to: pt)
                context.stroke(seg, with: .color(color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            }
            prevPt = pt
            prevTime = fr.time
        }
    }

    private func nearestVoicedFrame(in source: [PitchFrame], around time: Double) -> PitchFrame? {
        guard !source.isEmpty else { return nil }
        let idx = lowerBound(in: source, time: time)
        let candidates = [max(0, idx - 1), min(source.count - 1, idx)]
        var best: PitchFrame?
        var bestDist = 0.12
        for c in candidates {
            let fr = source[c]
            let d = abs(fr.time - time)
            if fr.isVoiced && fr.midi > 0 && d < bestDist {
                bestDist = d
                best = fr
            }
        }
        return best
    }

    private func lowerBound(in source: [PitchFrame], time: Double) -> Int {
        var lo = 0, hi = source.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if source[mid].time < time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private func upperBound(in source: [PitchFrame], time: Double) -> Int {
        var lo = 0, hi = source.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if source[mid].time <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private func formatAxisTime(_ sec: Int) -> String {
        if sec < 60 { return "\(sec)s" }
        return String(format: "%d:%02d", sec / 60, sec % 60)
    }
}
