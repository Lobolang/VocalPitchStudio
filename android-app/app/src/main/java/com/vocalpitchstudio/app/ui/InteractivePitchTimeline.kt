package com.vocalpitchstudio.app.ui

import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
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
import com.vocalpitchstudio.app.model.NoteBlock
import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.PitchMath
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

private val NATURAL_PCS = setOf(0, 2, 4, 5, 7, 9, 11) // C D E F G A B
private val MINE_ORANGE = Color(0xFFFB923C)
private val DARK_HALO = Color(0xD90D1022)

/**
 * Android v1.3 双向自由拖动全音名音高时间轴：
 * - Y 轴显示完整 C / D / E / F / G / A / B 音名（支持上下拖动浏览 C1 ~ C6 全部音域）
 * - X 轴时间线（支持左右拖动查看任意历史片段）
 * - 视觉去毛刺平滑滤波 + 原唱青蓝光带虚线 vs 我的暖橙高亮粗线，一眼区分
 * - 同步播放头 + 防重叠双悬浮音名标牌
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
    modifier: Modifier = Modifier
) {
    val visibleWindowSec = 10.0
    val visibleSemitones = 18.0
    val minAllowedMidi = 24.0 // C1
    val maxAllowedMidi = 84.0 // C6

    val totalDuration = max(
        frames.lastOrNull()?.time ?: 0.0,
        max(
            referenceFrames.lastOrNull()?.time ?: 0.0,
            referenceNotes.maxOfOrNull { it.endTime } ?: 0.0
        )
    )

    var viewportEndTime by remember { mutableDoubleStateOf(visibleWindowSec) }
    var viewportCenterMidi by remember { mutableDoubleStateOf(60.0) }
    var isFollowingLive by remember { mutableStateOf(true) }
    var isAutoPitchCenter by remember { mutableStateOf(true) }
    var isDragging by remember { mutableStateOf(false) }

    LaunchedEffect(isLive) {
        if (isLive) {
            isFollowingLive = true
            isAutoPitchCenter = true
        } else {
            viewportEndTime = max(visibleWindowSec, totalDuration + 0.5)
            isFollowingLive = false
        }
    }

    LaunchedEffect(focusTime) {
        val target = focusTime ?: return@LaunchedEffect
        isFollowingLive = false
        isAutoPitchCenter = true
        val maxEnd = max(visibleWindowSec, totalDuration + 0.5)
        viewportEndTime = (target + visibleWindowSec * 0.72).coerceIn(visibleWindowSec, maxEnd)
    }

    LaunchedEffect(playbackTime) {
        val pt = playbackTime ?: return@LaunchedEffect
        if (isDragging) return@LaunchedEffect
        val endNow = if (isLive && isFollowingLive) max(visibleWindowSec, totalDuration + 0.5) else viewportEndTime
        val startNow = max(0.0, endNow - visibleWindowSec)
        if (pt < startNow + 0.6 || pt > endNow - 1.2) {
            val maxEnd = max(visibleWindowSec, totalDuration + 0.5)
            viewportEndTime = (pt + visibleWindowSec * 0.72).coerceIn(visibleWindowSec, maxEnd)
        }
    }

    val effectiveEnd = if (isLive && isFollowingLive) {
        max(visibleWindowSec, totalDuration + 0.5)
    } else {
        viewportEndTime.coerceIn(visibleWindowSec, max(visibleWindowSec, totalDuration + 0.5))
    }
    val startT = max(0.0, effectiveEnd - visibleWindowSec)

    val halfSpan = visibleSemitones * 0.5
    val loClamp = minAllowedMidi + halfSpan
    val hiClamp = maxAllowedMidi - halfSpan
    val centerMidi = remember(startT, effectiveEnd, isAutoPitchCenter, viewportCenterMidi, frames.size, referenceFrames.size, showOriginal, showMine) {
        if (!isAutoPitchCenter) {
            viewportCenterMidi.coerceIn(loClamp, hiClamp)
        } else if (isLive) {
            val last = frames.lastOrNull { it.isVoiced && it.midi > 0 }
            ((last?.midi ?: viewportCenterMidi) - octaveShiftSemitones).coerceIn(loClamp, hiClamp)
        } else {
            val samples = ArrayList<Double>()
            if (showOriginal && referenceFrames.isNotEmpty()) {
                val s = lowerBound(referenceFrames, startT)
                val e = upperBound(referenceFrames, effectiveEnd)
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
                val e = upperBound(frames, effectiveEnd)
                val step = max(1, (e - s) / 40)
                var i = s
                while (i < e) {
                    val fr = frames[i]
                    if (fr.isVoiced && fr.midi > 0) samples.add(fr.midi - octaveShiftSemitones)
                    i += step
                }
            }
            if (samples.isEmpty()) viewportCenterMidi.coerceIn(loClamp, hiClamp)
            else {
                samples.sort()
                samples[samples.size / 2].coerceIn(loClamp, hiClamp)
            }
        }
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
    val pillTextPaint = remember {
        Paint().apply {
            isAntiAlias = true
            color = android.graphics.Color.WHITE
            textAlign = Paint.Align.CENTER
            typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
        }
    }

    Box(
        modifier = modifier
            .clip(RoundedCornerShape(14.dp))
            .background(Color.Black.copy(alpha = 0.42f))
            .border(1.dp, KTVColors.CardBorder, RoundedCornerShape(14.dp))
    ) {
        Canvas(
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(totalDuration, isLive) {
                    detectDragGestures(
                        onDragStart = {
                            isDragging = true
                            isFollowingLive = false
                            isAutoPitchCenter = false
                            viewportEndTime = effectiveEnd
                            viewportCenterMidi = centerMidi
                        },
                        onDragEnd = {
                            isDragging = false
                            val maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                            if (isLive && abs(viewportEndTime - maxEnd) < 0.4) {
                                isFollowingLive = true
                            }
                        },
                        onDragCancel = { isDragging = false },
                        onDrag = { change, dragAmount ->
                            change.consume()
                            val plotW = max(1f, size.width - 42.dp.toPx())
                            val plotH = max(1f, size.height - 34.dp.toPx())
                            val deltaSec = -dragAmount.x * (visibleWindowSec / plotW)
                            val maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                            viewportEndTime = (viewportEndTime + deltaSec).coerceIn(visibleWindowSec, maxEnd)

                            val deltaMidi = dragAmount.y * (visibleSemitones / plotH)
                            viewportCenterMidi = (viewportCenterMidi + deltaMidi).coerceIn(loClamp, hiClamp)
                        }
                    )
                }
        ) {
            val yAxisW = 38.dp.toPx()
            val xAxisH = 22.dp.toPx()
            val topPad = 10.dp.toPx()
            val plotW = max(1f, size.width - yAxisW - 10.dp.toPx())
            val plotH = max(1f, size.height - xAxisH - topPad)

            fun xForTime(t: Double): Float = yAxisW + ((t - startT) / visibleWindowSec).toFloat() * plotW
            fun yForMidi(m: Double): Float {
                val norm = ((m - minMidi) / (maxMidi - minMidi)).toFloat()
                return topPad + plotH * (1f - norm)
            }

            // 左侧 Y 轴底色
            drawRect(Color.White.copy(alpha = 0.025f), Offset(0f, topPad), Size(yAxisW, plotH))

            // 1. C D E F G A B 全音名水平网格与标签
            val firstM = floor(minMidi).toInt()
            val lastM = ceil(maxMidi).toInt()
            for (m in firstM..lastM) {
                val pc = ((m % 12) + 12) % 12
                if (pc !in NATURAL_PCS) continue
                val y = yForMidi(m.toDouble())
                if (y < topPad - 2f || y > topPad + plotH + 2f) continue
                val isC = (pc == 0)
                drawLine(
                    color = if (isC) KTVColors.NeonCyan.copy(alpha = 0.32f) else Color.White.copy(alpha = 0.09f),
                    start = Offset(yAxisW, y),
                    end = Offset(yAxisW + plotW, y),
                    strokeWidth = if (isC) 2.2f else 1.2f,
                    pathEffect = if (isC) null else PathEffect.dashPathEffect(floatArrayOf(6f, 8f))
                )
                labelPaint.textSize = (if (isC) 10.5f else 9.5f) * density
                labelPaint.color = if (isC) android.graphics.Color.rgb(56, 189, 248) else android.graphics.Color.argb(175, 255, 255, 255)
                labelPaint.isFakeBoldText = isC
                drawContext.canvas.nativeCanvas.drawText(
                    PitchMath.midiToNoteName(m.toDouble()),
                    yAxisW * 0.5f,
                    y + 3.5f * density,
                    labelPaint
                )
            }

            // 2. X 轴时间刻度（每 2 秒）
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

            // 右侧纵向滚动指示条 (C1~C6)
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

            // 裁切绘图区
            clipRect(yAxisW, topPad, yAxisW + plotW, topPad + plotH) {
                // 3. 原唱轨（半透明冰蓝光带 + 虚线）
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

                // 4. 我的音高轨（深色外描边 + 高亮暖橙粗实线）
                if (showMine && frames.isNotEmpty()) {
                    val segs = cleanSmoothSegments(frames, startT, effectiveEnd, octaveShiftSemitones.toDouble())
                    drawSmoothSegments(
                        segments = segs,
                        haloColor = DARK_HALO,
                        haloWidth = 5.5f * density,
                        strokeColor = MINE_ORANGE,
                        strokeWidth = 3.1f * density,
                        dashed = false,
                        xForTime = ::xForTime,
                        yForMidi = ::yForMidi
                    )

                    if (isLive) {
                        val last = frames.lastOrNull()
                        if (last != null && last.isVoiced && last.midi > 0 && last.time in startT..effectiveEnd) {
                            val lx = xForTime(last.time)
                            val ly = yForMidi(last.midi - octaveShiftSemitones)
                            drawCircle(MINE_ORANGE.copy(alpha = 0.35f), 8f * density, Offset(lx, ly))
                            drawCircle(Color.White, 3.6f * density, Offset(lx, ly))
                        }
                    }
                }

                // 5. 同步播放头 + 不重叠双悬浮音名标牌
                if (playbackTime != null && playbackTime in startT..effectiveEnd) {
                    val px = xForTime(playbackTime)
                    drawLine(KTVColors.NeonAmber, Offset(px, topPad), Offset(px, topPad + plotH), 2.5f)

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
                        drawCircle(Color.White, 5.5f * density, Offset(px, uy))
                        drawCircle(MINE_ORANGE, 4f * density, Offset(px, uy))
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

        // 右上角交互提示 / 一键自动居中
        if (!isAutoPitchCenter || (isLive && !isFollowingLive)) {
            Text(
                if (isLive) "↺ 回到实时" else "↺ 自动居中",
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = Color.Black,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(7.dp)
                    .clip(CircleShape)
                    .background(KTVColors.NeonCyan)
                    .clickable {
                        isAutoPitchCenter = true
                        if (isLive) {
                            isFollowingLive = true
                            viewportEndTime = max(visibleWindowSec, totalDuration + 0.5)
                        }
                    }
                    .padding(horizontal = 9.dp, vertical = 4.dp)
            )
        } else {
            Text(
                "↕拖音高 · ↔拖时间",
                fontSize = 9.sp,
                fontWeight = FontWeight.SemiBold,
                color = KTVColors.NeonCyan,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(7.dp)
                    .clip(CircleShape)
                    .background(Color.Black.copy(alpha = 0.58f))
                    .padding(horizontal = 7.dp, vertical = 3.dp)
            )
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
            if (cur.size >= 4) rawSegs.add(cur)
            cur = ArrayList()
            continue
        }
        val m = fr.midi - shiftSemitones
        val last = cur.lastOrNull()
        if (last != null && ((fr.time - last.first) > 0.085 || abs(m - last.second) > 2.5)) {
            if (cur.size >= 4) rawSegs.add(cur)
            cur = ArrayList()
        }
        cur.add(fr.time to m)
    }
    if (cur.size >= 4) rawSegs.add(cur)

    return rawSegs.map { seg ->
        val n = seg.size
        val med = DoubleArray(n)
        for (i in 0 until n) {
            val lo = max(0, i - 2)
            val hi = min(n - 1, i + 2)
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