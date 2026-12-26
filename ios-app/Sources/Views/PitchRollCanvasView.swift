import SwiftUI

/// v1.3 60/120fps KTV 实时滚动音高卷帘视图：
/// - 左侧 Y 轴完整显示 C / D / E / F / G / A / B 全音名刻度，支持上下手势微调音域视野
/// - 前奏 / 间奏无原唱音符块时显示「♪ 背景音乐间奏 · 无需跟唱 ♪」柔和提示
/// - 实时演唱曲线内置跳变过滤，消除毛刺竖线，命中绿光/微偏琥珀/跑调珊瑚红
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

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Canvas { context, size in
                let yAxisWidth: CGFloat = 36
                let plotWidth = max(1, size.width - yAxisWidth)
                let totalWindow = pastWindow + futureWindow
                let playheadX = yAxisWidth + plotWidth * CGFloat(pastWindow / totalWindow)
                let startTime = currentTime - pastWindow
                let endTime = currentTime + futureWindow

                // 1. 计算可见音域（默认 18 半音窗口 + 用户可上下手动偏移）
                let visibleNotes = notes.filter { $0.endTime >= startTime && $0.startTime <= endTime }
                let baseCenter: Double
                if !visibleNotes.isEmpty {
                    let sum = visibleNotes.reduce(0.0) { $0 + $1.midiPitch + keyTransposeSemitones }
                    baseCenter = sum / Double(visibleNotes.count)
                } else if let lastVoiced = userFrames.last(where: { $0.isVoiced && $0.midi > 0 }) {
                    baseCenter = lastVoiced.midi
                } else {
                    baseCenter = 60.0 // C4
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

                // 2. 左侧 Y 轴与 C D E F G A B 水平网格线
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

                // 裁切右侧绘图区
                context.clip(to: Path(CGRect(x: yAxisWidth, y: 0, width: plotWidth, height: size.height)))

                // 3. 若当前播放头前后 0.8s 内无任何目标音符块，渲染柔和间奏提示
                let hasActiveNoteNearNow = visibleNotes.contains {
                    currentTime >= $0.startTime - 0.5 && currentTime <= $0.endTime + 0.5
                }
                if !hasActiveNoteNearNow && !notes.isEmpty {
                    let banner = Text("♪ 背景音乐间奏 · 无需跟唱 ♪")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.55))
                    context.draw(banner, at: CGPoint(x: yAxisWidth + plotWidth * 0.5, y: size.height * 0.5), anchor: .center)
                }

                // 4. 绘制原唱参考音符条块（冰蓝 KTV 音高条）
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
                        with: .color(isActive ? KTVTheme.neonCyan.opacity(0.85) : KTVTheme.neonCyan.opacity(0.36))
                    )
                    context.stroke(
                        rounded,
                        with: .color(isActive ? .white.opacity(0.95) : KTVTheme.neonCyan.opacity(0.6)),
                        lineWidth: isActive ? 1.3 : 0.8
                    )
                }

                // 5. 绘制用户实时演唱音高曲线（剔除突跳竖线，视觉清晰不杂乱）
                let visibleUser = userFrames.filter { $0.time >= startTime && $0.time <= currentTime + 0.05 }
                var prevPoint: CGPoint?
                var prevTime: Double = -10
                var prevMidi: Double = -100

                for fr in visibleUser {
                    guard fr.isVoiced && fr.midi > 0 else {
                        prevPoint = nil
                        continue
                    }
                    let targetNote = visibleNotes.first { fr.time >= $0.startTime && fr.time <= $0.endTime }
                    var displayMidi = fr.midi
                    var strokeColor = Color(red: 0.99, green: 0.57, blue: 0.24) // 自由段暖橙

                    if let tn = targetNote {
                        let targetM = tn.midiPitch + keyTransposeSemitones
                        if allowOctaveShift {
                            let d0 = abs(fr.midi - targetM)
                            let dDown = abs(fr.midi - 12 - targetM)
                            let dUp = abs(fr.midi + 12 - targetM)
                            if dDown < d0 && dDown < dUp { displayMidi = fr.midi - 12 }
                            else if dUp < d0 && dUp < dDown { displayMidi = fr.midi + 12 }
                        }
                        let absCents = abs(displayMidi - targetM) * 100.0
                        strokeColor = KTVTheme.color(forCentError: absCents)
                    }

                    let pt = CGPoint(x: xForTime(fr.time), y: yForMidi(displayMidi))
                    if let p0 = prevPoint, (fr.time - prevTime) < 0.08, abs(displayMidi - prevMidi) < 2.5 {
                        var seg = Path()
                        seg.move(to: p0)
                        seg.addLine(to: pt)
                        context.stroke(seg, with: .color(.black.opacity(0.65)), style: StrokeStyle(lineWidth: 5.5, lineCap: .round))
                        context.stroke(seg, with: .color(strokeColor), style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
                    }
                    prevPoint = pt
                    prevTime = fr.time
                    prevMidi = displayMidi
                }

                // 6. 当前实时音高发光游标点
                if let last = visibleUser.last, last.isVoiced && last.midi > 0 {
                    let cy = yForMidi(last.midi)
                    let glowRect = CGRect(x: playheadX - 8, y: cy - 8, width: 16, height: 16)
                    context.fill(Path(ellipseIn: glowRect), with: .color(Color(red: 0.99, green: 0.57, blue: 0.24).opacity(0.38)))
                    let coreRect = CGRect(x: playheadX - 4, y: cy - 4, width: 8, height: 8)
                    context.fill(Path(ellipseIn: coreRect), with: .color(.white))
                }

                // 7. 播放头竖线
                var playhead = Path()
                playhead.move(to: CGPoint(x: playheadX, y: 0))
                playhead.addLine(to: CGPoint(x: playheadX, y: size.height))
                context.stroke(playhead, with: .color(.white.opacity(0.70)), lineWidth: 1.5)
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

            // 垂直音域偏移重置按钮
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
}