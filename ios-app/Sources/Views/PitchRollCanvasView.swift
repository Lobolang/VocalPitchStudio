import SwiftUI

/// v1.6 60/120fps KTV 实时滚动音高卷帘视图：
/// - 钢琴卷帘式半音底纹 + 左侧 Y 轴高亮当前所唱 Key（含升降号如 F#4）+ 横向瞄准虚线直连 Y 轴，一眼看清曲线对应哪个音！
/// - 自动平滑跟随当前演唱/原唱 Key（音高跳到哪里，视图自动平滑追到对应 Key 位置）
/// - 双轴手势：左右滑动直接快进/快退进度（带时间预览浮窗），上下滑动微调音域视野
/// - 支持一键「⛶ 全屏」或双击全屏大视野演唱
struct PitchRollCanvasView: View {
    let notes: [NoteBlock]
    let userFrames: [PitchFrame]
    let currentTime: Double
    let duration: Double
    let keyTransposeSemitones: Double
    let allowOctaveShift: Bool
    let isFullscreen: Bool
    let onScrubStart: (() -> Void)?
    let onSeek: ((Double) -> Void)?
    let onToggleFullscreen: (() -> Void)?

    @State private var smoothedCenterMidi: Double = 60.0
    @State private var manualVerticalShift: Double = 0.0
    @State private var dragStartShift: Double?
    @State private var dragAxis: DragAxis = .undecided
    @State private var scrubPreviewTime: Double?

    private enum DragAxis { case undecided, horizontal, vertical }

    private let pastWindow: Double = 2.5
    private let futureWindow: Double = 4.5
    private let naturalPitchClasses: Set<Int> = [0, 2, 4, 5, 7, 9, 11]
    private let goldenYellow = Color(red: 0.98, green: 0.80, blue: 0.08) // #FACC15

    init(
        notes: [NoteBlock],
        userFrames: [PitchFrame],
        currentTime: Double,
        duration: Double = 0.0,
        keyTransposeSemitones: Double,
        allowOctaveShift: Bool,
        isFullscreen: Bool = false,
        onScrubStart: (() -> Void)? = nil,
        onSeek: ((Double) -> Void)? = nil,
        onToggleFullscreen: (() -> Void)? = nil
    ) {
        self.notes = notes
        self.userFrames = userFrames
        self.currentTime = currentTime
        self.duration = duration
        self.keyTransposeSemitones = keyTransposeSemitones
        self.allowOctaveShift = allowOctaveShift
        self.isFullscreen = isFullscreen
        self.onScrubStart = onScrubStart
        self.onSeek = onSeek
        self.onToggleFullscreen = onToggleFullscreen
    }

    private var visibleSemitones: Double {
        isFullscreen ? 24.0 : 18.0
    }

    private var effectiveDisplayTime: Double {
        scrubPreviewTime ?? currentTime
    }

    /// 计算当前应该自动聚焦的目标中心音高（O(1) 尾部探测，零全量遍历卡顿）
    private func computeTargetCenterMidi(at time: Double) -> Double {
        let startTime = time - pastWindow
        let endTime = time + futureWindow
        let visibleNotes = notes.filter { $0.endTime >= startTime && $0.startTime <= endTime }

        var lastVoiced: PitchFrame?
        var idx = userFrames.count - 1
        var checked = 0
        while idx >= 0 && checked < 80 {
            let fr = userFrames[idx]
            if fr.time < time - 0.65 { break }
            if fr.isVoiced && fr.midi > 0 && abs(time - fr.time) < 0.6 {
                lastVoiced = fr
                break
            }
            idx -= 1
            checked += 1
        }

        if let lastVoiced {
            var m = lastVoiced.midi
            if allowOctaveShift, let tn = visibleNotes.first(where: { time >= $0.startTime - 0.3 && time <= $0.endTime + 0.3 }) {
                let targetM = tn.midiPitch + keyTransposeSemitones
                let d0 = abs(m - targetM)
                let dDown = abs(m - 12 - targetM)
                let dUp = abs(m + 12 - targetM)
                if dDown < d0 && dDown < dUp { m -= 12 }
                else if dUp < d0 && dUp < dDown { m += 12 }
            }
            if !visibleNotes.isEmpty {
                let noteAvg = visibleNotes.reduce(0.0) { $0 + $1.midiPitch + keyTransposeSemitones } / Double(visibleNotes.count)
                return 0.65 * m + 0.35 * noteAvg
            }
            return m
        }

        if !visibleNotes.isEmpty {
            let sum = visibleNotes.reduce(0.0) { $0 + $1.midiPitch + keyTransposeSemitones }
            return sum / Double(visibleNotes.count)
        }
        return smoothedCenterMidi
    }

