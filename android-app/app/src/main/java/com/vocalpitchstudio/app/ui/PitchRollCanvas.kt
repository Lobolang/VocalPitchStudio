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
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vocalpitchstudio.app.audio.VocalCueSheet
import com.vocalpitchstudio.app.audio.VocalDynamicLevel
import com.vocalpitchstudio.app.audio.VocalSlideKind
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

private val ROLL_NATURAL_PCS = setOf(0, 2, 4, 5, 7, 9, 11)
private val GOLDEN_YELLOW = Color(0xFFFACC15)
private val FALSETTO_PURPLE = Color(0xFFC084FC)
private val STRONG_ORANGE = Color(0xFFFB923C)
private val EMERALD_A = Color(0xFF34D399)
private val PINK_B = Color(0xFFF472B6)

/**
 * Android v2.0 KTV 实时滚动音高卷帘：
 * - 保留一键「⛶ 全屏」与双击全屏，无冗余文字提示
 * - 自动标注：💨 气口、☁️ 假声、🔥 强推、〰️ 颤音、↗️/↘️ 滑音、⚡ 转音、🔺 顶音 + 底部原唱强弱波浪带
 * - 支持扒唱模式 A–B 循环区间幕布与底角 A/B 虚线标牌
 */
@Composable
fun PitchRollCanvas(
    notes: List<NoteBlock>,
    userFrames: List<PitchFrame>,
    currentTime: Double,
    duration: Double = 0.0,
    keyTransposeSemitones: Double,
    allowOctaveShift: Boolean,
    isFullscreen: Boolean = false,
    cueSheet: VocalCueSheet = VocalCueSheet.EMPTY,
    showBreathCues: Boolean = true,
    showExpressionCues: Boolean = true,
    abLoopRange: Pair<Double, Double>? = null,
    onToggleBreathCues: (() -> Unit)? = null,
    onToggleExpressionCues: (() -> Unit)? = null,
    onScrubStart: (() -> Unit)? = null,
    onSeek: ((Double) -> Unit)? = null,
    onToggleFullscreen: (() -> Unit)? = null,
    modifier: Modifier = Modifier
) {
    val pastWindow = 2.5
    val futureWindow = 4.5
    val visibleSemitones = if (isFullscreen) 24.0 else 18.0

    var smoothedCenterMidi by remember { mutableDoubleStateOf(60.0) }
    var hasInitializedCenter by remember { mutableStateOf(false) }
    var manualVerticalShift by remember { mutableDoubleStateOf(0.0) }
    var scrubPreviewTime by remember { mutableStateOf<Double?>(null) }

    val displayTime = scrubPreviewTime ?: currentTime

    LaunchedEffect(currentTime, userFrames.size) {
        val startTime = currentTime - pastWindow
        val endTime = currentTime + futureWindow
        val visibleNotes = notes.filter { it.endTime >= startTime && it.startTime <= endTime }
        var lastVoiced: PitchFrame? = null
        var idx = userFrames.lastIndex
        var checked = 0
        while (idx >= 0 && checked < 80) {
            val fr = userFrames[idx]
            if (fr.time < currentTime - 0.65) break
            if (fr.isVoiced && fr.midi > 0 && abs(currentTime - fr.time) < 0.6) {
                lastVoiced = fr
                break
            }
            idx--
            checked++
        }
        val target = when {
            lastVoiced != null -> {
                var m = lastVoiced.midi
                if (allowOctaveShift) {
                    val tn = visibleNotes.firstOrNull { currentTime in (it.startTime - 0.3)..(it.endTime + 0.3) }
                    if (tn != null) {
                        val tm = tn.midiPitch + keyTransposeSemitones
                        val d0 = abs(m - tm)
                        val dDown = abs(m - 12 - tm)
                        val dUp = abs(m + 12 - tm)
                        if (dDown < d0 && dDown < dUp) m -= 12
                        else if (dUp < d0 && dUp < dDown) m += 12
                    }
                }
                if (visibleNotes.isNotEmpty()) {
                    val avgNote = visibleNotes.map { it.midiPitch + keyTransposeSemitones }.average()
                    0.65 * m + 0.35 * avgNote
                } else m
            }
            visibleNotes.isNotEmpty() -> visibleNotes.map { it.midiPitch + keyTransposeSemitones }.average()
            else -> smoothedCenterMidi
        }
        if (!hasInitializedCenter) {
            hasInitializedCenter = true
            smoothedCenterMidi = target
        } else if (abs(target - smoothedCenterMidi) > 0.35) {
            smoothedCenterMidi += (target - smoothedCenterMidi) * 0.16
        }
    }

    val labelPaint = remember {
        Paint().apply {
            isAntiAlias = true
            textAlign = Paint.Align.CENTER
            typeface = Typeface.MONOSPACE
        }
    }
    val sansPaint = remember {
        Paint().apply {
            isAntiAlias = true
            textAlign = Paint.Align.CENTER
            isFakeBoldText = true
        }
    }
    val pillPaint = remember { Paint().apply { isAntiAlias = true } }
    val pillStrokePaint = remember {
        Paint().apply {
            isAntiAlias = true
            style = Paint.Style.STROKE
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

    val shape = RoundedCornerShape(if (isFullscreen) 0.dp else 14.dp)

    Box(
        modifier = modifier
            .clip(shape)
            .background(Color.Black.copy(alpha = 0.46f))
            .border(if (isFullscreen) 0.dp else 1.dp, if (isFullscreen) Color.Transparent else KTVColors.CardBorder, shape)
    ) {
        Canvas(
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(onToggleFullscreen) {
                    if (onToggleFullscreen != null) {
                        detectTapGestures(onDoubleTap = { onToggleFullscreen() })
                    }
                }
                .pointerInput(duration, onScrubStart, onSeek, currentTime, isFullscreen) {
                    var axis = 0
                    var totalDx = 0f
                    var totalDy = 0f
                    var startShift = 0.0
                    var startScrubT = 0.0
                    var startNearPlayhead = false
                    detectDragGestures(
                        onDragStart = { startOffset ->
                            axis = 0
                            totalDx = 0f
                            totalDy = 0f
                            startShift = manualVerticalShift
                            startScrubT = currentTime
                            val yAxisW = 44.dp.toPx()
                            val plotW = max(1f, size.width - yAxisW)
                            val phX = yAxisW + plotW * (pastWindow / (pastWindow + futureWindow)).toFloat()
                            startNearPlayhead = abs(startOffset.x - phX) <= 32.dp.toPx()
                        },
                        onDragEnd = {
                            if (axis == 1) {
                                onSeek?.invoke(scrubPreviewTime ?: startScrubT)
                            }
                            scrubPreviewTime = null
                            axis = 0
                        },
                        onDragCancel = {
                            if (axis == 1) {
                                onSeek?.invoke(scrubPreviewTime ?: startScrubT)
                            }
                            scrubPreviewTime = null
                            axis = 0
                        },
                        onDrag = { change, dragAmount ->
                            change.consume()
                            totalDx += dragAmount.x
                            totalDy += dragAmount.y
                            if (axis == 0 && (abs(totalDx) > 6f || abs(totalDy) > 6f)) {
                                if ((startNearPlayhead || abs(totalDx) > abs(totalDy) * 1.15f) && onSeek != null && duration > 1.0) {
                                    axis = 1
                                    onScrubStart?.invoke()
                                } else {
                                    axis = 2
                                }
                            }
                            if (axis == 1) {
                                val plotW = max(1f, size.width - 44.dp.toPx())
                                val secPerPx = (pastWindow + futureWindow) / plotW
                                val deltaSec = -totalDx * secPerPx * 1.4
                                scrubPreviewTime = (startScrubT + deltaSec).coerceIn(0.0, max(0.0, duration - 0.1))
                            } else if (axis == 2) {
                                val deltaMidi = totalDy * (visibleSemitones / max(1f, size.height.toFloat()))
                                manualVerticalShift = (startShift + deltaMidi).coerceIn(-24.0, 24.0)
                            }
                        }
                    )
                }
        ) {
            val yAxisW = 44.dp.toPx()
            val plotW = max(1f, size.width - yAxisW)
            val totalWin = pastWindow + futureWindow
            val playheadX = yAxisW + plotW * (pastWindow / totalWin).toFloat()
            val startTime = displayTime - pastWindow
            val endTime = displayTime + futureWindow

            val hasWave = showExpressionCues && cueSheet.envelope.isNotEmpty()
            val envH = if (hasWave) 24.dp.toPx() else 0f
            val plotH = max(40f, size.height - envH)

            val halfSpan = visibleSemitones * 0.5
            val centerMidi = (smoothedCenterMidi + manualVerticalShift).coerceIn(24.0 + halfSpan, 88.0 - halfSpan)
            val minMidi = centerMidi - halfSpan
            val maxMidi = centerMidi + halfSpan

            fun xForTime(t: Double): Float = yAxisW + ((t - startTime) / totalWin).toFloat() * plotW
            fun yForMidi(m: Double): Float {
                val norm = ((m - minMidi) / (maxMidi - minMidi)).toFloat()
                return plotH * (1f - norm)
            }

            val visibleNotes = notes.filter { it.endTime >= startTime && it.startTime <= endTime }
            val segments = buildSmoothRollSegments(
                userFrames = userFrames,
                visibleNotes = visibleNotes,
                startTime = startTime - 0.15,
                endTime = displayTime + 0.06,
                keyTransposeSemitones = keyTransposeSemitones,
                allowOctaveShift = allowOctaveShift
            )
            val activeUserPt = segments.lastOrNull()?.lastOrNull()?.takeIf { abs(displayTime - it.first) < 0.28 }

            val rowH = plotH / visibleSemitones.toFloat()
            val firstM = floor(minMidi).toInt()
            val lastM = ceil(maxMidi).toInt()

            // 1. 钢琴卷帘底纹
            for (m in firstM..lastM) {
                val pc = ((m % 12) + 12) % 12
                val y = yForMidi(m.toDouble())
                if (pc !in ROLL_NATURAL_PCS) {
                    drawRect(Color.Black.copy(alpha = 0.24f), Offset(yAxisW, y - rowH * 0.5f), Size(plotW, rowH))
                } else if (pc == 0) {
                    drawRect(KTVColors.NeonCyan.copy(alpha = 0.06f), Offset(yAxisW, y - rowH * 0.5f), Size(plotW, rowH))
                }
            }

            if (activeUserPt != null) {
                val laneY = yForMidi(round(activeUserPt.second))
                drawRect(GOLDEN_YELLOW.copy(alpha = 0.15f), Offset(yAxisW, laneY - rowH * 0.52f), Size(plotW, rowH * 1.04f))
            }

            // 2. 左侧 Y 轴
            drawRect(Color(0xE00A0D1C), Offset.Zero, Size(yAxisW, size.height))
            drawLine(Color.White.copy(alpha = 0.26f), Offset(yAxisW, 0f), Offset(yAxisW, size.height), 2f)

            val activeSnappedInt = activeUserPt?.second?.roundToInt()
            for (m in firstM..lastM) {
                val pc = ((m % 12) + 12) % 12
                val isNat = pc in ROLL_NATURAL_PCS
                val isActRow = (activeSnappedInt == m)
                if (!isNat && !isActRow) continue
                val y = yForMidi(m.toDouble())
                if (y < 4f * density || y > plotH - 4f * density) continue
                val isC = (pc == 0)
                if (isNat) {
                    drawLine(
                        color = if (isC) KTVColors.NeonCyan.copy(alpha = 0.36f) else Color.White.copy(alpha = 0.10f),
                        start = Offset(yAxisW, y),
                        end = Offset(size.width, y),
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
                        y + 3.4f * density,
                        labelPaint
                    )
                }
            }

            if (activeUserPt != null) {
                val cy = yForMidi(activeUserPt.second).coerceIn(11f * density, plotH - 11f * density)
                pillPaint.color = android.graphics.Color.rgb(250, 204, 21)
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
                    PitchMath.midiToNoteName(activeUserPt.second),
                    yAxisW * 0.5f,
                    cy + 3.4f * density,
                    labelPaint
                )
            }

            if (hasWave) {
                sansPaint.textSize = 8.5f * density
                sansPaint.color = android.graphics.Color.argb(165, 255, 255, 255)
                drawContext.canvas.nativeCanvas.drawText("强弱", yAxisW * 0.5f, plotH + envH * 0.62f, sansPaint)
            }

            clipRect(yAxisW, 0f, size.width, size.height) {
                // 3. A–B 循环高亮幕布与底角 A/B 竖标
                if (abLoopRange != null && abLoopRange.second > abLoopRange.first + 0.5) {
                    val rawAx = xForTime(abLoopRange.first)
                    val rawBx = xForTime(abLoopRange.second)
                    val ax = max(yAxisW, rawAx)
                    val bx = min(size.width, rawBx)
                    if (bx > ax) {
                        drawRect(EMERALD_A.copy(alpha = 0.10f), Offset(ax, 0f), Size(bx - ax, plotH))
                    }
                    if (rawAx in yAxisW..size.width) {
                        drawLine(EMERALD_A, Offset(rawAx, 0f), Offset(rawAx, plotH), 2.0f * density, pathEffect = PathEffect.dashPathEffect(floatArrayOf(10f, 8f)))
                        pillPaint.color = android.graphics.Color.rgb(52, 211, 153)
                        drawContext.canvas.nativeCanvas.drawRoundRect(
                            RectF(rawAx - 9f * density, plotH - 19f * density, rawAx + 9f * density, plotH - 4f * density),
                            4f * density, 4f * density, pillPaint
                        )
                        labelPaint.textSize = 9.5f * density
                        labelPaint.color = android.graphics.Color.BLACK
                        labelPaint.isFakeBoldText = true
                        drawContext.canvas.nativeCanvas.drawText("A", rawAx, plotH - 8.2f * density, labelPaint)
                    }
                    if (rawBx in yAxisW..size.width) {
                        drawLine(PINK_B, Offset(rawBx, 0f), Offset(rawBx, plotH), 2.0f * density, pathEffect = PathEffect.dashPathEffect(floatArrayOf(10f, 8f)))
                        pillPaint.color = android.graphics.Color.rgb(244, 114, 182)
                        drawContext.canvas.nativeCanvas.drawRoundRect(
                            RectF(rawBx - 9f * density, plotH - 19f * density, rawBx + 9f * density, plotH - 4f * density),
                            4f * density, 4f * density, pillPaint
                        )
                        labelPaint.textSize = 9.5f * density
                        labelPaint.color = android.graphics.Color.WHITE
                        labelPaint.isFakeBoldText = true
                        drawContext.canvas.nativeCanvas.drawText("B", rawBx, plotH - 8.2f * density, labelPaint)
                    }
                }

                // 4. 💨 原唱换气点（气口）竖标
                if (showBreathCues && cueSheet.breathPoints.isNotEmpty()) {
                    for (b in cueSheet.breathPoints) {
                        if (b.time < startTime || b.time > endTime) continue
                        val bx = xForTime(b.time)
                        drawLine(
                            color = KTVColors.NeonCyan.copy(alpha = 0.42f),
                            start = Offset(bx, 38f * density),
                            end = Offset(bx, plotH - 4f * density),
                            strokeWidth = 1.2f * density,
                            pathEffect = PathEffect.dashPathEffect(floatArrayOf(6f, 8f))
                        )
                        val r = RectF(bx - 22f * density, 24f * density, bx + 22f * density, 39f * density)
                        pillPaint.color = android.graphics.Color.argb(225, 14, 116, 144)
                        pillStrokePaint.color = android.graphics.Color.argb(190, 125, 211, 252)
                        pillStrokePaint.strokeWidth = 0.9f * density
                        drawContext.canvas.nativeCanvas.drawRoundRect(r, 7.5f * density, 7.5f * density, pillPaint)
                        drawContext.canvas.nativeCanvas.drawRoundRect(r, 7.5f * density, 7.5f * density, pillStrokePaint)
                        sansPaint.textSize = 8.5f * density
                        sansPaint.color = android.graphics.Color.rgb(224, 242, 254)
                        drawContext.canvas.nativeCanvas.drawText("💨${b.shortLabel}", bx, 34.5f * density, sansPaint)
                    }
                }

                val hasActiveNoteNearNow = visibleNotes.any { displayTime in (it.startTime - 1.0)..(it.endTime + 1.0) }
                if (!hasActiveNoteNearNow && notes.isNotEmpty() && activeUserPt == null) {
                    bannerPaint.textSize = 11.5f * density
                    drawContext.canvas.nativeCanvas.drawText(
                        "♪ 背景音乐间奏 · 无需跟唱 ♪",
                        yAxisW + plotW * 0.5f,
                        plotH * 0.5f,
                        bannerPaint
                    )
                }

                // 5. 原唱目标音符条（按假声/强推/柔声样式 + 颤音/滑音/转音/顶音微标）
                val baseH = (if (isFullscreen) 14f else 12f) * density
                var lastBadgeRightX = -100f
                for (note in visibleNotes) {
                    val x1 = xForTime(note.startTime)
                    val x2 = xForTime(note.endTime)
                    val targetM = note.midiPitch + keyTransposeSemitones
                    val y = yForMidi(targetM)
                    val active = displayTime in note.startTime..note.endTime
                    val barW = max(6f * density, x2 - x1)
                    val cue = if (showExpressionCues) cueSheet.noteCues[VocalCueSheet.noteKey(note)] else null
                    val barH = when (cue?.dynamicLevel) {
                        VocalDynamicLevel.STRONG -> baseH + 2.5f * density
                        VocalDynamicLevel.SOFT -> baseH - 2.0f * density
                        else -> baseH
                    }
                    val rectTop = Offset(x1, y - barH * 0.5f)
                    val rectSize = Size(barW, barH)

                    when {
                        cue?.isFalsetto == true -> {
                            drawRoundRect(
                                color = if (active) FALSETTO_PURPLE.copy(alpha = 0.52f) else FALSETTO_PURPLE.copy(alpha = 0.28f),
                                topLeft = rectTop, size = rectSize, cornerRadius = CornerRadius(barH * 0.5f, barH * 0.5f)
                            )
                            drawRoundRect(
                                color = Color(0xFFE9D5FF),
                                topLeft = rectTop, size = rectSize, cornerRadius = CornerRadius(barH * 0.5f, barH * 0.5f),
                                style = Stroke(width = (if (active) 1.6f else 1.2f) * density, pathEffect = PathEffect.dashPathEffect(floatArrayOf(8f, 6f)))
                            )
                        }
                        cue?.dynamicLevel == VocalDynamicLevel.STRONG -> {
                            drawRoundRect(
                                color = if (active) STRONG_ORANGE.copy(alpha = 0.46f) else KTVColors.NeonCyan.copy(alpha = 0.36f),
                                topLeft = rectTop, size = rectSize, cornerRadius = CornerRadius(barH * 0.5f, barH * 0.5f)
                            )
                            drawRoundRect(
                                color = STRONG_ORANGE,
                                topLeft = rectTop, size = rectSize, cornerRadius = CornerRadius(barH * 0.5f, barH * 0.5f),
                                style = Stroke(width = (if (active) 1.8f else 1.3f) * density)
                            )
                        }
                        cue?.dynamicLevel == VocalDynamicLevel.SOFT -> {
                            drawRoundRect(
                                color = if (active) KTVColors.NeonCyan.copy(alpha = 0.40f) else Color.White.copy(alpha = 0.16f),
                                topLeft = rectTop, size = rectSize, cornerRadius = CornerRadius(barH * 0.5f, barH * 0.5f)
                            )
                            drawRoundRect(
                                color = KTVColors.NeonCyan.copy(alpha = 0.55f),
                                topLeft = rectTop, size = rectSize, cornerRadius = CornerRadius(barH * 0.5f, barH * 0.5f),
                                style = Stroke(width = 1.0f * density)
                            )
                        }
                        else -> {
                            drawRoundRect(
                                color = if (active) KTVColors.NeonCyan.copy(alpha = 0.54f) else KTVColors.NeonCyan.copy(alpha = 0.28f),
                                topLeft = rectTop, size = rectSize, cornerRadius = CornerRadius(barH * 0.5f, barH * 0.5f)
                            )
                            drawRoundRect(
                                color = if (active) KTVColors.NeonCyan.copy(alpha = 0.95f) else KTVColors.NeonCyan.copy(alpha = 0.58f),
                                topLeft = rectTop, size = rectSize, cornerRadius = CornerRadius(barH * 0.5f, barH * 0.5f),
                                style = Stroke(width = if (active) 2.2f else 1.4f)
                            )
                        }
                    }

                    if (barW >= 24f * density) {
                        labelPaint.textSize = (if (isFullscreen) 9.5f else 8.5f) * density
                        labelPaint.color = if (active) android.graphics.Color.WHITE else android.graphics.Color.argb(220, 255, 255, 255)
                        labelPaint.isFakeBoldText = true
                        drawContext.canvas.nativeCanvas.drawText(
                            PitchMath.midiToNoteName(targetM),
                            x1 + barW * 0.5f,
                            y + 3f * density,
                            labelPaint
                        )
                    }

                    val badgeText = cue?.primaryBadge
                    if (badgeText != null && barW >= 18f * density) {
                        val cx = x1 + barW * 0.5f
                        val bw = 42f * density
                        if (cx - bw * 0.5f > lastBadgeRightX + 4f * density) {
                            val by = max(44f * density, y - barH * 0.5f - 10f * density)
                            val bRect = RectF(cx - bw * 0.5f, by - 7.5f * density, cx + bw * 0.5f, by + 7.5f * density)
                            pillPaint.color = when {
                                cue.isFalsetto -> android.graphics.Color.argb(230, 126, 34, 206)
                                cue.isPeakNote -> android.graphics.Color.argb(230, 219, 39, 119)
                                cue.hasVibrato || cue.slideKind != VocalSlideKind.NONE -> android.graphics.Color.argb(230, 14, 116, 144)
                                cue.dynamicLevel == VocalDynamicLevel.SOFT -> android.graphics.Color.argb(230, 3, 105, 161)
                                else -> android.graphics.Color.argb(230, 194, 65, 12)
                            }
                            drawContext.canvas.nativeCanvas.drawRoundRect(bRect, 7.5f * density, 7.5f * density, pillPaint)
                            sansPaint.textSize = 8.5f * density
                            sansPaint.color = android.graphics.Color.WHITE
                            drawContext.canvas.nativeCanvas.drawText(badgeText, cx, by + 3f * density, sansPaint)
                            lastBadgeRightX = cx + bw * 0.5f
                        }
                    }
                }

                // 6. 纤细亮金黄实唱曲线 (2.0dp + 3.6dp 暗边)
                val darkOutline = Color(0xE00A0D1F)
                for (seg in segments) {
                    if (seg.size == 1) {
                        val pt = Offset(xForTime(seg[0].first), yForMidi(seg[0].second))
                        drawCircle(darkOutline, 3.2f * density, pt)
                        drawCircle(GOLDEN_YELLOW, 2.0f * density, pt)
                        continue
                    }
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
                    drawPath(path, darkOutline, style = Stroke(width = 3.6f * density, cap = StrokeCap.Round, join = StrokeJoin.Round))
                    drawPath(path, GOLDEN_YELLOW, style = Stroke(width = 2.0f * density, cap = StrokeCap.Round, join = StrokeJoin.Round))
                }

                // 7. 底部原唱强弱波浪带
                if (hasWave) {
                    drawRect(Color.Black.copy(alpha = 0.45f), Offset(yAxisW, plotH), Size(plotW, envH))
                    drawLine(Color.White.copy(alpha = 0.15f), Offset(yAxisW, plotH), Offset(size.width, plotH), 1f)
                    val midY = plotH + envH * 0.55f
                    var px = yAxisW
                    val stepPx = 4f * density
                    val barW = 2.2f * density
                    while (px < size.width) {
                        val t = startTime + ((px - yAxisW) / plotW).toDouble() * totalWin
                        val e = cueSheet.envelopeValue(t)
                        val bh = max(2f * density, e * (envH - 6f * density))
                        val col = when {
                            e > 0.72f -> STRONG_ORANGE.copy(alpha = 0.85f)
                            e > 0.42f -> KTVColors.NeonCyan.copy(alpha = 0.72f)
                            else -> FALSETTO_PURPLE.copy(alpha = 0.55f)
                        }
                        drawRect(col, Offset(px, midY - bh * 0.5f), Size(barW, bh))
                        px += stepPx
                    }
                }

                // 8. 播放头竖线 + 顶部可拖动圆点手柄
                drawLine(
                    if (scrubPreviewTime != null) GOLDEN_YELLOW else Color.White.copy(alpha = 0.82f),
                    Offset(playheadX, 0f),
                    Offset(playheadX, size.height),
                    if (scrubPreviewTime != null) 3.0f * density else 2.0f * density
                )
                if (onSeek != null) {
                    val hr = (if (scrubPreviewTime != null) 6.5f else 5.0f) * density
                    drawCircle(Color.White, hr + 1.4f * density, Offset(playheadX, hr + 3f * density))
                    drawCircle(GOLDEN_YELLOW, hr, Offset(playheadX, hr + 3f * density))
                }

                // 9. 实时发声亮点 + 横向虚线 + 浮动 Key 徽章
                if (activeUserPt != null) {
                    val cy = yForMidi(activeUserPt.second)
                    drawLine(
                        color = GOLDEN_YELLOW.copy(alpha = 0.75f),
                        start = Offset(yAxisW, cy),
                        end = Offset(playheadX, cy),
                        strokeWidth = 2f,
                        pathEffect = PathEffect.dashPathEffect(floatArrayOf(8f, 6f))
                    )
                    drawCircle(GOLDEN_YELLOW.copy(alpha = 0.42f), 8.5f * density, Offset(playheadX, cy))
                    drawCircle(Color.White, 4.2f * density, Offset(playheadX, cy))

                    val cents = PitchMath.centsFromNearestSemitone(activeUserPt.second)
                    val tag = "${PitchMath.midiToNoteName(activeUserPt.second)} ${String.format("%+.0f¢", cents)}"
                    val bx = min(size.width - 38f * density, playheadX + 42f * density)
                    val by = (cy - 16f * density).coerceIn(14f * density, plotH - 14f * density)
                    val rect = RectF(bx - 32f * density, by - 9f * density, bx + 32f * density, by + 9f * density)
                    pillPaint.color = android.graphics.Color.argb(215, 0, 0, 0)
                    pillStrokePaint.color = android.graphics.Color.rgb(250, 204, 21)
                    pillStrokePaint.strokeWidth = 1.2f * density
                    drawContext.canvas.nativeCanvas.drawRoundRect(rect, 6f * density, 6f * density, pillPaint)
                    drawContext.canvas.nativeCanvas.drawRoundRect(rect, 6f * density, 6f * density, pillStrokePaint)
                    labelPaint.textSize = 9.5f * density
                    labelPaint.color = android.graphics.Color.rgb(250, 204, 21)
                    labelPaint.isFakeBoldText = true
                    drawContext.canvas.nativeCanvas.drawText(tag, bx, by + 3.2f * density, labelPaint)
                }
            }
        }

        // 左右拖动进度时的中央实时时间预览
        scrubPreviewTime?.let { preview ->
            val diff = preview - currentTime
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                modifier = Modifier
                    .align(Alignment.Center)
                    .clip(RoundedCornerShape(12.dp))
                    .background(Color.Black.copy(alpha = 0.84f))
                    .border(1.dp, GOLDEN_YELLOW.copy(alpha = 0.75f), RoundedCornerShape(12.dp))
                    .padding(horizontal = 14.dp, vertical = 8.dp)
            ) {
                val s = preview.toInt().coerceAtLeast(0)
                Text("${s / 60}:${String.format("%02d", s % 60)}", fontSize = 18.sp, fontWeight = FontWeight.Black, color = GOLDEN_YELLOW)
                Text(
                    String.format("%s%.1fs", if (diff >= 0) "+" else "", diff),
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White.copy(alpha = 0.9f)
                )
            }
        }

        // 右上角紧凑工具条（归位 / 气口 / 唱法 / 全屏 — 无多余提示字）
        Row(
            horizontalArrangement = Arrangement.spacedBy(5.dp),
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier
                .align(Alignment.TopEnd)
                .padding(6.dp)
        ) {
            if (abs(manualVerticalShift) > 1.0) {
                Text(
                    "🎯 归位",
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.Black,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(KTVColors.NeonCyan)
                        .clickable { manualVerticalShift = 0.0 }
                        .padding(horizontal = 7.dp, vertical = 4.dp)
                )
            }

            if (onToggleBreathCues != null) {
                Text(
                    "💨 气口",
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = if (showBreathCues) KTVColors.NeonCyan else Color.White.copy(alpha = 0.7f),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(if (showBreathCues) KTVColors.NeonCyan.copy(alpha = 0.24f) else Color.Black.copy(alpha = 0.58f))
                        .border(0.8.dp, if (showBreathCues) KTVColors.NeonCyan.copy(alpha = 0.75f) else Color.White.copy(alpha = 0.22f), CircleShape)
                        .clickable { onToggleBreathCues() }
                        .padding(horizontal = 7.dp, vertical = 4.dp)
                )
            }

            if (onToggleExpressionCues != null) {
                Text(
                    "✨ 唱法",
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = if (showExpressionCues) Color(0xFFE9D5FF) else Color.White.copy(alpha = 0.7f),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(if (showExpressionCues) FALSETTO_PURPLE.copy(alpha = 0.28f) else Color.Black.copy(alpha = 0.58f))
                        .border(0.8.dp, if (showExpressionCues) FALSETTO_PURPLE.copy(alpha = 0.8f) else Color.White.copy(alpha = 0.22f), CircleShape)
                        .clickable { onToggleExpressionCues() }
                        .padding(horizontal = 7.dp, vertical = 4.dp)
                )
            }

            if (onToggleFullscreen != null) {
                Text(
                    if (isFullscreen) "✕ 退出" else "⛶ 全屏",
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.Black.copy(alpha = 0.68f))
                        .border(0.8.dp, Color.White.copy(alpha = 0.28f), CircleShape)
                        .clickable { onToggleFullscreen() }
                        .padding(horizontal = 8.dp, vertical = 4.dp)
                )
            }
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
    if (userFrames.isEmpty()) return emptyList()
    var lo = 0
    var hi = userFrames.size
    while (lo < hi) {
        val mid = (lo + hi) ushr 1
        if (userFrames[mid].time < startTime) lo = mid + 1 else hi = mid
    }
    val sIdx = lo
    lo = sIdx
    hi = userFrames.size
    while (lo < hi) {
        val mid = (lo + hi) ushr 1
        if (userFrames[mid].time <= endTime) lo = mid + 1 else hi = mid
    }
    val eIdx = lo
    if (sIdx >= eIdx) return emptyList()

    val rawSegs = ArrayList<List<Pair<Double, Double>>>()
    var cur = ArrayList<Pair<Double, Double>>()
    for (idx in sIdx until eIdx) {
        val fr = userFrames[idx]
        if (!fr.isVoiced || fr.midi <= 0.0) continue
        var displayMidi = fr.midi
        if (allowOctaveShift) {
            val tn = visibleNotes.firstOrNull { fr.time in (it.startTime - 0.15)..(it.endTime + 0.15) }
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
        if (last != null && ((fr.time - last.first) > 0.18 || abs(displayMidi - last.second) > 3.8)) {
            if (cur.isNotEmpty()) rawSegs.add(cur)
            cur = ArrayList()
        }
        cur.add(fr.time to displayMidi)
    }
    if (cur.isNotEmpty()) rawSegs.add(cur)

    return rawSegs.map { seg ->
        val n = seg.size
        if (n < 3) return@map seg
        val med = DoubleArray(n)
        for (i in 0 until n) {
            val l = max(0, i - 1)
            val r = min(n - 1, i + 1)
            val win = ArrayList<Double>(r - l + 1)
            for (k in l..r) win.add(seg[k].second)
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
