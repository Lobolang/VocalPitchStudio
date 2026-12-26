package com.vocalpitchstudio.app.ui

import android.media.AudioAttributes
import android.media.MediaPlayer
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vocalpitchstudio.app.audio.SongLibraryRepository
import com.vocalpitchstudio.app.model.PhraseEvaluation
import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.PitchMath
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.VocalReport
import kotlinx.coroutines.delay
import java.io.File
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

private enum class ReviewSource { MINE, ORIGINAL }
private val REPORT_ORANGE = Color(0xFFFB923C)

/**
 * Android v1.3 吸顶固定双轨对比复盘页：
 * - Tab 0「🎧 逐句音高复盘」：顶部永久固定双轨音高对比曲线（全音名 CDEFGAB 双向拖动 + 原唱/我的独立显隐开关），
 *   底部逐句列表独立 LazyColumn 滚动，下拉到任意一句都始终看得见上方音高曲线实时同步走！
 * - Tab 1「📊 六维雷达与建议」：综合评级、声音画像、6 维雷达图与 AI 诊断建议。
 */
@Composable
fun VocalReportScreen(
    report: VocalReport,
    reference: ReferenceAnalysis?,
    repo: SongLibraryRepository,
    tempUserWavFile: File? = null,
    onBack: () -> Unit
) {
    val hasTempMine = tempUserWavFile?.exists() == true
    val origVocalsFile = repo.vocalsFile(report.songId).takeIf { it.exists() }

    var selectedTab by remember { mutableIntStateOf(0) } // 0 = 逐句复盘(吸顶), 1 = 六维雷达
    var showOriginal by remember { mutableStateOf(true) }
    var showMine by remember { mutableStateOf(true) }

    var player by remember { mutableStateOf<MediaPlayer?>(null) }
    var activePhraseIdx by remember { mutableStateOf<Int?>(null) }
    var activeSource by remember { mutableStateOf<ReviewSource?>(null) }
    var playbackTime by remember { mutableStateOf<Double?>(null) }
    var focusTime by remember { mutableStateOf<Double?>(null) }
    var endLimitSec by remember { mutableDoubleStateOf(0.0) }

    fun stopPlayback() {
        runCatching { player?.stop(); player?.release() }
        player = null
        activePhraseIdx = null
        activeSource = null
    }

    fun togglePlay(phrase: PhraseEvaluation, source: ReviewSource) {
        if (activePhraseIdx == phrase.phraseIndex && activeSource == source) {
            stopPlayback()
            return
        }
        stopPlayback()
        val file = when (source) {
            ReviewSource.MINE -> tempUserWavFile
            ReviewSource.ORIGINAL -> origVocalsFile
        } ?: return
        if (!file.exists()) return

        try {
            val mp = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build()
                )
                setDataSource(file.absolutePath)
                setVolume(1.0f, 1.0f)
                prepare()
            }
            val startMs = max(0, (phrase.startTime * 1000.0).toInt())
            val durSec = mp.duration / 1000.0
            if (startMs >= mp.duration) {
                mp.release()
                return
            }
            mp.seekTo(startMs)
            mp.start()
            player = mp
            activePhraseIdx = phrase.phraseIndex
            activeSource = source
            endLimitSec = min(durSec, phrase.endTime + 0.35)
            focusTime = phrase.startTime
            playbackTime = phrase.startTime
        } catch (_: Exception) {
            stopPlayback()
        }
    }

    LaunchedEffect(activeSource, activePhraseIdx) {
        while (activeSource != null) {
            val mp = player
            if (mp == null || !mp.isPlaying) {
                stopPlayback()
                break
            }
            val t = mp.currentPosition / 1000.0
            playbackTime = t
            if (t >= endLimitSec) {
                stopPlayback()
                break
            }
            delay(33L)
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            stopPlayback()
            repo.deleteTemporaryReviewFile(tempUserWavFile)
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(KTVColors.BackgroundBrush)
            .padding(horizontal = 14.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        // 顶部返回 + 紧凑总分摘要
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Text(
                "‹ 返回",
                fontSize = 15.sp,
                fontWeight = FontWeight.Bold,
                color = KTVColors.NeonCyan,
                modifier = Modifier.clickable { onBack() }
            )
            Text(
                report.grade,
                fontSize = 26.sp,
                fontWeight = FontWeight.Black,
                color = KTVColors.colorForGrade(report.grade)
            )
            Column(modifier = Modifier.weight(1f)) {
                Text(report.title, fontSize = 14.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(
                    "总分 ${report.totalScore} · 音准 ${report.dimensions.pitch.toInt()} · 节奏 ${report.dimensions.rhythm.toInt()}",
                    fontSize = 10.5.sp,
                    color = KTVColors.TextSecondary
                )
            }
            Text(
                if (hasTempMine) "退出即删录音" else "仅原唱对比",
                fontSize = 9.5.sp,
                fontWeight = FontWeight.Bold,
                color = KTVColors.NeonCyan,
                modifier = Modifier
                    .clip(CircleShape)
                    .background(KTVColors.NeonCyan.copy(alpha = 0.16f))
                    .padding(horizontal = 8.dp, vertical = 4.dp)
            )
        }

        // 双 Tab 切换器
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(11.dp))
                .background(Color.Black.copy(alpha = 0.35f))
                .padding(3.dp),
            horizontalArrangement = Arrangement.spacedBy(4.dp)
        ) {
            ReportTabPill("🎧 逐句音高复盘", selectedTab == 0, Modifier.weight(1f)) { selectedTab = 0 }
            ReportTabPill("📊 六维雷达与建议", selectedTab == 1, Modifier.weight(1f)) { selectedTab = 1 }
        }

        if (selectedTab == 0) {
            // === Tab 0：顶部永久吸顶双轨曲线 + 下方独立滚动逐句列表 ===
            GlassCard(modifier = Modifier.fillMaxWidth()) {
                Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
                    // 原唱/我的显隐开关 + 停止按钮
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            TrackTogglePill(
                                label = if (showOriginal) "✓ 原唱(蓝带)" else "○ 原唱(蓝带)",
                                active = showOriginal,
                                color = KTVColors.NeonCyan
                            ) { showOriginal = !showOriginal }
                            TrackTogglePill(
                                label = if (showMine) "✓ 我的(暖橙)" else "○ 我的(暖橙)",
                                active = showMine,
                                color = REPORT_ORANGE
                            ) { showMine = !showMine }
                        }
                        if (activeSource != null) {
                            Text(
                                "■ 停止",
                                fontSize = 11.5.sp,
                                fontWeight = FontWeight.Bold,
                                color = KTVColors.NeonRed,
                                modifier = Modifier.clickable { stopPlayback() }
                            )
                        }
                    }

                    // 实时音高对比读数条
                    val curT = playbackTime ?: focusTime ?: 0.0
                    val rf = findNearestVoiced(reference?.frames.orEmpty(), curT)
                    val uf = findNearestVoiced(report.userFrames, curT)
                    val rName = rf?.let { PitchMath.midiToNoteName(it.midi) } ?: "--"
                    val uName = uf?.let { PitchMath.midiToNoteName(it.midi) } ?: "--"
                    val centStr = if (rf != null && uf != null) {
                        val diff = ((uf.midi - report.octaveShiftSemitones) - rf.midi) * 100.0
                        String.format("%+.0f¢", diff)
                    } else "--"

                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(9.dp))
                            .background(Color.Black.copy(alpha = 0.42f))
                            .border(1.dp, KTVColors.NeonCyan.copy(alpha = 0.32f), RoundedCornerShape(9.dp))
                            .padding(horizontal = 10.dp, vertical = 6.dp),
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text("原唱 $rName", fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                            Text("vs", fontSize = 11.5.sp, color = KTVColors.TextSecondary)
                            Text("我 $uName", fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = REPORT_ORANGE)
                        }
                        Text("偏差 $centStr · ${String.format("%.1fs", curT)}", fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonAmber)
                    }

                    InteractivePitchTimeline(
                        frames = report.userFrames,
                        referenceFrames = reference?.frames.orEmpty(),
                        referenceNotes = reference?.phrases?.flatMap { it.notes }.orEmpty(),
                        isLive = false,
                        octaveShiftSemitones = report.octaveShiftSemitones,
                        focusTime = focusTime,
                        playbackTime = playbackTime,
                        showOriginal = showOriginal,
                        showMine = showMine,
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(210.dp)
                    )
                }
            }

            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Text("逐句听音对比（下方独立滚动，上方曲线始终固定）", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                Text("共 ${report.phrases.size} 句", fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
            }

            // 独立滚动逐句列表
            LazyColumn(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f),
                verticalArrangement = Arrangement.spacedBy(9.dp)
            ) {
                items(report.phrases, key = { it.phraseIndex }) { ph ->
                    val isMine = activePhraseIdx == ph.phraseIndex && activeSource == ReviewSource.MINE
                    val isOrig = activePhraseIdx == ph.phraseIndex && activeSource == ReviewSource.ORIGINAL
                    val isActive = isMine || isOrig

                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(13.dp))
                            .background(if (isActive) KTVColors.NeonAmber.copy(alpha = 0.10f) else KTVColors.CardBg)
                            .border(
                                1.dp,
                                if (isActive) KTVColors.NeonAmber.copy(alpha = 0.6f) else KTVColors.CardBorder,
                                RoundedCornerShape(13.dp)
                            )
                            .padding(11.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            Text(
                                if (ph.lyric.isBlank()) "第 ${ph.phraseIndex + 1} 乐句" else "${ph.phraseIndex + 1}. ${ph.lyric}",
                                fontSize = 13.5.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = Color.White,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f)
                            )
                            Text(
                                "${ph.score.roundToInt()} ${ph.rating}",
                                fontSize = 12.5.sp,
                                fontWeight = FontWeight.Bold,
                                color = KTVColors.colorForRating(ph.rating)
                            )
                        }
                        Text(
                            "${String.format("%.1fs–%.1fs", ph.startTime, ph.endTime)} · 音准 ${String.format("%+.0f¢", ph.signedCentBias)} · 进唱 ${String.format("%+.0fms", ph.onsetOffsetMs)} · ${ph.feedback}",
                            fontSize = 10.5.sp,
                            color = if (ph.score < 75) KTVColors.NeonAmber else KTVColors.TextSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                            if (hasTempMine) {
                                CompareActionButton(
                                    text = if (isMine) "■ 停止(我的)" else "▶ 听我的",
                                    active = isMine,
                                    color = REPORT_ORANGE,
                                    modifier = Modifier.weight(1f),
                                    onClick = { togglePlay(ph, ReviewSource.MINE) }
                                )
                            }
                            if (origVocalsFile != null) {
                                CompareActionButton(
                                    text = if (isOrig) "■ 停止(原唱)" else "▶ 听原唱",
                                    active = isOrig,
                                    color = KTVColors.NeonCyan,
                                    modifier = Modifier.weight(1f),
                                    onClick = { togglePlay(ph, ReviewSource.ORIGINAL) }
                                )
                            }
                            Box(
                                modifier = Modifier
                                    .clip(RoundedCornerShape(9.dp))
                                    .background(Color.White.copy(alpha = 0.09f))
                                    .clickable {
                                        focusTime = ph.startTime
                                        if (activeSource == null) playbackTime = ph.startTime
                                    }
                                    .padding(horizontal = 12.dp, vertical = 7.dp)
                            ) {
                                Text("定位", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = Color.White)
                            }
                        }
                    }
                }
            }
        } else {
            // === Tab 1：六维总览雷达图与 AI 诊断建议 ===
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(14.dp)
            ) {
                GlassCard(modifier = Modifier.fillMaxWidth()) {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            report.personaTags.take(4).forEach { tag ->
                                Text(
                                    tag,
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = Color.White,
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .background(KTVColors.NeonPink.copy(alpha = 0.22f))
                                        .padding(horizontal = 10.dp, vertical = 4.dp)
                                )
                            }
                        }
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            MiniMetric("有效音域", "${report.lowestNote ?: "--"} ~ ${report.highestNote ?: "--"}", Modifier.weight(1f))
                            MiniMetric("颤音/滑音", "${report.vibratoCount}次 / ${report.glissandoCount}次", Modifier.weight(1f))
                            MiniMetric("对齐/八度", "${report.estimatedLatencyMs.toInt()}ms / ${report.octaveShiftSemitones}", Modifier.weight(1f))
                        }
                    }
                }

                GlassCard(modifier = Modifier.fillMaxWidth()) {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text("六维唱功能力雷达", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White)
                        RadarChart(dimensions = report.dimensions, modifier = Modifier.fillMaxWidth().height(235.dp))
                    }
                }

                GlassCard(modifier = Modifier.fillMaxWidth()) {
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text("✨ 声乐诊断与提升建议", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                        report.summaryAdvice.forEach { tip ->
                            Text("• $tip", fontSize = 13.sp, color = Color.White.copy(alpha = 0.9f))
                        }
                    }
                }
                Spacer(Modifier.height(12.dp))
            }
        }
    }
}

