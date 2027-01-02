package com.vocalpitchstudio.app.ui

import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vocalpitchstudio.app.model.NoteBlock
import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.PitchMath
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.round
import kotlin.math.roundToInt

private val NATURAL_PCS = setOf(0, 2, 4, 5, 7, 9, 11) // C D E F G A B
private val MINE_GOLD = Color(0xFFFA9E28)
private val DARK_HALO = Color(0xD90D1022)

/** 时间轴视口快照（用于进出全屏时 1:1 保持当前定位时间与音高中心，绝不跳回开头） */
data class TimelineViewportSnapshot(
    val endTime: Double,
    val centerMidi: Double,
    val smoothedAutoMidi: Double,
    val isFollowingLive: Boolean,
    val isAutoPitchCenter: Boolean
)

/**
 * Android v1.6 双向自由拖动全音名音高时间轴：
 * - 钢琴卷帘黑白键底纹 + 当前活跃 Key 高亮光带 + 横向虚线直指左侧 Y 轴高亮 Key 胶囊（含 # 升降号）
 * - 自动平滑追踪当前所唱 Key（唱高唱低自动平滑跳到对应 Key 位置）
 * - 内置「⛶ 全屏」与双击全屏模式，进出全屏 1:1 保持当前定位位置！
 */
@Composable
fun InteractivePitchTimeline(
    frames: List<PitchFrame>,
    referenceFrames: List<PitchFrame> = emptyList(),
    referenceNotes: List<NoteBlock> = emptyList(),
    isLive: Boolean,
    octaveShiftSemitones: Int = 0,
    focusTime: Double? = null,
    playbackTime: Double? = null,
    showOriginal: Boolean = true,
    showMine: Boolean = true,
    keepScreenOn: Boolean = isLive,
    isFullscreenInstance: Boolean = false,
    initialViewport: TimelineViewportSnapshot? = null,
    onViewportChanged: ((TimelineViewportSnapshot) -> Unit)? = null,
    onScrubStart: (() -> Unit)? = null,
    onScrubChange: ((Double) -> Unit)? = null,
    onScrubEnd: ((Double) -> Unit)? = null,
    onTapSeek: ((Double) -> Unit)? = null,
    modifier: Modifier = Modifier
) {
    val visibleWindowSec = 10.0
    val visibleSemitones = if (isFullscreenInstance) 24.0 else 18.0
    val minAllowedMidi = 24.0 // C1
    val maxAllowedMidi = 88.0 // E6

    val totalDuration = max(
        frames.lastOrNull()?.time ?: 0.0,
        max(
            referenceFrames.lastOrNull()?.time ?: 0.0,
            referenceNotes.maxOfOrNull { it.endTime } ?: 0.0
        )
    )
    val initialMaxEnd = max(visibleWindowSec, totalDuration + 0.5)
    val seededEnd = when {
        initialViewport != null -> initialViewport.endTime.coerceIn(visibleWindowSec, initialMaxEnd)
        playbackTime != null -> (playbackTime + visibleWindowSec * 0.72).coerceIn(visibleWindowSec, initialMaxEnd)
        focusTime != null -> (focusTime + visibleWindowSec * 0.72).coerceIn(visibleWindowSec, initialMaxEnd)
        isLive -> initialMaxEnd
        else -> visibleWindowSec
    }

    var viewportEndTime by remember { mutableDoubleStateOf(seededEnd) }
    var viewportCenterMidi by remember { mutableDoubleStateOf(initialViewport?.centerMidi ?: 60.0) }
    var smoothedAutoMidi by remember { mutableDoubleStateOf(initialViewport?.smoothedAutoMidi ?: 60.0) }
    var isFollowingLive by remember { mutableStateOf(initialViewport?.isFollowingLive ?: isLive) }
    var isAutoPitchCenter by remember { mutableStateOf(initialViewport?.isAutoPitchCenter ?: true) }
    var prevIsLive by remember { mutableStateOf(isLive) }
    var prevFocusTime by remember { mutableStateOf(focusTime) }
    var prevPlaybackTime by remember { mutableStateOf(playbackTime) }
    var prevFramesSize by remember { mutableStateOf(frames.size) }
    var hasInitializedAutoMidi by remember { mutableStateOf(initialViewport != null) }
    var isDragging by remember { mutableStateOf(false) }
    var isScrubbingPlayhead by remember { mutableStateOf(false) }
    var lastScrubTime by remember { mutableStateOf<Double?>(null) }
    var fullscreenSeedViewport by remember { mutableStateOf<TimelineViewportSnapshot?>(null) }

    val halfSpan = visibleSemitones * 0.5
    val loClamp = minAllowedMidi + halfSpan
    val hiClamp = maxAllowedMidi - halfSpan

    fun computeTargetAuto(startT: Double, endT: Double): Double {
        if (playbackTime != null) {
            if (showMine) {
                nearestVoiced(frames, playbackTime)?.let { return (it.midi - octaveShiftSemitones).coerceIn(loClamp, hiClamp) }
            }
            if (showOriginal) {
                nearestVoiced(referenceFrames, playbackTime)?.let { return it.midi.coerceIn(loClamp, hiClamp) }
            }
        }
        if (isLive) {
            val last = frames.lastOrNull { it.isVoiced && it.midi > 0 }
            if (last != null) return (last.midi - octaveShiftSemitones).coerceIn(loClamp, hiClamp)
        }
        val samples = ArrayList<Double>()
        if (showOriginal && referenceFrames.isNotEmpty()) {
            val s = lowerBound(referenceFrames, startT)
            val e = upperBound(referenceFrames, endT)
            val step = max(1, (e - s) / 40)
            var i = s
            while (i < e) {
                val fr = referenceFrames[i]
                if (fr.isVoiced && fr.midi > 0) samples.add(fr.midi)
                i += step
            }
        }
        if (showMine && frames.isNotEmpty()) {
            val s = lowerBound(frames, startT)
            val e = upperBound(frames, endT)
            val step = max(1, (e - s) / 40)
            var i = s
            while (i < e) {
                val fr = frames[i]
                if (fr.isVoiced && fr.midi > 0) samples.add(fr.midi - octaveShiftSemitones)
                i += step
            }
        }
        if (samples.isEmpty()) return smoothedAutoMidi.coerceIn(loClamp, hiClamp)
        samples.sort()
        return samples[samples.size / 2].coerceIn(loClamp, hiClamp)
    }

    val effectiveEnd = if (isLive && isFollowingLive) {
        max(visibleWindowSec, totalDuration + 0.5)
    } else {
        viewportEndTime.coerceIn(visibleWindowSec, max(visibleWindowSec, totalDuration + 0.5))
    }
    val startT = max(0.0, effectiveEnd - visibleWindowSec)

    fun currentSnapshot(): TimelineViewportSnapshot {
        val maxEnd = max(visibleWindowSec, totalDuration + 0.5)
        val curEnd = if (isLive && isFollowingLive) maxEnd else viewportEndTime.coerceIn(visibleWindowSec, maxEnd)
        val curCenter = if (isAutoPitchCenter) smoothedAutoMidi.coerceIn(loClamp, hiClamp) else viewportCenterMidi.coerceIn(loClamp, hiClamp)
        return TimelineViewportSnapshot(
            endTime = curEnd,
            centerMidi = curCenter,
            smoothedAutoMidi = smoothedAutoMidi,
            isFollowingLive = isFollowingLive,
            isAutoPitchCenter = isAutoPitchCenter
        )
    }

    fun openFullscreenPreservingViewport() {
        fullscreenSeedViewport = currentSnapshot()
    }

    val latestSnapshot by rememberUpdatedState(currentSnapshot())
    val latestOnViewportChanged by rememberUpdatedState(onViewportChanged)
    DisposableEffect(isFullscreenInstance) {
        onDispose {
            if (isFullscreenInstance) {
                latestOnViewportChanged?.invoke(latestSnapshot)
            }
        }
    }

    LaunchedEffect(isLive) {
        if (isLive != prevIsLive) {
            prevIsLive = isLive
            if (isLive) {
                isFollowingLive = true
                isAutoPitchCenter = true
            } else {
                viewportEndTime = max(visibleWindowSec, totalDuration + 0.5)
                isFollowingLive = false
            }
        }
    }

    LaunchedEffect(focusTime) {
        val target = focusTime ?: return@LaunchedEffect
        // 首次打开全屏并已传入父视口快照时，绝不覆盖用户刚才拖动/定位到的视野！
        if (initialViewport != null && target == prevFocusTime) return@LaunchedEffect
        prevFocusTime = target
        isFollowingLive = false
        isAutoPitchCenter = true
        val maxEnd = max(visibleWindowSec, totalDuration + 0.5)
        val newEnd = (target + visibleWindowSec * 0.72).coerceIn(visibleWindowSec, maxEnd)
        viewportEndTime = newEnd
        smoothedAutoMidi = computeTargetAuto(max(0.0, newEnd - visibleWindowSec), newEnd)
    }

    LaunchedEffect(playbackTime, frames.size) {
        val ptChanged = (playbackTime != prevPlaybackTime)
        val framesChanged = (frames.size != prevFramesSize)
        prevPlaybackTime = playbackTime
        prevFramesSize = frames.size

        if (!hasInitializedAutoMidi) {
            hasInitializedAutoMidi = true
            val effInit = if (isLive && isFollowingLive) max(visibleWindowSec, totalDuration + 0.5) else viewportEndTime
            smoothedAutoMidi = computeTargetAuto(max(0.0, effInit - visibleWindowSec), effInit)
        }

        val pt = playbackTime
        if (pt != null && ptChanged && !isDragging && !isScrubbingPlayhead) {
            val endNow = if (isLive && isFollowingLive) max(visibleWindowSec, totalDuration + 0.5) else viewportEndTime
            val startNow = max(0.0, endNow - visibleWindowSec)
            if (pt < startNow + 0.6 || pt > endNow - 1.2) {
                val maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                viewportEndTime = (pt + visibleWindowSec * 0.72).coerceIn(visibleWindowSec, maxEnd)
            }
        }
        if (isAutoPitchCenter && (ptChanged || framesChanged)) {
            val effNow = if (isLive && isFollowingLive) max(visibleWindowSec, totalDuration + 0.5) else viewportEndTime
            val target = computeTargetAuto(max(0.0, effNow - visibleWindowSec), effNow)
            if (abs(target - smoothedAutoMidi) > 0.3) {
                smoothedAutoMidi += (target - smoothedAutoMidi) * 0.24
            }
        }
        if (isFullscreenInstance && (ptChanged || framesChanged)) {
            onViewportChanged?.invoke(currentSnapshot())
        }
    }

    val centerMidi = if (isAutoPitchCenter) {
        smoothedAutoMidi.coerceIn(loClamp, hiClamp)
    } else {
        viewportCenterMidi.coerceIn(loClamp, hiClamp)
    }
    val minMidi = centerMidi - halfSpan
    val maxMidi = centerMidi + halfSpan

    val labelPaint = remember {
        Paint().apply {
            isAntiAlias = true
            textAlign = Paint.Align.CENTER
            typeface = Typeface.MONOSPACE
        }
    }
    val pillPaint = remember { Paint().apply { isAntiAlias = true } }
    val pillStrokePaint = remember {
        Paint().apply {
            isAntiAlias = true
            style = Paint.Style.STROKE
        }
    }
    val pillTextPaint = remember {
        Paint().apply {
            isAntiAlias = true
            color = android.graphics.Color.WHITE
            textAlign = Paint.Align.CENTER
            typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
        }
    }

    val shape = RoundedCornerShape(if (isFullscreenInstance) 0.dp else 14.dp)

    val latestStartT by rememberUpdatedState(startT)
    val latestTotalDuration by rememberUpdatedState(totalDuration)
    val latestPlaybackTime by rememberUpdatedState(playbackTime)
    val latestCenterMidi by rememberUpdatedState(centerMidi)
    val latestOnTapSeek by rememberUpdatedState(onTapSeek)
    val latestOnScrubStart by rememberUpdatedState(onScrubStart)
    val latestOnScrubChange by rememberUpdatedState(onScrubChange)
    val latestOnScrubEnd by rememberUpdatedState(onScrubEnd)

    Box(
        modifier = modifier
            .clip(shape)
            .background(Color.Black.copy(alpha = 0.46f))
            .border(if (isFullscreenInstance) 0.dp else 1.dp, if (isFullscreenInstance) Color.Transparent else KTVColors.CardBorder, shape)
    ) {
        Canvas(
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(isFullscreenInstance, isLive) {
                    detectTapGestures(
                        onTap = { offset ->
                            val tapCb = latestOnTapSeek
                            if (!isLive && tapCb != null) {
                                val yAxisW = 44.dp.toPx()
                                val plotW = max(1f, size.width - yAxisW - 10.dp.toPx())
                                val ratio = ((offset.x - yAxisW) / plotW).coerceIn(0f, 1f)
                                val tappedT = (latestStartT + ratio * visibleWindowSec).coerceIn(0.0, max(0.1, latestTotalDuration))
                                tapCb(tappedT)
                            }
                        },
                        onDoubleTap = {
                            if (!isFullscreenInstance) openFullscreenPreservingViewport()
                        }
                    )
                }
                .pointerInput(isLive, isFullscreenInstance) {
                    var scrubbingLine = false
                    var fingerX = 0f
                    detectDragGestures(
                        onDragStart = { startOffset ->
                            val yAxisW = 44.dp.toPx()
                            val plotW = max(1f, size.width - yAxisW - 10.dp.toPx())
                            val curEnd = if (isLive && isFollowingLive) max(visibleWindowSec, latestTotalDuration + 0.5) else viewportEndTime
                            val curStart = max(0.0, curEnd - visibleWindowSec)
                            val pt = latestPlaybackTime
                            val playheadX = if (pt != null) yAxisW + ((pt - curStart) / visibleWindowSec).toFloat() * plotW else -9999f
                            val scrubChangeCb = latestOnScrubChange

                            if (!isLive && scrubChangeCb != null && pt != null && abs(startOffset.x - playheadX) <= 32.dp.toPx()) {
                                scrubbingLine = true
                                fingerX = startOffset.x
                                isScrubbingPlayhead = true
                                latestOnScrubStart?.invoke()
                                val ratio = ((fingerX - yAxisW) / plotW).coerceIn(0f, 1f)
                                val targetT = (curStart + ratio * visibleWindowSec).coerceIn(0.0, max(0.1, latestTotalDuration))
                                lastScrubTime = targetT
                                scrubChangeCb(targetT)
                            } else {
                                scrubbingLine = false
                                isDragging = true
                                isFollowingLive = false
                                isAutoPitchCenter = false
                                viewportEndTime = curEnd
                                viewportCenterMidi = latestCenterMidi
                            }
                        },
                        onDragEnd = {
                            if (scrubbingLine) {
                                val finalT = lastScrubTime ?: latestPlaybackTime ?: 0.0
                                scrubbingLine = false
                                isScrubbingPlayhead = false
                                lastScrubTime = null
                                latestOnScrubEnd?.invoke(finalT)
                            } else {
                                isDragging = false
                                val maxEnd = max(visibleWindowSec, latestTotalDuration + 0.5)
                                if (isLive && abs(viewportEndTime - maxEnd) < 0.4) {
                                    isFollowingLive = true
                                }
                            }
                            if (isFullscreenInstance) latestOnViewportChanged?.invoke(latestSnapshot)
                        },
                        onDragCancel = {
                            if (scrubbingLine) {
                                val finalT = lastScrubTime ?: latestPlaybackTime ?: 0.0
                                scrubbingLine = false
                                isScrubbingPlayhead = false
                                lastScrubTime = null
                                latestOnScrubEnd?.invoke(finalT)
                            }
                            isDragging = false
                        },
                        onDrag = { change, dragAmount ->
                            change.consume()
                            val yAxisW = 44.dp.toPx()
                            val plotW = max(1f, size.width - yAxisW - 10.dp.toPx())
                            val plotH = max(1f, size.height - 34.dp.toPx())
                            val maxEnd = max(visibleWindowSec, latestTotalDuration + 0.5)

                            if (scrubbingLine) {
                                fingerX += dragAmount.x
                                // 拖到窗口左右边缘时自动平滑推屏
                                if (fingerX > yAxisW + plotW - 18.dp.toPx() && viewportEndTime < maxEnd) {
                                    viewportEndTime = min(maxEnd, viewportEndTime + 0.14)
                                } else if (fingerX < yAxisW + 18.dp.toPx() && viewportEndTime > visibleWindowSec) {
                                    viewportEndTime = max(visibleWindowSec, viewportEndTime - 0.14)
                                }
                                val curStart = max(0.0, viewportEndTime - visibleWindowSec)
                                val ratio = ((fingerX - yAxisW) / plotW).coerceIn(0f, 1f)
                                val targetT = (curStart + ratio * visibleWindowSec).coerceIn(0.0, max(0.1, latestTotalDuration))
                                lastScrubTime = targetT
                                latestOnScrubChange?.invoke(targetT)
                            } else {
                                val deltaSec = -dragAmount.x * (visibleWindowSec / plotW)
                                viewportEndTime = (viewportEndTime + deltaSec).coerceIn(visibleWindowSec, maxEnd)

                                val deltaMidi = dragAmount.y * (visibleSemitones / plotH)
                                viewportCenterMidi = (viewportCenterMidi + deltaMidi).coerceIn(loClamp, hiClamp)
                            }
                        }
                    )
                }
        ) {
            val yAxisW = 44.dp.toPx()
            val xAxisH = 22.dp.toPx()
            val topPad = 10.dp.toPx()
            val plotW = max(1f, size.width - yAxisW - 10.dp.toPx())
            val plotH = max(1f, size.height - xAxisH - topPad)

            fun xForTime(t: Double): Float = yAxisW + ((t - startT) / visibleWindowSec).toFloat() * plotW
            fun yForMidi(m: Double): Float {
                val norm = ((m - minMidi) / (maxMidi - minMidi)).toFloat()
                return topPad + plotH * (1f - norm)
            }

            // 当前活跃音高点（实时最新点 OR 同步回放点）
            val activeDisplayMidi: Double? = when {
                playbackTime != null -> {
                    val u = if (showMine) nearestVoiced(frames, playbackTime) else null
                    val r = if (showOriginal) nearestVoiced(referenceFrames, playbackTime) else null
                    when {
                        u != null -> u.midi - octaveShiftSemitones
                        r != null -> r.midi
                        else -> null
                    }
                }
                isLive -> frames.lastOrNull()?.takeIf { it.isVoiced && it.midi > 0 }?.let { it.midi - octaveShiftSemitones }
                else -> null
            }

            val rowH = plotH / visibleSemitones.toFloat()
            val firstM = floor(minMidi).toInt()
            val lastM = ceil(maxMidi).toInt()

            // 1. 钢琴卷帘黑白键底纹
            for (m in firstM..lastM) {
                val pc = ((m % 12) + 12) % 12
                val y = yForMidi(m.toDouble())
                val laneTop = max(topPad, y - rowH * 0.5f)
                if (pc !in NATURAL_PCS) {
                    drawRect(Color.Black.copy(alpha = 0.24f), Offset(yAxisW, laneTop), Size(plotW, rowH))
                } else if (pc == 0) {
                    drawRect(KTVColors.NeonCyan.copy(alpha = 0.06f), Offset(yAxisW, laneTop), Size(plotW, rowH))
                }
            }

            // 2. 当前活跃 Key 高亮横带
            if (activeDisplayMidi != null) {
                val laneY = yForMidi(round(activeDisplayMidi))
                drawRect(MINE_GOLD.copy(alpha = 0.15f), Offset(yAxisW, laneY - rowH * 0.52f), Size(plotW, rowH * 1.04f))
            }

            // 3. 左侧 Y 轴与 C D E F G A B 全音名刻度
            drawRect(Color(0xE00A0D1C), Offset(0f, topPad), Size(yAxisW, plotH))

            val activeSnappedInt = activeDisplayMidi?.roundToInt()
            for (m in firstM..lastM) {
                val pc = ((m % 12) + 12) % 12
                val isNat = pc in NATURAL_PCS
                val isActRow = (activeSnappedInt == m)
                if (!isNat && !isActRow) continue
                val y = yForMidi(m.toDouble())
                if (y < topPad - 2f || y > topPad + plotH + 2f) continue
                val isC = (pc == 0)
                if (isNat) {
                    drawLine(
                        color = if (isC) KTVColors.NeonCyan.copy(alpha = 0.35f) else Color.White.copy(alpha = 0.10f),
                        start = Offset(yAxisW, y),
                        end = Offset(yAxisW + plotW, y),
                        strokeWidth = if (isC) 2.2f else 1.2f,
                        pathEffect = if (isC) null else PathEffect.dashPathEffect(floatArrayOf(6f, 8f))
                    )
                }
                if (!isActRow) {
                    labelPaint.textSize = (if (isC) 10.5f else 9.5f) * density
                    labelPaint.color = if (isC) android.graphics.Color.rgb(56, 189, 248) else android.graphics.Color.argb(185, 255, 255, 255)
                    labelPaint.isFakeBoldText = isC
                    drawContext.canvas.nativeCanvas.drawText(
                        PitchMath.midiToNoteName(m.toDouble()),
                        yAxisW * 0.5f,
                        y + 3.5f * density,
                        labelPaint
                    )
                }
            }

            // 4. 左侧 Y 轴高亮当前精确 Key 胶囊（含 # 升降号）
            if (activeDisplayMidi != null) {
                val cy = yForMidi(activeDisplayMidi).coerceIn(topPad + 10f * density, topPad + plotH - 10f * density)
                pillPaint.color = android.graphics.Color.rgb(250, 158, 40)
                drawContext.canvas.nativeCanvas.drawRoundRect(
                    RectF(3f * density, cy - 9f * density, yAxisW - 3f * density, cy + 9f * density),
                    5f * density,
                    5f * density,
                    pillPaint
                )
                labelPaint.textSize = 10f * density
                labelPaint.color = android.graphics.Color.BLACK
                labelPaint.isFakeBoldText = true
                drawContext.canvas.nativeCanvas.drawText(
                    PitchMath.midiToNoteName(activeDisplayMidi),
                    yAxisW * 0.5f,
                    cy + 3.4f * density,
                    labelPaint
                )
            }

            // 5. X 轴时间刻度（每 2 秒）
            val firstTick = (floor(startT / 2.0) * 2).toInt()
            val lastTick = (ceil(effectiveEnd / 2.0) * 2).toInt()
            for (sec in max(0, firstTick)..lastTick step 2) {
                val t = sec.toDouble()
                if (t < startT - 0.01 || t > effectiveEnd + 0.01) continue
                val x = xForTime(t)
                drawLine(
                    color = Color.White.copy(alpha = 0.07f),
                    start = Offset(x, topPad),
                    end = Offset(x, topPad + plotH),
                    strokeWidth = 1.2f,
                    pathEffect = PathEffect.dashPathEffect(floatArrayOf(6f, 8f))
                )
                labelPaint.textSize = 9.5f * density
                labelPaint.color = android.graphics.Color.argb(145, 255, 255, 255)
                labelPaint.isFakeBoldText = false
                drawContext.canvas.nativeCanvas.drawText(
                    formatTimeTick(sec),
                    x,
                    topPad + plotH + 14f * density,
                    labelPaint
                )
            }

            // 坐标轴边框
            drawLine(Color.White.copy(alpha = 0.28f), Offset(yAxisW, topPad), Offset(yAxisW, topPad + plotH), 2f)
            drawLine(Color.White.copy(alpha = 0.28f), Offset(yAxisW, topPad + plotH), Offset(yAxisW + plotW, topPad + plotH), 2f)

            // 右侧纵向滚动指示条 (C1~E6)
            val totalSpan = maxAllowedMidi - minAllowedMidi
            val barH = max(22f * density, plotH * (visibleSemitones / totalSpan).toFloat())
            val progressFromTop = ((maxAllowedMidi - maxMidi) / max(1.0, totalSpan - visibleSemitones)).toFloat()
            val barY = topPad + progressFromTop * (plotH - barH)
            drawRoundRect(
                color = KTVColors.NeonCyan.copy(alpha = 0.45f),
                topLeft = Offset(yAxisW + plotW + 3f * density, barY),
                size = Size(3f * density, barH),
                cornerRadius = CornerRadius(2f * density, 2f * density)
            )

            clipRect(yAxisW, topPad, yAxisW + plotW, topPad + plotH) {
                // 6. 原唱轨（半透明冰蓝光带 + 虚线）
                if (showOriginal) {
                    for (nb in referenceNotes) {
                        if (nb.endTime < startT || nb.startTime > effectiveEnd) continue
                        val x1 = xForTime(nb.startTime)
                        val x2 = xForTime(nb.endTime)
                        val y = yForMidi(nb.midiPitch)
                        drawRoundRect(
                            color = KTVColors.NeonCyan.copy(alpha = 0.18f),
                            topLeft = Offset(x1, y - 5f * density),
                            size = Size(max(4f * density, x2 - x1), 10f * density),
                            cornerRadius = CornerRadius(5f * density, 5f * density)
                        )
                    }
                    if (referenceFrames.isNotEmpty()) {
                        val segs = cleanSmoothSegments(referenceFrames, startT, effectiveEnd, 0.0)
                        drawSmoothSegments(
                            segments = segs,
                            haloColor = KTVColors.NeonCyan.copy(alpha = 0.26f),
                            haloWidth = 10f * density,
                            strokeColor = KTVColors.NeonCyan,
                            strokeWidth = 1.9f * density,
                            dashed = true,
                            xForTime = ::xForTime,
                            yForMidi = ::yForMidi
                        )
                    }
                }

                // 7. 我的音高轨（深色外描边 + 高亮金橙粗实线）
                if (showMine && frames.isNotEmpty()) {
                    val segs = cleanSmoothSegments(frames, startT, effectiveEnd, octaveShiftSemitones.toDouble())
                    drawSmoothSegments(
                        segments = segs,
                        haloColor = DARK_HALO,
                        haloWidth = 3.8f * density,
                        strokeColor = MINE_GOLD,
                        strokeWidth = 2.2f * density,
                        dashed = false,
                        xForTime = ::xForTime,
                        yForMidi = ::yForMidi
                    )

                    if (isLive) {
                        val last = frames.lastOrNull()
                        if (last != null && last.isVoiced && last.midi > 0 && last.time in startT..effectiveEnd) {
                            val dispM = last.midi - octaveShiftSemitones
                            val lx = xForTime(last.time)
                            val ly = yForMidi(dispM)
                            drawLine(
                                color = MINE_GOLD.copy(alpha = 0.75f),
                                start = Offset(yAxisW, ly),
                                end = Offset(lx, ly),
                                strokeWidth = 2f,
                                pathEffect = PathEffect.dashPathEffect(floatArrayOf(8f, 6f))
                            )
                            drawCircle(MINE_GOLD.copy(alpha = 0.38f), 8f * density, Offset(lx, ly))
                            drawCircle(Color.White, 4f * density, Offset(lx, ly))

                            val cents = PitchMath.centsFromNearestSemitone(dispM)
                            val tag = "${PitchMath.midiToNoteName(dispM)} ${String.format("%+.0f¢", cents)}"
                            val bx = if (lx + 42f * density < yAxisW + plotW) lx + 36f * density else lx - 36f * density
                            val by = (ly - 15f * density).coerceIn(topPad + 12f * density, topPad + plotH - 12f * density)
                            val rect = RectF(bx - 32f * density, by - 9f * density, bx + 32f * density, by + 9f * density)
                            pillPaint.color = android.graphics.Color.argb(215, 0, 0, 0)
                            pillStrokePaint.color = android.graphics.Color.rgb(250, 158, 40)
                            pillStrokePaint.strokeWidth = 1.2f * density
                            drawContext.canvas.nativeCanvas.drawRoundRect(rect, 6f * density, 6f * density, pillPaint)
                            drawContext.canvas.nativeCanvas.drawRoundRect(rect, 6f * density, 6f * density, pillStrokePaint)
                            pillTextPaint.textSize = 9.2f * density
                            pillTextPaint.color = android.graphics.Color.rgb(250, 158, 40)
                            drawContext.canvas.nativeCanvas.drawText(tag, bx, by + 3.2f * density, pillTextPaint)
                        }
                    }
                }

                // 8. 同步播放头竖线 + 顶部醒目可拖动圆形抓手 + 防重叠双悬浮音名标牌
                if (playbackTime != null && playbackTime in startT..effectiveEnd) {
                    val px = xForTime(playbackTime)
                    drawLine(KTVColors.NeonAmber, Offset(px, topPad), Offset(px, topPad + plotH), if (isScrubbingPlayhead) 3.2f * density else 2.2f * density)

                    if (!isLive && onScrubChange != null) {
                        val hr = (if (isScrubbingPlayhead) 7.5f else 6.0f) * density
                        drawCircle(Color.White, hr + 1.6f * density, Offset(px, topPad + hr + 1f * density))
                        drawCircle(KTVColors.NeonAmber, hr, Offset(px, topPad + hr + 1f * density))
                        drawCircle(KTVColors.NeonAmber, 3.5f * density, Offset(px, topPad + plotH - 3.5f * density))

                        if (isScrubbingPlayhead) {
                            val sInt = playbackTime.toInt().coerceAtLeast(0)
                            val tenths = ((playbackTime - floor(playbackTime)) * 10.0).toInt().coerceIn(0, 9)
                            val tStr = "${sInt / 60}:${String.format("%02d", sInt % 60)}.$tenths"
                            val tx = px.coerceIn(yAxisW + 28f * density, yAxisW + plotW - 28f * density)
                            pillTextPaint.textSize = 9.5f * density
                            pillTextPaint.color = android.graphics.Color.rgb(251, 191, 36)
                            drawPill(
                                text = tStr,
                                cx = tx,
                                cy = topPad + 24f * density,
                                bgColor = android.graphics.Color.argb(230, 0, 0, 0),
                                density = density,
                                pillPaint = pillPaint,
                                textPaint = pillTextPaint
                            )
                        }
                    }

                    val refFr = if (showOriginal) nearestVoiced(referenceFrames, playbackTime) else null
                    val usrFr = if (showMine) nearestVoiced(frames, playbackTime) else null

                    var refY: Float? = null
                    var usrY: Float? = null

                    if (refFr != null) {
                        val ry = yForMidi(refFr.midi)
                        drawCircle(Color.White, 5f * density, Offset(px, ry))
                        drawCircle(KTVColors.NeonCyan, 3.6f * density, Offset(px, ry))
                        refY = (ry - 13f * density).coerceIn(topPad + 11f * density, topPad + plotH - 11f * density)
                    }
                    if (usrFr != null) {
                        val uy = yForMidi(usrFr.midi - octaveShiftSemitones)
                        drawLine(
                            color = MINE_GOLD.copy(alpha = 0.65f),
                            start = Offset(yAxisW, uy),
                            end = Offset(px, uy),
                            strokeWidth = 1.8f,
                            pathEffect = PathEffect.dashPathEffect(floatArrayOf(8f, 6f))
                        )
                        drawCircle(Color.White, 5.5f * density, Offset(px, uy))
                        drawCircle(MINE_GOLD, 4f * density, Offset(px, uy))
                        usrY = (uy + 13f * density).coerceIn(topPad + 11f * density, topPad + plotH - 11f * density)
                    }
                    if (refY != null && usrY != null && abs(refY - usrY) < 20f * density) {
                        val lo = min(refY, usrY)
                        val hi = max(refY, usrY)
                        refY = (lo - 10f * density).coerceAtLeast(topPad + 11f * density)
                        usrY = (hi + 10f * density).coerceAtMost(topPad + plotH - 11f * density)
                    }

                    val badgeX = if (px + 56f * density < yAxisW + plotW) px + 30f * density else px - 30f * density
                    pillTextPaint.textSize = 9f * density
                    pillTextPaint.color = android.graphics.Color.WHITE
                    if (refFr != null && refY != null) {
                        drawPill(
                            text = "原 ${PitchMath.midiToNoteName(refFr.midi)}",
                            cx = badgeX,
                            cy = refY,
                            bgColor = android.graphics.Color.argb(242, 14, 116, 144),
                            density = density,
                            pillPaint = pillPaint,
                            textPaint = pillTextPaint
                        )
                    }
                    if (usrFr != null && usrY != null) {
                        drawPill(
                            text = "我 ${PitchMath.midiToNoteName(usrFr.midi)}",
                            cx = badgeX,
                            cy = usrY,
                            bgColor = android.graphics.Color.argb(242, 217, 90, 20),
                            density = density,
                            pillPaint = pillPaint,
                            textPaint = pillTextPaint
                        )
                    }
                }
            }
        }

        // 右上角极简工具条：仅保留归位按钮(偏离时) + 全屏按钮（移除拖音高/拖时间提示字）
        Row(
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier
                .align(Alignment.TopEnd)
                .padding(7.dp)
        ) {
            if (!isAutoPitchCenter || (isLive && !isFollowingLive)) {
                Text(
                    if (isLive) "↺ 回到实时" else "🎯 自动追音",
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.Black,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(KTVColors.NeonCyan)
                        .clickable {
                            isAutoPitchCenter = true
                            if (isLive) {
                                isFollowingLive = true
                                viewportEndTime = max(visibleWindowSec, totalDuration + 0.5)
                            }
                            if (isFullscreenInstance) onViewportChanged?.invoke(currentSnapshot())
                        }
                        .padding(horizontal = 8.dp, vertical = 4.dp)
                )
            }

            if (!isFullscreenInstance) {
                Text(
                    "⛶ 全屏",
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.68f))
                        .border(0.8.dp, Color.White.copy(alpha = 0.28f), CircleShape)
                        .clickable { openFullscreenPreservingViewport() }
                        .padding(horizontal = 8.dp, vertical = 4.dp)
                )
            }
        }
    }

    val activeFullscreenSeed = fullscreenSeedViewport
    if (activeFullscreenSeed != null && !isFullscreenInstance) {
        Dialog(
            onDismissRequest = { fullscreenSeedViewport = null },
            properties = DialogProperties(usePlatformDefaultWidth = false)
        ) {
            KeepScreenOnEffect(enabled = keepScreenOn, reason = "fullscreen_timeline")
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .background(KTVColors.BackgroundBrush)
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("全屏音高时间轴 · 自动追随当前 Key", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White)
                        val ptHeader = playbackTime
                        val userAtPt = if (!isLive && ptHeader != null && showMine) nearestVoiced(frames, ptHeader) else null
                        val refAtPt = if (!isLive && ptHeader != null && userAtPt == null && showOriginal) nearestVoiced(referenceFrames, ptHeader) else null
                        val lastV = userAtPt ?: refAtPt ?: frames.lastOrNull { it.isVoiced && it.midi > 0 }
                        val isRefOnly = (userAtPt == null && refAtPt != null)
                        Text(
                            if (lastV != null) {
                                val m = if (isRefOnly) lastV.midi else (lastV.midi - octaveShiftSemitones)
                                "当前音高：${PitchMath.midiToNoteName(m)} · ${String.format("%.1f Hz", lastV.frequency)} · ${String.format("%+.0f¢", PitchMath.centsFromNearestSemitone(m))}"
                            } else "自动追踪当前 Key",
                            fontSize = 11.5.sp,
                            fontWeight = FontWeight.Bold,
                            color = MINE_GOLD
                        )
                    }
                    Text(
                        "✕ 退出全屏",
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.White,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(Color.White.copy(alpha = 0.14f))
                            .clickable { fullscreenSeedViewport = null }
                            .padding(horizontal = 12.dp, vertical = 7.dp)
                    )
                }

                InteractivePitchTimeline(
                    frames = frames,
                    referenceFrames = referenceFrames,
                    referenceNotes = referenceNotes,
                    isLive = isLive,
                    octaveShiftSemitones = octaveShiftSemitones,
                    focusTime = focusTime,
                    playbackTime = playbackTime,
                    showOriginal = showOriginal,
                    showMine = showMine,
                    isFullscreenInstance = true,
                    initialViewport = activeFullscreenSeed,
                    onViewportChanged = { updated ->
                        viewportEndTime = updated.endTime
                        viewportCenterMidi = updated.centerMidi
                        smoothedAutoMidi = updated.smoothedAutoMidi
                        isFollowingLive = updated.isFollowingLive
                        isAutoPitchCenter = updated.isAutoPitchCenter
                    },
                    onScrubStart = onScrubStart,
                    onScrubChange = onScrubChange,
                    onScrubEnd = onScrubEnd,
                    onTapSeek = onTapSeek,
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f)
                )
            }
        }
    }
}

