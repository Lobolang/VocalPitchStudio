package com.vocalpitchstudio.app.ui

import android.graphics.Paint
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vocalpitchstudio.app.model.DimensionScores
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

@Composable
fun RadarChart(
    dimensions: DimensionScores,
    modifier: Modifier = Modifier
) {
    val items = remember(dimensions) { dimensions.radarItems() }
    val anim = remember { Animatable(0f) }
    LaunchedEffect(dimensions) {
        anim.animateTo(1f, animationSpec = tween(durationMillis = 750))
    }

    Canvas(modifier = modifier) {
        val cx = size.width / 2f
        val cy = size.height / 2f
        val radius = min(size.width, size.height) * 0.34f
        val count = items.size

        fun pt(idx: Int, ratio: Float): Offset {
            val angle = -PI / 2.0 + (2.0 * PI * idx / count)
            return Offset(cx + radius * ratio * cos(angle).toFloat(), cy + radius * ratio * sin(angle).toFloat())
        }

        for (lvl in listOf(0.25f, 0.5f, 0.75f, 1.0f)) {
            val p = Path()
            for (i in 0 until count) {
                val o = pt(i, lvl)
                if (i == 0) p.moveTo(o.x, o.y) else p.lineTo(o.x, o.y)
            }
            p.close()
            drawPath(p, color = Color.White.copy(alpha = 0.14f), style = Stroke(width = 1.5f))
        }

        for (i in 0 until count) {
            drawLine(Color.White.copy(alpha = 0.15f), Offset(cx, cy), pt(i, 1f), strokeWidth = 1.5f)
        }

        val dataPath = Path()
        for (i in 0 until count) {
            val ratio = max(0.05f, (items[i].second / 100.0).toFloat() * anim.value)
            val o = pt(i, ratio)
            if (i == 0) dataPath.moveTo(o.x, o.y) else dataPath.lineTo(o.x, o.y)
        }
        dataPath.close()

        drawPath(
            dataPath,
            brush = Brush.linearGradient(
                listOf(KTVColors.NeonPink.copy(alpha = 0.55f), KTVColors.NeonCyan.copy(alpha = 0.45f))
            )
        )
        drawPath(dataPath, color = KTVColors.NeonCyan, style = Stroke(width = 2.5.dp.toPx()))

        val txtPaint = Paint().apply {
            isAntiAlias = true
            textSize = 11.sp.toPx()
            color = android.graphics.Color.WHITE
            textAlign = Paint.Align.CENTER
            isFakeBoldText = true
        }
        for (i in 0 until count) {
            val ratio = max(0.05f, (items[i].second / 100.0).toFloat() * anim.value)
            val dp = pt(i, ratio)
            drawCircle(KTVColors.NeonCyan, radius = 4.dp.toPx(), center = dp)
            val lp = pt(i, 1.28f)
            drawContext.canvas.nativeCanvas.drawText(
                "${items[i].first} ${items[i].second.roundToInt()}",
                lp.x,
                lp.y + txtPaint.textSize * 0.35f,
                txtPaint
            )
        }
    }
}
