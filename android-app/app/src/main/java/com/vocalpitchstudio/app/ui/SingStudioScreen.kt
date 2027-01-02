package com.vocalpitchstudio.app.ui

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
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
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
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
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vocalpitchstudio.app.audio.AndroidRoutingMode
import com.vocalpitchstudio.app.audio.AudioEngineController
import com.vocalpitchstudio.app.audio.LyricSegmentCue
import com.vocalpitchstudio.app.audio.ScoringConfig
import com.vocalpitchstudio.app.audio.SongLibraryRepository
import com.vocalpitchstudio.app.audio.VocalCueAnalyzer
import com.vocalpitchstudio.app.audio.VocalCueSheet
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
    val cueSheet = remember(analysis) { VocalCueAnalyzer.analyze(analysis) }
    var lyrics by remember { mutableStateOf<LRCLyrics?>(repo.loadLyrics(song.id)) }
    var allowOctaveShift by remember { mutableStateOf(true) }

    // v2.0 扒唱精练（A–B 循环）与原唱细节标注开关
    var isStudyMode by remember { mutableStateOf(false) }
    var showBreathCues by remember { mutableStateOf(true) }
    var showExpressionCues by remember { mutableStateOf(true) }
    var studyAudioPreset by remember { mutableStateOf("vocal") } // "vocal" | "mix" | "bgm"
    var pointA by remember { mutableDoubleStateOf(0.0) }
    var pointB by remember { mutableDoubleStateOf(8.0) }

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
    val isABLoopEnabled by audio.isABLoopEnabled.collectAsState()
    val loopCount by audio.loopIterationCount.collectAsState()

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
    var showPartialChoiceDialog by remember { mutableStateOf(false) }
    var pendingSungRange by remember { mutableStateOf<VocalScoringEngine.SungRangeInfo?>(null) }
    var showFineMixer by remember { mutableStateOf(false) }
    var showABFineSliders by remember { mutableStateOf(false) }

    val totalDur = if (songDuration > 0) songDuration else song.duration.coerceAtLeast(1.0)

    fun performSeek(targetSeconds: Double, resetAudioTake: Boolean = false) {
        val clamped = targetSeconds.coerceIn(0.0, kotlin.math.max(0.0, totalDur - 0.15))
        dragProgressTime = clamped
        audio.seekSingAlong(clamped, resetAudioTake = resetAudioTake)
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
        performSeek(targetSeconds, resetAudioTake = isStudyMode)
        if (wasPlayingBeforeScrub && isPlayingSong && audio.isPaused.value) {
            audio.resumeSingAlong()
        }
        wasPlayingBeforeScrub = false
    }

    fun syncABToEngine(enabled: Boolean = isStudyMode) {
        audio.setABLoop(pointA, pointB, enabled)
    }

    fun applyStudyAudioPreset(preset: String) {
        studyAudioPreset = preset
        when (preset) {
            "vocal" -> {
                audio.setAccompanimentVolume(0f)
                audio.setGuideVocalVolume(1.0f)
            }
            "mix" -> {
                audio.setAccompanimentVolume(0.30f)
                audio.setGuideVocalVolume(1.0f)
            }
            else -> {
                audio.setAccompanimentVolume(0.95f)
                audio.setGuideVocalVolume(0f)
            }
        }
    }

    fun lockCurrentPhraseForAB(autoSeek: Boolean = true, anchorTime: Double = currentTime) {
        val phrases = analysis?.phrases.orEmpty()
        val cur = anchorTime
        if (phrases.isNotEmpty()) {
            val target = phrases.firstOrNull { cur in (it.startTime - 0.4)..(it.endTime + 0.4) }
                ?: phrases.firstOrNull { it.startTime >= cur }
                ?: phrases.last()
            pointA = kotlin.math.max(0.0, target.startTime - 0.25)
            pointB = kotlin.math.min(totalDur, kotlin.math.max(pointA + 1.5, target.endTime + 0.3))
        } else {
            pointA = kotlin.math.max(0.0, cur)
            pointB = kotlin.math.min(totalDur, pointA + 6.0)
        }
        syncABToEngine(true)
        if (autoSeek) {
            if (isPlayingSong) {
                performSeek(pointA, resetAudioTake = true)
            } else {
                dragProgressTime = pointA
                audio.seekSingAlong(pointA, resetAudioTake = false)
            }
        }
    }

    fun initDefaultABRange() {
        val first = analysis?.phrases?.firstOrNull()
        if (first != null) {
            pointA = kotlin.math.max(0.0, first.startTime - 0.25)
            pointB = kotlin.math.min(totalDur, kotlin.math.max(pointA + 2.0, first.endTime + 0.25))
        } else {
            pointA = 0.0
            pointB = kotlin.math.min(totalDur, 8.0)
        }
    }

    fun switchToNormalMode() {
        if (!isStudyMode) return
        // 彻底隔离扒唱与正常跟唱：先切状态并停止清空扒唱会话/音高轨/临时干声，归零到 0:00 绝不带入进度或误触发打分
        isStudyMode = false
        showPartialChoiceDialog = false
        pendingSungRange = null
        audio.clearABLoop()
        audio.resetForModeSwitch(toTime = 0.0)
        repo.deleteTemporaryReviewFile(tempReviewFile)
        tempReviewFile = null
        lastScoredPhrase = -1
        liveRating = null
        liveScore = 0.0
        combo = 0
        isDraggingProgress = false
        dragProgressTime = 0.0

        audio.setPlaybackRate(1.0f)
        audio.setAccompanimentVolume(1.0f)
        audio.setGuideVocalVolume(0f)
    }

    fun switchToStudyMode() {
        if (isStudyMode) return
        val hintTime = currentTime
        if (hintTime > 0.2) {
            lockCurrentPhraseForAB(autoSeek = false, anchorTime = hintTime)
        } else {
            initDefaultABRange()
        }
        isStudyMode = true
        showPartialChoiceDialog = false
        pendingSungRange = null
        audio.resetForModeSwitch(toTime = pointA)
        repo.deleteTemporaryReviewFile(tempReviewFile)
        tempReviewFile = null
        lastScoredPhrase = -1
        liveRating = null
        liveScore = 0.0
        combo = 0
        isDraggingProgress = false
        dragProgressTime = pointA

        applyStudyAudioPreset(studyAudioPreset)
        if (kotlin.math.abs(playbackRate - 1.0f) < 0.02f) audio.setPlaybackRate(0.75f)
        syncABToEngine(true)
    }

    fun launchSingAlong(forceFromStart: Boolean = false) {
        onRequestMicAndRun {
            lastScoredPhrase = -1
            liveRating = null
            liveScore = 0.0
            combo = 0
            isDraggingProgress = false
            showPartialChoiceDialog = false
            pendingSungRange = null
            repo.deleteTemporaryReviewFile(tempReviewFile)
            val tmp = repo.temporaryReviewFile(UUID.randomUUID().toString())
            tempReviewFile = tmp
            val startAt = when {
                isStudyMode -> {
                    syncABToEngine(true)
                    pointA
                }
                !forceFromStart && currentTime > 0.5 && currentTime < totalDur - 2.0 -> currentTime
                else -> 0.0
            }
            dragProgressTime = startAt
            audio.startSingAlong(
                accompanimentFile = repo.accompanimentFile(song.id),
                vocalGuideFile = repo.vocalsFile(song.id),
                tempReviewWavFile = tmp,
                initialStartTime = startAt
            )
        }
    }

    LaunchedEffect(song.id) {
        audio.clearABLoop()
        audio.resetForModeSwitch(toTime = 0.0)
        audio.refreshAutoRoutingMode()
        audio.setPitchShift(0f)
        audio.setPlaybackRate(1.0f)
        audio.setAccompanimentVolume(1.0f)
        audio.setGuideVocalVolume(0f)
        dragProgressTime = 0.0

        val cur = analysis
        if (cur != null && cur.analysisVersion < com.vocalpitchstudio.app.audio.SongSeparationService.CURRENT_ANALYSIS_VERSION) {
            repo.reanalyzeSongFromSeparatedStems(song)?.let { upgraded ->
                analysis = upgraded
            }
        }
    }

    LaunchedEffect(analysis) {
        initDefaultABRange()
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

    fun finishFullScore() {
        val take = audio.stopAndCollectTake(preferABRange = null)
        val ref = analysis ?: return
        var report = VocalScoringEngine.evaluatePerformance(
            reference = ref,
            userFrames = take.frames,
            config = ScoringConfig(allowOctaveShift = allowOctaveShift, keyTransposeSemitones = pitchShift.toDouble())
        )
        if (kotlin.math.abs(take.startTimeSec) > 0.1 || kotlin.math.abs(take.playbackRate - 1.0) > 0.02) {
            report = report.copy(
                userAudioOffsetSec = take.startTimeSec,
                recordedPlaybackRate = take.playbackRate
            )
        }
        val savedAudio = repo.saveReportAudio(take.audioFile, report.id)
        if (savedAudio != null) tempReviewFile = savedAudio
        repo.saveReport(report)
        navigatedToReport = true
        onFinishedReport(report, ref, savedAudio ?: take.audioFile)
    }

    fun finishSegmentScore(startTime: Double, endTime: Double, label: String, preferABRange: Pair<Double, Double>?) {
        val take = audio.stopAndCollectTake(preferABRange = preferABRange)
        val ref = analysis ?: return
        val (report, slicedRef) = VocalScoringEngine.evaluateSegmentPerformance(
            reference = ref,
            userFrames = take.frames,
            startTime = startTime,
            endTime = endTime,
            label = label,
            config = ScoringConfig(allowOctaveShift = allowOctaveShift, keyTransposeSemitones = pitchShift.toDouble()),
            userAudioOffsetSec = take.startTimeSec,
            recordedPlaybackRate = take.playbackRate
        )
        val savedAudio = repo.saveReportAudio(take.audioFile, report.id)
        if (savedAudio != null) tempReviewFile = savedAudio
        repo.saveReport(report)
        navigatedToReport = true
        onFinishedReport(report, slicedRef, savedAudio ?: take.audioFile)
    }

    fun handleFinishTap() {
        showFullscreenRoll = false
        val ref = analysis ?: return
        if (isStudyMode) {
            finishSegmentScore(pointA, pointB, label = "A-B", preferABRange = (pointA to pointB))
            return
        }
        val curFrames = audio.currentCapturedFramesSnapshot()
        val sung = VocalScoringEngine.detectSungRange(ref, curFrames)
        if (sung != null && sung.totalPhraseCount >= 3 && (sung.sungPhraseCount.toDouble() / sung.totalPhraseCount.toDouble()) < 0.82) {
            audio.pauseSingAlong()
            pendingSungRange = sung
            showPartialChoiceDialog = true
            return
        }
        finishFullScore()
    }

    LaunchedEffect(currentTime, isRunning, isPlayingSong, isPaused, isStudyMode, isABLoopEnabled) {
        if (!isDraggingProgress) dragProgressTime = currentTime
        if (!isRunning || !isPlayingSong || isPaused) return@LaunchedEffect
        if (!isStudyMode) {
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
        }
        if (!isStudyMode && !isABLoopEnabled && songDuration > 1.0 && currentTime >= songDuration - 0.15) {
            finishFullScore()
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            audio.clearABLoop()
            if (audio.isRunning.value) audio.stop()
            if (!navigatedToReport) repo.deleteTemporaryReviewFile(tempReviewFile)
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(KTVColors.BackgroundBrush)
            .statusBarsPadding()
            .navigationBarsPadding()
            .padding(horizontal = 14.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        // 1. 顶部信息 + 40dp 易点关闭按钮 + 导入LRC + 收音模式切换（避让状态栏）
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(top = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(40.dp)
                    .clip(CircleShape)
                    .background(Color.White.copy(alpha = 0.12f))
                    .border(0.8.dp, Color.White.copy(alpha = 0.18f), CircleShape)
                    .clickable {
                        audio.stop()
                        repo.deleteTemporaryReviewFile(tempReviewFile)
                        onClose()
                    },
                contentAlignment = Alignment.Center
            ) {
                Text(
                    "✕",
                    fontSize = 17.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White
                )
            }
            Column(modifier = Modifier.weight(1f)) {
                Text(song.title, fontSize = 15.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val noteStr = if (currentFrame.isVoiced) "当前 ${PitchMath.midiToNoteName(currentFrame.midi)}" else "等待发声"
                Text("${song.estimatedKey} · $noteStr", fontSize = 11.sp, color = KTVColors.NeonCyan, maxLines = 1)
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
                    .padding(horizontal = 10.dp, vertical = 6.dp)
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
                    .padding(horizontal = 10.dp, vertical = 6.dp)
            )
        }

        // 1.5 模式切换：正常跟唱 / 扒唱精练 (A-B)
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(11.dp))
                .background(Color.Black.copy(alpha = 0.35f))
                .border(0.8.dp, Color.White.copy(alpha = 0.10f), RoundedCornerShape(11.dp))
                .padding(3.dp),
            horizontalArrangement = Arrangement.spacedBy(4.dp)
        ) {
            Box(
                modifier = Modifier
                    .weight(1f)
                    .clip(RoundedCornerShape(8.dp))
                    .background(if (!isStudyMode) KTVColors.AccentBrush else androidx.compose.ui.graphics.SolidColor(Color.Transparent))
                    .clickable { switchToNormalMode() }
                    .padding(vertical = 6.dp),
                contentAlignment = Alignment.Center
            ) {
                Text("🎤 正常跟唱", fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = if (!isStudyMode) Color.White else Color.White.copy(alpha = 0.65f))
            }
            Box(
                modifier = Modifier
                    .weight(1f)
                    .clip(RoundedCornerShape(8.dp))
                    .background(if (isStudyMode) KTVColors.AccentBrush else androidx.compose.ui.graphics.SolidColor(Color.Transparent))
                    .clickable { switchToStudyMode() }
                    .padding(vertical = 6.dp),
                contentAlignment = Alignment.Center
            ) {
                Text("🔁 扒唱精练 (A-B)", fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = if (isStudyMode) Color.White else Color.White.copy(alpha = 0.65f))
            }
        }

        // 2. 紧凑居中双行歌词卡（轻内边距不挤占画布，点击跳句）
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(14.dp))
                .background(KTVColors.CardBg)
                .border(1.dp, KTVColors.CardBorder, RoundedCornerShape(14.dp))
                .clickable {
                    if (lyrics?.lines?.isNotEmpty() == true || analysis?.phrases?.isNotEmpty() == true) {
                        showLyricJumpDialog = true
                    }
                }
                .padding(horizontal = 12.dp, vertical = 8.dp)
        ) {
            CompactCenteredLyrics(
                now = if (isDraggingProgress) dragProgressTime else currentTime,
                isRunning = isRunning,
                lyrics = lyrics,
                analysis = analysis,
                cueSheet = cueSheet,
                showBreathCues = showBreathCues,
                showExpressionCues = showExpressionCues,
                isFullscreen = false
            )
        }

        // 3. KTV 实时音高卷帘（留足呼吸空间 + 自动追音 + 左右滑进度 + 一键全屏）
        val shownTime = if (isDraggingProgress) dragProgressTime else currentTime
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .heightIn(min = 156.dp)
        ) {
            PitchRollCanvas(
                notes = analysis?.phrases?.flatMap { it.notes }.orEmpty(),
                userFrames = history,
                currentTime = shownTime,
                duration = totalDur,
                keyTransposeSemitones = pitchShift.toDouble(),
                allowOctaveShift = allowOctaveShift,
                isFullscreen = false,
                cueSheet = cueSheet,
                showBreathCues = showBreathCues,
                showExpressionCues = showExpressionCues,
                abLoopRange = if (isStudyMode) (pointA to pointB) else null,
                onToggleBreathCues = { showBreathCues = !showBreathCues },
                onToggleExpressionCues = { showExpressionCues = !showExpressionCues },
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

        // 4. 紧凑单行交互进度条（时间戳 + -10s + 滑块 + +10s + 总时长）
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp)
        ) {
            Text(
                fmtSec(if (isDraggingProgress) dragProgressTime else shownTime),
                fontSize = 10.sp,
                fontWeight = FontWeight.SemiBold,
                color = if (isDraggingProgress) KTVColors.NeonAmber else KTVColors.TextSecondary,
                modifier = Modifier.widthIn(min = 30.dp)
            )
            Text(
                "-10s",
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = Color.White.copy(alpha = 0.85f),
                modifier = Modifier
                    .clip(CircleShape)
                    .background(Color.White.copy(alpha = 0.10f))
                    .clickable { performSeek(shownTime - 10.0) }
                    .padding(horizontal = 7.dp, vertical = 3.dp)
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
                modifier = Modifier.weight(1f).height(24.dp),
                colors = SliderDefaults.colors(
                    thumbColor = KTVColors.NeonPink,
                    activeTrackColor = KTVColors.NeonPink,
                    inactiveTrackColor = Color.White.copy(alpha = 0.16f)
                )
            )
            Text(
                "+10s",
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = Color.White.copy(alpha = 0.85f),
                modifier = Modifier
                    .clip(CircleShape)
                    .background(Color.White.copy(alpha = 0.10f))
                    .clickable { performSeek(shownTime + 10.0) }
                    .padding(horizontal = 7.dp, vertical = 3.dp)
            )
            Text(
                fmtSec(totalDur),
                fontSize = 10.sp,
                color = KTVColors.TextSecondary,
                modifier = Modifier.widthIn(min = 30.dp),
                textAlign = TextAlign.End
            )
        }

        // 5. 紧凑扒唱 A-B 控制台 或 可折叠调音台（默认精简清爽，点「调音」展开细调滑块）
        if (isStudyMode) {
            val emeraldA = Color(0xFF34D399)
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(14.dp))
                    .background(KTVColors.CardBg)
                    .border(1.dp, KTVColors.CardBorder, RoundedCornerShape(14.dp))
                    .padding(horizontal = 10.dp, vertical = 9.dp)
            ) {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text(
                            "🔁 A–B ${fmtSecDeci(pointA)} → ${fmtSecDeci(pointB)}",
                            fontSize = 11.5.sp,
                            fontWeight = FontWeight.Bold,
                            color = Color.White
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text(
                                "第 $loopCount 遍",
                                fontSize = 10.sp,
                                fontWeight = FontWeight.Bold,
                                color = emeraldA,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(emeraldA.copy(alpha = 0.2f))
                                    .padding(horizontal = 7.dp, vertical = 2.dp)
                            )
                            Text(
                                if (showABFineSliders) "收起微调 ▴" else "微调A/B ▾",
                                fontSize = 10.sp,
                                fontWeight = FontWeight.Bold,
                                color = KTVColors.NeonCyan,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(KTVColors.NeonCyan.copy(alpha = 0.16f))
                                    .clickable { showABFineSliders = !showABFineSliders }
                                    .padding(horizontal = 8.dp, vertical = 3.dp)
                            )
                        }
                    }
                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                        StudyMiniPill("🎙 纯原唱", studyAudioPreset == "vocal", KTVColors.NeonPink, Modifier.weight(1f)) { applyStudyAudioPreset("vocal") }
                        StudyMiniPill("🎵 原唱+伴", studyAudioPreset == "mix", KTVColors.NeonPink, Modifier.weight(1f)) { applyStudyAudioPreset("mix") }
                        StudyMiniPill("🎹 纯伴奏", studyAudioPreset == "bgm", KTVColors.NeonPink, Modifier.weight(1f)) { applyStudyAudioPreset("bgm") }
                    }
                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                        listOf(0.65f, 0.75f, 0.85f, 1.0f).forEach { sp ->
                            StudyMiniPill(
                                String.format("%.2gx", sp),
                                kotlin.math.abs(playbackRate - sp) < 0.02f,
                                KTVColors.NeonCyan,
                                Modifier.weight(1f)
                            ) { audio.setPlaybackRate(sp) }
                        }
                    }
                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                        StudyMiniPill("📍设A", false, emeraldA, Modifier.weight(1f)) {
                            pointA = currentTime.coerceIn(0.0, kotlin.math.max(0.0, pointB - 0.8))
                            syncABToEngine(true)
                        }
                        StudyMiniPill("📍设B", false, KTVColors.NeonPink, Modifier.weight(1f)) {
                            pointB = currentTime.coerceIn(pointA + 0.8, totalDur)
                            syncABToEngine(true)
                        }
                        StudyMiniPill("🎯锁本句", false, KTVColors.NeonCyan, Modifier.weight(1f)) { lockCurrentPhraseForAB(true) }
                        StudyMiniPill("↺重听A", false, KTVColors.NeonAmber, Modifier.weight(1f)) { performSeek(pointA, resetAudioTake = true) }
                    }
                    AnimatedVisibility(visible = showABFineSliders) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text("A", fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = emeraldA)
                            Slider(
                                value = pointA.toFloat().coerceIn(0f, (totalDur - 0.8).coerceAtLeast(0.1).toFloat()),
                                onValueChange = { v ->
                                    pointA = v.toDouble().coerceAtMost(pointB - 0.8)
                                    syncABToEngine(true)
                                },
                                valueRange = 0f..(totalDur - 0.8).coerceAtLeast(0.1).toFloat(),
                                modifier = Modifier.weight(1f).height(24.dp),
                                colors = SliderDefaults.colors(thumbColor = emeraldA, activeTrackColor = emeraldA)
                            )
                            Text("B", fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonPink)
                            Slider(
                                value = pointB.toFloat().coerceIn(0.8f.coerceAtMost(totalDur.toFloat()), totalDur.toFloat()),
                                onValueChange = { v ->
                                    pointB = v.toDouble().coerceAtLeast(pointA + 0.8)
                                    syncABToEngine(true)
                                },
                                valueRange = 0.8f.coerceAtMost(totalDur.toFloat())..totalDur.toFloat(),
                                modifier = Modifier.weight(1f).height(24.dp),
                                colors = SliderDefaults.colors(thumbColor = KTVColors.NeonPink, activeTrackColor = KTVColors.NeonPink)
                            )
                        }
                    }
                }
            }
        } else {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(14.dp))
                    .background(KTVColors.CardBg)
                    .border(1.dp, KTVColors.CardBorder, RoundedCornerShape(14.dp))
                    .padding(horizontal = 10.dp, vertical = 9.dp)
            ) {
                Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        ToggleChip(
                            text = if (isBgmOn) "🎵 伴奏：开" else "🔇 伴奏：关",
                            active = isBgmOn,
                            activeColor = KTVColors.NeonGreen,
                            modifier = Modifier.weight(1f),
                            onClick = { audio.toggleAccompaniment() }
                        )
                        ToggleChip(
                            text = if (isGuideOn) "🎤 原唱：开" else "🎤 原唱：关",
                            active = isGuideOn,
                            activeColor = KTVColors.NeonPink,
                            modifier = Modifier.weight(1f),
                            onClick = { audio.toggleGuideVocal() }
                        )
                    }

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        // 快捷升降调微调（不用展开也能一键升降半音）
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp)
                        ) {
                            Text("升降调", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                            Text(
                                "－",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Black,
                                color = Color.White,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(Color.White.copy(alpha = 0.12f))
                                    .clickable { audio.setPitchShift((pitchShift - 1f).coerceAtLeast(-6f)) }
                                    .padding(horizontal = 7.dp, vertical = 3.dp)
                            )
                            Text(
                                if (pitchShift == 0f) "原调" else String.format("%+.0f", pitchShift),
                                fontSize = 10.5.sp,
                                fontWeight = FontWeight.Bold,
                                color = if (pitchShift == 0f) Color.White else KTVColors.NeonCyan,
                                modifier = Modifier.widthIn(min = 24.dp),
                                textAlign = TextAlign.Center
                            )
                            Text(
                                "＋",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Black,
                                color = Color.White,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(Color.White.copy(alpha = 0.12f))
                                    .clickable { audio.setPitchShift((pitchShift + 1f).coerceAtMost(6f)) }
                                    .padding(horizontal = 7.dp, vertical = 3.dp)
                            )
                        }

                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text(
                                if (allowOctaveShift) "八度适配" else "原调挑战",
                                fontSize = 10.sp,
                                fontWeight = FontWeight.Bold,
                                color = if (allowOctaveShift) KTVColors.NeonCyan else Color.White,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(if (allowOctaveShift) KTVColors.NeonCyan.copy(alpha = 0.18f) else Color.White.copy(alpha = 0.10f))
                                    .clickable { allowOctaveShift = !allowOctaveShift }
                                    .padding(horizontal = 8.dp, vertical = 4.dp)
                            )
                            val rateBadge = if (kotlin.math.abs(playbackRate - 1.0f) > 0.02f) " ${String.format("%.2fx", playbackRate)}" else ""
                            Text(
                                if (showFineMixer) "收起 ▴" else "🎛 细调$rateBadge ▾",
                                fontSize = 10.sp,
                                fontWeight = FontWeight.Bold,
                                color = if (showFineMixer) KTVColors.NeonAmber else Color.White.copy(alpha = 0.9f),
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(if (showFineMixer) KTVColors.NeonAmber.copy(alpha = 0.18f) else Color.White.copy(alpha = 0.12f))
                                    .clickable { showFineMixer = !showFineMixer }
                                    .padding(horizontal = 8.dp, vertical = 4.dp)
                            )
                        }
                    }

                    AnimatedVisibility(visible = showFineMixer) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(max = 160.dp)
                                .verticalScroll(rememberScrollState()),
                            verticalArrangement = Arrangement.spacedBy(3.dp)
                        ) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text("伴奏量", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                                Slider(
                                    value = if (isBgmOn) bgmVolume else 0f,
                                    onValueChange = { audio.setAccompanimentVolume(it) },
                                    valueRange = 0f..1f,
                                    modifier = Modifier.weight(1f).height(24.dp),
                                    colors = SliderDefaults.colors(thumbColor = KTVColors.NeonGreen, activeTrackColor = KTVColors.NeonGreen)
                                )
                                Text("${((if (isBgmOn) bgmVolume else 0f) * 100).toInt()}%", fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = Color.White)
                            }
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text("原唱量", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                                Slider(
                                    value = if (isGuideOn) guideVolume else 0f,
                                    onValueChange = { audio.setGuideVocalVolume(it) },
                                    valueRange = 0f..1f,
                                    modifier = Modifier.weight(1f).height(24.dp),
                                    colors = SliderDefaults.colors(thumbColor = KTVColors.NeonPink, activeTrackColor = KTVColors.NeonPink)
                                )
                                Text(
                                    "${((if (isGuideOn) guideVolume else 0f) * 100).toInt()}%",
                                    fontSize = 10.5.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = if (isGuideOn) KTVColors.NeonPink else KTVColors.TextSecondary
                                )
                            }
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text("升降调", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                                Slider(
                                    value = pitchShift,
                                    onValueChange = { audio.setPitchShift(it) },
                                    valueRange = -6f..6f,
                                    steps = 11,
                                    modifier = Modifier.weight(1f).height(24.dp),
                                    colors = SliderDefaults.colors(thumbColor = KTVColors.NeonCyan, activeTrackColor = KTVColors.NeonCyan)
                                )
                                Text(String.format("%+.0f", pitchShift), fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = Color.White)
                            }
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text("语速 ${String.format("%.2fx", playbackRate)}", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                                Slider(
                                    value = playbackRate,
                                    onValueChange = { audio.setPlaybackRate(it) },
                                    valueRange = 0.75f..1.25f,
                                    modifier = Modifier.weight(1f).height(24.dp),
                                    colors = SliderDefaults.colors(thumbColor = KTVColors.NeonPink, activeTrackColor = KTVColors.NeonPink)
                                )
                            }
                        }
                    }
                }
            }
        }

        // 6. 底部主操作按钮（开始 / ↺重唱 + ⏸暂停继续 + ✨分析 A-B 段或完成打分）
        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (!isRunning) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(16.dp))
                        .background(KTVColors.AccentBrush)
                        .clickable { launchSingAlong(forceFromStart = false) }
                        .padding(vertical = 14.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        if (isStudyMode) "🔁 开始扒唱 A-B 段" else "🎤 开始跟唱打分",
                        fontSize = 16.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.White
                    )
                }
            } else {
                Box(
                    modifier = Modifier
                        .weight(0.68f)
                        .clip(RoundedCornerShape(16.dp))
                        .background(KTVColors.NeonCyan.copy(alpha = 0.18f))
                        .border(1.2.dp, KTVColors.NeonCyan.copy(alpha = 0.75f), RoundedCornerShape(16.dp))
                        .clickable { launchSingAlong(forceFromStart = true) }
                        .padding(vertical = 14.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text("↺ 重唱", fontSize = 14.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan, maxLines = 1)
                }

                val pauseColor = if (isPaused) KTVColors.NeonGreen else KTVColors.NeonAmber
                Box(
                    modifier = Modifier
                        .weight(0.76f)
                        .clip(RoundedCornerShape(16.dp))
                        .background(pauseColor.copy(alpha = 0.22f))
                        .border(1.2.dp, pauseColor, RoundedCornerShape(16.dp))
                        .clickable {
                            if (isPaused) audio.resumeSingAlong() else audio.pauseSingAlong()
                        }
                        .padding(vertical = 14.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text(if (isPaused) "▶ 继续" else "⏸ 暂停", fontSize = 14.sp, fontWeight = FontWeight.Bold, color = pauseColor, maxLines = 1)
                }

                Box(
                    modifier = Modifier
                        .weight(1.22f)
                        .clip(RoundedCornerShape(16.dp))
                        .background(KTVColors.AccentBrush)
                        .clickable { handleFinishTap() }
                        .padding(vertical = 14.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        if (isStudyMode) "✨ 分析 A-B 段" else "✨ 完成打分",
                        fontSize = 14.5.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.White,
                        maxLines = 1
                    )
                }
            }
        }
    }

    if (showPartialChoiceDialog) {
        val sung = pendingSungRange
        AlertDialog(
            onDismissRequest = {
                showPartialChoiceDialog = false
                if (isPlayingSong && isPaused) audio.resumeSingAlong()
            },
            containerColor = Color(0xFF14182D),
            titleContentColor = Color.White,
            title = { Text("未唱完全曲，选择分析范围", fontSize = 15.sp, fontWeight = FontWeight.Bold) },
            text = {
                if (sung != null) {
                    Text(
                        "检测到你已唱第 ${sung.firstPhraseNumber}–${sung.lastPhraseNumber} 句（${fmtSec(sung.startTime)}–${fmtSec(sung.endTime)}，共 ${sung.sungPhraseCount}/${sung.totalPhraseCount} 句）。\n选择「仅分析已唱段落」将不扣未唱完的完整度分。",
                        fontSize = 12.5.sp,
                        color = Color.White.copy(alpha = 0.85f)
                    )
                }
            },
            confirmButton = {
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    if (sung != null) {
                        TextButton(onClick = {
                            showPartialChoiceDialog = false
                            finishSegmentScore(sung.startTime, sung.endTime, label = "片段", preferABRange = null)
                        }) {
                            Text("🎯 仅分析已唱段落（推荐）", color = KTVColors.NeonCyan, fontWeight = FontWeight.Bold)
                        }
                    }
                    TextButton(onClick = {
                        showPartialChoiceDialog = false
                        finishFullScore()
                    }) {
                        Text("📊 按整首歌结算", color = KTVColors.NeonAmber)
                    }
                }
            },
            dismissButton = {
                TextButton(onClick = {
                    showPartialChoiceDialog = false
                    if (isPlayingSong && isPaused) audio.resumeSingAlong()
                }) {
                    Text("继续唱", color = KTVColors.TextSecondary)
                }
            }
        )
    }

    // 全屏 KTV 音高卷帘弹窗
    if (showFullscreenRoll) {
        val shownTimeFS = if (isDraggingProgress) dragProgressTime else currentTime
        Dialog(
            onDismissRequest = { showFullscreenRoll = false },
            properties = DialogProperties(usePlatformDefaultWidth = false)
        ) {
            KeepScreenOnEffect(enabled = isRunning && !isPaused, reason = "fullscreen_ktv")
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .background(KTVColors.BackgroundBrush)
                    .statusBarsPadding()
                    .navigationBarsPadding()
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 14.dp, vertical = 12.dp),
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

                if (lyrics?.lines?.isNotEmpty() == true) {
                    Box(modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 2.dp)) {
                        CompactCenteredLyrics(
                            now = shownTimeFS,
                            isRunning = isRunning,
                            lyrics = lyrics,
                            analysis = analysis,
                            cueSheet = cueSheet,
                            showBreathCues = showBreathCues,
                            showExpressionCues = showExpressionCues,
                            isFullscreen = true
                        )
                    }
                }

                PitchRollCanvas(
                    notes = analysis?.phrases?.flatMap { it.notes }.orEmpty(),
                    userFrames = history,
                    currentTime = shownTimeFS,
                    duration = totalDur,
                    keyTransposeSemitones = pitchShift.toDouble(),
                    allowOctaveShift = allowOctaveShift,
                    isFullscreen = true,
                    cueSheet = cueSheet,
                    showBreathCues = showBreathCues,
                    showExpressionCues = showExpressionCues,
                    abLoopRange = if (isStudyMode) (pointA to pointB) else null,
                    onToggleBreathCues = { showBreathCues = !showBreathCues },
                    onToggleExpressionCues = { showExpressionCues = !showExpressionCues },
                    onScrubStart = { beginKtvScrub() },
                    onSeek = { target -> finishKtvScrub(target) },
                    onToggleFullscreen = { showFullscreenRoll = false },
                    modifier = Modifier.fillMaxWidth().weight(1f)
                )

                if (isStudyMode) {
                    Row(
                        modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 4.dp),
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        StudyMiniPill(String.format("%.2gx", playbackRate), true, KTVColors.NeonCyan, Modifier.weight(1f)) {
                            val next = when {
                                playbackRate < 0.7f -> 0.75f
                                playbackRate < 0.8f -> 0.85f
                                playbackRate < 0.95f -> 1.0f
                                else -> 0.65f
                            }
                            audio.setPlaybackRate(next)
                        }
                        StudyMiniPill("🎯 锁当前句", false, KTVColors.NeonCyan, Modifier.weight(1f)) { lockCurrentPhraseForAB(true) }
                        StudyMiniPill("↺ 重听A", false, KTVColors.NeonAmber, Modifier.weight(1f)) { performSeek(pointA, resetAudioTake = true) }
                        if (isRunning) {
                            StudyMiniPill("✨ 分析AB", true, KTVColors.NeonPink, Modifier.weight(1f)) { handleFinishTap() }
                        }
                    }
                }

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
                            "↺ 重唱",
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Bold,
                            color = KTVColors.NeonCyan,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(KTVColors.NeonCyan.copy(alpha = 0.20f))
                                .clickable { launchSingAlong(forceFromStart = true) }
                                .padding(horizontal = 9.dp, vertical = 5.dp)
                        )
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
                                        val target = kotlin.math.max(0.0, line.time - 0.3)
                                        if (isStudyMode) {
                                            pointA = target
                                            val ph = analysis?.phrases?.firstOrNull { it.endTime > line.time + 0.3 }
                                            pointB = if (ph != null) kotlin.math.min(totalDur, kotlin.math.max(pointA + 2.0, ph.endTime + 0.3))
                                            else kotlin.math.min(totalDur, pointA + 8.0)
                                            syncABToEngine(true)
                                        }
                                        performSeek(target, resetAudioTake = isStudyMode)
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
                                        val target = kotlin.math.max(0.0, ph.startTime - 0.3)
                                        if (isStudyMode) {
                                            pointA = target
                                            pointB = kotlin.math.min(totalDur, kotlin.math.max(pointA + 1.5, ph.endTime + 0.3))
                                            syncABToEngine(true)
                                        }
                                        performSeek(target, resetAudioTake = isStudyMode)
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

