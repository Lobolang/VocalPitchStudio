package com.vocalpitchstudio.app.ui

import android.graphics.Paint
import android.graphics.Typeface
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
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

private val ROLL_NATURAL_PCS = setOf(0, 2, 4, 5, 7, 9, 11)
private val GOLDEN_YELLOW = Color(0xFFFACC15)

/**
 * Android v1.4 KTV 实时滚动音高卷帘：
 * - 左侧 Y 轴完整显示 C / D / E / F / G / A / B 全音名刻度，支持上下拖动微调视野
 * - 用户实时演唱音高改为「一条丝滑亮金黄曲线 (#FACC15)」+ 5 点平滑与二次贝塞尔拟合，告别彩色竖点堆叠
 * - 纯前奏/中间间奏/尾奏无目标音符块时显示「♪ 背景音乐间奏 · 无需跟唱 ♪」
 */
@Composable
fun PitchRollCanvas(
    notes: List<NoteBlock>,
    userFrames: List<PitchFrame>,
    currentTime: Double,
    keyTransposeSemitones: Double,
    allowOctaveShift: Boolean,
    modifier: Modifier = Modifier
) {
    val pastWindow = 2.5
    val futureWindow = 4.5
    val visibleSemitones = 18.0

    var manualVerticalShift by remember { mutableDoubleStateOf(0.0) }

    val labelPaint = remember {
        Paint().apply {
            isAntiAlias = true
            textAlign = Paint.Align.CENTER
            typeface = Typeface.MONOSPACE
        }
    }
    val bannerPaint = remember {
        Paint().apply {
            isAntiAlias = true
            color = android.graphics.Color.argb(150, 255, 255, 255)
            textAlign = Paint.Align.CENTER
            isFakeBoldText = true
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
                .pointerInput(Unit) {
                    detectVerticalDragGestures { change, dragAmount ->
                        change.consume()
                        manualVerticalShift = (manualVerticalShift + dragAmount * 0.05).coerceIn(-24.0, 24.0)
                    }
                }
        ) {
            val yAxisW = 36.dp.toPx()
            val plotW = max(1f, size.width - yAxisW)
            val totalWin = pastWindow + futureWindow
            val playheadX = yAxisW + plotW * (pastWindow / totalWin).toFloat()
            val startTime = currentTime - pastWindow
            val endTime = currentTime + futureWindow

            val visibleNotes = notes.filter { it.endTime >= startTime && it.startTime <= endTime }
            val baseCenter = when {
                visibleNotes.isNotEmpty() -> visibleNotes.map { it.midiPitch + keyTransposeSemitones }.average()
                else -> userFrames.lastOrNull { it.isVoiced && it.midi > 0 }?.midi ?: 60.0
            }
            val centerMidi = (baseCenter + manualVerticalShift).coerceIn(33.0, 75.0)
            val minMidi = centerMidi - visibleSemitones * 0.5
            val maxMidi = centerMidi + visibleSemitones * 0.5

            fun xForTime(t: Double): Float = yAxisW + ((t - startTime) / totalWin).toFloat() * plotW
            fun yForMidi(m: Double): Float {
                val norm = ((m - minMidi) / (maxMidi - minMidi)).toFloat()
                return size.height * (1f - norm)
            }

            drawRect(Color.White.copy(alpha = 0.025f), Offset.Zero, Size(yAxisW, size.height))
            drawLine(Color.White.copy(alpha = 0.26f), Offset(yAxisW, 0f), Offset(yAxisW, size.height), 2f)

            val firstM = floor(minMidi).toInt()
            val lastM = ceil(maxMidi).toInt()
            for (m in firstM..lastM) {
                val pc = ((m % 12) + 12) % 12
                if (pc !in ROLL_NATURAL_PCS) continue
                val y = yForMidi(m.toDouble())
                if (y < 4f * density || y > size.height - 4f * density) continue
                val isC = (pc == 0)
                drawLine(
                    color = if (isC) KTVColors.NeonCyan.copy(alpha = 0.30f) else Color.White.copy(alpha = 0.09f),
                    start = Offset(yAxisW, y),
                    end = Offset(size.width, y),
                    strokeWidth = if (isC) 2.2f else 1.2f,
                    pathEffect = if (isC) null else PathEffect.dashPathEffect(floatArrayOf(6f, 8f))
                )
                labelPaint.textSize = (if (isC) 10f else 9f) * density
                labelPaint.color = if (isC) android.graphics.Color.rgb(56, 189, 248) else android.graphics.Color.argb(175, 255, 255, 255)
                labelPaint.isFakeBoldText = isC
                drawContext.canvas.nativeCanvas.drawText(
                    PitchMath.midiToNoteName(m.toDouble()),
                    yAxisW * 0.5f,
                    y + 3.2f * density,
                    labelPaint
                )
            }

            clipRect(yAxisW, 0f, size.width, size.height) {
                val hasActiveNoteNearNow = visibleNotes.any { currentTime in (it.startTime - 0.5)..(it.endTime + 0.5) }
                if (!hasActiveNoteNearNow && notes.isNotEmpty()) {
                    bannerPaint.textSize = 11.5f * density
                    drawContext.canvas.nativeCanvas.drawText(
                        "♪ 背景音乐间奏 · 无需跟唱 ♪",
                        yAxisW + plotW * 0.5f,
                        size.height * 0.5f,
                        bannerPaint
                    )
                }

                // 蓝色目标音符条块
                for (note in visibleNotes) {
                    val x1 = xForTime(note.startTime)
                    val x2 = xForTime(note.endTime)
                    val y = yForMidi(note.midiPitch + keyTransposeSemitones)
                    val active = currentTime in note.startTime..note.endTime
                    val rectTop = Offset(x1, y - 5.5f * density)
                    val rectSize = Size(max(5f * density, x2 - x1), 11f * density)
                    drawRoundRect(
                        color = if (active) KTVColors.NeonCyan.copy(alpha = 0.82f) else KTVColors.NeonCyan.copy(alpha = 0.35f),
                        topLeft = rectTop,
                        size = rectSize,
                        cornerRadius = CornerRadius(5.5f * density, 5.5f * density)
                    )
                    drawRoundRect(
                        color = if (active) Color.White.copy(alpha = 0.95f) else KTVColors.NeonCyan.copy(alpha = 0.62f),
                        topLeft = rectTop,
                        size = rectSize,
                        cornerRadius = CornerRadius(5.5f * density, 5.5f * density),
                        style = Stroke(width = if (active) 2.5f else 1.5f)
                    )
                }

                // 单条丝滑亮金黄演唱曲线（5 点中值平滑 + 二次贝塞尔曲线）
                val segments = buildSmoothRollSegments(
                    userFrames = userFrames,
                    visibleNotes = visibleNotes,
                    startTime = startTime - 0.15,
                    endTime = currentTime + 0.05,
                    keyTransposeSemitones = keyTransposeSemitones,
                    allowOctaveShift = allowOctaveShift
                )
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
                    val lastPt = seg.last()
                    path.lineTo(xForTime(lastPt.first), yForMidi(lastPt.second))
                    drawPath(path, GOLDEN_YELLOW.copy(alpha = 0.28f), style = Stroke(width = 8.5f * density, cap = StrokeCap.Round, join = StrokeJoin.Round))
                    drawPath(path, GOLDEN_YELLOW, style = Stroke(width = 3.2f * density, cap = StrokeCap.Round, join = StrokeJoin.Round))
                }

                val lastPt = segments.lastOrNull()?.lastOrNull()
                if (lastPt != null && abs(currentTime - lastPt.first) < 0.16) {
                    val cy = yForMidi(lastPt.second)
                    drawCircle(GOLDEN_YELLOW.copy(alpha = 0.40f), 8f * density, Offset(playheadX, cy))
                    drawCircle(Color.White, 4f * density, Offset(playheadX, cy))
                }

                drawLine(Color.White.copy(alpha = 0.72f), Offset(playheadX, 0f), Offset(playheadX, size.height), 2.5f)
            }
        }

        if (abs(manualVerticalShift) > 1.0) {
            Text(
                "音域归位",
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = Color.Black,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(7.dp)
                    .clip(CircleShape)
                    .background(KTVColors.NeonCyan)
                    .clickable { manualVerticalShift = 0.0 }
                    .padding(horizontal = 8.dp, vertical = 4.dp)
            )
        }
    }
}