@Composable
private fun ReportTabPill(text: String, selected: Boolean, modifier: Modifier, onClick: () -> Unit) {
    Box(
        modifier = modifier
            .clip(RoundedCornerShape(8.dp))
            .background(if (selected) KTVColors.AccentBrush else androidx.compose.ui.graphics.SolidColor(Color.Transparent))
            .clickable { onClick() }
            .padding(vertical = 7.dp),
        contentAlignment = Alignment.Center
    ) {
        Text(
            text,
            fontSize = 12.sp,
            fontWeight = FontWeight.Bold,
            color = if (selected) Color.White else KTVColors.TextSecondary
        )
    }
}

@Composable
private fun TrackTogglePill(label: String, active: Boolean, color: Color, onClick: () -> Unit) {
    Text(
        label,
        fontSize = 10.5.sp,
        fontWeight = FontWeight.Bold,
        color = if (active) color else KTVColors.TextSecondary,
        modifier = Modifier
            .clip(CircleShape)
            .background(if (active) color.copy(alpha = 0.22f) else Color.White.copy(alpha = 0.08f))
            .clickable { onClick() }
            .padding(horizontal = 9.dp, vertical = 4.dp)
    )
}

@Composable
private fun MiniMetric(title: String, value: String, modifier: Modifier) {
    Column(
        modifier = modifier
            .clip(RoundedCornerShape(10.dp))
            .background(Color.White.copy(alpha = 0.06f))
            .padding(8.dp)
    ) {
        Text(title, fontSize = 10.sp, color = KTVColors.TextSecondary)
        Text(value, fontSize = 12.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun CompareActionButton(
    text: String,
    active: Boolean,
    color: Color,
    modifier: Modifier,
    onClick: () -> Unit
) {
    Box(
        modifier = modifier
            .clip(RoundedCornerShape(9.dp))
            .background(if (active) color else color.copy(alpha = 0.22f))
            .clickable { onClick() }
            .padding(vertical = 7.dp),
        contentAlignment = Alignment.Center
    ) {
        Text(
            text,
            fontSize = 11.sp,
            fontWeight = FontWeight.Bold,
            color = if (active) Color.Black else color
        )
    }
}

private fun findNearestVoiced(frames: List<PitchFrame>, time: Double): PitchFrame? {
    if (frames.isEmpty()) return null
    var lo = 0
    var hi = frames.lastIndex
    while (lo < hi) {
        val mid = (lo + hi) / 2
        if (frames[mid].time < time) lo = mid + 1 else hi = mid
    }
    var best: PitchFrame? = null
    var bestDist = 0.14
    for (idx in max(0, lo - 1)..min(frames.lastIndex, lo + 1)) {
        val fr = frames[idx]
        val d = abs(fr.time - time)
        if (fr.isVoiced && fr.midi > 0 && d < bestDist) {
            bestDist = d
            best = fr
        }
    }
    return best
}