@Composable
private fun CompactCenteredLyrics(
    now: Double,
    isRunning: Boolean,
    lyrics: LRCLyrics?,
    analysis: ReferenceAnalysis?,
    cueSheet: VocalCueSheet,
    showBreathCues: Boolean,
    showExpressionCues: Boolean,
    isFullscreen: Boolean
) {
    val phrases = analysis?.phrases.orEmpty()
    val allNotes = remember(analysis) { phrases.flatMap { it.notes } }
    val inVocalPhrase = phrases.any { now in (it.startTime - 0.25)..(it.endTime + 0.25) }
    val nextPhrase = phrases.firstOrNull { it.startTime > now + 0.25 }
    val displayLines = remember(lyrics) { lyrics?.singingLines().orEmpty() }

    Column(
        modifier = Modifier.fillMaxWidth(),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(3.dp)
    ) {
        if (displayLines.isNotEmpty()) {
            val switchTime = now + 0.25
            val activeIdx = displayLines.indexOfLast { it.time <= switchTime }.takeIf { it >= 0 }
            val upcomingCountdownIdx: Int? = if (!isRunning) {
                null
            } else if (activeIdx == null) {
                0
            } else if (activeIdx + 1 < displayLines.size) {
                val curLine = displayLines[activeIdx]
                val nextLine = displayLines[activeIdx + 1]
                val gapToNext = nextLine.time - now
                val finishedCurrent = !inVocalPhrase && (now - curLine.time) > 2.2
                if (finishedCurrent && gapToNext > 0.25 && gapToNext <= 3.5) activeIdx + 1 else null
            } else {
                null
            }

            if (upcomingCountdownIdx != null) {
                val upLine = displayLines[upcomingCountdownIdx]
                val afterLine = displayLines.getOrNull(upcomingCountdownIdx + 1)?.text.orEmpty()
                val rem = (upLine.time - now).coerceAtLeast(0.0)
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    if (rem <= 3.2) {
                        val lit = kotlin.math.ceil(rem).toInt().coerceIn(1, 3)
                        Row(horizontalArrangement = Arrangement.spacedBy(3.dp)) {
                            for (i in 0 until 3) {
                                Box(
                                    modifier = Modifier
                                        .height(6.dp)
                                        .clip(CircleShape)
                                        .background(if ((3 - i) <= lit) Color(0xFFFACC15) else Color.White.copy(alpha = 0.22f))
                                        .padding(horizontal = 3.dp)
                                )
                            }
                        }
                    }
                    Text(
                        upLine.text,
                        fontSize = if (isFullscreen) 17.sp else 15.5.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.White.copy(alpha = 0.92f),
                        textAlign = TextAlign.Center,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                if (afterLine.isNotBlank()) {
                    Text(
                        afterLine,
                        fontSize = if (isFullscreen) 13.5.sp else 12.sp,
                        color = Color.White.copy(alpha = 0.38f),
                        textAlign = TextAlign.Center,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
            } else {
                val idx = activeIdx ?: 0
                val line = displayLines[idx]
                val lineStart = line.time
                val lineEnd = line.endTime ?: displayLines.getOrNull(idx + 1)?.time ?: (lineStart + 4.0)
                val nextText = displayLines.getOrNull(idx + 1)?.text.orEmpty()

                val styled = remember(line.text, lineStart, lineEnd, showBreathCues, showExpressionCues, cueSheet) {
                    val segs = VocalCueAnalyzer.buildStyledLyricSegments(
                        text = line.text.ifBlank { "♪" },
                        lineStart = lineStart,
                        lineEnd = lineEnd,
                        notes = allNotes,
                        cueSheet = cueSheet
                    )
                    buildAnnotatedString {
                        for (s in segs) {
                            when (s.cue) {
                                LyricSegmentCue.BREATH -> {
                                    if (showBreathCues) {
                                        withStyle(SpanStyle(color = KTVColors.NeonCyan, fontSize = 12.sp)) { append("💨") }
                                    } else append(" ")
                                }
                                LyricSegmentCue.FALSETTO -> {
                                    if (showExpressionCues) {
                                        withStyle(SpanStyle(color = Color(0xFFD8B4FE), textDecoration = TextDecoration.Underline, fontWeight = FontWeight.Bold)) {
                                            append("${s.text}☁️")
                                        }
                                    } else append(s.text)
                                }
                                LyricSegmentCue.STRONG -> {
                                    if (showExpressionCues) {
                                        withStyle(SpanStyle(color = Color(0xFFFDBA74), fontWeight = FontWeight.Black)) { append(s.text) }
                                    } else append(s.text)
                                }
                                LyricSegmentCue.SOFT -> {
                                    if (showExpressionCues) {
                                        withStyle(SpanStyle(color = Color(0xFFBAE6FD), fontWeight = FontWeight.SemiBold)) { append("${s.text}💧") }
                                    } else append(s.text)
                                }
                                LyricSegmentCue.NORMAL -> append(s.text)
                            }
                        }
                    }
                }
                val mainSize = when {
                    line.text.length > 16 -> if (isFullscreen) 15.sp else 13.5.sp
                    line.text.length > 12 -> if (isFullscreen) 16.5.sp else 15.sp
                    else -> if (isFullscreen) 18.sp else 16.5.sp
                }
                Text(
                    styled,
                    fontSize = mainSize,
                    fontWeight = FontWeight.Bold,
                    color = Color.White,
                    textAlign = TextAlign.Center,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
                if (nextText.isNotBlank()) {
                    Text(
                        nextText,
                        fontSize = if (isFullscreen) 13.5.sp else 12.sp,
                        color = Color.White.copy(alpha = 0.38f),
                        textAlign = TextAlign.Center,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
            }
        } else {
            val activePh = phrases.firstOrNull { now in it.startTime..it.endTime }
            val waitSec = nextPhrase?.let { kotlin.math.ceil(it.startTime - now).toInt().coerceAtLeast(1) }
            Text(
                when {
                    activePh != null -> "第 ${activePh.index + 1} / ${phrases.size} 乐句"
                    isRunning && waitSec != null -> "♪ 间奏 · ${waitSec}s 后进唱 ♪"
                    else -> "♪ 跟随音高条演唱 ♪"
                },
                fontSize = 14.sp,
                fontWeight = FontWeight.Bold,
                color = KTVColors.NeonCyan,
                textAlign = TextAlign.Center
            )
        }
    }
}

@Composable
private fun StudyMiniPill(
    text: String,
    active: Boolean,
    tint: Color,
    modifier: Modifier,
    onClick: () -> Unit
) {
    Box(
        modifier = modifier
            .clip(RoundedCornerShape(8.dp))
            .background(if (active) tint.copy(alpha = 0.32f) else Color.White.copy(alpha = 0.08f))
            .border(if (active) 1.2.dp else 0.8.dp, if (active) tint else tint.copy(alpha = 0.32f), RoundedCornerShape(8.dp))
            .clickable { onClick() }
            .padding(vertical = 6.dp, horizontal = 4.dp),
        contentAlignment = Alignment.Center
    ) {
        Text(text, fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = if (active) Color.White else tint, maxLines = 1)
    }
}

private fun fmtSec(sec: Double): String {
    val s = sec.toInt().coerceAtLeast(0)
    return "${s / 60}:${String.format("%02d", s % 60)}"
}

private fun fmtSecDeci(sec: Double): String {
    val c = sec.coerceAtLeast(0.0)
    val s = c.toInt()
    val d = ((c - s) * 10).toInt().coerceIn(0, 9)
    return "${s / 60}:${String.format("%02d", s % 60)}.$d"
}