    var body: some View {
        let displayTime = effectiveDisplayTime
        let halfSpan = visibleSemitones * 0.5
        let centerMidi = max(24.0 + halfSpan, min(88.0 - halfSpan, smoothedCenterMidi + manualVerticalShift))
        let minMidi = centerMidi - halfSpan
        let maxMidi = centerMidi + halfSpan

        ZStack(alignment: .topTrailing) {
            GeometryReader { geo in
                let yAxisWidth: CGFloat = 44
                let plotWidth = max(1, geo.size.width - yAxisWidth)
                let totalWindow = pastWindow + futureWindow
                let playheadX = yAxisWidth + plotWidth * CGFloat(pastWindow / totalWindow)
                let startTime = displayTime - pastWindow
                let endTime = displayTime + futureWindow

                Canvas { context, size in
                    let visibleNotes = notes.filter { $0.endTime >= startTime && $0.startTime <= endTime }
                    let segments = buildSmoothUserSegments(
                        visibleNotes: visibleNotes,
                        startTime: startTime,
                        endTime: displayTime + 0.06
                    )
                    let activeUserPt: (time: Double, midi: Double)? = {
                        guard let last = segments.last?.last, abs(displayTime - last.time) < 0.28 else { return nil }
                        return last
                    }()

                    func xForTime(_ t: Double) -> CGFloat {
                        yAxisWidth + CGFloat((t - startTime) / totalWindow) * plotWidth
                    }
                    func yForMidi(_ m: Double) -> CGFloat {
                        let norm = (m - minMidi) / (maxMidi - minMidi)
                        return size.height * (1.0 - CGFloat(norm))
                    }

                    let rowHeight = size.height / CGFloat(visibleSemitones)
                    let firstMidi = Int(floor(minMidi))
                    let lastMidi = Int(ceil(maxMidi))

                    // 1. 钢琴卷帘黑白键半音行底纹（黑键行微暗、白键行微亮，相邻半音清晰可辨）
                    for m in firstMidi...lastMidi {
                        let pc = ((m % 12) + 12) % 12
                        let y = yForMidi(Double(m))
                        let isBlack = !naturalPitchClasses.contains(pc)
                        let laneRect = CGRect(x: yAxisWidth, y: y - rowHeight * 0.5, width: plotWidth, height: rowHeight)
                        if isBlack {
                            context.fill(Path(laneRect), with: .color(.black.opacity(0.24)))
                        } else if pc == 0 {
                            context.fill(Path(laneRect), with: .color(KTVTheme.neonCyan.opacity(0.06)))
                        }
                    }

                    // 2. 当前所唱 Key 的高亮光带（贯通整行，直指左侧 Y 轴！）
                    if let active = activeUserPt {
                        let snappedMidi = active.midi.rounded()
                        let laneY = yForMidi(snappedMidi)
                        let activeLane = CGRect(x: yAxisWidth, y: laneY - rowHeight * 0.52, width: plotWidth, height: rowHeight * 1.04)
                        context.fill(Path(activeLane), with: .color(goldenYellow.opacity(0.14)))
                    }

                    // 3. 左侧 Y 轴与 C D E F G A B 全音名刻度
                    context.fill(
                        Path(CGRect(x: 0, y: 0, width: yAxisWidth, height: size.height)),
                        with: .color(Color(red: 0.04, green: 0.05, blue: 0.11).opacity(0.88))
                    )
                    var yAxisLine = Path()
                    yAxisLine.move(to: CGPoint(x: yAxisWidth, y: 0))
                    yAxisLine.addLine(to: CGPoint(x: yAxisWidth, y: size.height))
                    context.stroke(yAxisLine, with: .color(.white.opacity(0.26)), lineWidth: 1)

                    let activeSnappedInt: Int? = activeUserPt.map { Int($0.midi.rounded()) }
                    for m in firstMidi...lastMidi {
                        let pc = ((m % 12) + 12) % 12
                        let isNatural = naturalPitchClasses.contains(pc)
                        let isActiveRow = (activeSnappedInt == m)
                        guard isNatural || isActiveRow else { continue }
                        let y = yForMidi(Double(m))
                        guard y >= 4 && y <= size.height - 4 else { continue }
                        let isC = (pc == 0)

                        if isNatural {
                            var hLine = Path()
                            hLine.move(to: CGPoint(x: yAxisWidth, y: y))
                            hLine.addLine(to: CGPoint(x: size.width, y: y))
                            context.stroke(
                                hLine,
                                with: .color(isC ? KTVTheme.neonCyan.opacity(0.36) : .white.opacity(0.10)),
                                style: StrokeStyle(lineWidth: isC ? 1.1 : 0.65, dash: isC ? [] : [3, 4])
                            )
                        }

                        if !isActiveRow {
                            let text = Text(PitchMath.midiToNoteName(Double(m)))
                                .font(.system(size: isC ? 10.5 : 9.5, weight: isC ? .bold : .medium, design: .monospaced))
                                .foregroundColor(isC ? KTVTheme.neonCyan : Color.white.opacity(0.72))
                            context.draw(text, at: CGPoint(x: yAxisWidth * 0.5, y: y), anchor: .center)
                        }
                    }

                    // 4. 在 Y 轴上用高亮金色胶囊醒目标出当前正在唱的 Key（含 # 升降号）
                    if let active = activeUserPt {
                        let cy = max(11, min(size.height - 11, yForMidi(active.midi)))
                        let pillRect = CGRect(x: 3, y: cy - 9, width: yAxisWidth - 6, height: 18)
                        context.fill(Path(roundedRect: pillRect, cornerRadius: 5), with: .color(goldenYellow))
                        let keyTxt = Text(PitchMath.midiToNoteName(active.midi))
                            .font(.system(size: 10, weight: .black, design: .monospaced))
                            .foregroundColor(.black)
                        context.draw(keyTxt, at: CGPoint(x: yAxisWidth * 0.5, y: cy), anchor: .center)
                    }

                    context.clip(to: Path(CGRect(x: yAxisWidth, y: 0, width: plotWidth, height: size.height)))

                    // 5. 纯间奏/前奏/尾奏提示（仅在周围 1.1s 均无目标音符块时显示）
                    let hasActiveNoteNearNow = visibleNotes.contains {
                        displayTime >= $0.startTime - 1.0 && displayTime <= $0.endTime + 1.0
                    }
                    if !hasActiveNoteNearNow && !notes.isEmpty && activeUserPt == nil {
                        let banner = Text("♪ 背景音乐间奏 · 无需跟唱 ♪")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(.white.opacity(0.55))
                        context.draw(banner, at: CGPoint(x: yAxisWidth + plotWidth * 0.5, y: size.height * 0.5), anchor: .center)
                    }

                    // 6. 原唱目标音符条块（冰蓝圆角条 + 内嵌 Key 音名标签）
                    for note in visibleNotes {
                        let x1 = xForTime(note.startTime)
                        let x2 = xForTime(note.endTime)
                        let targetM = note.midiPitch + keyTransposeSemitones
                        let y = yForMidi(targetM)
                        let barW = max(6, x2 - x1)
                        let barH: CGFloat = isFullscreen ? 14 : 12
                        let rect = CGRect(x: x1, y: y - barH * 0.5, width: barW, height: barH)
                        let rounded = Path(roundedRect: rect, cornerRadius: barH * 0.5)

                        let isActive = displayTime >= note.startTime && displayTime <= note.endTime
                        context.fill(
                            rounded,
                            with: .color(isActive ? KTVTheme.neonCyan.opacity(0.54) : KTVTheme.neonCyan.opacity(0.28))
                        )
                        context.stroke(
                            rounded,
                            with: .color(isActive ? KTVTheme.neonCyan.opacity(0.95) : KTVTheme.neonCyan.opacity(0.58)),
                            lineWidth: isActive ? 1.3 : 0.8
                        )
                        if barW >= 24 {
                            let noteTxt = Text(PitchMath.midiToNoteName(targetM))
                                .font(.system(size: isFullscreen ? 9.5 : 8.5, weight: .bold, design: .monospaced))
                                .foregroundColor(.white.opacity(isActive ? 0.96 : 0.85))
                            context.draw(noteTxt, at: CGPoint(x: x1 + barW * 0.5, y: y), anchor: .center)
                        }
                    }

                    // 7. 用户实时演唱音高：精致纤细亮金黄线 (2.0pt) + 锐利细暗边 (3.6pt)，既醒目压在蓝条上又不遮挡音名！
                    let darkOutline = Color(red: 0.04, green: 0.05, blue: 0.12).opacity(0.88)
                    for seg in segments {
                        if seg.count == 1 {
                            let pt = CGPoint(x: xForTime(seg[0].time), y: yForMidi(seg[0].midi))
                            context.fill(Path(ellipseIn: CGRect(x: pt.x - 3.2, y: pt.y - 3.2, width: 6.4, height: 6.4)), with: .color(darkOutline))
                            context.fill(Path(ellipseIn: CGRect(x: pt.x - 2.0, y: pt.y - 2.0, width: 4.0, height: 4.0)), with: .color(goldenYellow))
                            continue
                        }
                        guard seg.count >= 2 else { continue }
                        var path = Path()
                        path.move(to: CGPoint(x: xForTime(seg[0].time), y: yForMidi(seg[0].midi)))
                        for i in 1..<seg.count {
                            let pPrev = CGPoint(x: xForTime(seg[i - 1].time), y: yForMidi(seg[i - 1].midi))
                            let pCur = CGPoint(x: xForTime(seg[i].time), y: yForMidi(seg[i].midi))
                            let mid = CGPoint(x: (pPrev.x + pCur.x) * 0.5, y: (pPrev.y + pCur.y) * 0.5)
                            path.addQuadCurve(to: mid, control: pPrev)
                        }
                        if let last = seg.last {
                            path.addLine(to: CGPoint(x: xForTime(last.time), y: yForMidi(last.midi)))
                        }
                        context.stroke(path, with: .color(darkOutline), style: StrokeStyle(lineWidth: 3.6, lineCap: .round, lineJoin: .round))
                        context.stroke(path, with: .color(goldenYellow), style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                    }

                    // 8. 播放头竖线 + 顶部可拖动圆点手柄
                    var playhead = Path()
                    playhead.move(to: CGPoint(x: playheadX, y: 0))
                    playhead.addLine(to: CGPoint(x: playheadX, y: size.height))
                    context.stroke(playhead, with: .color(scrubPreviewTime != nil ? goldenYellow : .white.opacity(0.82)), lineWidth: scrubPreviewTime != nil ? 2.6 : 1.7)
                    if onSeek != nil {
                        let hr: CGFloat = scrubPreviewTime != nil ? 6.5 : 5.0
                        let knob = Path(ellipseIn: CGRect(x: playheadX - hr, y: 3, width: hr * 2, height: hr * 2))
                        context.fill(knob, with: .color(goldenYellow))
                        context.stroke(knob, with: .color(.white), lineWidth: 1.4)
                    }

                    // 9. 当前实时发声亮点 + 横向虚线直指 Y 轴 + 浮动 Key/音分徽章
                    if let active = activeUserPt {
                        let cy = yForMidi(active.midi)
                        var guide = Path()
                        guide.move(to: CGPoint(x: yAxisWidth, y: cy))
                        guide.addLine(to: CGPoint(x: playheadX, y: cy))
                        context.stroke(guide, with: .color(goldenYellow.opacity(0.75)), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))

                        context.fill(Path(ellipseIn: CGRect(x: playheadX - 8.5, y: cy - 8.5, width: 17, height: 17)), with: .color(goldenYellow.opacity(0.42)))
                        context.fill(Path(ellipseIn: CGRect(x: playheadX - 4.2, y: cy - 4.2, width: 8.4, height: 8.4)), with: .color(.white))

                        let cents = PitchMath.centsFromNearestSemitone(active.midi)
                        let badgeStr = "\(PitchMath.midiToNoteName(active.midi)) \(String(format: "%+.0f¢", cents))"
                        let bx = min(size.width - 38, playheadX + 42)
                        let by = max(14, min(size.height - 14, cy - 16))
                        let bRect = CGRect(x: bx - 32, y: by - 9, width: 64, height: 18)
                        context.fill(Path(roundedRect: bRect, cornerRadius: 6), with: .color(Color.black.opacity(0.84)))
                        context.stroke(Path(roundedRect: bRect, cornerRadius: 6), with: .color(goldenYellow), lineWidth: 1.1)
                        let bTxt = Text(badgeStr)
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(goldenYellow)
                        context.draw(bTxt, at: CGPoint(x: bx, y: by), anchor: .center)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    onToggleFullscreen?()
                }
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { val in
                            if dragAxis == .undecided {
                                let nearPlayhead = abs(val.startLocation.x - playheadX) <= 32
                                if (nearPlayhead || abs(val.translation.width) > abs(val.translation.height) * 1.15) && onSeek != nil && duration > 1.0 {
                                    dragAxis = .horizontal
                                    onScrubStart?()
                                } else {
                                    dragAxis = .vertical
                                    dragStartShift = manualVerticalShift
                                }
                            }
                            if dragAxis == .horizontal {
                                let secPerPx = totalWindow / Double(plotWidth)
                                let deltaSec = -Double(val.translation.width) * secPerPx * 1.4
                                let cand = max(0.0, min(max(0.0, duration - 0.1), currentTime + deltaSec))
                                scrubPreviewTime = cand
                            } else {
                                let deltaMidi = Double(val.translation.height) * (visibleSemitones / Double(max(1, geo.size.height)))
                                manualVerticalShift = max(-24, min(24, (dragStartShift ?? 0) + deltaMidi))
                            }
                        }
                        .onEnded { _ in
                            if dragAxis == .horizontal, let target = scrubPreviewTime {
                                onSeek?(target)
                            }
                            scrubPreviewTime = nil
                            dragStartShift = nil
                            dragAxis = .undecided
                        }
                )
            }

            // 滑动快进/快退进度时的中央实时时间浮窗
            if let preview = scrubPreviewTime {
                let diff = preview - currentTime
                VStack(spacing: 2) {
                    Text(formatScrubTime(preview))
                        .font(.title3.bold().monospacedDigit())
                        .foregroundStyle(goldenYellow)
                    Text(String(format: "%@%.1fs · 松手跳转", diff >= 0 ? "快进 +" : "回退 ", diff))
                        .font(.caption2.bold())
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(goldenYellow.opacity(0.75), lineWidth: 1))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .allowsHitTesting(false)
            }

            // 顶部右侧交互工具条：仅在手动偏离时显示归位 + 极简全屏按钮（无冗余文字提示）
            HStack(spacing: 6) {
                if abs(manualVerticalShift) > 1.0 {
                    Button("🎯 自动追音") {
                        withAnimation(.easeOut(duration: 0.2)) { manualVerticalShift = 0 }
                    }
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(KTVTheme.neonCyan.opacity(0.9), in: Capsule())
                    .foregroundStyle(.black)
                }

                if let toggleFS = onToggleFullscreen {
                    Button {
                        toggleFS()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            Text(isFullscreen ? "退出" : "全屏")
                        }
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.28), lineWidth: 0.9))
                        .foregroundStyle(.white)
                    }
                }
            }
            .padding(7)
        }
        .background(Color.black.opacity(0.46))
        .clipShape(RoundedRectangle(cornerRadius: isFullscreen ? 0 : 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: isFullscreen ? 0 : 14, style: .continuous)
                .stroke(isFullscreen ? Color.clear : KTVTheme.cardBorder, lineWidth: 1)
        )
        .onAppear {
            smoothedCenterMidi = computeTargetCenterMidi(at: currentTime)
        }
        .onChange(of: currentTime) { _, newT in
            let target = computeTargetCenterMidi(at: newT)
            // 平滑阻尼自动跟随：大跨度跳音顺滑跟上，微小颤音不抖动画面
            if abs(target - smoothedCenterMidi) > 0.35 {
                smoothedCenterMidi += (target - smoothedCenterMidi) * 0.16
            }
        }
    }

    private func buildSmoothUserSegments(
        visibleNotes: [NoteBlock],
        startTime: Double,
        endTime: Double
    ) -> [[(time: Double, midi: Double)]] {
        guard !userFrames.isEmpty else { return [] }
        // O(log N) 二分切片，彻底消除长歌 60fps 全量遍历导致的绘线卡顿！
        let loTime = startTime - 0.18
        var lo = 0, hi = userFrames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if userFrames[mid].time < loTime { lo = mid + 1 } else { hi = mid }
        }
        let sIdx = lo
        lo = sIdx; hi = userFrames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if userFrames[mid].time <= endTime { lo = mid + 1 } else { hi = mid }
        }
        let eIdx = lo
        guard sIdx < eIdx else { return [] }

        var rawSegs: [[(time: Double, midi: Double)]] = []
        var cur: [(time: Double, midi: Double)] = []

        for idx in sIdx..<eIdx {
            let fr = userFrames[idx]
            // v1.9 抗微断点桥接：仅在间隔 > 180ms 或大跳音时分段，保证连贯不断裂
            guard fr.isVoiced && fr.midi > 0 else {
                continue
            }
            var displayMidi = fr.midi
            if allowOctaveShift, let tn = visibleNotes.first(where: { fr.time >= $0.startTime - 0.15 && fr.time <= $0.endTime + 0.15 }) {
                let targetM = tn.midiPitch + keyTransposeSemitones
                let d0 = abs(fr.midi - targetM)
                let dDown = abs(fr.midi - 12 - targetM)
                let dUp = abs(fr.midi + 12 - targetM)
                if dDown < d0 && dDown < dUp { displayMidi = fr.midi - 12 }
                else if dUp < d0 && dUp < dDown { displayMidi = fr.midi + 12 }
            }
            if let last = cur.last {
                if (fr.time - last.time) > 0.18 || abs(displayMidi - last.midi) > 3.8 {
                    if !cur.isEmpty { rawSegs.append(cur) }
                    cur.removeAll(keepingCapacity: true)
                }
            }
            cur.append((fr.time, displayMidi))
        }
        if !cur.isEmpty { rawSegs.append(cur) }

        return rawSegs.map { seg in
            let n = seg.count
            guard n >= 3 else { return seg }
            var med = [Double](repeating: 0, count: n)
            for i in 0..<n {
                let lo = max(0, i - 1)
                let hi = min(n - 1, i + 1)
                let win = seg[lo...hi].map(\.midi).sorted()
                med[i] = win[win.count / 2]
            }
            return (0..<n).map { i in
                let p = med[max(0, i - 1)]
                let c = med[i]
                let nx = med[min(n - 1, i + 1)]
                return (seg[i].time, 0.25 * p + 0.50 * c + 0.25 * nx)
            }
        }
    }

    private func formatScrubTime(_ sec: Double) -> String {
        let s = max(0, Int(sec))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
