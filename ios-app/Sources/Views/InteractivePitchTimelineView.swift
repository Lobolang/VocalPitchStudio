import SwiftUI

/// v1.6 双向自由拖动全音名音高时间轴视图：
/// - 钢琴卷帘黑白键底纹 + 当前所唱 Key 高亮光带 + 横向虚线直指左侧 Y 轴高亮 Key 胶囊（含 # 升降号）
/// - 自动平滑追踪当前所唱 Key（唱高唱低自动平滑跳到对应 Key 位置，手指上下拖也可自由看 C1~C6）
/// - 内置「⛶ 全屏」按钮与双击全屏模式，在练声仪和唱功复盘页均可一键放大全屏细看每一个音！
/// 时间轴视口快照（用于进出全屏时 1:1 无缝保持当前定位时间与音高中心，绝不跳回开头）
struct TimelineViewportSnapshot: Identifiable, Equatable {
    let id = UUID()
    var endTime: Double
    var centerMidi: Double
    var smoothedAutoMidi: Double
    var isFollowingLive: Bool
    var isAutoPitchCenter: Bool
}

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
    let isFullscreenInstance: Bool
    let initialViewport: TimelineViewportSnapshot?
    let onViewportChanged: ((TimelineViewportSnapshot) -> Void)?
    let onScrubStart: (() -> Void)?
    let onScrubChange: ((Double) -> Void)?
    let onScrubEnd: ((Double) -> Void)?
    let onTapSeek: ((Double) -> Void)?

    @State private var viewportEndTime: Double
    @State private var viewportCenterMidi: Double
    @State private var smoothedAutoMidi: Double
    @State private var isFollowingLive: Bool
    @State private var isAutoPitchCenter: Bool
    @State private var dragStartEndTime: Double?
    @State private var dragStartCenterMidi: Double?
    @State private var isScrubbingPlayhead: Bool = false
    @State private var lastScrubTime: Double?
    @State private var fullscreenSeedViewport: TimelineViewportSnapshot?

    private let visibleWindowSec: Double = 10.0
    private let minAllowedMidi: Double = 24.0   // C1
    private let maxAllowedMidi: Double = 88.0   // E6
    private let naturalPitchClasses: Set<Int> = [0, 2, 4, 5, 7, 9, 11]
    private let mineGold = Color(red: 0.99, green: 0.65, blue: 0.16) // 高亮金橙色

    init(
        frames: [PitchFrame],
        referenceFrames: [PitchFrame] = [],
        referenceNotes: [NoteBlock] = [],
        isLive: Bool,
        octaveShiftSemitones: Int = 0,
        focusTime: Double? = nil,
        playbackTime: Double? = nil,
        showOriginal: Bool = true,
        showMine: Bool = true,
        isFullscreenInstance: Bool = false,
        initialViewport: TimelineViewportSnapshot? = nil,
        onViewportChanged: ((TimelineViewportSnapshot) -> Void)? = nil,
        onScrubStart: (() -> Void)? = nil,
        onScrubChange: ((Double) -> Void)? = nil,
        onScrubEnd: ((Double) -> Void)? = nil,
        onTapSeek: ((Double) -> Void)? = nil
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
        self.isFullscreenInstance = isFullscreenInstance
        self.initialViewport = initialViewport
        self.onViewportChanged = onViewportChanged
        self.onScrubStart = onScrubStart
        self.onScrubChange = onScrubChange
        self.onScrubEnd = onScrubEnd
        self.onTapSeek = onTapSeek

        let maxFrameT = frames.last?.time ?? 0
        let maxRefFrameT = referenceFrames.last?.time ?? 0
        let maxNoteT = referenceNotes.map(\.endTime).max() ?? 0
        let totalDur = max(maxFrameT, max(maxRefFrameT, maxNoteT))
        let maxEnd = max(10.0, totalDur + 0.5)

        if let seed = initialViewport {
            _viewportEndTime = State(initialValue: max(10.0, min(maxEnd, seed.endTime)))
            _viewportCenterMidi = State(initialValue: seed.centerMidi)
            _smoothedAutoMidi = State(initialValue: seed.smoothedAutoMidi)
            _isFollowingLive = State(initialValue: seed.isFollowingLive)
            _isAutoPitchCenter = State(initialValue: seed.isAutoPitchCenter)
        } else if let anchorT = playbackTime ?? focusTime {
            let seededEnd = max(10.0, min(maxEnd, anchorT + 10.0 * 0.72))
            _viewportEndTime = State(initialValue: seededEnd)
            _viewportCenterMidi = State(initialValue: 60.0)
            _smoothedAutoMidi = State(initialValue: 60.0)
            _isFollowingLive = State(initialValue: isLive)
            _isAutoPitchCenter = State(initialValue: true)
        } else {
            _viewportEndTime = State(initialValue: isLive ? maxEnd : 10.0)
            _viewportCenterMidi = State(initialValue: 60.0)
            _smoothedAutoMidi = State(initialValue: 60.0)
            _isFollowingLive = State(initialValue: isLive)
            _isAutoPitchCenter = State(initialValue: true)
        }
    }

    private func currentViewportSnapshot() -> TimelineViewportSnapshot {
        let halfSpan = visibleSemitones * 0.5
        let loClamp = minAllowedMidi + halfSpan
        let hiClamp = maxAllowedMidi - halfSpan
        let curCenter = isAutoPitchCenter
            ? max(loClamp, min(hiClamp, smoothedAutoMidi))
            : max(loClamp, min(hiClamp, viewportCenterMidi))
        return TimelineViewportSnapshot(
            endTime: effectiveEndTime,
            centerMidi: curCenter,
            smoothedAutoMidi: smoothedAutoMidi,
            isFollowingLive: isFollowingLive,
            isAutoPitchCenter: isAutoPitchCenter
        )
    }

    private func openFullscreenPreservingViewport() {
        fullscreenSeedViewport = currentViewportSnapshot()
    }

    private func fullscreenHeaderTarget() -> (frame: PitchFrame, isRefOnly: Bool)? {
        if !isLive, let pt = playbackTime {
            if showMine, let u = nearestVoicedFrame(in: frames, around: pt) {
                return (u, false)
            }
            if showOriginal, let r = nearestVoicedFrame(in: referenceFrames, around: pt) {
                return (r, true)
            }
        }
        if let last = frames.last(where: { $0.isVoiced && $0.midi > 0 }) {
            return (last, false)
        }
        return nil
    }

    private func notifyViewportIfNeeded() {
        guard isFullscreenInstance, let cb = onViewportChanged else { return }
        cb(currentViewportSnapshot())
    }

    private var visibleSemitones: Double {
        isFullscreenInstance ? 24.0 : 18.0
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

    /// 计算当前需要自动跟随的目标 Key 中心
    private func computeTargetAutoMidi(startT: Double, endT: Double) -> Double {
        let halfSpan = visibleSemitones * 0.5
        let loClamp = minAllowedMidi + halfSpan
        let hiClamp = maxAllowedMidi - halfSpan

        if let pt = playbackTime {
            if showMine, let u = nearestVoicedFrame(in: frames, around: pt) {
                return max(loClamp, min(hiClamp, u.midi - Double(octaveShiftSemitones)))
            }
            if showOriginal, let r = nearestVoicedFrame(in: referenceFrames, around: pt) {
                return max(loClamp, min(hiClamp, r.midi))
            }
        }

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
            return max(loClamp, min(hiClamp, smoothedAutoMidi))
        }
        sampleMidis.sort()
        return max(loClamp, min(hiClamp, sampleMidis[sampleMidis.count / 2]))
    }

    var body: some View {
        let endT = effectiveEndTime
        let startT = max(0.0, endT - visibleWindowSec)
        let halfSpan = visibleSemitones * 0.5
        let loClamp = minAllowedMidi + halfSpan
        let hiClamp = maxAllowedMidi - halfSpan
        let centerMidi = isAutoPitchCenter
            ? max(loClamp, min(hiClamp, smoothedAutoMidi))
            : max(loClamp, min(hiClamp, viewportCenterMidi))
        let minMidi = centerMidi - halfSpan
        let maxMidi = centerMidi + halfSpan

        ZStack(alignment: .topTrailing) {
            GeometryReader { geo in
                let yAxisWidth: CGFloat = 44
                let xAxisHeight: CGFloat = 22
                let topPad: CGFloat = 12
                let plotWidth = max(1, geo.size.width - yAxisWidth - 10)
                let plotHeight = max(1, geo.size.height - xAxisHeight - topPad)

                Canvas { context, _ in
                    var ctx = context
                    drawTimelineCanvas(
                        in: &ctx,
                        yAxisWidth: yAxisWidth,
                        topPad: topPad,
                        plotWidth: plotWidth,
                        plotHeight: plotHeight,
                        startT: startT,
                        endT: endT,
                        minMidi: minMidi,
                        maxMidi: maxMidi
                    )
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if !isFullscreenInstance {
                        openFullscreenPreservingViewport()
                    }
                }
                .onTapGesture(count: 1) { location in
                    handleSingleTap(location: location, yAxisWidth: yAxisWidth, plotWidth: plotWidth, startT: startT)
                }
                .gesture(
                    makeTimelineDragGesture(
                        yAxisWidth: yAxisWidth,
                        plotWidth: plotWidth,
                        plotHeight: plotHeight,
                        startT: startT,
                        centerMidi: centerMidi,
                        loClamp: loClamp,
                        hiClamp: hiClamp
                    )
                )
            }

            // 顶部右侧交互工具条：仅保留归位按钮(偏离时) + 极简全屏按钮（移除拖音高/拖时间提示字）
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
                        notifyViewportIfNeeded()
                    } label: {
                        Label(isLive ? "回到实时" : "自动追音", systemImage: "scope")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(KTVTheme.neonCyan.opacity(0.88), in: Capsule())
                            .foregroundStyle(.black)
                    }
                }

                if !isFullscreenInstance {
                    Button {
                        openFullscreenPreservingViewport()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                            Text("全屏")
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
        .clipShape(RoundedRectangle(cornerRadius: isFullscreenInstance ? 0 : 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: isFullscreenInstance ? 0 : 14, style: .continuous)
                .stroke(isFullscreenInstance ? Color.clear : KTVTheme.cardBorder, lineWidth: 1)
        )
        .onAppear {
            if let seed = initialViewport {
                let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                viewportEndTime = max(visibleWindowSec, min(maxEnd, seed.endTime))
                viewportCenterMidi = seed.centerMidi
                smoothedAutoMidi = seed.smoothedAutoMidi
                isFollowingLive = seed.isFollowingLive
                isAutoPitchCenter = seed.isAutoPitchCenter
            } else {
                if let pt = playbackTime ?? focusTime {
                    let curStart = max(0.0, effectiveEndTime - visibleWindowSec)
                    if pt < curStart + 0.6 || pt > effectiveEndTime - 1.2 {
                        let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                        viewportEndTime = max(visibleWindowSec, min(maxEnd, pt + visibleWindowSec * 0.72))
                    }
                }
                let effEnd = effectiveEndTime
                smoothedAutoMidi = computeTargetAutoMidi(startT: max(0.0, effEnd - visibleWindowSec), endT: effEnd)
            }
        }
        .onDisappear {
            notifyViewportIfNeeded()
        }
        .onChange(of: frames.count) { _, _ in
            guard isAutoPitchCenter else { return }
            let target = computeTargetAutoMidi(startT: startT, endT: endT)
            if abs(target - smoothedAutoMidi) > 0.3 {
                smoothedAutoMidi += (target - smoothedAutoMidi) * 0.22
            }
        }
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
            let newEnd = viewportEndTime
            let newStart = max(0.0, newEnd - visibleWindowSec)
            smoothedAutoMidi = computeTargetAutoMidi(startT: newStart, endT: newEnd)
        }
        .onChange(of: playbackTime) { _, pt in
            guard let t = pt, dragStartEndTime == nil, !isScrubbingPlayhead else { return }
            let curStart = max(0.0, effectiveEndTime - visibleWindowSec)
            if t < curStart + 0.6 || t > effectiveEndTime - 1.2 {
                let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                viewportEndTime = max(visibleWindowSec, min(maxEnd, t + visibleWindowSec * 0.72))
            }
            if isAutoPitchCenter {
                let effEnd = effectiveEndTime
                let target = computeTargetAutoMidi(startT: max(0.0, effEnd - visibleWindowSec), endT: effEnd)
                if abs(target - smoothedAutoMidi) > 0.3 {
                    smoothedAutoMidi += (target - smoothedAutoMidi) * 0.22
                }
            }
            notifyViewportIfNeeded()
        }
        .fullScreenCover(item: $fullscreenSeedViewport) { seed in
            ZStack {
                KTVTheme.backgroundGradient.ignoresSafeArea()
                VStack(spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("全屏音高时间轴 · 自动追踪当前 Key")
                                .font(.headline)
                                .foregroundStyle(.white)
                            if let header = fullscreenHeaderTarget() {
                                let m = header.isRefOnly ? header.frame.midi : (header.frame.midi - Double(octaveShiftSemitones))
                                Text("当前音高：\(PitchMath.midiToNoteName(m)) · \(String(format: "%.1f Hz", header.frame.frequency)) · \(String(format: "%+.0f¢", PitchMath.centsFromNearestSemitone(m)))")
                                    .font(.caption.monospacedDigit().bold())
                                    .foregroundStyle(mineGold)
                            } else {
                                Text("自动追踪当前 Key")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button {
                            fullscreenSeedViewport = nil
                        } label: {
                            Label("退出全屏", systemImage: "xmark.circle.fill")
                                .font(.subheadline.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color.white.opacity(0.14), in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)

                    InteractivePitchTimelineView(
                        frames: frames,
                        referenceFrames: referenceFrames,
                        referenceNotes: referenceNotes,
                        isLive: isLive,
                        octaveShiftSemitones: octaveShiftSemitones,
                        focusTime: focusTime,
                        playbackTime: playbackTime,
                        showOriginal: showOriginal,
                        showMine: showMine,
                        isFullscreenInstance: true,
                        initialViewport: seed,
                        onViewportChanged: { updated in
                            viewportEndTime = updated.endTime
                            viewportCenterMidi = updated.centerMidi
                            smoothedAutoMidi = updated.smoothedAutoMidi
                            isFollowingLive = updated.isFollowingLive
                            isAutoPitchCenter = updated.isAutoPitchCenter
                        },
                        onScrubStart: onScrubStart,
                        onScrubChange: onScrubChange,
                        onScrubEnd: onScrubEnd,
                        onTapSeek: onTapSeek
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    // MARK: - 手势与画布绘制拆分（v1.8 抓住黄色竖线拖选进度且拖动即暂停防卡顿，空白处拖动平移动态视野）
    private func handleSingleTap(location: CGPoint, yAxisWidth: CGFloat, plotWidth: CGFloat, startT: Double) {
        guard !isLive, let tapCb = onTapSeek else { return }
        let clampedX = max(yAxisWidth, min(yAxisWidth + plotWidth, location.x))
        let ratio = Double((clampedX - yAxisWidth) / max(1, plotWidth))
        let tappedTime = max(0.0, min(max(0.1, totalDuration), startT + ratio * visibleWindowSec))
        tapCb(tappedTime)
    }

    private func makeTimelineDragGesture(
        yAxisWidth: CGFloat,
        plotWidth: CGFloat,
        plotHeight: CGFloat,
        startT: Double,
        centerMidi: Double,
        loClamp: Double,
        hiClamp: Double
    ) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .local)
            .onChanged { value in
                // 首次触摸判定：若起点靠近黄色播放头竖线（±32pt）且允许拖动进度，则进入「拖竖线选进度」模式
                if !isScrubbingPlayhead && dragStartEndTime == nil {
                    if !isLive, let scrubChange = onScrubChange, let pt = playbackTime {
                        let playheadX = yAxisWidth + CGFloat((pt - startT) / visibleWindowSec) * plotWidth
                        if abs(value.startLocation.x - playheadX) <= 32 {
                            isScrubbingPlayhead = true
                            onScrubStart?()
                            let clampedX = max(yAxisWidth, min(yAxisWidth + plotWidth, value.location.x))
                            let ratio = Double((clampedX - yAxisWidth) / max(1, plotWidth))
                            let targetT = max(0.0, min(max(0.1, totalDuration), startT + ratio * visibleWindowSec))
                            lastScrubTime = targetT
                            scrubChange(targetT)
                            return
                        }
                    }
                    dragStartEndTime = effectiveEndTime
                    dragStartCenterMidi = centerMidi
                    isFollowingLive = false
                    isAutoPitchCenter = false
                }

                if isScrubbingPlayhead {
                    let curEnd = effectiveEndTime
                    let curStart = max(0.0, curEnd - visibleWindowSec)
                    // 拖到画布左右边缘时自动平滑推屏，方便长歌跨窗拖选
                    let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                    if value.location.x > yAxisWidth + plotWidth - 18 && curEnd < maxEnd {
                        viewportEndTime = min(maxEnd, curEnd + 0.14)
                    } else if value.location.x < yAxisWidth + 18 && curEnd > visibleWindowSec {
                        viewportEndTime = max(visibleWindowSec, curEnd - 0.14)
                    }
                    let effStart = max(0.0, effectiveEndTime - visibleWindowSec)
                    let clampedX = max(yAxisWidth, min(yAxisWidth + plotWidth, value.location.x))
                    let ratio = Double((clampedX - yAxisWidth) / max(1, plotWidth))
                    let targetT = max(0.0, min(max(0.1, totalDuration), effStart + ratio * visibleWindowSec))
                    lastScrubTime = targetT
                    onScrubChange?(targetT)
                    return
                }

                let secPerPx = visibleWindowSec / Double(plotWidth)
                let deltaSec = -Double(value.translation.width) * secPerPx
                let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                let candT = (dragStartEndTime ?? visibleWindowSec) + deltaSec
                viewportEndTime = max(visibleWindowSec, min(maxEnd, candT))

                let midiPerPx = visibleSemitones / Double(plotHeight)
                let deltaMidi = Double(value.translation.height) * midiPerPx
                let candM = (dragStartCenterMidi ?? 60.0) + deltaMidi
                viewportCenterMidi = max(loClamp, min(hiClamp, candM))
            }
            .onEnded { _ in
                if isScrubbingPlayhead {
                    let finalT = lastScrubTime ?? playbackTime ?? 0.0
                    isScrubbingPlayhead = false
                    lastScrubTime = nil
                    onScrubEnd?(finalT)
                    notifyViewportIfNeeded()
                    return
                }
                dragStartEndTime = nil
                dragStartCenterMidi = nil
                let maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                if isLive && abs(viewportEndTime - maxEnd) < 0.4 {
                    isFollowingLive = true
                }
                notifyViewportIfNeeded()
            }
    }

    private func drawTimelineCanvas(
        in context: inout GraphicsContext,
        yAxisWidth: CGFloat,
        topPad: CGFloat,
        plotWidth: CGFloat,
        plotHeight: CGFloat,
        startT: Double,
        endT: Double,
        minMidi: Double,
        maxMidi: Double
    ) {
        func xForTime(_ t: Double) -> CGFloat {
            yAxisWidth + CGFloat((t - startT) / visibleWindowSec) * plotWidth
        }
        func yForMidi(_ m: Double) -> CGFloat {
            let norm = (m - minMidi) / (maxMidi - minMidi)
            return topPad + plotHeight * (1.0 - CGFloat(norm))
        }

        let activeFocusFrame: PitchFrame? = {
            if let pt = playbackTime {
                if showMine, let u = nearestVoicedFrame(in: frames, around: pt) { return u }
                if showOriginal, let r = nearestVoicedFrame(in: referenceFrames, around: pt) { return r }
                return nil
            }
            if isLive, let last = frames.last, last.isVoiced && last.midi > 0 {
                return last
            }
            return nil
        }()
        let activeDisplayMidi: Double? = activeFocusFrame.map { fr in
            let isRef = (playbackTime != nil && (!showMine || nearestVoicedFrame(in: frames, around: playbackTime!) == nil))
            return isRef ? fr.midi : (fr.midi - Double(octaveShiftSemitones))
        }

        let rowHeight = plotHeight / CGFloat(visibleSemitones)
        let firstMidi = Int(floor(minMidi))
        let lastMidi = Int(ceil(maxMidi))

        // 1. 钢琴卷帘黑白键底纹
        for m in firstMidi...lastMidi {
            let pc = ((m % 12) + 12) % 12
            let y = yForMidi(Double(m))
            let laneRect = CGRect(x: yAxisWidth, y: max(topPad, y - rowHeight * 0.5), width: plotWidth, height: rowHeight)
            if !naturalPitchClasses.contains(pc) {
                context.fill(Path(laneRect), with: .color(.black.opacity(0.24)))
            } else if pc == 0 {
                context.fill(Path(laneRect), with: .color(KTVTheme.neonCyan.opacity(0.06)))
            }
        }

        // 2. 当前活跃 Key 高亮光带
        if let am = activeDisplayMidi {
            let laneY = yForMidi(am.rounded())
            let activeLane = CGRect(x: yAxisWidth, y: laneY - rowHeight * 0.52, width: plotWidth, height: rowHeight * 1.04)
            context.fill(Path(activeLane), with: .color(mineGold.opacity(0.15)))
        }

        // 3. 左侧 Y 轴与 C D E F G A B 全音名刻度
        context.fill(
            Path(CGRect(x: 0, y: topPad, width: yAxisWidth, height: plotHeight)),
            with: .color(Color(red: 0.04, green: 0.05, blue: 0.11).opacity(0.88))
        )

        let activeSnappedInt: Int? = activeDisplayMidi.map { Int($0.rounded()) }
        for m in firstMidi...lastMidi {
            let pc = ((m % 12) + 12) % 12
            let isNatural = naturalPitchClasses.contains(pc)
            let isActiveRow = (activeSnappedInt == m)
            guard isNatural || isActiveRow else { continue }
            let y = yForMidi(Double(m))
            guard y >= topPad - 2 && y <= topPad + plotHeight + 2 else { continue }

            let isC = (pc == 0)
            if isNatural {
                var hLine = Path()
                hLine.move(to: CGPoint(x: yAxisWidth, y: y))
                hLine.addLine(to: CGPoint(x: yAxisWidth + plotWidth, y: y))
                context.stroke(
                    hLine,
                    with: .color(isC ? KTVTheme.neonCyan.opacity(0.35) : .white.opacity(0.10)),
                    style: StrokeStyle(lineWidth: isC ? 1.1 : 0.65, dash: isC ? [] : [3, 4])
                )
            }

            if !isActiveRow {
                let label = Text(PitchMath.midiToNoteName(Double(m)))
                    .font(.system(size: isC ? 10.5 : 9.5, weight: isC ? .bold : .medium, design: .monospaced))
                    .foregroundColor(isC ? KTVTheme.neonCyan : Color.white.opacity(0.72))
                context.draw(label, at: CGPoint(x: yAxisWidth * 0.5, y: y), anchor: .center)
            }
        }

        // 4. 在 Y 轴上直接用高亮金橙胶囊标出当前对应的精确 Key（含 # 升降号）
        if let am = activeDisplayMidi {
            let cy = max(topPad + 10, min(topPad + plotHeight - 10, yForMidi(am)))
            let pillRect = CGRect(x: 3, y: cy - 9, width: yAxisWidth - 6, height: 18)
            context.fill(Path(roundedRect: pillRect, cornerRadius: 5), with: .color(mineGold))
            let keyTxt = Text(PitchMath.midiToNoteName(am))
                .font(.system(size: 10, weight: .black, design: .monospaced))
                .foregroundColor(.black)
            context.draw(keyTxt, at: CGPoint(x: yAxisWidth * 0.5, y: cy), anchor: .center)
        }

        // 5. X 轴时间刻度（每 2 秒）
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

        var axes = Path()
        axes.move(to: CGPoint(x: yAxisWidth, y: topPad))
        axes.addLine(to: CGPoint(x: yAxisWidth, y: topPad + plotHeight))
        axes.addLine(to: CGPoint(x: yAxisWidth + plotWidth, y: topPad + plotHeight))
        context.stroke(axes, with: .color(.white.opacity(0.28)), lineWidth: 1)

        let totalSpan = maxAllowedMidi - minAllowedMidi
        let barH = max(24, plotHeight * CGFloat(visibleSemitones / totalSpan))
        let progressFromTop = CGFloat((maxAllowedMidi - maxMidi) / max(1, totalSpan - visibleSemitones))
        let barY = topPad + progressFromTop * (plotHeight - barH)
        context.fill(
            Path(roundedRect: CGRect(x: yAxisWidth + plotWidth + 3, y: barY, width: 3, height: barH), cornerRadius: 1.5),
            with: .color(KTVTheme.neonCyan.opacity(0.45))
        )

        let clipRect = CGRect(x: yAxisWidth, y: topPad, width: plotWidth, height: plotHeight)
        context.clip(to: Path(clipRect))

        // 6. 原唱轨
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
                let refSegs = cleanSmoothSegments(source: referenceFrames, startT: startT, endT: endT, shiftSemitones: 0)
                drawSegments(
                    in: &context,
                    segments: refSegs,
                    haloColor: KTVTheme.neonCyan.opacity(0.26),
                    haloWidth: 10.0,
                    strokeColor: KTVTheme.neonCyan,
                    lineWidth: 1.9,
                    dash: [5, 3],
                    xForTime: xForTime,
                    yForMidi: yForMidi
                )
            }
        }

        // 7. 我的音高轨
        if showMine && !frames.isEmpty {
            let mySegs = cleanSmoothSegments(source: frames, startT: startT, endT: endT, shiftSemitones: Double(octaveShiftSemitones))
            drawSegments(
                in: &context,
                segments: mySegs,
                haloColor: Color(red: 0.05, green: 0.06, blue: 0.13).opacity(0.85),
                haloWidth: 3.8,
                strokeColor: mineGold,
                lineWidth: 2.2,
                dash: [],
                xForTime: xForTime,
                yForMidi: yForMidi
            )

            if isLive, let last = frames.last, last.isVoiced && last.midi > 0,
               last.time >= startT && last.time <= endT {
                let dispM = last.midi - Double(octaveShiftSemitones)
                let lx = xForTime(last.time)
                let ly = yForMidi(dispM)

                var guide = Path()
                guide.move(to: CGPoint(x: yAxisWidth, y: ly))
                guide.addLine(to: CGPoint(x: lx, y: ly))
                context.stroke(guide, with: .color(mineGold.opacity(0.75)), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))

                context.fill(Path(ellipseIn: CGRect(x: lx - 8, y: ly - 8, width: 16, height: 16)), with: .color(mineGold.opacity(0.38)))
                context.fill(Path(ellipseIn: CGRect(x: lx - 4, y: ly - 4, width: 8, height: 8)), with: .color(.white))

                let cents = PitchMath.centsFromNearestSemitone(dispM)
                let tag = "\(PitchMath.midiToNoteName(dispM)) \(String(format: "%+.0f¢", cents))"
                let bx = (lx + 42 < yAxisWidth + plotWidth) ? (lx + 36) : (lx - 36)
                let by = max(topPad + 12, min(topPad + plotHeight - 12, ly - 15))
                drawPillBadge(in: &context, text: tag, center: CGPoint(x: bx, y: by), fill: Color.black.opacity(0.84), border: mineGold, textColor: mineGold, width: 64)
            }
        }

        // 8. 同步播放头竖线 + 顶部可拖动圆点手柄 + 双音名悬浮标牌
        if let pt = playbackTime, pt >= startT && pt <= endT {
            let px = xForTime(pt)
            var pLine = Path()
            pLine.move(to: CGPoint(x: px, y: topPad))
            pLine.addLine(to: CGPoint(x: px, y: topPad + plotHeight))
            context.stroke(pLine, with: .color(KTVTheme.neonAmber), lineWidth: isScrubbingPlayhead ? 2.8 : 2.0)

            // 顶部醒目可拖动圆形抓手（练声仪/复盘均可直接抓住此竖线丝滑选进度）
            if !isLive && onScrubChange != nil {
                let hr: CGFloat = isScrubbingPlayhead ? 7.5 : 6.0
                let handleRect = CGRect(x: px - hr, y: topPad + 1, width: hr * 2, height: hr * 2)
                context.fill(Path(ellipseIn: handleRect), with: .color(KTVTheme.neonAmber))
                context.stroke(Path(ellipseIn: handleRect), with: .color(.white), lineWidth: 1.8)
                let footRect = CGRect(x: px - 3.5, y: topPad + plotHeight - 7, width: 7, height: 7)
                context.fill(Path(ellipseIn: footRect), with: .color(KTVTheme.neonAmber))
                if isScrubbingPlayhead {
                    let secInt = max(0, Int(pt))
                    let tenths = Int((pt - floor(pt)) * 10)
                    let tStr = String(format: "%d:%02d.%d", secInt / 60, secInt % 60, tenths)
                    let tx = max(yAxisWidth + 28, min(yAxisWidth + plotWidth - 28, px))
                    drawPillBadge(
                        in: &context,
                        text: tStr,
                        center: CGPoint(x: tx, y: topPad + 24),
                        fill: Color.black.opacity(0.88),
                        border: KTVTheme.neonAmber,
                        textColor: KTVTheme.neonAmber,
                        width: 52
                    )
                }
            }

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
                var guide = Path()
                guide.move(to: CGPoint(x: yAxisWidth, y: uy))
                guide.addLine(to: CGPoint(x: px, y: uy))
                context.stroke(guide, with: .color(mineGold.opacity(0.65)), style: StrokeStyle(lineWidth: 1.1, dash: [4, 3]))

                context.fill(Path(ellipseIn: CGRect(x: px - 4.5, y: uy - 4.5, width: 9, height: 9)), with: .color(mineGold))
                context.stroke(Path(ellipseIn: CGRect(x: px - 4.5, y: uy - 4.5, width: 9, height: 9)), with: .color(.white), lineWidth: 1.2)
                usrLabelY = max(topPad + 12, min(topPad + plotHeight - 12, uy + 13))
            }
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

    // MARK: - 视觉去毛刺平滑滤波（保护短快音与花腔，剔除极端跳变毛刺）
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
                continue
            }
            let m = fr.midi - shiftSemitones
            if let last = cur.last {
                if (fr.time - last.time) > 0.16 || abs(m - last.midi) > 3.8 {
                    if cur.count >= 2 { rawSegments.append(cur) }
                    cur.removeAll(keepingCapacity: true)
                }
            }
            cur.append((fr.time, m))
        }
        if cur.count >= 2 { rawSegments.append(cur) }

        return rawSegments.map { seg in
            let n = seg.count
            guard n >= 3 else { return seg }
            var med = [Double](repeating: 0, count: n)
            for i in 0..<n {
                let lo = max(0, i - 1)
                let hi = min(n - 1, i + 1)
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

    private func drawPillBadge(
        in context: inout GraphicsContext,
        text: String,
        center: CGPoint,
        fill: Color,
        border: Color? = nil,
        textColor: Color = .white,
        width: CGFloat = 48
    ) {
        let rect = CGRect(x: center.x - width * 0.5, y: center.y - 8.5, width: width, height: 17)
        context.fill(Path(roundedRect: rect, cornerRadius: 5), with: .color(fill))
        if let border {
            context.stroke(Path(roundedRect: rect, cornerRadius: 5), with: .color(border), lineWidth: 1)
        }
        let txt = Text(text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundColor(textColor)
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
