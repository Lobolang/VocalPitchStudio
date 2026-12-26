package com.vocalpitchstudio.app.ui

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
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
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

    var player by remember { mutableStateOf<MediaPlayer?>(null) }
    var activePhraseIdx by remember { mutableStateOf<Int?>(null) }
    var activeSource by remember { mutableStateOf<ReviewSource?>(null) }
    var playbackTime by remember { mutableStateOf<Double?>(null) }
    var focusTime by remember { mutableStateOf<Double?>(null) }
    var endLimitSec by remember { mutableDoubleStateOf(0.0) }

    fun stopPlayback() {
        try { player?.stop(); player?.release() } catch (_: Exception) {}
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
                setDataSource(file.absolutePath)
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

    // 30fps 同步驱动上方双轨曲线黄色播放头与实时音高标牌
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
            // 严格隐私保护：离开报告页立即物理删除临时个人干声文件
            repo.deleteTemporaryReviewFile(tempUserWavFile)
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(KTVColors.BackgroundBrush)
            .verticalScroll(rememberScrollState())
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        // 顶部返回栏
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Text(
                "‹ 返回",
                fontSize = 16.sp,
                fontWeight = FontWeight.Bold,
                color = KTVColors.NeonCyan,
                modifier = Modifier.clickable { onBack() }
            )
            Text(
                if (hasTempMine) "退出自动删临时录音" else "仅保留原唱对比",
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = KTVColors.NeonPink,
                modifier = Modifier
                    .clip(CircleShape)
                    .background(KTVColors.NeonPink.copy(alpha = 0.18f))
                    .padding(horizontal = 9.dp, vertical = 4.dp)
            )
        }

        // 1. 评级英雄卡
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("声乐小助手 · 多维唱功报告", fontSize = 11.sp, color = KTVColors.TextSecondary)
                Text(report.title, fontSize = 19.sp, fontWeight = FontWeight.Bold, color = Color.White)
                Row(verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text(report.grade, fontSize = 48.sp, fontWeight = FontWeight.Black, color = KTVColors.colorForGrade(report.grade))
                    Text("${report.totalScore} 分", fontSize = 22.sp, fontWeight = FontWeight.Bold, color = Color.White)
                }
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

        // 2. 边听边看双轨音高对比曲线 + 实时音高读数栏
        if (report.userFrames.isNotEmpty() || !reference?.frames.isNullOrEmpty()) {
            GlassCard(modifier = Modifier.fillMaxWidth()) {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                        Text("双轨音高对比 (C1–C6)", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White)
                        if (activeSource != null) {
                            Text("停止", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonRed, modifier = Modifier.clickable { stopPlayback() })
                        }
                    }

                    // 实时音高对比读数栏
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
                            .clip(RoundedCornerShape(10.dp))
                            .background(Color.Black.copy(alpha = 0.42f))
                            .border(1.dp, KTVColors.NeonCyan.copy(alpha = 0.35f), RoundedCornerShape(10.dp))
                            .padding(horizontal = 10.dp, vertical = 7.dp),
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Text("原唱 $rName  vs  我 $uName", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                        Text("$centStr · ${String.format("%.1fs", curT)}", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonAmber)
                    }

                    InteractivePitchTimeline(
                        frames = report.userFrames,
                        referenceFrames = reference?.frames.orEmpty(),
                        referenceNotes = reference?.phrases?.flatMap { it.notes }.orEmpty(),
                        isLive = false,
                        octaveShiftSemitones = report.octaveShiftSemitones,
                        focusTime = focusTime,
                        playbackTime = playbackTime,
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(225.dp)
                    )
                    Text("━ 蓝：原唱曲线   ━ 粉：我的曲线   ┃ 黄：播放进度", fontSize = 10.sp, color = KTVColors.TextSecondary)
                }
            }
        }

        // 3. 逐句听音对比（听我的 / 听原唱 / 看曲线）
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("逐句听音对比复盘", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White)
                report.phrases.forEach { ph ->
                    val isMine = activePhraseIdx == ph.phraseIndex && activeSource == ReviewSource.MINE
                    val isOrig = activePhraseIdx == ph.phraseIndex && activeSource == ReviewSource.ORIGINAL
                    Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            Text(
                                ph.lyric.ifBlank { "第 ${ph.phraseIndex + 1} 乐句" },
                                fontSize = 14.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = Color.White,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f)
                            )
                            Text(
                                "${ph.score.roundToInt()} ${ph.rating}",
                                fontSize = 13.sp,
                                fontWeight = FontWeight.Bold,
                                color = KTVColors.colorForRating(ph.rating)
                            )
                        }
                        Text(
                            "${String.format("%.1fs–%.1fs", ph.startTime, ph.endTime)} · 音准 ${String.format("%+.0f¢", ph.signedCentBias)} · 进唱 ${String.format("%+.0fms", ph.onsetOffsetMs)} · ${ph.feedback}",
                            fontSize = 11.sp,
                            color = if (ph.score < 75) KTVColors.NeonAmber else KTVColors.TextSecondary
                        )
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            if (hasTempMine) {
                                CompareActionButton(
                                    text = if (isMine) "■ 停止(我的)" else "▶ 听我的",
                                    active = isMine,
                                    color = KTVColors.NeonPink,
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
                                Text("看曲线", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = Color.White)
                            }
                        }
                    }
                    HorizontalDivider(color = Color.White.copy(alpha = 0.08f))
                }
            }
        }

        // 4. 6 维雷达图
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("六维唱功能力雷达", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White)
                RadarChart(dimensions = report.dimensions, modifier = Modifier.fillMaxWidth().height(235.dp))
            }
        }

        // 5. 诊断建议
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text("✨ 声乐诊断与提升建议", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                report.summaryAdvice.forEach { tip ->
                    Text("• $tip", fontSize = 13.sp, color = Color.White.copy(alpha = 0.9f))
                }
            }
        }
        Spacer(Modifier.height(16.dp))
    }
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
