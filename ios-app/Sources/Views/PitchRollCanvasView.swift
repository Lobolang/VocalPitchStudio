import SwiftUI

/// 高性能 60/120fps KTV 实时滚动音高卷帘视图（带左侧清晰 Y 轴 C1~C6 音高刻度）：
/// - 左侧固定 Y 轴显示标准八度刻度（C1/C2/C3/C4/C5/C6）与水平参考线
/// - 蓝色圆角条块为原唱参考 MIDI 音符块（随升降调实时上下平移）
/// - 彩色霓虹轨迹为用户的实时演唱音高曲线，命中音准发翡翠绿光、微偏琥珀黄、跑调珊瑚红
struct PitchRollCanvasView: View {
    let notes: [NoteBlock]
    let userFrames: [PitchFrame]
    let currentTime: Double
    let keyTransposeSemitones: Double
    let allowOctaveShift: Bool

    /// 可见时间窗口（秒）：指针左侧 2.5s 历史 + 右侧 4.5s 预告
    private let pastWindow: Double = 2.5
    private let futureWindow: Double = 4.5
    private let cTicks: [(midi: Double, label: String)] = [
        (24, "C1"), (36, "C2"), (48, "C3"), (60, "C4"), (72, "C5"), (84, "C6")
    ]

    var body: some View {
        Canvas { context, size in
            let yAxisWidth: CGFloat = 32
            let plotWidth = max(1, size.width - yAxisWidth)
            let totalWindow = pastWindow + futureWindow
            let playheadX = yAxisWidth + plotWidth * CGFloat(pastWindow / totalWindow)
            let startTime = currentTime - pastWindow
            let endTime = currentTime + futureWindow

            // 1. 计算动态音域显示范围（至少跨越 24 半音以保证 Y 轴至少清晰显示 2~3 个 C 音刻度）
            let visibleNotes = notes.filter { $0.endTime >= startTime && $0.startTime <= endTime }
            let centerMidi: Double
            if !visibleNotes.isEmpty {
                let sum = visibleNotes.reduce(0.0) { $0 + $1.midiPitch + keyTransposeSemitones }
                centerMidi = sum / Double(visibleNotes.count)
            } else if let lastVoiced = userFrames.last(where: { $0.isVoiced && $0.midi > 0 }) {
                centerMidi = lastVoiced.midi
            } else {
                centerMidi = 60.0 // C4
            }
            let minMidi = max(20.0, centerMidi - 13.0)
            let maxMidi = min(88.0, centerMidi + 13.0)

            func xForTime(_ t: Double) -> CGFloat {
                yAxisWidth + CGFloat((t - startTime) / totalWindow) * plotWidth
            }
            func yForMidi(_ m: Double) -> CGFloat {
                let norm = (m - minMidi) / (maxMidi - minMidi)
                return size.height * (1.0 - CGFloat(norm))
            }

            // 2. 左侧 Y 轴与 C1~C6 水平引导线
            var yAxisLine = Path()
            yAxisLine.move(to: CGPoint(x: yAxisWidth, y: 0))
            yAxisLine.addLine(to: CGPoint(x: yAxisWidth, y: size.height))
            context.stroke(yAxisLine, with: .color(.white.opacity(0.24)), lineWidth: 1)

            for tick in cTicks where tick.midi >= minMidi && tick.midi <= maxMidi {
                let y = yForMidi(tick.midi)
                let isC4 = (tick.midi == 60)
                var hLine = Path()
                hLine.move(to: CGPoint(x: yAxisWidth, y: y))
                hLine.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(
                    hLine,
                    with: .color(.white.opacity(isC4 ? 0.25 : 0.12)),
                    style: StrokeStyle(lineWidth: isC4 ? 1.0 : 0.7, dash: isC4 ? [] : [4, 4])
                )
                let text = Text(tick.label)
                    .font(.system(size: 10, weight: isC4 ? .bold : .medium, design: .monospaced))
                    .foregroundColor(isC4 ? KTVTheme.neonCyan : Color.white.opacity(0.68))
                context.draw(text, at: CGPoint(x: yAxisWidth * 0.5, y: y), anchor: .center)
            }

            // 裁切右侧绘图区避免音高条盖住 Y 轴文字
            context.clip(to: Path(CGRect(x: yAxisWidth, y: 0, width: plotWidth, height: size.height)))

            // 3. 绘制参考音符条块（KTV 目标音准条）
            for note in visibleNotes {
                let x1 = xForTime(note.startTime)
                let x2 = xForTime(note.endTime)
                let targetM = note.midiPitch + keyTransposeSemitones
                let y = yForMidi(targetM)
                let rect = CGRect(x: x1, y: y - 5.5, width: max(4, x2 - x1), height: 11)
                let rounded = Path(roundedRect: rect, cornerRadius: 5.5)

                let isActive = currentTime >= note.startTime && currentTime <= note.endTime
                context.fill(
                    rounded,
                    with: .color(isActive ? KTVTheme.neonCyan.opacity(0.88) : KTVTheme.neonCyan.opacity(0.38))
                )
                if isActive {
                    context.stroke(rounded, with: .color(.white.opacity(0.9)), lineWidth: 1.2)
                }
            }

            // 4. 绘制用户实时演唱音高曲线（按与目标音准偏差着色）
            let visibleUser = userFrames.filter { $0.time >= startTime && $0.time <= currentTime + 0.05 }
            var prevPoint: CGPoint?
            var prevTime: Double = -10

            for fr in visibleUser {
                guard fr.isVoiced && fr.midi > 0 else {
                    prevPoint = nil
                    continue
                }
                let targetNote = visibleNotes.first { fr.time >= $0.startTime && fr.time <= $0.endTime }
                var displayMidi = fr.midi
                var strokeColor = KTVTheme.neonPink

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
                if let p0 = prevPoint, (fr.time - prevTime) < 0.08 {
                    var seg = Path()
                    seg.move(to: p0)
                    seg.addLine(to: pt)
                    context.stroke(seg, with: .color(strokeColor), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                }
                prevPoint = pt
                prevTime = fr.time
            }

            // 5. 当前实时音高发光游标点
            if let last = visibleUser.last, last.isVoiced && last.midi > 0 {
                let cy = yForMidi(last.midi)
                let glowRect = CGRect(x: playheadX - 8, y: cy - 8, width: 16, height: 16)
                context.fill(Path(ellipseIn: glowRect), with: .color(KTVTheme.neonPink.opacity(0.35)))
                let coreRect = CGRect(x: playheadX - 4, y: cy - 4, width: 8, height: 8)
                context.fill(Path(ellipseIn: coreRect), with: .color(.white))
            }

            // 6. 播放头竖线
            var playhead = Path()
            playhead.move(to: CGPoint(x: playheadX, y: 0))
            playhead.addLine(to: CGPoint(x: playheadX, y: size.height))
            context.stroke(playhead, with: .color(.white.opacity(0.65)), lineWidth: 1.5)
        }
        .background(Color.black.opacity(0.35))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(KTVTheme.cardBorder, lineWidth: 1)
        )
    }
}
