import SwiftUI

/// v1.3 双向自由拖动全音名音高时间轴视图：
/// - Y 轴：完整显示 C / D / E / F / G / A / B 自然音名（支持上下拖动浏览 C1 ~ C6 全部音域，默认窗口 18 半音）
/// - X 轴：时间线（0s, 2s, 4s...，支持左右拖动回看任意历史时刻）
/// - 内置视觉去毛刺平滑滤波（剔除 <50ms 噪点与跳变竖线），曲线顺滑清晰
/// - 原唱与我的双轨高对比区分：原唱 = 半透明青蓝轨道 + 虚线；我的 = 暗描边 + 高亮暖橙实线
/// - 支持同步播放头（黄色竖线）+ 不重叠的原唱/我的双悬浮音名标牌
struct InteractivePitchTimelineView: View {
    let frames: [PitchFrame]
    let referenceFrames: [PitchFrame]
    let referenceNotes: [NoteBlock]
    let isLive: Bool
    let octaveShiftSemitones: Int
    let focusTime: Double?
    let playbackTime: Double?
    let showOriginal: Bool
    let showMine: Bool

    @State private var viewportEndTime: Double = 10.0
    @State private var viewportCenterMidi: Double = 60.0 // 默认围绕 C4 居中（显示约 E3 ~ A#4）
    @State private var isFollowingLive: Bool = true
    @State private var isAutoPitchCenter: Bool = true
    @State private var dragStartEndTime: Double?
    @State private var dragStartCenterMidi: Double?

    private let visibleWindowSec: Double = 10.0
    private let visibleSemitones: Double = 18.0 // 约 1.5 个八度，确保 C D E F G A B 清晰不拥挤
    private let minAllowedMidi: Double = 24.0   // C1
    private let maxAllowedMidi: Double = 84.0   // C6
    private let naturalPitchClasses: Set<Int> = [0, 2, 4, 5, 7, 9, 11] // C D E F G A B

