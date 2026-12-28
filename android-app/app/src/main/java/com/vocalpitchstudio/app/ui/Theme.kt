package com.vocalpitchstudio.app.ui

import android.view.View
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.dp
import java.util.WeakHashMap

private val screenAwakeReasonsByView = WeakHashMap<View, MutableSet<String>>()

/**
 * 防息屏副作用（按 Window 对应根 View 引用计数，同时兼容主页面与全屏 Dialog）：
 * 唱歌/实时识音/音频回放/AI分离期间保持屏幕常亮，停止、暂停或离页自动恢复系统休眠。
 */
@Composable
fun KeepScreenOnEffect(enabled: Boolean, reason: String) {
    val view = LocalView.current
    DisposableEffect(view, enabled, reason) {
        val reasons = screenAwakeReasonsByView.getOrPut(view) { mutableSetOf() }
        if (enabled) reasons.add(reason) else reasons.remove(reason)
        view.keepScreenOn = reasons.isNotEmpty()
        onDispose {
            val current = screenAwakeReasonsByView[view]
            current?.remove(reason)
            view.keepScreenOn = current?.isNotEmpty() == true
            if (current != null && current.isEmpty()) {
                screenAwakeReasonsByView.remove(view)
            }
        }
    }
}

object KTVColors {
    val BgTop = Color(0xFF171438)
    val BgBottom = Color(0xFF080D17)
    val CardBg = Color.White.copy(alpha = 0.06f)
    val CardBorder = Color.White.copy(alpha = 0.14f)

    val NeonPink = Color(0xFFF54D9E)
    val NeonCyan = Color(0xFF38BDF8)
    val NeonGreen = Color(0xFF34D399)
    val NeonAmber = Color(0xFFFBBF24)
    val NeonRed = Color(0xFFF87171)
    val TextSecondary = Color(0xFF94A3B8)

    val BackgroundBrush = Brush.verticalGradient(listOf(BgTop, BgBottom))
    val AccentBrush = Brush.horizontalGradient(listOf(NeonPink, NeonCyan))

    fun colorForCentError(absCents: Double): Color = when {
        absCents <= 25.0 -> NeonGreen
        absCents <= 60.0 -> NeonAmber
        else -> NeonRed
    }

    fun colorForGrade(grade: String): Color = when (grade) {
        "SSS", "SS" -> NeonPink
        "S" -> NeonCyan
        "A" -> NeonGreen
        "B" -> NeonAmber
        else -> NeonRed
    }

    fun colorForRating(rating: String): Color = when (rating) {
        "Perfect" -> NeonGreen
        "Great" -> NeonCyan
        "Good" -> NeonAmber
        "OK" -> Color(0xFFFB923C)
        else -> NeonRed
    }
}

@Composable
fun GlassCard(
    modifier: Modifier = Modifier,
    content: @Composable BoxScope.() -> Unit
) {
    val shape = RoundedCornerShape(16.dp)
    Box(
        modifier = modifier
            .clip(shape)
            .background(KTVColors.CardBg)
            .border(1.dp, KTVColors.CardBorder, shape)
            .padding(14.dp),
        content = content
    )
}
