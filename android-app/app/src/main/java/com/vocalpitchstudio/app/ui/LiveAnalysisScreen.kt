package com.vocalpitchstudio.app.ui

import android.content.Intent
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
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import com.vocalpitchstudio.app.audio.LiveAnalysisItem
import com.vocalpitchstudio.app.audio.LiveAnalysisRepository
import com.vocalpitchstudio.app.audio.SongLibraryRepository
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.VocalReport
import kotlinx.coroutines.delay
import java.io.File
import kotlin.math.max

/**
 * 任意录音 / Live 视频「AI 拆音高 + 扒唱分析」详情页（Android）
 */
@Composable
fun LiveAnalysisScreen(
    item: LiveAnalysisItem,
    liveRepo: LiveAnalysisRepository,
    songRepo: SongLibraryRepository,
    onBack: () -> Unit,
    onOpenMatchedReport: (VocalReport, ReferenceAnalysis, File) -> Unit
) {
    val context = LocalContext.current
    val songs by songRepo.songs.collectAsState()
    val analysis = remember(item.id) { liveRepo.loadAnalysis(item.id) }
    val totalDur = max(1.0, analysis?.duration ?: item.duration)

    var trackMode by remember { mutableIntStateOf(0) } // 0=纯人声, 1=纯伴奏, 2=原混音
    var player by remember { mutableStateOf<MediaPlayer?>(null) }
    var isPlaying by remember { mutableStateOf(false) }
    var playbackTime by remember { mutableDoubleStateOf(max(0.0, (analysis?.phrases?.firstOrNull()?.startTime ?: 0.0) - 0.2)) }
    var isScrubbing by remember { mutableStateOf(false) }
    var scrubTime by remember { mutableDoubleStateOf(playbackTime) }
    var wasPlayingBeforeScrub by remember { mutableStateOf(false) }
    var showMatchDialog by remember { mutableStateOf(false) }

    KeepScreenOnEffect(enabled = isPlaying, reason = "live_analysis_playback")

    fun activeFile(mode: Int): File = when (mode) {
        0 -> liveRepo.vocalsFile(item.id)
        1 -> liveRepo.accompanimentFile(item.id)
        else -> liveRepo.originalFile(item.id)
    }

    fun releasePlayer() {
        runCatching { player?.stop() }
        runCatching { player?.release() }
        player = null
        isPlaying = false
    }

    fun prepareAndSeek(mode: Int, sec: Double, autoPlay: Boolean) {
        val f = activeFile(mode)
        if (!f.exists()) return
        releasePlayer()
        runCatching {
            val mp = MediaPlayer().apply {
                setDataSource(f.absolutePath)
                prepare()
                val ms = (sec * 1000.0).toInt().coerceIn(0, max(0, duration - 50))
                seekTo(ms)
                setOnCompletionListener { isPlaying = false }
                if (autoPlay) start()
            }
            player = mp
            isPlaying = autoPlay
            playbackTime = sec.coerceIn(0.0, totalDur)
            scrubTime = playbackTime
        }
    }

    fun pauseAudio() {
        runCatching { player?.pause() }
        isPlaying = false
    }

    fun seekCurrent(sec: Double, autoPlay: Boolean) {
        val clamped = sec.coerceIn(0.0, max(0.0, totalDur - 0.05))
        playbackTime = clamped
        scrubTime = clamped
        val mp = player
        if (mp == null) {
            prepareAndSeek(trackMode, clamped, autoPlay)
            return
        }
        runCatching {
            mp.seekTo((clamped * 1000.0).toInt().coerceIn(0, max(0, mp.duration - 50)))
            if (autoPlay) {
                mp.start()
                isPlaying = true
            } else {
                mp.pause()
                isPlaying = false
            }
        }
    }

    fun shareAudioFile(file: File, label: String) {
        if (!file.exists()) return
        runCatching {
            val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = "audio/wav"
                putExtra(Intent.EXTRA_STREAM, uri)
                putExtra(Intent.EXTRA_SUBJECT, "${item.title}_$label")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            context.startActivity(Intent.createChooser(intent, "导出 $label"))
        }
    }

    LaunchedEffect(item.id) {
        prepareAndSeek(0, playbackTime, autoPlay = false)
    }

    LaunchedEffect(isPlaying) {
        while (isPlaying) {
            val mp = player
            if (mp == null || !runCatching { mp.isPlaying }.getOrDefault(false)) {
                isPlaying = false
                break
            }
            if (!isScrubbing) {
                playbackTime = (runCatching { mp.currentPosition }.getOrDefault(0) / 1000.0).coerceIn(0.0, totalDur)
            }
            delay(40)
        }
    }

    DisposableEffect(Unit) {
        onDispose { releasePlayer() }
    }

    val shownT = if (isScrubbing) scrubTime else playbackTime

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(KTVColors.BackgroundBrush)
            .verticalScroll(rememberScrollState())
            .padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(
                "‹ 返回",
                fontSize = 14.sp,
                fontWeight = FontWeight.Bold,
                color = KTVColors.NeonCyan,
                modifier = Modifier.clickable { onBack() }.padding(vertical = 4.dp)
            )
            Text("AI 扒唱分析", fontSize = 16.sp, fontWeight = FontWeight.Bold, color = Color.White)
            Text(
                if (item.sourceType == "video") "Live 视频" else "音频",
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = Color(0xFFC084FC),
                modifier = Modifier
                    .clip(CircleShape)
                    .background(Color(0xFF9333EA).copy(alpha = 0.3f))
                    .padding(horizontal = 8.dp, vertical = 3.dp)
            )
        }

        // 1. 媒体标题与三轨切换播放器
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(9.dp)) {
                Text(item.title, fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(
                    "${fmtLiveClock(totalDur)} · ${item.profile.separationEngine} + ${item.profile.pitchEngine}",
                    fontSize = 11.sp,
                    color = KTVColors.TextSecondary
                )

                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    listOf("🎤 纯人声", "🎹 纯伴奏", "🎬 原混音").forEachIndexed { idx, label ->
                        val active = trackMode == idx
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .clip(RoundedCornerShape(9.dp))
                                .background(if (active) KTVColors.NeonCyan.copy(alpha = 0.25f) else Color.White.copy(alpha = 0.07f))
                                .clickable {
                                    if (trackMode != idx) {
                                        val wasP = isPlaying
                                        trackMode = idx
                                        prepareAndSeek(idx, playbackTime, autoPlay = wasP)
                                    }
                                }
                                .padding(vertical = 7.dp),
                            contentAlignment = Alignment.Center
                        ) {
                            Text(label, fontSize = 11.sp, fontWeight = FontWeight.Bold, color = if (active) KTVColors.NeonCyan else Color.White.copy(alpha = 0.8f))
                        }
                    }
                }

                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Box(
                        modifier = Modifier
                            .size(34.dp)
                            .clip(CircleShape)
                            .background(KTVColors.AccentBrush)
                            .clickable {
                                if (isPlaying) pauseAudio()
                                else seekCurrent(if (playbackTime >= totalDur - 0.25) 0.0 else playbackTime, autoPlay = true)
                            },
                        contentAlignment = Alignment.Center
                    ) {
                        Text(if (isPlaying) "⏸" else "▶", fontSize = 13.sp, color = Color.White)
                    }
                    Text(fmtLiveClock(shownT), fontSize = 11.sp, color = Color.White)
                    Slider(
                        value = shownT.toFloat().coerceIn(0f, totalDur.toFloat()),
                        onValueChange = { v ->
                            if (!isScrubbing) {
                                wasPlayingBeforeScrub = isPlaying
                                isScrubbing = true
                                pauseAudio()
                            }
                            scrubTime = v.toDouble()
                            playbackTime = v.toDouble()
                        },
                        onValueChangeFinished = {
                            isScrubbing = false
                            seekCurrent(scrubTime, autoPlay = wasPlayingBeforeScrub)
                        },
                        valueRange = 0f..totalDur.toFloat(),
                        colors = SliderDefaults.colors(thumbColor = KTVColors.NeonCyan, activeTrackColor = KTVColors.NeonCyan),
                        modifier = Modifier.weight(1f)
                    )
                    Text(fmtLiveClock(totalDur), fontSize = 11.sp, color = KTVColors.TextSecondary)
                }
            }
        }

        // 2. 交互式全屏音高轨迹时间轴
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("${item.profile.pitchEngine} 音高轨迹", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                    Text("支持点击定位与全屏", fontSize = 10.sp, color = KTVColors.TextSecondary)
                }
                InteractivePitchTimeline(
                    frames = analysis?.frames.orEmpty(),
                    referenceFrames = emptyList(),
                    referenceNotes = analysis?.phrases?.flatMap { it.notes }.orEmpty(),
                    isLive = false,
                    octaveShiftSemitones = 0,
                    focusTime = null,
                    playbackTime = shownT,
                    showOriginal = true,
                    showMine = true,
                    keepScreenOn = isPlaying,
                    onScrubStart = {
                        wasPlayingBeforeScrub = isPlaying
                        pauseAudio()
                    },
                    onScrubChange = { t ->
                        playbackTime = t
                        scrubTime = t
                    },
                    onScrubEnd = { t -> seekCurrent(t, autoPlay = wasPlayingBeforeScrub) },
                    onTapSeek = { t -> seekCurrent(t, autoPlay = true) },
                    modifier = Modifier.fillMaxWidth().height(230.dp)
                )
            }
        }

        // 3. 现场演唱画像 4 格
        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            LiveStatBox("真实音域", "${item.profile.lowestNote}–${item.profile.highestNote}", "跨度 ${item.profile.spanSemitones} 半音", KTVColors.NeonPink, Modifier.weight(1f))
            LiveStatBox("假声占比", "${item.profile.falsettoRatioPercent}%", "高音轻混占比", Color(0xFFC084FC), Modifier.weight(1f))
        }
        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            LiveStatBox("颤音 / 滑音", "颤 ${item.profile.vibratoCount} · 滑 ${item.profile.glissandoCount}", "乐句内纯净统计", KTVColors.NeonAmber, Modifier.weight(1f))
            LiveStatBox("动态张力", String.format("%.1f dB", item.profile.dynamicRangeDb), "强弱声压跨度", KTVColors.NeonGreen, Modifier.weight(1f))
        }

        // 4. 关联曲库原曲打分 + 导出纯人声/纯伴奏
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(9.dp)) {
                Text("一键联动扩展", fontSize = 13.5.sp, fontWeight = FontWeight.Bold, color = Color.White)
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(12.dp))
                        .background(KTVColors.AccentBrush)
                        .clickable { showMatchDialog = true }
                        .padding(vertical = 11.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text("🎯 关联曲库原曲生成六维唱功报告", fontSize = 13.sp, fontWeight = FontWeight.Bold, color = Color.White)
                }
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .clip(RoundedCornerShape(10.dp))
                            .background(KTVColors.NeonCyan.copy(alpha = 0.18f))
                            .clickable { shareAudioFile(liveRepo.vocalsFile(item.id), "纯人声") }
                            .padding(vertical = 9.dp),
                        contentAlignment = Alignment.Center
                    ) {
                        Text("📤 导出纯人声", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                    }
                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .clip(RoundedCornerShape(10.dp))
                            .background(Color.White.copy(alpha = 0.10f))
                            .clickable { shareAudioFile(liveRepo.accompanimentFile(item.id), "纯伴奏") }
                            .padding(vertical = 9.dp),
                        contentAlignment = Alignment.Center
                    ) {
                        Text("🎹 导出纯伴奏", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    }
                }
            }
        }
        Spacer(Modifier.height(10.dp))
    }

    if (showMatchDialog) {
        AlertDialog(
            onDismissRequest = { showMatchDialog = false },
            containerColor = Color(0xFF12182B),
            titleContentColor = Color.White,
            title = { Text("选择曲库原曲对比打分", fontSize = 15.sp, fontWeight = FontWeight.Bold) },
            text = {
                if (songs.isEmpty()) {
                    Text("离线曲库暂无歌曲，请先在「曲库K歌」导入原曲。", fontSize = 12.sp, color = KTVColors.TextSecondary)
                } else {
                    Column(
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                        modifier = Modifier.verticalScroll(rememberScrollState())
                    ) {
                        songs.forEach { song ->
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(Color.White.copy(alpha = 0.07f))
                                    .clickable {
                                        val ref = songRepo.loadAnalysis(song.id)
                                        val rep = if (ref != null) liveRepo.scoreAgainstSong(item, ref) else null
                                        if (ref != null && rep != null) {
                                            showMatchDialog = false
                                            releasePlayer()
                                            onOpenMatchedReport(rep, ref, liveRepo.vocalsFile(item.id))
                                        }
                                    }
                                    .padding(10.dp),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(song.title, fontSize = 12.5.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text("${song.artist} · ${fmtLiveClock(song.duration)}", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                                }
                                Text("打分 ›", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                            }
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { showMatchDialog = false }) {
                    Text("关闭", color = KTVColors.NeonCyan)
                }
            }
        )
    }
}

@Composable
private fun LiveStatBox(title: String, value: String, sub: String, tint: Color, modifier: Modifier) {
    GlassCard(modifier = modifier) {
        Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(title, fontSize = 10.sp, color = KTVColors.TextSecondary)
            Text(value, fontSize = 15.sp, fontWeight = FontWeight.Black, color = tint, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(sub, fontSize = 10.sp, color = KTVColors.TextSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

private fun fmtLiveClock(sec: Double): String {
    val s = max(0, sec.toInt())
    return String.format("%02d:%02d", s / 60, s % 60)
}