    init(
        frames: [PitchFrame],
        referenceFrames: [PitchFrame] = [],
        referenceNotes: [NoteBlock] = [],
        isLive: Bool,
        octaveShiftSemitones: Int = 0,
        focusTime: Double? = nil,
        playbackTime: Double? = nil,
        showOriginal: Bool = true,
        showMine: Bool = true
    ) {
        self.frames = frames
        self.referenceFrames = referenceFrames
        self.referenceNotes = referenceNotes
        self.isLive = isLive
        self.octaveShiftSemitones = octaveShiftSemitones
        self.focusTime = focusTime
        self.playbackTime = playbackTime
        self.showOriginal = showOriginal
        self.showMine = showMine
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

    private func computeEffectiveCenterMidi(startT: Double, endT: Double) -> Double {
        let halfSpan = visibleSemitones * 0.5
        let loClamp = minAllowedMidi + halfSpan
        let hiClamp = maxAllowedMidi - halfSpan
        guard isAutoPitchCenter else {
            return max(loClamp, min(hiClamp, viewportCenterMidi))
        }

        // 根据当前实时/回放或可视窗口内有效音高自动居中
        if isLive, let last = frames.last(where: { $0.isVoiced && $0.midi > 0 }) {
            let m = last.midi - Double(octaveShiftSemitones)
            return max(loClamp, min(hiClamp, m))
        }
        var sampleMidis: [Double] = []
        if showOriginal && !referenceFrames.isEmpty {
            let s = lowerBound(in: referenceFrames, time: startT)
            let e = upperBound(in: referenceFrames, time: endT)
            if s < e {
                for i in stride(from: s, to: e, by: max(1, (e - s) / 40)) {
                    let fr = referenceFrames[i]
                    if fr.isVoiced && fr.midi > 0 { sampleMidis.append(fr.midi) }
                }
            }
        }
        if showMine && !frames.isEmpty {
            let s = lowerBound(in: frames, time: startT)
            let e = upperBound(in: frames, time: endT)
            if s < e {
                for i in stride(from: s, to: e, by: max(1, (e - s) / 40)) {
                    let fr = frames[i]
                    if fr.isVoiced && fr.midi > 0 {
                        sampleMidis.append(fr.midi - Double(octaveShiftSemitones))
                    }
                }
            }
        }
        guard !sampleMidis.isEmpty else {
            return max(loClamp, min(hiClamp, viewportCenterMidi))
        }
        sampleMidis.sort()
        let med = sampleMidis[sampleMidis.count / 2]
        return max(loClamp, min(hiClamp, med))
    }

    var body: some View {
        let endT = effectiveEndTime
        let startT = max(0.0, endT - visibleWindowSec)
        let centerMidi = computeEffectiveCenterMidi(startT: startT, endT: endT)
        let minMidi = centerMidi - visibleSemitones * 0.5
        let maxMidi = centerMidi + visibleSemitones * 0.5

        ZStack(alignment: .topTrailing) {
            GeometryReader { geo in
                let yAxisWidth: CGFloat = 38
                let xAxisHeight: CGFloat = 22
                let topPad: CGFloat = 12
                let plotWidth = max(1, geo.size.width - yAxisWidth - 10)
                let plotHeight = max(1, geo.size.height - xAxisHeight - topPad)

                Canvas { context, _ in
                    func xForTime(_ t: Double) -> CGFloat {
                        yAxisWidth + CGFloat((t - startT) / visibleWindowSec) * plotWidth
                    }
                    func yForMidi(_ m: Double) -> CGFloat {
                        let norm = (m - minMidi) / (maxMidi - minMidi)
                        return topPad + plotHeight * (1.0 - CGFloat(norm))
                    }

                    // 1. 左侧 Y 轴背景条 + C D E F G A B 全音名水平网格与刻度
                    context.fill(
                        Path(CGRect(x: 0, y: topPad, width: yAxisWidth, height: plotHeight)),
                        with: .color(.white.opacity(0.025))
                    )

                    let firstMidi = Int(floor(minMidi))
                    let lastMidi = Int(ceil(maxMidi))
                    for m in firstMidi...lastMidi {
                        let pc = ((m % 12) + 12) % 12
                        guard naturalPitchClasses.contains(pc) else { continue }
                        let y = yForMidi(Double(m))
                        guard y >= topPad - 2 && y <= topPad + plotHeight + 2 else { continue }

                        let isC = (pc == 0)
                        var hLine = Path()
                        hLine.move(to: CGPoint(x: yAxisWidth, y: y))
                        hLine.addLine(to: CGPoint(x: yAxisWidth + plotWidth, y: y))
                        context.stroke(
                            hLine,
                            with: .color(isC ? KTVTheme.neonCyan.opacity(0.32) : .white.opacity(0.09)),
                            style: StrokeStyle(lineWidth: isC ? 1.0 : 0.65, dash: isC ? [] : [3, 4])
                        )

                        let noteLabel = PitchMath.midiToNoteName(Double(m))
                        let label = Text(noteLabel)
                            .font(.system(size: isC ? 10.5 : 9.5, weight: isC ? .bold : .medium, design: .monospaced))
                            .foregroundColor(isC ? KTVTheme.neonCyan : Color.white.opacity(0.68))
                        context.draw(label, at: CGPoint(x: yAxisWidth * 0.5, y: y), anchor: .center)
                    }

                    // 2. X 轴时间刻度（每 2 秒）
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
                            with: .color(.white.opacity(0.07)),
                            style: StrokeStyle(lineWidth: 0.65, dash: [3, 4])
                        )

                        let tLabel = Text(formatAxisTime(sec))
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundColor(Color.white.opacity(0.55))
                        context.draw(tLabel, at: CGPoint(x: x, y: topPad + plotHeight + 11), anchor: .center)
                    }

                    // 坐标轴线
                    var axes = Path()
                    axes.move(to: CGPoint(x: yAxisWidth, y: topPad))
                    axes.addLine(to: CGPoint(x: yAxisWidth, y: topPad + plotHeight))
                    axes.addLine(to: CGPoint(x: yAxisWidth + plotWidth, y: topPad + plotHeight))
                    context.stroke(axes, with: .color(.white.opacity(0.28)), lineWidth: 1)

                    // 右侧纵向音域滚动条指示器 (C1 ~ C6)
                    let totalSpan = maxAllowedMidi - minAllowedMidi
                    let barH = max(24, plotHeight * CGFloat(visibleSemitones / totalSpan))
                    let progressFromTop = CGFloat((maxAllowedMidi - maxMidi) / max(1, totalSpan - visibleSemitones))
                    let barY = topPad + progressFromTop * (plotHeight - barH)
                    context.fill(
                        Path(roundedRect: CGRect(x: yAxisWidth + plotWidth + 3, y: barY, width: 3, height: barH), cornerRadius: 1.5),
                        with: .color(KTVTheme.neonCyan.opacity(0.45))
                    )

                    // 裁切绘图区
                    let clipRect = CGRect(x: yAxisWidth, y: topPad, width: plotWidth, height: plotHeight)
                    context.clip(to: Path(clipRect))

                    // 3. 原唱轨（半透明冰蓝光带 + 蓝色虚线，与我的轨一眼区分）
                    if showOriginal {
                        if !referenceNotes.isEmpty {
                            for nb in referenceNotes where nb.endTime >= startT && nb.startTime <= endT {
                                let x1 = xForTime(nb.startTime)
                                let x2 = xForTime(nb.endTime)
                                let y = yForMidi(nb.midiPitch)
                                let rect = CGRect(x: x1, y: y - 5, width: max(4, x2 - x1), height: 10)
                                context.fill(Path(roundedRect: rect, cornerRadius: 5), with: .color(KTVTheme.neonCyan.opacity(0.18)))
                            }
                        }
                        if !referenceFrames.isEmpty {
                            let refSegs = cleanSmoothSegments(
                                source: referenceFrames,
                                startT: startT,
                                endT: endT,
                                shiftSemitones: 0
                            )
                            drawSegments(
                                in: &context,
                                segments: refSegs,
                                haloColor: KTVTheme.neonCyan.opacity(0.26),
                                haloWidth: 10.0,
                                strokeColor: KTVTheme.neonCyan,
                                lineWidth: 1.8,
                                dash: [5, 3],
                                xForTime: xForTime,
                                yForMidi: yForMidi
                            )
                        }
                    }

                    // 4. 我的音高轨（深色外描边 + 高对比暖橙粗实线，清晰绝不混淆）
                    let mineColor = Color(red: 0.99, green: 0.57, blue: 0.24) // Vibrant Warm Coral-Orange #FB923C
                    if showMine && !frames.isEmpty {
                        let mySegs = cleanSmoothSegments(
                            source: frames,
                            startT: startT,
                            endT: endT,
                            shiftSemitones: Double(octaveShiftSemitones)
                        )
                        drawSegments(
                            in: &context,
                            segments: mySegs,
                            haloColor: Color(red: 0.05, green: 0.06, blue: 0.13).opacity(0.85),
                            haloWidth: 5.5,
                            strokeColor: mineColor,
                            lineWidth: 3.1,
                            dash: [],
                            xForTime: xForTime,
                            yForMidi: yForMidi
                        )

                        if isLive, let last = frames.last, last.isVoiced && last.midi > 0,
                           last.time >= startT && last.time <= endT {
                            let lx = xForTime(last.time)
                            let ly = yForMidi(last.midi - Double(octaveShiftSemitones))
                            context.fill(
                                Path(ellipseIn: CGRect(x: lx - 7.5, y: ly - 7.5, width: 15, height: 15)),
                                with: .color(mineColor.opacity(0.35))
                            )
                            context.fill(
                                Path(ellipseIn: CGRect(x: lx - 3.5, y: ly - 3.5, width: 7, height: 7)),
                                with: .color(.white)
                            )
                        }
                    }

                    // 5. 同步播放头竖线（琥珀黄）+ 防重叠双音名悬浮标牌
                    if let pt = playbackTime, pt >= startT && pt <= endT {
                        let px = xForTime(pt)
                        var pLine = Path()
                        pLine.move(to: CGPoint(x: px, y: topPad))
                        pLine.addLine(to: CGPoint(x: px, y: topPad + plotHeight))
                        context.stroke(pLine, with: .color(KTVTheme.neonAmber), lineWidth: 1.8)

                        let refFr = showOriginal ? nearestVoicedFrame(in: referenceFrames, around: pt) : nil
                        let usrFr = showMine ? nearestVoicedFrame(in: frames, around: pt) : nil

                        var refLabelY: CGFloat?
                        var usrLabelY: CGFloat?

                        if let r = refFr {
                            let ry = yForMidi(r.midi)
                            context.fill(Path(ellipseIn: CGRect(x: px - 4, y: ry - 4, width: 8, height: 8)), with: .color(KTVTheme.neonCyan))
                            context.stroke(Path(ellipseIn: CGRect(x: px - 4, y: ry - 4, width: 8, height: 8)), with: .color(.white), lineWidth: 1)
                            refLabelY = max(topPad + 12, min(topPad + plotHeight - 12, ry - 13))
                        }
                        if let u = usrFr {
                            let uy = yForMidi(u.midi - Double(octaveShiftSemitones))
                            context.fill(Path(ellipseIn: CGRect(x: px - 4.5, y: uy - 4.5, width: 9, height: 9)), with: .color(mineColor))
                            context.stroke(Path(ellipseIn: CGRect(x: px - 4.5, y: uy - 4.5, width: 9, height: 9)), with: .color(.white), lineWidth: 1.2)
                            usrLabelY = max(topPad + 12, min(topPad + plotHeight - 12, uy + 13))
                        }
                        // 如果两个标签太近，强制上下错开 20pt 绝不重叠
                        if let ry = refLabelY, let uy = usrLabelY, abs(ry - uy) < 20 {
                            refLabelY = max(topPad + 11, min(ry, uy) - 10)
                            usrLabelY = min(topPad + plotHeight - 11, max(ry, uy) + 10)
                        }

                        let badgeX = (px + 54 < yAxisWidth + plotWidth) ? (px + 30) : (px - 30)
                        if let r = refFr, let ry = refLabelY {
                            drawPillBadge(
                                in: &context,
                                text: "原 \(PitchMath.midiToNoteName(r.midi))",
                                center: CGPoint(x: badgeX, y: ry),
                                fill: Color(red: 0.05, green: 0.45, blue: 0.56).opacity(0.95)
                            )
                        }
                        if let u = usrFr, let uy = usrLabelY {
                            drawPillBadge(
                                in: &context,
                                text: "我 \(PitchMath.midiToNoteName(u.midi))",
                                center: CGPoint(x: badgeX, y: uy),
                                fill: Color(red: 0.85, green: 0.35, blue: 0.08).opacity(0.95)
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
                                dragStartCenterMidi = centerMidi
                                isFollowingLive = false
                                isAutoPitchCenter = false
                            }
                            // 水平拖时间线
                            let secPerPx = visibleWindowSec / Double(plotWidth)
                            let deltaSec = -Double(value.translation.width) * secPerPx
                            let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                            let candT = (dragStartEndTime ?? visibleWindowSec) + deltaSec
                            viewportEndTime = max(visibleWindowSec, min(maxEnd, candT))

                            // 垂直拖音高范围（手指向上拖看更低音，向下拖看更高音，或直觉跟随内容）
                            let midiPerPx = visibleSemitones / Double(plotHeight)
                            let deltaMidi = Double(value.translation.height) * midiPerPx
                            let halfSpan = visibleSemitones * 0.5
                            let candM = (dragStartCenterMidi ?? 60.0) + deltaMidi
                            viewportCenterMidi = max(minAllowedMidi + halfSpan, min(maxAllowedMidi - halfSpan, candM))
                        }
                        .onEnded { _ in
                            dragStartEndTime = nil
                            dragStartCenterMidi = nil
                            let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                            if isLive && abs(viewportEndTime - maxEnd) < 0.4 {
                                isFollowingLive = true
                            }
                        }
                )
            }

            // 顶部交互按钮（双向拖动提示 / 回到实时 / 自动居中音高）
            HStack(spacing: 6) {
                if !isAutoPitchCenter || (isLive && !isFollowingLive) {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) {
                            isAutoPitchCenter = true
                            if isLive {
                                isFollowingLive = true
                                viewportEndTime = max(visibleWindowSec, totalDuration + 0.5)
                            }
                        }
                    } label: {
                        Label(isLive ? "回到实时" : "自动居中", systemImage: "scope")
                            .font(.caption2.bold())
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(KTVTheme.neonCyan.opacity(0.88), in: Capsule())
                            .foregroundStyle(.black)
                    }
                } else {
                    Text("↕拖音高 · ↔拖时间")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(KTVTheme.neonCyan.opacity(0.9))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.55), in: Capsule())
                }
            }
            .padding(7)
        }
        .background(Color.black.opacity(0.42))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(KTVTheme.cardBorder, lineWidth: 1)
        )
        .onChange(of: isLive) { _, nowLive in
            if nowLive {
                isFollowingLive = true
                isAutoPitchCenter = true
            } else {
                viewportEndTime = max(visibleWindowSec, totalDuration + 0.5)
                isFollowingLive = false
            }
        }
        .onChange(of: focusTime) { _, target in
            guard let t = target else { return }
            isFollowingLive = false
            isAutoPitchCenter = true
            let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
            viewportEndTime = max(visibleWindowSec, min(maxEnd, t + visibleWindowSec * 0.72))
        }
        .onChange(of: playbackTime) { _, pt in
            guard let t = pt, dragStartEndTime == nil else { return }
            let curStart = max(0.0, effectiveEndTime - visibleWindowSec)
            if t < curStart + 0.6 || t > effectiveEndTime - 1.2 {
                let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                viewportEndTime = max(visibleWindowSec, min(maxEnd, t + visibleWindowSec * 0.72))
            }
        }
    }

    // MARK: - 视觉去毛刺平滑滤波（剔除 <50ms 噪点与跳变竖线，输出干净连续段）
    private func cleanSmoothSegments(
        source: [PitchFrame],
        startT: Double,
        endT: Double,
        shiftSemitones: Double
    ) -> [[(time: Double, midi: Double)]] {
        let startIdx = lowerBound(in: source, time: startT - 0.2)
        let endIdx = upperBound(in: source, time: endT + 0.2)
        guard startIdx < endIdx else { return [] }

        var rawSegments: [[(time: Double, midi: Double)]] = []
        var cur: [(time: Double, midi: Double)] = []

        for i in startIdx..<endIdx {
            let fr = source[i]
            guard fr.isVoiced && fr.midi > 0 else {
                if cur.count >= 4 { rawSegments.append(cur) }
                cur.removeAll(keepingCapacity: true)
                continue
            }
            let m = fr.midi - shiftSemitones
            if let last = cur.last {
                // 时间间隔过大或单帧突跳 > 2.5 半音（八度毛刺/辅音噪点）立即断开，绝不画杂乱竖线
                if (fr.time - last.time) > 0.085 || abs(m - last.midi) > 2.5 {
                    if cur.count >= 4 { rawSegments.append(cur) }
                    cur.removeAll(keepingCapacity: true)
                }
            }
            cur.append((fr.time, m))
        }
        if cur.count >= 4 { rawSegments.append(cur) }

        // 对每段做 5 点中值 + 轻度移动平均，让曲线丝滑干净
        return rawSegments.map { seg in
            let n = seg.count
            var med = [Double](repeating: 0, count: n)
            for i in 0..<n {
                let lo = max(0, i - 2)
                let hi = min(n - 1, i + 2)
                let win = seg[lo...hi].map(\.midi).sorted()
                med[i] = win[win.count / 2]
            }
            var smooth: [(time: Double, midi: Double)] = []
            smooth.reserveCapacity(n)
            for i in 0..<n {
                let prev = med[max(0, i - 1)]
                let curr = med[i]
                let next = med[min(n - 1, i + 1)]
                smooth.append((seg[i].time, 0.25 * prev + 0.50 * curr + 0.25 * next))
            }
            return smooth
        }
    }

    private func drawSegments(
        in context: inout GraphicsContext,
        segments: [[(time: Double, midi: Double)]],
        haloColor: Color,
        haloWidth: CGFloat,
        strokeColor: Color,
        lineWidth: CGFloat,
        dash: [CGFloat],
        xForTime: (Double) -> CGFloat,
        yForMidi: (Double) -> CGFloat
    ) {
        for seg in segments where seg.count >= 2 {
            var path = Path()
            let p0 = CGPoint(x: xForTime(seg[0].time), y: yForMidi(seg[0].midi))
            path.move(to: p0)
            for i in 1..<seg.count {
                let pPrev = CGPoint(x: xForTime(seg[i - 1].time), y: yForMidi(seg[i - 1].midi))
                let pCur = CGPoint(x: xForTime(seg[i].time), y: yForMidi(seg[i].midi))
                let mid = CGPoint(x: (pPrev.x + pCur.x) * 0.5, y: (pPrev.y + pCur.y) * 0.5)
                path.addQuadCurve(to: mid, control: pPrev)
            }
            if let last = seg.last {
                path.addLine(to: CGPoint(x: xForTime(last.time), y: yForMidi(last.midi)))
            }

            context.stroke(
                path,
                with: .color(haloColor),
                style: StrokeStyle(lineWidth: haloWidth, lineCap: .round, lineJoin: .round)
            )
            context.stroke(
                path,
                with: .color(strokeColor),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round, dash: dash)
            )
        }
    }

    private func drawPillBadge(in context: inout GraphicsContext, text: String, center: CGPoint, fill: Color) {
        let rect = CGRect(x: center.x - 24, y: center.y - 8, width: 48, height: 16)
        context.fill(Path(roundedRect: rect, cornerRadius: 5), with: .color(fill))
        let txt = Text(text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundColor(.white)
        context.draw(txt, at: center, anchor: .center)
    }

    private func nearestVoicedFrame(in source: [PitchFrame], around time: Double) -> PitchFrame? {
        guard !source.isEmpty else { return nil }
        let idx = lowerBound(in: source, time: time)
        let candidates = [max(0, idx - 1), min(source.count - 1, idx)]
        var best: PitchFrame?
        var bestDist = 0.14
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