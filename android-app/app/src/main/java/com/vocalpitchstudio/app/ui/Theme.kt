package com.vocalpitchstudio.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp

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
