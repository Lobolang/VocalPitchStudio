package com.vocalpitchstudio.app.ui

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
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
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vocalpitchstudio.app.audio.AndroidRoutingMode
import com.vocalpitchstudio.app.audio.AudioEngineController
import com.vocalpitchstudio.app.audio.ScoringConfig
import com.vocalpitchstudio.app.audio.SongLibraryRepository
import com.vocalpitchstudio.app.audio.VocalScoringEngine
import com.vocalpitchstudio.app.model.LRCLyrics
import com.vocalpitchstudio.app.model.PitchMath
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.SongPackage
import com.vocalpitchstudio.app.model.VocalReport
import kotlinx.coroutines.launch
import java.io.File
import java.util.UUID

@Composable
fun SingStudioScreen(
    song: SongPackage,
    audio: AudioEngineController,
    repo: SongLibraryRepository,
    onRequestMicAndRun: (() -> Unit) -> Unit,
    onClose: () -> Unit,
    onFinishedReport: (VocalReport, ReferenceAnalysis?, File?) -> Unit
) {
    val scope = rememberCoroutineScope()
    var analysis by remember { mutableStateOf(repo.loadAnalysis(song.id)) }
    var lyrics by remember { mutableStateOf<LRCLyrics?>(repo.loadLyrics(song.id)) }
    var allowOctaveShift by remember { mutableStateOf(true) }

    val isRunning by audio.isRunning.collectAsState()
    val isPlayingSong by audio.isPlayingSong.collectAsState()
    val isPaused by audio.isPaused.collectAsState()
    val currentTime by audio.currentTime.collectAsState()
    val songDuration by audio.songDuration.collectAsState()
    val currentFrame by audio.currentFrame.collectAsState()
    val history by audio.pitchHistory.collectAsState()
    val routingMode by audio.routingMode.collectAsState()
    val isBgmOn by audio.isAccompanimentEnabled.collectAsState()
    val isGuideOn by audio.isGuideVocalEnabled.collectAsState()
    val bgmVolume by audio.accompanimentVolume.collectAsState()
    val pitchShift by audio.pitchShiftSemitones.collectAsState()
    val playbackRate by audio.playbackRate.collectAsState()

    var lastScoredPhrase by remember { mutableIntStateOf(-1) }
    var liveRating by remember { mutableStateOf<String?>(null) }
    var liveScore by remember { mutableDoubleStateOf(0.0) }
    var combo by remember { mutableIntStateOf(0) }
    var tempReviewFile by remember { mutableStateOf<File?>(null) }
    var navigatedToReport by remember { mutableStateOf(false) }

    val lrcPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            scope.launch {
                repo.attachLrc(uri, song)
                lyrics = repo.loadLyrics(song.id)
                analysis = repo.loadAnalysis(song.id)
            }
        }
    }

    fun finishAndScore() {
        val frames = audio.stop()
        val ref = analysis ?: return
        val report = VocalScoringEngine.evaluatePerformance(
            reference = ref,
            userFrames = frames,
            config = ScoringConfig(allowOctaveShift = allowOctaveShift, keyTransposeSemitones = pitchShift.toDouble())
        )
        repo.saveReport(report)
        navigatedToReport = true
        onFinishedReport(report, ref, tempReviewFile)
    }

    LaunchedEffect(currentTime, isPaused) {
        if (isPaused) return@LaunchedEffect
        val phrases = analysis?.phrases ?: return@LaunchedEffect
        val done = phrases.lastOrNull { it.endTime <= currentTime - 0.1 && it.index > lastScoredPhrase }
        if (done != null) {
            lastScoredPhrase = done.index
            val (sc, rt) = VocalScoringEngine.evaluateRealtimePhrase(
                done, history, pitchShift.toDouble(), allowOctaveShift
            )
            liveScore = sc
            liveRating = rt
            combo = if (rt == "Perfect" || rt == "Great") combo + 1 else 0
        }
        if (isPlayingSong && songDuration > 1.0 && currentTime >= songDuration - 0.15) {
            finishAndScore()
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            if (audio.isRunning.value) audio.stop()
            if (!navigatedToReport) repo.deleteTemporaryReviewFile(tempReviewFile)
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(KTVColors.BackgroundBrush)
            .padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        // 1. 顶部信息 + 导入LRC + 收音模式切换
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Text(
                "✕",
                fontSize = 20.sp,
                color = Color.White.copy(alpha = 0.8f),
                modifier = Modifier
                    .clickable {
                        audio.stop()
                        repo.deleteTemporaryReviewFile(tempReviewFile)
                        onClose()
                    }
                    .padding(4.dp)
            )
            Column(modifier = Modifier.weight(1f)) {
                Text(song.title, fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val noteStr = if (currentFrame.isVoiced) "当前 ${PitchMath.midiToNoteName(currentFrame.midi)}" else "等待发声"
                Text("${song.estimatedKey} · $noteStr", fontSize = 11.sp, color = KTVColors.NeonCyan)
            }
            Text(
                if (lyrics == null) "🔍 搜词" else "换LRC",
                fontSize = 11.sp,
                fontWeight = FontWeight.Bold,
                color = KTVColors.NeonCyan,
                maxLines = 1,
                modifier = Modifier
                    .clip(CircleShape)
                    .background(KTVColors.NeonCyan.copy(alpha = 0.2f))
                    .clickable {
                        if (lyrics == null) {
                            scope.launch {
                                val ok = repo.searchOnlineLyrics(song)
                                if (ok) {
                                    lyrics = repo.loadLyrics(song.id)
                                    analysis = repo.loadAnalysis(song.id)
                                } else {
                                    lrcPicker.launch(arrayOf("*/*"))
                                }
                            }
                        } else {
                            lrcPicker.launch(arrayOf("*/*"))
                        }
                    }
                    .padding(horizontal = 9.dp, vertical = 5.dp)
            )
            Text(
                if (routingMode == AndroidRoutingMode.SPEAKER_AEC) "🔊 防串音" else "🎧 耳机",
                fontSize = 11.sp,
                fontWeight = FontWeight.Bold,
                color = if (routingMode == AndroidRoutingMode.SPEAKER_AEC) KTVColors.NeonGreen else KTVColors.NeonPink,
                maxLines = 1,
                modifier = Modifier
                    .clip(CircleShape)
                    .background((if (routingMode == AndroidRoutingMode.SPEAKER_AEC) KTVColors.NeonGreen else KTVColors.NeonPink).copy(alpha = 0.18f))
                    .clickable(enabled = !isRunning) {
                        val next = if (routingMode == AndroidRoutingMode.HEADPHONE) AndroidRoutingMode.SPEAKER_AEC else AndroidRoutingMode.HEADPHONE
                        audio.setRoutingMode(next)
                    }
                    .padding(horizontal = 9.dp, vertical = 5.dp)
            )
        }

        // 2. 同步滚动歌词卡（自动标注背景音乐间奏倒计时，无需跟唱）
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(modifier = Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
                val phrases = analysis?.phrases.orEmpty()
                val inVocalPhrase = phrases.any { currentTime in (it.startTime - 0.5)..(it.endTime + 0.4) }
                val nextPhrase = phrases.firstOrNull { it.startTime > currentTime + 0.5 }
                val lrc = lyrics

                if (lrc != null && lrc.lines.isNotEmpty()) {
                    val activeIdx = lrc.activeLineIndex(currentTime)
                    val cur = activeIdx?.let { lrc.lines[it].text } ?: ""
                    val nxt = activeIdx?.let { lrc.lines.getOrNull(it + 1)?.text } ?: (lrc.lines.firstOrNull()?.text ?: "")

                    if (!inVocalPhrase && isRunning) {
                        val waitSec = nextPhrase?.let { kotlin.math.ceil(it.startTime - currentTime).toInt().coerceAtLeast(1) }
                        Text(
                            if (waitSec != null) "♪ 背景音乐间奏 · 无需跟唱 (${waitSec}s 后进唱) ♪" else "♪ 间奏 / 尾奏 · 无需跟唱 ♪",
                            fontSize = 14.sp,
                            fontWeight = FontWeight.Bold,
                            color = KTVColors.NeonCyan,
                            textAlign = TextAlign.Center
                        )
                    } else {
                        Text(
                            if (cur.isBlank()) "♪ 准备进唱 ♪" else cur,
                            fontSize = 17.sp,
                            fontWeight = FontWeight.Black,
                            color = KTVColors.NeonPink,
                            textAlign = TextAlign.Center,
                            maxLines = 2
                        )
                    }
                    if (nxt.isNotBlank()) {
                        Text("下一句：$nxt", fontSize = 11.5.sp, color = Color.White.copy(alpha = 0.55f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                } else {
                    val activePh = phrases.firstOrNull { currentTime in it.startTime..it.endTime }
                    val waitSec = nextPhrase?.let { kotlin.math.ceil(it.startTime - currentTime).toInt().coerceAtLeast(1) }
                    Text(
                        when {
                            activePh != null -> "第 ${activePh.index + 1} / ${phrases.size} 乐句 · 跟随蓝条演唱"
                            isRunning && waitSec != null -> "♪ 背景音乐间奏 · 无需跟唱 (${waitSec}s 后进唱) ♪"
                            else -> "♪ 跟随下方蓝色音高条演唱 ♪"
                        },
                        fontSize = 14.sp,
                        fontWeight = FontWeight.Bold,
                        color = KTVColors.NeonCyan,
                        textAlign = TextAlign.Center
                    )
                    Text("未检测到文件内嵌歌词 · 可点右上角导入 .lrc", fontSize = 10.sp, color = KTVColors.TextSecondary)
                }
            }
        }

        // 3. KTV 实时音高卷帘（带左侧 Y 轴 C1~C6 刻度）
        Box(modifier = Modifier.fillMaxWidth().weight(1f)) {
            PitchRollCanvas(
                notes = analysis?.phrases?.flatMap { it.notes }.orEmpty(),
                userFrames = history,
                currentTime = currentTime,
                keyTransposeSemitones = pitchShift.toDouble(),
                allowOctaveShift = allowOctaveShift,
                modifier = Modifier.fillMaxSize()
            )
            if (isPaused) {
                Text(
                    "已暂停 · 点击下方继续",
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.Black,
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(10.dp)
                        .clip(CircleShape)
                        .background(KTVColors.NeonAmber)
                        .padding(horizontal = 10.dp, vertical = 4.dp)
                )
            } else if (liveRating != null) {
                Column(
                    horizontalAlignment = Alignment.End,
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(10.dp)
                        .clip(RoundedCornerShape(10.dp))
                        .background(Color.Black.copy(alpha = 0.65f))
                        .padding(horizontal = 10.dp, vertical = 6.dp)
                ) {
                    Text(liveRating!!, fontSize = 16.sp, fontWeight = FontWeight.Black, color = KTVColors.colorForRating(liveRating!!))
                    if (combo >= 2) Text("$combo COMBO", fontSize = 10.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonAmber)
                    Text("${liveScore.toInt()} 分", fontSize = 10.sp, color = Color.White.copy(alpha = 0.8f))
                }
            }
        }

        // 4. 进度条
        val totalDur = if (songDuration > 0) songDuration else song.duration.coerceAtLeast(1.0)
        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
            LinearProgressIndicator(
                progress = { (currentTime / totalDur).toFloat().coerceIn(0f, 1f) },
                modifier = Modifier.fillMaxWidth().height(5.dp).clip(CircleShape),
                color = KTVColors.NeonPink,
                trackColor = Color.White.copy(alpha = 0.12f)
            )
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Text(fmtSec(currentTime), fontSize = 10.sp, color = KTVColors.TextSecondary)
                Text(fmtSec(totalDur), fontSize = 10.sp, color = KTVColors.TextSecondary)
            }
        }

        // 5. 独立调音台（背景音乐开关 + 原唱引导开关 + 伴奏量 + 升降调 + 语速）
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    ToggleChip(
                        text = if (isBgmOn) "🎵 背景音乐：开" else "🔇 背景音乐：关",
                        active = isBgmOn,
                        activeColor = KTVColors.NeonGreen,
                        modifier = Modifier.weight(1f),
                        onClick = { audio.toggleAccompaniment() }
                    )
                    ToggleChip(
                        text = if (isGuideOn) "🎤 原唱引导：开" else "🎤 原唱引导：关",
                        active = isGuideOn,
                        activeColor = KTVColors.NeonPink,
                        modifier = Modifier.weight(1f),
                        onClick = { audio.toggleGuideVocal() }
                    )
                }

                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("伴奏量", fontSize = 11.sp, color = KTVColors.TextSecondary)
                    Slider(
                        value = bgmVolume,
                        onValueChange = { audio.setAccompanimentVolume(it) },
                        valueRange = 0f..1f,
                        enabled = isBgmOn,
                        modifier = Modifier.weight(1f).height(28.dp),
                        colors = SliderDefaults.colors(thumbColor = KTVColors.NeonGreen, activeTrackColor = KTVColors.NeonGreen)
                    )
                    Text("${((if (isBgmOn) bgmVolume else 0f) * 100).toInt()}%", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = Color.White)
                }

                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("升降调", fontSize = 11.sp, color = KTVColors.TextSecondary)
                    Slider(
                        value = pitchShift,
                        onValueChange = { audio.setPitchShift(it) },
                        valueRange = -6f..6f,
                        steps = 11,
                        modifier = Modifier.weight(1f).height(28.dp),
                        colors = SliderDefaults.colors(thumbColor = KTVColors.NeonCyan, activeTrackColor = KTVColors.NeonCyan)
                    )
                    Text(String.format("%+.0f", pitchShift), fontSize = 11.sp, fontWeight = FontWeight.Bold, color = Color.White)
                }

                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("语速 ${String.format("%.2fx", playbackRate)}", fontSize = 11.sp, color = KTVColors.TextSecondary)
                    Slider(
                        value = playbackRate,
                        onValueChange = { audio.setPlaybackRate(it) },
                        valueRange = 0.75f..1.25f,
                        modifier = Modifier.weight(1f).height(28.dp),
                        colors = SliderDefaults.colors(thumbColor = KTVColors.NeonPink, activeTrackColor = KTVColors.NeonPink)
                    )
                    Text(
                        if (allowOctaveShift) "八度适配:开" else "原调挑战",
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        color = if (allowOctaveShift) KTVColors.NeonCyan else Color.White,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(if (allowOctaveShift) KTVColors.NeonCyan.copy(alpha = 0.2f) else Color.White.copy(alpha = 0.1f))
                            .clickable { allowOctaveShift = !allowOctaveShift }
                            .padding(horizontal = 8.dp, vertical = 4.dp)
                    )
                }
            }
        }

        // 6. 底部主操作按钮（开始 / ⏸暂停继续 + ✨完成打分）
        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            if (!isRunning) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(16.dp))
                        .background(KTVColors.AccentBrush)
                        .clickable {
                            onRequestMicAndRun {
                                lastScoredPhrase = -1
                                liveRating = null
                                combo = 0
                                repo.deleteTemporaryReviewFile(tempReviewFile)
                                val tmp = repo.temporaryReviewFile(UUID.randomUUID().toString())
                                tempReviewFile = tmp
                                audio.startSingAlong(
                                    accompanimentFile = repo.accompanimentFile(song.id),
                                    vocalGuideFile = repo.vocalsFile(song.id),
                                    tempReviewWavFile = tmp
                                )
                            }
                        }
                        .padding(vertical = 14.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text("🎤 开始跟唱打分", fontSize = 16.sp, fontWeight = FontWeight.Bold, color = Color.White)
                }
            } else {
                val pauseColor = if (isPaused) KTVColors.NeonGreen else KTVColors.NeonAmber
                Box(
                    modifier = Modifier
                        .weight(0.85f)
                        .clip(RoundedCornerShape(16.dp))
                        .background(pauseColor.copy(alpha = 0.22f))
                        .border(1.2.dp, pauseColor, RoundedCornerShape(16.dp))
                        .clickable {
                            if (isPaused) audio.resumeSingAlong() else audio.pauseSingAlong()
                        }
                        .padding(vertical = 14.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text(if (isPaused) "▶ 继续" else "⏸ 暂停", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = pauseColor)
                }

                Box(
                    modifier = Modifier
                        .weight(1.25f)
                        .clip(RoundedCornerShape(16.dp))
                        .background(KTVColors.AccentBrush)
                        .clickable { finishAndScore() }
                        .padding(vertical = 14.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text("✨ 完成打分", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White)
                }
            }
        }
    }
}

@Composable
private fun ToggleChip(
    text: String,
    active: Boolean,
    activeColor: Color,
    modifier: Modifier,
    onClick: () -> Unit
) {
    Box(
        modifier = modifier
            .clip(RoundedCornerShape(10.dp))
            .background(if (active) activeColor.copy(alpha = 0.22f) else Color.White.copy(alpha = 0.08f))
            .clickable { onClick() }
            .padding(vertical = 8.dp),
        contentAlignment = Alignment.Center
    ) {
        Text(
            text,
            fontSize = 12.sp,
            fontWeight = FontWeight.Bold,
            color = if (active) activeColor else Color.White.copy(alpha = 0.7f)
        )
    }
}

private fun fmtSec(sec: Double): String {
    val s = sec.toInt().coerceAtLeast(0)
    return "${s / 60}:${String.format("%02d", s % 60)}"
}