private fun buildSmoothRollSegments(
    userFrames: List<PitchFrame>,
    visibleNotes: List<NoteBlock>,
    startTime: Double,
    endTime: Double,
    keyTransposeSemitones: Double,
    allowOctaveShift: Boolean
): List<List<Pair<Double, Double>>> {
    val rawSegs = ArrayList<List<Pair<Double, Double>>>()
    var cur = ArrayList<Pair<Double, Double>>()
    for (fr in userFrames) {
        if (fr.time < startTime || fr.time > endTime) continue
        if (!fr.isVoiced || fr.midi <= 0.0) {
            if (cur.size >= 3) rawSegs.add(cur)
            cur = ArrayList()
            continue
        }
        var displayMidi = fr.midi
        if (allowOctaveShift) {
            val tn = visibleNotes.firstOrNull { fr.time in it.startTime..it.endTime }
            if (tn != null) {
                val targetM = tn.midiPitch + keyTransposeSemitones
                val d0 = abs(fr.midi - targetM)
                val dDown = abs(fr.midi - 12 - targetM)
                val dUp = abs(fr.midi + 12 - targetM)
                if (dDown < d0 && dDown < dUp) displayMidi = fr.midi - 12
                else if (dUp < d0 && dUp < dDown) displayMidi = fr.midi + 12
            }
        }
        val last = cur.lastOrNull()
        if (last != null && ((fr.time - last.first) > 0.085 || abs(displayMidi - last.second) > 2.5)) {
            if (cur.size >= 3) rawSegs.add(cur)
            cur = ArrayList()
        }
        cur.add(fr.time to displayMidi)
    }
    if (cur.size >= 3) rawSegs.add(cur)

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