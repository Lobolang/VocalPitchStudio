package com.vocalpitchstudio.app.ui

import android.graphics.Paint
import android.graphics.Typeface
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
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
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vocalpitchstudio.app.model.NoteBlock
import com.vocalpitchstudio.app.model.PitchFrame
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * KTV 实时滚动音高卷帘（带左侧清晰 Y 轴 C1~C6 音高刻度）。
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
    val totalWindow = pastWindow + futureWindow
    val cTicks = remember {
        listOf(24.0 to "C1", 36.0 to "C2", 48.0 to "C3", 60.0 to "C4", 72.0 to "C5", 84.0 to "C6")
    }
    val shape = RoundedCornerShape(16.dp)

    Canvas(
        modifier = modifier
            .clip(shape)
            .background(Color.Black.copy(alpha = 0.36f))
            .border(1.dp, KTVColors.CardBorder, shape)
    ) {
        val yAxisW = 34.dp.toPx()
        val plotW = max(1f, size.width - yAxisW)
        val playheadX = yAxisW + plotW * (pastWindow / totalWindow).toFloat()
        val startTime = currentTime - pastWindow
        val endTime = currentTime + futureWindow

        val visibleNotes = notes.filter { it.endTime >= startTime && it.startTime <= endTime }
        val centerMidi = when {
            visibleNotes.isNotEmpty() -> visibleNotes.map { it.midiPitch + keyTransposeSemitones }.average()
            else -> userFrames.lastOrNull { it.isVoiced && it.midi > 0 }?.midi ?: 60.0
        }
        val minMidi = max(20.0, centerMidi - 13.0)
        val maxMidi = min(88.0, centerMidi + 13.0)

        fun xFor(t: Double): Float = yAxisW + ((t - startTime) / totalWindow).toFloat() * plotW
        fun yFor(m: Double): Float = size.height * (1f - ((m - minMidi) / (maxMidi - minMidi)).toFloat())

        val labelPaint = Paint().apply {
            isAntiAlias = true
            textSize = 10.sp.toPx()
            typeface = Typeface.MONOSPACE
            textAlign = Paint.Align.CENTER
        }
        val dash = PathEffect.dashPathEffect(floatArrayOf(10f, 10f), 0f)

        drawLine(Color.White.copy(alpha = 0.25f), Offset(yAxisW, 0f), Offset(yAxisW, size.height), strokeWidth = 2f)
        for ((midi, name) in cTicks) {
            if (midi !in minMidi..maxMidi) continue
            val y = yFor(midi)
            val isC4 = midi == 60.0
            drawLine(
                color = Color.White.copy(alpha = if (isC4) 0.26f else 0.12f),
                start = Offset(yAxisW, y),
                end = Offset(size.width, y),
                strokeWidth = if (isC4) 2f else 1.3f,
                pathEffect = if (isC4) null else dash
            )
            labelPaint.color = if (isC4) android.graphics.Color.parseColor("#38BDF8") else android.graphics.Color.argb(180, 226, 232, 240)
            labelPaint.isFakeBoldText = isC4
            drawContext.canvas.nativeCanvas.drawText(name, yAxisW * 0.5f, y + labelPaint.textSize * 0.35f, labelPaint)
        }

        clipRect(left = yAxisW, top = 0f, right = size.width, bottom = size.height) {
            for (nb in visibleNotes) {
                val x1 = xFor(nb.startTime)
                val x2 = xFor(nb.endTime)
                val y = yFor(nb.midiPitch + keyTransposeSemitones)
                val isActive = currentTime in nb.startTime..nb.endTime
                drawRoundRect(
                    color = KTVColors.NeonCyan.copy(alpha = if (isActive) 0.88f else 0.38f),
                    topLeft = Offset(x1, y - 5.5.dp.toPx()),
                    size = Size(max(5f, x2 - x1), 11.dp.toPx()),
                    cornerRadius = CornerRadius(5.5.dp.toPx(), 5.5.dp.toPx())
                )
            }

            var prevPt: Offset? = null
            var prevT = -10.0
            for (fr in userFrames) {
                if (fr.time < startTime || fr.time > currentTime + 0.05) continue
                if (!fr.isVoiced || fr.midi <= 0.0) {
                    prevPt = null
                    continue
                }
                val targetNote = visibleNotes.firstOrNull { fr.time in it.startTime..it.endTime }
                var displayMidi = fr.midi
                var segColor = KTVColors.NeonPink
                if (targetNote != null) {
                    val targetM = targetNote.midiPitch + keyTransposeSemitones
                    if (allowOctaveShift) {
                        val d0 = abs(fr.midi - targetM)
                        val dDown = abs(fr.midi - 12 - targetM)
                        val dUp = abs(fr.midi + 12 - targetM)
                        if (dDown < d0 && dDown < dUp) displayMidi = fr.midi - 12
                        else if (dUp < d0 && dUp < dDown) displayMidi = fr.midi + 12
                    }
                    segColor = KTVColors.colorForCentError(abs(displayMidi - targetM) * 100.0)
                }
                val pt = Offset(xFor(fr.time), yFor(displayMidi))
                val p0 = prevPt
                if (p0 != null && (fr.time - prevT) < 0.08) {
                    drawLine(segColor, p0, pt, strokeWidth = 3.5.dp.toPx(), cap = StrokeCap.Round)
                }
                prevPt = pt
                prevT = fr.time
            }

            drawLine(Color.White.copy(alpha = 0.65f), Offset(playheadX, 0f), Offset(playheadX, size.height), strokeWidth = 2f)
        }
    }
}
