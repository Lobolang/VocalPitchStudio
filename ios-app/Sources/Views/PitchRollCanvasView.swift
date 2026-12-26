import SwiftUI

/// v1.4 60/120fps KTV 实时滚动音高卷帘视图：
/// - 左侧 Y 轴完整显示 C / D / E / F / G / A / B 全音名刻度，支持上下拖动微调视野
/// - 用户实时音高采用「一条丝滑发光亮金黄曲线 (#FACC15)」，内置 5 点平滑与毛刺剔除，彻底消除彩色竖点堆叠
/// - 纯前奏/中间间奏/尾奏无目标音符块时显示「♪ 背景音乐间奏 · 无需跟唱 ♪」
struct PitchRollCanvasView: View {
    let notes: [NoteBlock]
    let userFrames: [PitchFrame]
    let currentTime: Double
    let keyTransposeSemitones: Double
    let allowOctaveShift: Bool

    @State private var manualVerticalShift: Double = 0.0
    @State private var dragStartShift: Double?

    private let pastWindow: Double = 2.5
    private let futureWindow: Double = 4.5
    private let visibleSemitones: Double = 18.0
    private let naturalPitchClasses: Set<Int> = [0, 2, 4, 5, 7, 9, 11]
    private let goldenYellow = Color(red: 0.98, green: 0.80, blue: 0.08) // #FACC15

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Canvas { context, size in
                let yAxisWidth: CGFloat = 36
                let plotWidth = max(1, size.width - yAxisWidth)
                let totalWindow = pastWindow + futureWindow
                let playheadX = yAxisWidth + plotWidth * CGFloat(pastWindow / totalWindow)
                let startTime = currentTime - pastWindow
                let endTime = currentTime + futureWindow

                let visibleNotes = notes.filter { $0.endTime >= startTime && $0.startTime <= endTime }
                let baseCenter: Double
                if !visibleNotes.isEmpty {
                    let sum = visibleNotes.reduce(0.0) { $0 + $1.midiPitch + keyTransposeSemitones }
                    baseCenter = sum / Double(visibleNotes.count)
                } else if let lastVoiced = userFrames.last(where: { $0.isVoiced && $0.midi > 0 }) {
                    baseCenter = lastVoiced.midi
                } else {
                    baseCenter = 60.0
                }
                let centerMidi = max(33.0, min(75.0, baseCenter + manualVerticalShift))
                let minMidi = centerMidi - visibleSemitones * 0.5
                let maxMidi = centerMidi + visibleSemitones * 0.5

                func xForTime(_ t: Double) -> CGFloat {
                    yAxisWidth + CGFloat((t - startTime) / totalWindow) * plotWidth
                }
                func yForMidi(_ m: Double) -> CGFloat {
                    let norm = (m - minMidi) / (maxMidi - minMidi)
                    return size.height * (1.0 - CGFloat(norm))
                }

                // 1. 左侧 Y 轴与 C D E F G A B 水平网格
                context.fill(
                    Path(CGRect(x: 0, y: 0, width: yAxisWidth, height: size.height)),
                    with: .color(.white.opacity(0.025))
                )
                var yAxisLine = Path()
                yAxisLine.move(to: CGPoint(x: yAxisWidth, y: 0))
                yAxisLine.addLine(to: CGPoint(x: yAxisWidth, y: size.height))
                context.stroke(yAxisLine, with: .color(.white.opacity(0.26)), lineWidth: 1)

                let firstMidi = Int(floor(minMidi))
                let lastMidi = Int(ceil(maxMidi))
                for m in firstMidi...lastMidi {
                    let pc = ((m % 12) + 12) % 12
                    guard naturalPitchClasses.contains(pc) else { continue }
                    let y = yForMidi(Double(m))
                    guard y >= 4 && y <= size.height - 4 else { continue }
                    let isC = (pc == 0)
                    var hLine = Path()
                    hLine.move(to: CGPoint(x: yAxisWidth, y: y))
                    hLine.addLine(to: CGPoint(x: size.width, y: y))
                    context.stroke(
                        hLine,
                        with: .color(isC ? KTVTheme.neonCyan.opacity(0.30) : .white.opacity(0.09)),
                        style: StrokeStyle(lineWidth: isC ? 1.0 : 0.65, dash: isC ? [] : [3, 4])
                    )
                    let text = Text(PitchMath.midiToNoteName(Double(m)))
                        .font(.system(size: isC ? 10 : 9, weight: isC ? .bold : .medium, design: .monospaced))
                        .foregroundColor(isC ? KTVTheme.neonCyan : Color.white.opacity(0.68))
                    context.draw(text, at: CGPoint(x: yAxisWidth * 0.5, y: y), anchor: .center)
                }

                context.clip(to: Path(CGRect(x: yAxisWidth, y: 0, width: plotWidth, height: size.height)))

                // 2. 纯间奏/前奏/尾奏提示
                let hasActiveNoteNearNow = visibleNotes.contains {
                    currentTime >= $0.startTime - 0.5 && currentTime <= $0.endTime + 0.5
                }
                if !hasActiveNoteNearNow && !notes.isEmpty {
                    let banner = Text("♪ 背景音乐间奏 · 无需跟唱 ♪")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.55))
                    context.draw(banner, at: CGPoint(x: yAxisWidth + plotWidth * 0.5, y: size.height * 0.5), anchor: .center)
                }

                // 3. 原唱目标音符条块（冰蓝圆角条）
                for note in visibleNotes {
                    let x1 = xForTime(note.startTime)
                    let x2 = xForTime(note.endTime)
                    let targetM = note.midiPitch + keyTransposeSemitones
                    let y = yForMidi(targetM)
                    let rect = CGRect(x: x1, y: y - 5.5, width: max(5, x2 - x1), height: 11)
                    let rounded = Path(roundedRect: rect, cornerRadius: 5.5)

                    let isActive = currentTime >= note.startTime && currentTime <= note.endTime
                    context.fill(
                        rounded,
                        with: .color(isActive ? KTVTheme.neonCyan.opacity(0.82) : KTVTheme.neonCyan.opacity(0.35))
                    )
                    context.stroke(
                        rounded,
                        with: .color(isActive ? .white.opacity(0.95) : KTVTheme.neonCyan.opacity(0.62)),
                        lineWidth: isActive ? 1.3 : 0.8
                    )
                }

                // 4. 用户实时演唱音高：单条丝滑亮金黄曲线（5 点中值 + 二次贝塞尔平滑，彻底告别彩色竖斑点）
                let segments = buildSmoothUserSegments(
                    visibleNotes: visibleNotes,
                    startTime: startTime,
                    endTime: currentTime + 0.05
                )
                for seg in segments where seg.count >= 2 {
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
                    // 柔和金黄光晕 + 清晰亮黄主线
                    context.stroke(path, with: .color(goldenYellow.opacity(0.28)), style: StrokeStyle(lineWidth: 8.5, lineCap: .round, lineJoin: .round))
                    context.stroke(path, with: .color(goldenYellow), style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                }

                // 5. 当前实时发声亮点
                if let lastSeg = segments.last, let lastPt = lastSeg.last, abs(currentTime - lastPt.time) < 0.16 {
                    let cy = yForMidi(lastPt.midi)
                    context.fill(Path(ellipseIn: CGRect(x: playheadX - 8, y: cy - 8, width: 16, height: 16)), with: .color(goldenYellow.opacity(0.40)))
                    context.fill(Path(ellipseIn: CGRect(x: playheadX - 4, y: cy - 4, width: 8, height: 8)), with: .color(.white))
                }

                // 6. 播放头竖线
                var playhead = Path()
                playhead.move(to: CGPoint(x: playheadX, y: 0))
                playhead.addLine(to: CGPoint(x: playheadX, y: size.height))
                context.stroke(playhead, with: .color(.white.opacity(0.72)), lineWidth: 1.5)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { val in
                        if dragStartShift == nil { dragStartShift = manualVerticalShift }
                        let deltaMidi = Double(val.translation.height) * 0.08
                        manualVerticalShift = max(-24, min(24, (dragStartShift ?? 0) + deltaMidi))
                    }
                    .onEnded { _ in dragStartShift = nil }
            )

            if abs(manualVerticalShift) > 1.0 {
                Button("音域归位") {
                    withAnimation(.easeOut(duration: 0.2)) { manualVerticalShift = 0 }
                }
                .font(.caption2.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(KTVTheme.neonCyan.opacity(0.85), in: Capsule())
                .foregroundStyle(.black)
                .padding(7)
            }
        }
        .background(Color.black.opacity(0.42))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(KTVTheme.cardBorder, lineWidth: 1)
        )
    }

    private func buildSmoothUserSegments(
        visibleNotes: [NoteBlock],
        startTime: Double,
        endTime: Double
    ) -> [[(time: Double, midi: Double)]] {
        let visibleUser = userFrames.filter { $0.time >= startTime - 0.15 && $0.time <= endTime }
        var rawSegs: [[(time: Double, midi: Double)]] = []
        var cur: [(time: Double, midi: Double)] = []

        for fr in visibleUser {
            guard fr.isVoiced && fr.midi > 0 else {
                if cur.count >= 3 { rawSegs.append(cur) }
                cur.removeAll(keepingCapacity: true)
                continue
            }
            var displayMidi = fr.midi
            if allowOctaveShift, let tn = visibleNotes.first(where: { fr.time >= $0.startTime && fr.time <= $0.endTime }) {
                let targetM = tn.midiPitch + keyTransposeSemitones
                let d0 = abs(fr.midi - targetM)
                let dDown = abs(fr.midi - 12 - targetM)
                let dUp = abs(fr.midi + 12 - targetM)
                if dDown < d0 && dDown < dUp { displayMidi = fr.midi - 12 }
                else if dUp < d0 && dUp < dDown { displayMidi = fr.midi + 12 }
            }
            if let last = cur.last {
                if (fr.time - last.time) > 0.085 || abs(displayMidi - last.midi) > 2.5 {
                    if cur.count >= 3 { rawSegs.append(cur) }
                    cur.removeAll(keepingCapacity: true)
                }
            }
            cur.append((fr.time, displayMidi))
        }
        if cur.count >= 3 { rawSegs.append(cur) }

        return rawSegs.map { seg in
            let n = seg.count
            var med = [Double](repeating: 0, count: n)
            for i in 0..<n {
                let lo = max(0, i - 2)
                let hi = min(n - 1, i + 2)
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
}