private fun DrawScope.drawSmoothSegments(
    segments: List<List<Pair<Double, Double>>>,
    haloColor: Color,
    haloWidth: Float,
    strokeColor: Color,
    strokeWidth: Float,
    dashed: Boolean,
    xForTime: (Double) -> Float,
    yForMidi: (Double) -> Float
) {
    val dashEffect = if (dashed) PathEffect.dashPathEffect(floatArrayOf(12f, 8f)) else null
    for (seg in segments) {
        if (seg.size < 2) continue
        val path = Path()
        path.moveTo(xForTime(seg[0].first), yForMidi(seg[0].second))
        for (i in 1 until seg.size) {
            val px = xForTime(seg[i - 1].first)
            val py = yForMidi(seg[i - 1].second)
            val cx = xForTime(seg[i].first)
            val cy = yForMidi(seg[i].second)
            path.quadraticTo(px, py, (px + cx) * 0.5f, (py + cy) * 0.5f)
        }
        val last = seg.last()
        path.lineTo(xForTime(last.first), yForMidi(last.second))

        drawPath(path, haloColor, style = Stroke(width = haloWidth, cap = StrokeCap.Round, join = StrokeJoin.Round))
        drawPath(path, strokeColor, style = Stroke(width = strokeWidth, cap = StrokeCap.Round, join = StrokeJoin.Round, pathEffect = dashEffect))
    }
}

