package com.vocalpitchstudio.app.ui

import android.graphics.Paint
import android.graphics.Typeface
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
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
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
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

/**
 * 可左右自由拖动的 X/Y 轴双轨音高时间轴（与 iOS InteractivePitchTimelineView 功能完全一致）：
 * - Y 轴仅标注 C1 / C2 / C3 / C4 / C5 / C6
 * - X 轴标注时间线 (0s, 2s, 4s...)
 * - 支持叠加蓝线原唱曲线 + 粉线我的曲线 + 黄色联动播放头与实时音高标牌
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
    modifier: Modifier = Modifier
) {
    val visibleWindowSec = 10.0
    val minMidi = 24.0 // C1
    val maxMidi = 84.0 // C6
    val yLabels = remember {
        listOf(24.0 to "C1", 36.0 to "C2", 48.0 to "C3", 60.0 to "C4", 72.0 to "C5", 84.0 to "C6")
    }

    val totalDuration = max(
        frames.lastOrNull()?.time ?: 0.0,
        max(referenceFrames.lastOrNull()?.time ?: 0.0, referenceNotes.maxOfOrNull { it.endTime } ?: 0.0)
    )

    var viewportEndTime by remember { mutableDoubleStateOf(visibleWindowSec) }
    var isFollowingLive by remember { mutableStateOf(true) }
    var isDragging by remember { mutableStateOf(false) }

    LaunchedEffect(isLive) {
        if (isLive) {
            isFollowingLive = true
        } else {
            viewportEndTime = max(visibleWindowSec, totalDuration + 0.5)
            isFollowingLive = false
        }
    }

    LaunchedEffect(focusTime) {
        focusTime?.let { t ->
            isFollowingLive = false
            val maxEnd = max(visibleWindowSec, totalDuration + 0.5)
            viewportEndTime = (t + visibleWindowSec * 0.72).coerceIn(visibleWindowSec, maxEnd)
        }
    }

    LaunchedEffect(playbackTime) {
        val pt = playbackTime ?: return@LaunchedEffect
        if (isDragging) return@LaunchedEffect
        val curStart = max(0.0, viewportEndTime - visibleWindowSec)
        if (pt < curStart + 0.6 || pt > viewportEndTime - 1.2) {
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

    val shape = RoundedCornerShape(16.dp)
    Box(
        modifier = modifier
            .clip(shape)
            .background(Color.Black.copy(alpha = 0.38f))
            .border(1.dp, KTVColors.CardBorder, shape)
    ) {
        Canvas(
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(totalDuration, isLive) {
                    detectHorizontalDragGestures(
                        onDragStart = {
                            isDragging = true
                            isFollowingLive = false
                            viewportEndTime = effectiveEnd
                        },
                        onDragEnd = {
                            isDragging = false
                            val maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                            if (isLive && abs(viewportEndTime - maxEnd) < 0.4) {
                                isFollowingLive = true
                            }
                        },
                        onDragCancel = { isDragging = false },
                        onHorizontalDrag = { _, dragAmount ->
                            val plotW = max(1f, size.width - 100f)
                            val secPerPx = visibleWindowSec / plotW.toDouble()
                            val maxEnd = max(visibleWindowSec, totalDuration + 0.5)
                            viewportEndTime = (viewportEndTime - dragAmount * secPerPx).coerceIn(visibleWindowSec, maxEnd)
                        }
                    )
                }
        ) {
            val yAxisW = 36.dp.toPx()
            val xAxisH = 24.dp.toPx()
            val topPad = 14.dp.toPx()
            val plotW = max(1f, size.width - yAxisW - 8.dp.toPx())
            val plotH = max(1f, size.height - xAxisH - topPad)

            fun xFor(t: Double): Float = yAxisW + ((t - startT) / visibleWindowSec).toFloat() * plotW
            fun yFor(m: Double): Float {
                val c = m.coerceIn(minMidi, maxMidi)
                val norm = (c - minMidi) / (maxMidi - minMidi)
                return topPad + plotH * (1f - norm.toFloat())
            }

            val labelPaint = Paint().apply {
                isAntiAlias = true
                textSize = 10.sp.toPx()
                typeface = Typeface.MONOSPACE
                textAlign = Paint.Align.CENTER
            }
            val dashEffect = PathEffect.dashPathEffect(floatArrayOf(10f, 10f), 0f)

            // 1. Y 轴 C1~C6 网格与标签
            for ((midi, name) in yLabels) {
                val y = yFor(midi)
                val isC4 = midi == 60.0
                drawLine(
                    color = Color.White.copy(alpha = if (isC4) 0.25f else 0.11f),
                    start = Offset(yAxisW, y),
                    end = Offset(yAxisW + plotW, y),
                    strokeWidth = if (isC4) 2.2f else 1.4f,
                    pathEffect = if (isC4) null else dashEffect
                )
                labelPaint.color = if (isC4) android.graphics.Color.parseColor("#38BDF8") else android.graphics.Color.argb(180, 226, 232, 240)
                labelPaint.isFakeBoldText = isC4
                drawContext.canvas.nativeCanvas.drawText(name, yAxisW * 0.48f, y + labelPaint.textSize * 0.35f, labelPaint)
            }

            // 2. X 轴时间刻度（每 2 秒）
            val firstSec = max(0, floor(startT / 2.0).toInt() * 2)
            val lastSec = ceil(effectiveEnd / 2.0).toInt() * 2
            labelPaint.isFakeBoldText = false
            labelPaint.color = android.graphics.Color.argb(150, 203, 213, 225)
            for (sec in firstSec..lastSec step 2) {
                val t = sec.toDouble()
                if (t < startT - 0.01 || t > effectiveEnd + 0.01) continue
                val x = xFor(t)
                drawLine(
                    color = Color.White.copy(alpha = 0.08f),
                    start = Offset(x, topPad),
                    end = Offset(x, topPad + plotH),
                    strokeWidth = 1.2f,
                    pathEffect = dashEffect
                )
                val tText = if (sec < 60) "${sec}s" else String.format("%d:%02d", sec / 60, sec % 60)
                drawContext.canvas.nativeCanvas.drawText(tText, x, topPad + plotH + 16.dp.toPx(), labelPaint)
            }

            // 坐标轴线
            drawLine(Color.White.copy(alpha = 0.26f), Offset(yAxisW, topPad), Offset(yAxisW, topPad + plotH), strokeWidth = 2f)
            drawLine(Color.White.copy(alpha = 0.26f), Offset(yAxisW, topPad + plotH), Offset(yAxisW + plotW, topPad + plotH), strokeWidth = 2f)

            clipRect(left = yAxisW, top = topPad - 8f, right = yAxisW + plotW, bottom = topPad + plotH + 8f) {
                // 3. 原唱音符块
                for (nb in referenceNotes) {
                    if (nb.endTime < startT || nb.startTime > effectiveEnd) continue
                    val x1 = xFor(nb.startTime)
                    val x2 = xFor(nb.endTime)
                    val y = yFor(nb.midiPitch)
                    drawRoundRect(
                        color = KTVColors.NeonCyan.copy(alpha = 0.24f),
                        topLeft = Offset(x1, y - 5.dp.toPx()),
                        size = Size(max(4f, x2 - x1), 10.dp.toPx()),
                        cornerRadius = CornerRadius(5.dp.toPx(), 5.dp.toPx())
                    )
                }

                // 4. 原唱曲线（蓝）
                drawPitchSeries(referenceFrames, startT, effectiveEnd, 0.0, KTVColors.NeonCyan, 2.3.dp.toPx(), ::xFor, ::yFor)

                // 5. 用户曲线（粉）
                drawPitchSeries(frames, startT, effectiveEnd, octaveShiftSemitones.toDouble(), KTVColors.NeonPink, 2.8.dp.toPx(), ::xFor, ::yFor)

                // 实时发光点
                if (isLive) {
                    val last = frames.lastOrNull()
                    if (last != null && last.isVoiced && last.midi > 0 && last.time in startT..effectiveEnd) {
                        val pt = Offset(xFor(last.time), yFor(last.midi - octaveShiftSemitones))
                        drawCircle(KTVColors.NeonPink.copy(alpha = 0.35f), radius = 9.dp.toPx(), center = pt)
                        drawCircle(Color.White, radius = 4.dp.toPx(), center = pt)
                    }
                }

                // 6. 复盘黄色播放头与实时音高标牌
                if (playbackTime != null && playbackTime in startT..effectiveEnd) {
                    val px = xFor(playbackTime)
                    drawLine(KTVColors.NeonAmber, Offset(px, topPad), Offset(px, topPad + plotH), strokeWidth = 2.2.dp.toPx())

                    val tagPaint = Paint().apply {
                        isAntiAlias = true
                        textSize = 10.sp.toPx()
                        typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
                        textAlign = Paint.Align.LEFT
                    }

                    nearestVoiced(referenceFrames, playbackTime)?.let { rf ->
                        val ry = yFor(rf.midi)
                        drawCircle(KTVColors.NeonCyan, radius = 4.5.dp.toPx(), center = Offset(px, ry))
                        tagPaint.color = android.graphics.Color.parseColor("#7DD3FC")
                        drawContext.canvas.nativeCanvas.drawText(
                            PitchMath.midiToNoteName(rf.midi),
                            min(yAxisW + plotW - 32.dp.toPx(), px + 6.dp.toPx()),
                            max(topPad + 12.dp.toPx(), ry - 6.dp.toPx()),
                            tagPaint
                        )
                    }
                    nearestVoiced(frames, playbackTime)?.let { uf ->
                        val uy = yFor(uf.midi - octaveShiftSemitones)
                        drawCircle(KTVColors.NeonPink, radius = 4.5.dp.toPx(), center = Offset(px, uy))
                        tagPaint.color = android.graphics.Color.parseColor("#FBCFE8")
                        drawContext.canvas.nativeCanvas.drawText(
                            PitchMath.midiToNoteName(uf.midi),
                            min(yAxisW + plotW - 32.dp.toPx(), px + 6.dp.toPx()),
                            min(topPad + plotH - 4.dp.toPx(), uy + 14.dp.toPx()),
                            tagPaint
                        )
                    }
                }
            }
        }

        if (isLive && !isFollowingLive) {
            Text(
                text = "回到实时 ⏭",
                color = Color.Black,
                fontSize = 11.sp,
                fontWeight = FontWeight.Bold,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(8.dp)
                    .clip(CircleShape)
                    .background(KTVColors.NeonCyan)
                    .clickable {
                        isFollowingLive = true
                        viewportEndTime = max(visibleWindowSec, totalDuration + 0.5)
                    }
                    .padding(horizontal = 10.dp, vertical = 4.dp)
            )
        }
    }
}

private fun androidx.compose.ui.graphics.drawscope.DrawScope.drawPitchSeries(
    source: List<PitchFrame>,
    startT: Double,
    endT: Double,
    shiftSemitones: Double,
    color: Color,
    strokePx: Float,
    xFor: (Double) -> Float,
    yFor: (Double) -> Float
) {
    if (source.isEmpty()) return
    var prevPt: Offset? = null
    var prevTime = -10.0
    for (fr in source) {
        if (fr.time < startT - 0.15) continue
        if (fr.time > endT + 0.15) break
        if (!fr.isVoiced || fr.midi <= 0.0) {
            prevPt = null
            continue
        }
        val pt = Offset(xFor(fr.time), yFor(fr.midi - shiftSemitones))
        val p0 = prevPt
        if (p0 != null && (fr.time - prevTime) < 0.09) {
            drawLine(color = color, start = p0, end = pt, strokeWidth = strokePx, cap = StrokeCap.Round)
        }
        prevPt = pt
        prevTime = fr.time
    }
}

private fun nearestVoiced(frames: List<PitchFrame>, time: Double): PitchFrame? {
    if (frames.isEmpty()) return null
    var lo = 0
    var hi = frames.lastIndex
    while (lo < hi) {
        val mid = (lo + hi) / 2
        if (frames[mid].time < time) lo = mid + 1 else hi = mid
    }
    var best: PitchFrame? = null
    var bestDist = 0.14
    for (i in max(0, lo - 1)..min(frames.lastIndex, lo + 1)) {
        val fr = frames[i]
        val d = abs(fr.time - time)
        if (fr.isVoiced && fr.midi > 0 && d < bestDist) {
            bestDist = d
            best = fr
        }
    }
    return best
}
