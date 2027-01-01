package com.vocalpitchstudio.app.ui

import android.content.Intent
import android.media.MediaPlayer
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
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
import androidx.compose.runtime.rememberCoroutineScope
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
import com.vocalpitchstudio.app.audio.LiveSegmentCandidate
import com.vocalpitchstudio.app.audio.LiveSegmentMatchResult
import com.vocalpitchstudio.app.audio.LiveSegmentMatcher
import com.vocalpitchstudio.app.audio.SongLibraryRepository
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.SongPackage
import com.vocalpitchstudio.app.model.VocalReport
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 任意录音 / Live 视频「AI 拆音高 + 扒唱分析」详情页（Android）
 */
@Composable
fun LiveAnalysisScreen(
    item: LiveAnalysisItem,
    liveRepo: LiveAnalysisRepository,
    songRepo: SongLibraryRepository,
    onBack: () -> Unit,
    onOpenMatchedReport: (VocalReport, ReferenceAnalysis, File, Double) -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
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

    // 关联曲库原曲 + 智能歌词/旋律段落匹配状态
    var showMatchDialog by remember { mutableStateOf(false) }
    var selectedSong by remember { mutableStateOf<SongPackage?>(null) }
    var selectedSongRef by remember { mutableStateOf<ReferenceAnalysis?>(null) }
    var isMatchingSegment by remember { mutableStateOf(false) }
    var matchResult by remember { mutableStateOf<LiveSegmentMatchResult?>(null) }
    var activeCandidate by remember { mutableStateOf<LiveSegmentCandidate?>(null) }
    var segmentOnlyMode by remember { mutableStateOf(true) }
    var applyDetectedKeyShift by remember { mutableStateOf(false) }
    var lyricSearchQuery by remember { mutableStateOf("") }
    var isEvaluatingMatch by remember { mutableStateOf(false) }

    KeepScreenOnEffect(enabled = isPlaying, reason = "live_analysis_playback")

    fun resetMatchState() {
        selectedSong = null
        selectedSongRef = null
        isMatchingSegment = false
        matchResult = null
        activeCandidate = null
        segmentOnlyMode = true
        applyDetectedKeyShift = false
        lyricSearchQuery = ""
        isEvaluatingMatch = false
    }

    fun beginMatchingSong(song: SongPackage) {
        val clipAna = analysis ?: return
        val songRef = songRepo.loadAnalysis(song.id) ?: return
        selectedSong = song
        selectedSongRef = songRef
        isMatchingSegment = true
        matchResult = null
        activeCandidate = null
        lyricSearchQuery = ""

        scope.launch {
            val res = withContext(Dispatchers.Default) {
                LiveSegmentMatcher.matchClipSync(clipAna, songRef, recognizedLyrics = null)
            }
            matchResult = res
            activeCandidate = res.candidates.firstOrNull()
            segmentOnlyMode = res.isPartialClip
            applyDetectedKeyShift = false
            isMatchingSegment = false
        }
    }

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
            .statusBarsPadding()
            .navigationBarsPadding()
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
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(12.dp))
                        .background(KTVColors.AccentBrush)
                        .clickable {
                            resetMatchState()
                            showMatchDialog = true
                        }
                        .padding(vertical = 10.dp),
                    horizontalAlignment = Alignment.CenterHorizontally
                ) {
                    Text("🎯 关联曲库原曲生成六维唱功报告", fontSize = 13.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    Text("支持片段视频自动匹配旋律 & 按歌词选择对应段落打分", fontSize = 10.sp, color = Color.White.copy(alpha = 0.85f))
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
        val selSong = selectedSong
        val selRef = selectedSongRef
        AlertDialog(
            onDismissRequest = { showMatchDialog = false },
            containerColor = Color(0xFF12182B),
            titleContentColor = Color.White,
            title = {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        if (selSong == null) "选择曲库原曲" else "确认对应歌词段落",
                        fontSize = 15.sp,
                        fontWeight = FontWeight.Bold
                    )
                    if (selSong != null) {
                        Text(
                            "‹ 换歌",
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Bold,
                            color = KTVColors.NeonCyan,
                            modifier = Modifier.clickable { resetMatchState() }
                        )
                    }
                }
            },
            text = {
                if (selSong == null || selRef == null) {
                    if (songs.isEmpty()) {
                        Text("离线曲库暂无歌曲，请先在「曲库K歌」导入原曲。", fontSize = 12.sp, color = KTVColors.TextSecondary)
                    } else {
                        Column(
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                            modifier = Modifier
                                .heightIn(max = 360.dp)
                                .verticalScroll(rememberScrollState())
                        ) {
                            songs.forEach { song ->
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(10.dp))
                                        .background(Color.White.copy(alpha = 0.07f))
                                        .clickable { beginMatchingSong(song) }
                                        .padding(10.dp),
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(song.title, fontSize = 12.5.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                        Text("${song.artist} · ${fmtLiveClock(song.duration)}${if (song.hasLyrics) " · 含歌词" else ""}", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                                    }
                                    Text("匹配段落 ›", fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                                }
                            }
                        }
                    }
                } else if (isMatchingSegment) {
                    Column(
                        modifier = Modifier.fillMaxWidth().padding(vertical = 24.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        CircularProgressIndicator(color = KTVColors.NeonCyan)
                        Text("正在匹配《${selSong.title}》对应段落...", fontSize = 12.5.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    }
                } else {
                    val cand = activeCandidate
                    val phrases = selRef.phrases
                    val searchHits = if (lyricSearchQuery.isBlank()) emptyList()
                    else LiveSegmentMatcher.searchPhrasesByKeyword(lyricSearchQuery, phrases)
                    val displayIndices = if (searchHits.isEmpty()) phrases.indices.toList() else searchHits.map { it.first }

                    Column(
                        verticalArrangement = Arrangement.spacedBy(9.dp),
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(max = 420.dp)
                            .verticalScroll(rememberScrollState())
                    ) {
                        if (cand != null) {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(KTVColors.NeonCyan.copy(alpha = 0.12f))
                                    .border(0.9.dp, KTVColors.NeonCyan.copy(alpha = 0.45f), RoundedCornerShape(10.dp))
                                    .padding(9.dp),
                                verticalArrangement = Arrangement.spacedBy(4.dp)
                            ) {
                                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                    Text("✨ ${cand.matchReason}", fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                                    if (cand.combinedScore > 0) {
                                        Text(
                                            "匹配度 ${cand.combinedScore.roundToInt()}%",
                                            fontSize = 10.5.sp,
                                            fontWeight = FontWeight.Bold,
                                            color = if (cand.combinedScore >= 65) KTVColors.NeonGreen else KTVColors.NeonAmber
                                        )
                                    }
                                }
                                Text(
                                    "第 ${cand.startPhraseIdx + 1}–${cand.endPhraseIdx + 1} 句 · ${fmtLiveClock(cand.startTime)}–${fmtLiveClock(cand.endTime)}",
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = Color.White
                                )
                                if (cand.previewLyric.isNotEmpty()) {
                                    Text("「${cand.previewLyric}」", fontSize = 11.sp, color = Color.White.copy(alpha = 0.84f), maxLines = 2, overflow = TextOverflow.Ellipsis)
                                }
                            }

                            val cands = matchResult?.candidates.orEmpty()
                            if (cands.size > 1) {
                                Row(
                                    modifier = Modifier.horizontalScroll(rememberScrollState()),
                                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                                ) {
                                    cands.forEachIndexed { idx, c ->
                                        val on = (c.id == cand.id)
                                        Text(
                                            "候选${idx + 1} ${fmtLiveClock(c.startTime)} (${c.combinedScore.roundToInt()}%)",
                                            fontSize = 10.5.sp,
                                            fontWeight = FontWeight.Bold,
                                            color = if (on) KTVColors.NeonCyan else Color.White.copy(alpha = 0.85f),
                                            modifier = Modifier
                                                .clip(CircleShape)
                                                .background(if (on) KTVColors.NeonCyan.copy(alpha = 0.25f) else Color.White.copy(alpha = 0.08f))
                                                .clickable { activeCandidate = c }
                                                .padding(horizontal = 8.dp, vertical = 4.dp)
                                        )
                                    }
                                }
                            }
                        }

                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Column(modifier = Modifier.weight(1f)) {
                                Text("片段打分模式（推荐）", fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = Color.White)
                                Text("仅按所选段落算六维分，不扣未唱完分", fontSize = 10.sp, color = KTVColors.TextSecondary)
                            }
                            Switch(
                                checked = segmentOnlyMode,
                                onCheckedChange = { segmentOnlyMode = it },
                                colors = SwitchDefaults.colors(checkedTrackColor = KTVColors.NeonGreen)
                            )
                        }

                        val ks = cand?.keyShiftSemitones ?: 0
                        if (abs(ks) in 2..6) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text(
                                    "检测到移调 ${if (ks > 0) "+$ks" else "$ks"} Key · 自动适配",
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = KTVColors.NeonAmber
                                )
                                Switch(
                                    checked = applyDetectedKeyShift,
                                    onCheckedChange = { applyDetectedKeyShift = it },
                                    colors = SwitchDefaults.colors(checkedTrackColor = KTVColors.NeonAmber)
                                )
                            }
                        }

                        if (phrases.isNotEmpty()) {
                            OutlinedTextField(
                                value = lyricSearchQuery,
                                onValueChange = { lyricSearchQuery = it },
                                singleLine = true,
                                placeholder = { Text("🔍 输入唱到的歌词快速定位段落", fontSize = 11.sp, color = KTVColors.TextSecondary) },
                                colors = OutlinedTextFieldDefaults.colors(
                                    focusedTextColor = Color.White,
                                    unfocusedTextColor = Color.White,
                                    focusedBorderColor = KTVColors.NeonCyan,
                                    unfocusedBorderColor = Color.White.copy(alpha = 0.22f)
                                ),
                                modifier = Modifier.fillMaxWidth()
                            )

                            Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
                                displayIndices.forEach { idx ->
                                    val ph = phrases[idx]
                                    val sIdx = cand?.startPhraseIdx ?: 0
                                    val eIdx = cand?.endPhraseIdx ?: 0
                                    val inRange = idx in sIdx..eIdx
                                    val isStart = idx == sIdx
                                    val isEnd = idx == eIdx
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(8.dp))
                                            .background(if (inRange) KTVColors.NeonCyan.copy(alpha = 0.16f) else Color.White.copy(alpha = 0.04f))
                                            .border(
                                                0.8.dp,
                                                if (inRange) KTVColors.NeonCyan.copy(alpha = 0.5f) else Color.White.copy(alpha = 0.07f),
                                                RoundedCornerShape(8.dp)
                                            )
                                            .clickable {
                                                val clipAna = analysis ?: return@clickable
                                                val dur = matchResult?.clipActiveDuration ?: clipAna.duration
                                                val estEnd = LiveSegmentMatcher.estimateEndPhraseIdx(phrases, idx, dur)
                                                activeCandidate = LiveSegmentMatcher.alignClipToPhraseRange(clipAna, selRef, idx, estEnd)
                                            }
                                            .padding(horizontal = 8.dp, vertical = 6.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                                    ) {
                                        Text(fmtLiveClock(ph.startTime), fontSize = 10.sp, color = if (inRange) KTVColors.NeonCyan else KTVColors.TextSecondary)
                                        Text(
                                            if (ph.lyric.isBlank()) "第 ${ph.index + 1} 乐句" else "${ph.index + 1}. ${ph.lyric}",
                                            fontSize = 11.sp,
                                            fontWeight = if (inRange) FontWeight.SemiBold else FontWeight.Normal,
                                            color = if (inRange) Color.White else Color.White.copy(alpha = 0.75f),
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.weight(1f)
                                        )
                                        if (isStart) {
                                            Text("起", fontSize = 9.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                                        }
                                        if (isEnd) {
                                            Text("止", fontSize = 9.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonPink)
                                        } else if (idx >= sIdx) {
                                            Text(
                                                "设为止",
                                                fontSize = 9.5.sp,
                                                fontWeight = FontWeight.Bold,
                                                color = Color.White.copy(alpha = 0.8f),
                                                modifier = Modifier
                                                    .clip(CircleShape)
                                                    .background(Color.White.copy(alpha = 0.12f))
                                                    .clickable {
                                                        val clipAna = analysis ?: return@clickable
                                                        activeCandidate = LiveSegmentMatcher.alignClipToPhraseRange(clipAna, selRef, sIdx, max(sIdx, idx))
                                                    }
                                                    .padding(horizontal = 6.dp, vertical = 2.dp)
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            },
            confirmButton = {
                if (selSong != null && selRef != null && !isMatchingSegment) {
                    TextButton(
                        enabled = !isEvaluatingMatch,
                        onClick = {
                            val clipAna = analysis ?: return@TextButton
                            isEvaluatingMatch = true
                            val cand = activeCandidate
                            val segOnly = segmentOnlyMode
                            val applyShift = applyDetectedKeyShift
                            scope.launch {
                                val out = withContext(Dispatchers.Default) {
                                    LiveSegmentMatcher.evaluateSegment(
                                        clipAnalysis = clipAna,
                                        songReference = selRef,
                                        candidate = cand,
                                        segmentOnlyMode = segOnly,
                                        applyDetectedKeyShift = applyShift
                                    )
                                }
                                isEvaluatingMatch = false
                                showMatchDialog = false
                                releasePlayer()
                                onOpenMatchedReport(out.report, out.reference, liveRepo.vocalsFile(item.id), out.userAudioOffsetSec)
                            }
                        }
                    ) {
                        Text(
                            if (isEvaluatingMatch) "计算中..." else "🎯 生成唱功报告",
                            color = KTVColors.NeonCyan,
                            fontWeight = FontWeight.Bold
                        )
                    }
                }
            },
            dismissButton = {
                TextButton(onClick = { showMatchDialog = false }) {
                    Text("关闭", color = KTVColors.TextSecondary)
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
