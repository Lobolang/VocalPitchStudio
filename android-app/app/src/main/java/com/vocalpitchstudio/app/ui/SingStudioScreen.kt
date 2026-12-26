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
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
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
    val guideVolume by audio.guideVocalVolume.collectAsState()
    val pitchShift by audio.pitchShiftSemitones.collectAsState()
    val playbackRate by audio.playbackRate.collectAsState()

    var lastScoredPhrase by remember { mutableIntStateOf(-1) }
    var liveRating by remember { mutableStateOf<String?>(null) }
    var liveScore by remember { mutableDoubleStateOf(0.0) }
    var combo by remember { mutableIntStateOf(0) }
    var tempReviewFile by remember { mutableStateOf<File?>(null) }
    var navigatedToReport by remember { mutableStateOf(false) }
    var isDraggingProgress by remember { mutableStateOf(false) }
    var dragProgressTime by remember { mutableDoubleStateOf(0.0) }
    var wasPlayingBeforeScrub by remember { mutableStateOf(false) }
    var showFullscreenRoll by remember { mutableStateOf(false) }
    var showLyricJumpDialog by remember { mutableStateOf(false) }

    val totalDur = if (songDuration > 0) songDuration else song.duration.coerceAtLeast(1.0)

    fun performSeek(targetSeconds: Double) {
        val clamped = targetSeconds.coerceIn(0.0, kotlin.math.max(0.0, totalDur - 0.15))
        dragProgressTime = clamped
        audio.seekSingAlong(clamped)
        val phrases = analysis?.phrases.orEmpty()
        lastScoredPhrase = phrases.lastOrNull { it.endTime <= clamped + 0.05 }?.index ?: -1
        liveRating = null
    }

    fun beginKtvScrub() {
        wasPlayingBeforeScrub = isPlayingSong && !isPaused
        if (wasPlayingBeforeScrub) {
            audio.pauseSingAlong()
        }
    }

    fun finishKtvScrub(targetSeconds: Double) {
        performSeek(targetSeconds)
        if (wasPlayingBeforeScrub && isPlayingSong && audio.isPaused.value) {
            audio.resumeSingAlong()
        }
        wasPlayingBeforeScrub = false
    }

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
        if (!isDraggingProgress) dragProgressTime = currentTime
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
            combo = if (rt == "Perfect" || rt == "Great" || rt == "Good") combo + 1 else 0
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

        // 2. 同步滚动歌词卡（点击可弹出选句跳转进度）
        GlassCard(
            modifier = Modifier
                .fillMaxWidth()
                .clickable {
                    if (lyrics?.lines?.isNotEmpty() == true || analysis?.phrases?.isNotEmpty() == true) {
                        showLyricJumpDialog = true
                    }
                }
        ) {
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

        // 3. KTV 实时音高卷帘（高亮当前 Key + 自动追音 + 左右滑进度 + 一键全屏）
        val shownTime = if (isDraggingProgress) dragProgressTime else currentTime
        Box(modifier = Modifier.fillMaxWidth().weight(1f)) {
            PitchRollCanvas(
                notes = analysis?.phrases?.flatMap { it.notes }.orEmpty(),
                userFrames = history,
                currentTime = shownTime,
                duration = totalDur,
                keyTransposeSemitones = pitchShift.toDouble(),
                allowOctaveShift = allowOctaveShift,
                isFullscreen = false,
                onScrubStart = { beginKtvScrub() },
                onSeek = { target -> finishKtvScrub(target) },
                onToggleFullscreen = { showFullscreenRoll = true },
                modifier = Modifier.fillMaxSize()
            )
            if (isPaused) {
                Text(
                    "已暂停 · 点击下方继续",
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.Black,
                    modifier = Modifier
                        .align(Alignment.TopStart)
                        .padding(start = 50.dp, top = 8.dp)
                        .clip(CircleShape)
                        .background(KTVColors.NeonAmber)
                        .padding(horizontal = 10.dp, vertical = 4.dp)
                )
            } else if (liveRating != null) {
                Column(
                    horizontalAlignment = Alignment.Start,
                    modifier = Modifier
                        .align(Alignment.TopStart)
                        .padding(start = 50.dp, top = 8.dp)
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

        // 4. 可拖动交互进度条 + ±10s 微调
        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                Text(
                    "-10s",
                    fontSize = 10.5.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White.copy(alpha = 0.85f),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.White.copy(alpha = 0.10f))
                        .clickable { performSeek(shownTime - 10.0) }
                        .padding(horizontal = 8.dp, vertical = 4.dp)
                )
                Slider(
                    value = shownTime.toFloat().coerceIn(0f, totalDur.toFloat()),
                    onValueChange = { v ->
                        if (!isDraggingProgress) {
                            isDraggingProgress = true
                            beginKtvScrub()
                        }
                        dragProgressTime = v.toDouble()
                    },
                    onValueChangeFinished = {
                        isDraggingProgress = false
                        finishKtvScrub(dragProgressTime)
                    },
                    valueRange = 0f..totalDur.toFloat(),
                    modifier = Modifier.weight(1f).height(26.dp),
                    colors = SliderDefaults.colors(
                        thumbColor = KTVColors.NeonPink,
                        activeTrackColor = KTVColors.NeonPink,
                        inactiveTrackColor = Color.White.copy(alpha = 0.16f)
                    )
                )
                Text(
                    "+10s",
                    fontSize = 10.5.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White.copy(alpha = 0.85f),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.White.copy(alpha = 0.10f))
                        .clickable { performSeek(shownTime + 10.0) }
                        .padding(horizontal = 8.dp, vertical = 4.dp)
                )
            }
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Text(fmtSec(shownTime), fontSize = 10.sp, color = KTVColors.TextSecondary)
                Text(
                    if (isDraggingProgress) "松手跳转到 ${fmtSec(dragProgressTime)}" else "拖动进度条 / 点歌词选句跳转",
                    fontSize = 10.sp,
                    color = if (isDraggingProgress) KTVColors.NeonAmber else KTVColors.TextSecondary
                )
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
                        value = if (isBgmOn) bgmVolume else 0f,
                        onValueChange = { audio.setAccompanimentVolume(it) },
                        valueRange = 0f..1f,
                        modifier = Modifier.weight(1f).height(26.dp),
                        colors = SliderDefaults.colors(thumbColor = KTVColors.NeonGreen, activeTrackColor = KTVColors.NeonGreen)
                    )
                    Text("${((if (isBgmOn) bgmVolume else 0f) * 100).toInt()}%", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = Color.White)
                }

                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("原唱量", fontSize = 11.sp, color = KTVColors.TextSecondary)
                    Slider(
                        value = if (isGuideOn) guideVolume else 0f,
                        onValueChange = { audio.setGuideVocalVolume(it) },
                        valueRange = 0f..1f,
                        modifier = Modifier.weight(1f).height(26.dp),
                        colors = SliderDefaults.colors(thumbColor = KTVColors.NeonPink, activeTrackColor = KTVColors.NeonPink)
                    )
                    Text(
                        "${((if (isGuideOn) guideVolume else 0f) * 100).toInt()}%",
                        fontSize = 11.sp,
                        fontWeight = FontWeight.Bold,
                        color = if (isGuideOn) KTVColors.NeonPink else KTVColors.TextSecondary
                    )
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

    // 全屏 KTV 音高卷帘弹窗
    if (showFullscreenRoll) {
        val shownTimeFS = if (isDraggingProgress) dragProgressTime else currentTime
        Dialog(
            onDismissRequest = { showFullscreenRoll = false },
            properties = DialogProperties(usePlatformDefaultWidth = false)
        ) {
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .background(KTVColors.BackgroundBrush)
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(song.title, fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(
                            if (currentFrame.isVoiced) "当前 Key：${PitchMath.midiToNoteName(currentFrame.midi)} (${String.format("%+.0f¢", PitchMath.centsFromNearestSemitone(currentFrame.midi))})"
                            else "全屏跟唱 · 音高自动追随当前 Key",
                            fontSize = 11.5.sp,
                            fontWeight = FontWeight.Bold,
                            color = Color(0xFFFACC15)
                        )
                    }
                    if (liveRating != null) {
                        Text(
                            "${liveRating!!} ${liveScore.toInt()}",
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Bold,
                            color = KTVColors.colorForRating(liveRating!!),
                            modifier = Modifier
                                .padding(end = 8.dp)
                                .clip(CircleShape)
                                .background(KTVColors.colorForRating(liveRating!!).copy(alpha = 0.2f))
                                .padding(horizontal = 9.dp, vertical = 4.dp)
                        )
                    }
                    Text(
                        "✕ 退出全屏",
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.White,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(Color.White.copy(alpha = 0.14f))
                            .clickable { showFullscreenRoll = false }
                            .padding(horizontal = 11.dp, vertical = 6.dp)
                    )
                }

                val lrc = lyrics
                if (lrc != null && lrc.lines.isNotEmpty()) {
                    val activeIdx = lrc.activeLineIndex(currentTime)
                    val cur = activeIdx?.let { lrc.lines[it].text } ?: "♪ 准备进唱 ♪"
                    Text(
                        cur,
                        fontSize = 16.sp,
                        fontWeight = FontWeight.Bold,
                        color = KTVColors.NeonPink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 2.dp),
                        textAlign = TextAlign.Center
                    )
                }

                PitchRollCanvas(
                    notes = analysis?.phrases?.flatMap { it.notes }.orEmpty(),
                    userFrames = history,
                    currentTime = shownTimeFS,
                    duration = totalDur,
                    keyTransposeSemitones = pitchShift.toDouble(),
                    allowOctaveShift = allowOctaveShift,
                    isFullscreen = true,
                    onScrubStart = { beginKtvScrub() },
                    onSeek = { target -> finishKtvScrub(target) },
                    onToggleFullscreen = { showFullscreenRoll = false },
                    modifier = Modifier.fillMaxWidth().weight(1f)
                )

                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Text(fmtSec(shownTimeFS), fontSize = 11.sp, color = KTVColors.TextSecondary)
                    Slider(
                        value = shownTimeFS.toFloat().coerceIn(0f, totalDur.toFloat()),
                        onValueChange = { v ->
                            if (!isDraggingProgress) {
                                isDraggingProgress = true
                                beginKtvScrub()
                            }
                            dragProgressTime = v.toDouble()
                        },
                        onValueChangeFinished = {
                            isDraggingProgress = false
                            finishKtvScrub(dragProgressTime)
                        },
                        valueRange = 0f..totalDur.toFloat(),
                        modifier = Modifier.weight(1f),
                        colors = SliderDefaults.colors(thumbColor = KTVColors.NeonPink, activeTrackColor = KTVColors.NeonPink)
                    )
                    Text(fmtSec(totalDur), fontSize = 11.sp, color = KTVColors.TextSecondary)
                    if (isRunning) {
                        Text(
                            if (isPaused) "▶ 继续" else "⏸ 暂停",
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Bold,
                            color = if (isPaused) KTVColors.NeonGreen else KTVColors.NeonAmber,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background((if (isPaused) KTVColors.NeonGreen else KTVColors.NeonAmber).copy(alpha = 0.22f))
                                .clickable { if (isPaused) audio.resumeSingAlong() else audio.pauseSingAlong() }
                                .padding(horizontal = 10.dp, vertical = 5.dp)
                        )
                    }
                }
            }
        }
    }

    // 点击歌词快速选句跳转弹窗
    if (showLyricJumpDialog) {
        Dialog(onDismissRequest = { showLyricJumpDialog = false }) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(16.dp))
                    .background(Color(0xFF14182D))
                    .border(1.dp, KTVColors.CardBorder, RoundedCornerShape(16.dp))
                    .padding(14.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                    Text("点击歌词跳转进度", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    Text("关闭", fontSize = 12.sp, color = KTVColors.NeonCyan, modifier = Modifier.clickable { showLyricJumpDialog = false })
                }
                val lrcLines = lyrics?.lines?.filter { it.text.isNotBlank() }.orEmpty()
                LazyColumn(
                    modifier = Modifier.fillMaxWidth().height(320.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    if (lrcLines.isNotEmpty()) {
                        items(lrcLines) { line ->
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(8.dp))
                                    .background(Color.White.copy(alpha = 0.06f))
                                    .clickable {
                                        performSeek(kotlin.math.max(0.0, line.time - 0.3))
                                        showLyricJumpDialog = false
                                    }
                                    .padding(horizontal = 10.dp, vertical = 8.dp),
                                horizontalArrangement = Arrangement.spacedBy(10.dp)
                            ) {
                                Text(fmtSec(line.time), fontSize = 11.sp, color = KTVColors.NeonCyan)
                                Text(line.text, fontSize = 13.sp, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                        }
                    } else {
                        val phrases = analysis?.phrases.orEmpty()
                        items(phrases) { ph ->
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(8.dp))
                                    .background(Color.White.copy(alpha = 0.06f))
                                    .clickable {
                                        performSeek(kotlin.math.max(0.0, ph.startTime - 0.3))
                                        showLyricJumpDialog = false
                                    }
                                    .padding(horizontal = 10.dp, vertical = 8.dp),
                                horizontalArrangement = Arrangement.spacedBy(10.dp)
                            ) {
                                Text(fmtSec(ph.startTime), fontSize = 11.sp, color = KTVColors.NeonCyan)
                                Text("第 ${ph.index + 1} 乐句", fontSize = 13.sp, color = Color.White)
                            }
                        }
                    }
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