private fun DrawScope.drawPill(
    text: String,
    cx: Float,
    cy: Float,
    bgColor: Int,
    density: Float,
    pillPaint: Paint,
    textPaint: Paint
) {
    val hw = 24f * density
    val hh = 8f * density
    pillPaint.color = bgColor
    drawContext.canvas.nativeCanvas.drawRoundRect(
        RectF(cx - hw, cy - hh, cx + hw, cy + hh),
        5f * density,
        5f * density,
        pillPaint
    )
    drawContext.canvas.nativeCanvas.drawText(text, cx, cy + 3.2f * density, textPaint)
}

private fun cleanSmoothSegments(
    source: List<PitchFrame>,
    startT: Double,
    endT: Double,
    shiftSemitones: Double
): List<List<Pair<Double, Double>>> {
    val sIdx = lowerBound(source, startT - 0.2)
    val eIdx = upperBound(source, endT + 0.2)
    if (sIdx >= eIdx) return emptyList()

    val rawSegs = ArrayList<List<Pair<Double, Double>>>()
    var cur = ArrayList<Pair<Double, Double>>()

    for (i in sIdx until eIdx) {
        val fr = source[i]
        if (!fr.isVoiced || fr.midi <= 0.0) {
            continue
        }
        val m = fr.midi - shiftSemitones
        val last = cur.lastOrNull()
        if (last != null && ((fr.time - last.first) > 0.16 || abs(m - last.second) > 3.8)) {
            if (cur.size >= 2) rawSegs.add(cur)
            cur = ArrayList()
        }
        cur.add(fr.time to m)
    }
    if (cur.size >= 2) rawSegs.add(cur)

    return rawSegs.map { seg ->
        val n = seg.size
        if (n < 3) return@map seg
        val med = DoubleArray(n)
        for (i in 0 until n) {
            val lo = max(0, i - 1)
            val hi = min(n - 1, i + 1)
            val win = ArrayList<Double>(hi - lo + 1)
            for (k in lo..hi) win.add(seg[k].second)
            win.sort()
            med[i] = win[win.size / 2]
        }
        List(n) { i ->
            val p = med[max(0, i - 1)]
            val c = med[i]
            val nx = med[min(n - 1, i + 1)]
            seg[i].first to (0.25 * p + 0.50 * c + 0.25 * nx)
        }
    }
}

private fun nearestVoiced(source: List<PitchFrame>, time: Double): PitchFrame? {
    if (source.isEmpty()) return null
    val idx = lowerBound(source, time)
    var best: PitchFrame? = null
    var bestDist = 0.14
    for (c in listOf(max(0, idx - 1), min(source.lastIndex, idx))) {
        val fr = source[c]
        val d = abs(fr.time - time)
        if (fr.isVoiced && fr.midi > 0 && d < bestDist) {
            bestDist = d
            best = fr
        }
    }
    return best
}

private fun lowerBound(source: List<PitchFrame>, time: Double): Int {
    var lo = 0
    var hi = source.size
    while (lo < hi) {
        val mid = (lo + hi) ushr 1
        if (source[mid].time < time) lo = mid + 1 else hi = mid
    }
    return lo
}

private fun upperBound(source: List<PitchFrame>, time: Double): Int {
    var lo = 0
    var hi = source.size
    while (lo < hi) {
        val mid = (lo + hi) ushr 1
        if (source[mid].time <= time) lo = mid + 1 else hi = mid
    }
    return lo
}

private fun formatTimeTick(sec: Int): String =
    if (sec < 60) "${sec}s" else "${sec / 60}:${String.format("%02d", sec % 60)}"
