package com.vocalpitchstudio.app.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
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
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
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
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vocalpitchstudio.app.audio.AICoachMessage
import com.vocalpitchstudio.app.audio.AIExtensionSettings
import com.vocalpitchstudio.app.audio.AIVocalCoachService
import com.vocalpitchstudio.app.audio.SongLibraryRepository
import com.vocalpitchstudio.app.audio.VocalPurifyService
import com.vocalpitchstudio.app.audio.VocalScoringEngine
import com.vocalpitchstudio.app.audio.VoiceDemoLabService
import com.vocalpitchstudio.app.model.DiagnosisItem
import com.vocalpitchstudio.app.model.PhraseEvaluation
import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.PitchMath
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.SeparationProgress
import com.vocalpitchstudio.app.model.VocalReport
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

private enum class ReviewAudioMode(val label: String) {
    MINE("🟠 听我的"),
    ORIGINAL("🔵 听原唱"),
    BOTH("🟣 我+原唱"),
    GENERATED("✨ 生成版")
}

private val REPORT_ORANGE = Color(0xFFFB923C)
private val REPORT_PURPLE = Color(0xFFB873FA)

/**
 * Android v2.2 六维唱功复盘页：
 * - Tab 0「🎧 音高对比复盘」：全曲连续播放 + 点击/拖动时间轴任意定位 + 听我的/听原唱/我+原唱合听三模式无缝秒切（自动补偿延迟）
 * - Tab 1「📊 六维雷达与诊断」：六维（音准/节奏/感情/气息/吐字/技巧）+ 公开评分公式弹窗 + 分音区音准热力 + 逐曲实测诊断（一键跳回合听）
 */
@Composable
fun VocalReportScreen(
    report: VocalReport,
    reference: ReferenceAnalysis?,
    repo: SongLibraryRepository,
    tempUserWavFile: File? = null,
    userAudioOffsetSec: Double = 0.0,
    isLiveSegmentReport: Boolean = false,
    onBack: () -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val extSettings by AIExtensionSettings.state.collectAsState()
    val audioVer by repo.audioStoreVersion.collectAsState()

    // v2.4 可选扩展：外放干声 AI 提纯重算（非破坏式）与大模型 AI 声乐私教
    var purifiedResult by remember(report.id) { mutableStateOf(VocalPurifyService.loadCachedResult(context, report.id)) }
    var usePurifiedView by remember(report.id) { mutableStateOf(false) }
    var isPurifying by remember { mutableStateOf(false) }
    var purifyProgress by remember { mutableStateOf(SeparationProgress("", 0f)) }
    var purifyError by remember { mutableStateOf<String?>(null) }

    var showCoachSection by remember { mutableStateOf(true) }
    var coachMessages by remember(report.id) { mutableStateOf<List<AICoachMessage>>(emptyList()) }
    var coachQuestion by remember { mutableStateOf("") }
    var isCoachLoading by remember { mutableStateOf(false) }
    var coachError by remember { mutableStateOf<String?>(null) }
    var copiedCoachMsgId by remember { mutableStateOf<String?>(null) }

    val activeReport = if (usePurifiedView) (purifiedResult?.refinedReport ?: report) else report
    val rawUserWav = remember(audioVer, report.id, tempUserWavFile) {
        repo.existingReportAudioFile(report.id) ?: tempUserWavFile?.takeIf { it.exists() }
    }
    val resolvedUserWav = remember(audioVer, report.id, tempUserWavFile, usePurifiedView, purifiedResult) {
        if (usePurifiedView) {
            VocalPurifyService.existingPurifiedAudioFile(context, report.id) ?: rawUserWav
        } else {
            rawUserWav
        }
    }
    val hasTempMine = resolvedUserWav != null
    val origVocalsFile = repo.vocalsFile(report.songId).takeIf { it.exists() }
    val accBgmFile = repo.accompanimentFile(report.songId).takeIf { it.exists() }
    val canPlayAny = hasTempMine || origVocalsFile != null

    var selectedTab by remember { mutableIntStateOf(0) }
    var showOriginal by remember { mutableStateOf(true) }
    var showMine by remember { mutableStateOf(true) }
    var showRulesDialog by remember { mutableStateOf(false) }
    var showDebugLogDialog by remember { mutableStateOf(false) }
    var debugLogText by remember { mutableStateOf("") }
    var copiedDebugLog by remember { mutableStateOf(false) }
    var showDeleteAudioDialog by remember { mutableStateOf(false) }

    // v2.0 低调试验区：我的音色满分示范版（默认折叠在报告底部）
    var showTimbreLab by remember { mutableStateOf(false) }
    var seedVcUrl by remember { mutableStateOf(VoiceDemoLabService.loadServerUrl(context)) }
    var isGeneratingDemo by remember { mutableStateOf(false) }
    var labStatus by remember { mutableStateOf<String?>(null) }
    var generatedDemo by remember { mutableStateOf<VoiceDemoLabService.GeneratedDemo?>(null) }
    var demoPlayer by remember { mutableStateOf<MediaPlayer?>(null) }
    var isPlayingDemo by remember { mutableStateOf(false) }
    var demoPlayWithBgm by remember { mutableStateOf(true) }

    val saveDemoLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("audio/wav")
    ) { uri: Uri? ->
        val demo = generatedDemo
        if (uri != null && demo != null) {
            val srcFile = if (demoPlayWithBgm) demo.fullMixFile else demo.vocalOnlyFile
            runCatching {
                context.contentResolver.openOutputStream(uri)?.use { out ->
                    srcFile.inputStream().use { inp -> inp.copyTo(out) }
                }
                labStatus = "✓ 已保存到本地文件"
            }.onFailure { err ->
                labStatus = "保存失败：${err.message}"
            }
        }
    }

    val effectiveReference = remember(report.id, reference) {
        val ref = reference ?: return@remember null
        val segS = report.segmentStartTime
        val segE = report.segmentEndTime
        if (segS != null && segE != null && (ref.phrases.size > report.phrases.size + 2 || ref.duration > segE + 1.5)) {
            VocalScoringEngine.sliceReference(ref, segS, segE, label = "")
        } else ref
    }
    val effectiveAudioOffsetSec = if (abs(userAudioOffsetSec) > 0.01) userAudioOffsetSec else (report.userAudioOffsetSec ?: 0.0)
    val effectiveAudioRate = (report.recordedPlaybackRate ?: 1.0).let { if (it in 0.4..1.6) it else 1.0 }
    val isSlowRecordedTake = abs(effectiveAudioRate - 1.0) > 0.02
    val isSegmentMode = isLiveSegmentReport || report.isSegmentReport || abs(effectiveAudioOffsetSec) > 0.5

    var audioMode by remember {
        mutableStateOf(
            when {
                hasTempMine && origVocalsFile != null && !isSlowRecordedTake -> ReviewAudioMode.BOTH
                hasTempMine -> ReviewAudioMode.MINE
                else -> ReviewAudioMode.ORIGINAL
            }
        )
    }

    var minePlayer by remember { mutableStateOf<MediaPlayer?>(null) }
    var origPlayer by remember { mutableStateOf<MediaPlayer?>(null) }
    var loadedMinePath by remember { mutableStateOf<String?>(null) }
    var loadedOrigPath by remember { mutableStateOf<String?>(null) }
    var isPlaying by remember { mutableStateOf(false) }
    var playbackNotice by remember { mutableStateOf<String?>(null) }
    var pendingMineStartAtRefSec by remember { mutableStateOf<Double?>(null) }
    KeepScreenOnEffect(enabled = isPlaying || isPlayingDemo, reason = "report_playback")
    val minPlaybackTime = if (isSegmentMode) {
        max(0.0, (report.segmentStartTime ?: report.phrases.firstOrNull()?.startTime ?: max(0.0, effectiveAudioOffsetSec)) - 0.6)
    } else 0.0
    var playbackTime by remember { mutableDoubleStateOf(max(minPlaybackTime, (report.segmentStartTime ?: report.phrases.firstOrNull()?.startTime ?: 0.0) - 0.2)) }
    var focusTime by remember { mutableStateOf<Double?>(playbackTime) }
    var isScrubbingBar by remember { mutableStateOf(false) }
    var scrubBarTime by remember { mutableDoubleStateOf(playbackTime) }
    var wasPlayingBeforeScrub by remember { mutableStateOf(false) }

    val totalDuration = if (isSegmentMode) {
        val segEnd = report.segmentEndTime ?: max(report.phrases.maxOfOrNull { it.endTime } ?: 0.0, report.userFrames.lastOrNull()?.time ?: 0.0)
        max(
            minPlaybackTime + 1.0,
            max(
                effectiveReference?.duration ?: 0.0,
                max(segEnd + 0.4, (report.phrases.maxOfOrNull { it.endTime } ?: 0.0) + 0.4)
            )
        )
    } else {
        max(
            1.0,
            max(
                max(effectiveReference?.duration ?: 0.0, report.phrases.maxOfOrNull { it.endTime } ?: 0.0),
                max(
                    report.userFrames.lastOrNull()?.time ?: 0.0,
                    max((origPlayer?.duration ?: 0) / 1000.0, (minePlayer?.duration ?: 0) / 1000.0)
                )
            )
        )
    }

    fun mediaAttrs(): AudioAttributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
        .build()

    fun applyMixVolumes(mode: ReviewAudioMode = audioMode) {
        when (mode) {
            ReviewAudioMode.MINE -> {
                runCatching { minePlayer?.setVolume(1.0f, 1.0f) }
                runCatching { origPlayer?.setVolume(0.0f, 0.0f) }
                runCatching { demoPlayer?.setVolume(0.0f, 0.0f) }
            }
            ReviewAudioMode.ORIGINAL -> {
                runCatching { minePlayer?.setVolume(0.0f, 0.0f) }
                runCatching { origPlayer?.setVolume(1.0f, 1.0f) }
                runCatching { demoPlayer?.setVolume(0.0f, 0.0f) }
            }
            ReviewAudioMode.BOTH -> {
                runCatching { minePlayer?.setVolume(1.0f, 1.0f) }
                runCatching { origPlayer?.setVolume(0.62f, 0.62f) }
                runCatching { demoPlayer?.setVolume(0.0f, 0.0f) }
            }
            ReviewAudioMode.GENERATED -> {
                runCatching { minePlayer?.setVolume(0.0f, 0.0f) }
                runCatching { origPlayer?.setVolume(0.0f, 0.0f) }
                runCatching { demoPlayer?.setVolume(1.0f, 1.0f) }
            }
        }
    }

    fun preparePlayers(forceReloadMine: Boolean = false) {
        val uWav = resolvedUserWav
        val uPath = uWav?.absolutePath
        if (forceReloadMine || (minePlayer != null && loadedMinePath != uPath)) {
            runCatching { minePlayer?.stop(); minePlayer?.release() }
            minePlayer = null
            loadedMinePath = null
        }
        if (minePlayer == null && uWav != null && uWav.exists() && uWav.length() > 44L) {
            runCatching {
                minePlayer = MediaPlayer().apply {
                    setAudioAttributes(mediaAttrs())
                    setDataSource(uWav.absolutePath)
                    prepare()
                }
                loadedMinePath = uPath
            }
        }
        val oPath = origVocalsFile?.absolutePath
        if (origPlayer != null && loadedOrigPath != oPath) {
            runCatching { origPlayer?.stop(); origPlayer?.release() }
            origPlayer = null
            loadedOrigPath = null
        }
        if (origPlayer == null && origVocalsFile != null && origVocalsFile.exists()) {
            runCatching {
                origPlayer = MediaPlayer().apply {
                    setAudioAttributes(mediaAttrs())
                    setDataSource(origVocalsFile.absolutePath)
                    prepare()
                }
                loadedOrigPath = oPath
            }
        }
        applyMixVolumes()
    }

    fun mineSongRange(): Pair<Double, Double>? {
        val mp = minePlayer ?: return null
        val durSec = runCatching { mp.duration / 1000.0 }.getOrDefault(0.0)
        if (durSec <= 0.05) return null
        val lagSec = report.estimatedLatencyMs / 1000.0
        val minSong = effectiveAudioOffsetSec - lagSec
        val maxSong = minSong + durSec * effectiveAudioRate
        return minSong to maxSong
    }

    fun isTimeInsideMineRange(refSec: Double): Boolean {
        val range = mineSongRange() ?: return false
        return refSec >= range.first - 0.5 && refSec < range.second - 0.06
    }

    fun pausePlayback() {
        runCatching { minePlayer?.pause() }
        runCatching { origPlayer?.pause() }
        runCatching { demoPlayer?.pause() }
        pendingMineStartAtRefSec = null
        isPlaying = false
    }

    fun syncPlayersTo(
        refTimeSec: Double,
        startPlaying: Boolean,
        mode: ReviewAudioMode = audioMode,
        fallbackToMineStartIfOutOfRange: Boolean = false
    ) {
        playbackNotice = null
        pendingMineStartAtRefSec = null

        if (mode == ReviewAudioMode.GENERATED) {
            runCatching { minePlayer?.pause() }
            runCatching { origPlayer?.pause() }
            val demo = generatedDemo
            if (demoPlayer == null && demo != null) {
                val f = if (demoPlayWithBgm) demo.fullMixFile else demo.vocalOnlyFile
                runCatching {
                    demoPlayer = MediaPlayer().apply {
                        setAudioAttributes(mediaAttrs())
                        setDataSource(f.absolutePath)
                        prepare()
                    }
                }
            }
            val dp = demoPlayer ?: run {
                isPlaying = false
                return
            }
            val targetMs = (refTimeSec * 1000.0).toInt().coerceIn(0, max(0, dp.duration - 50))
            runCatching { dp.seekTo(targetMs) }
            applyMixVolumes(ReviewAudioMode.GENERATED)
            if (startPlaying) {
                val started = runCatching { dp.start(); true }.getOrDefault(false)
                isPlaying = started
            }
            return
        }

        runCatching { demoPlayer?.pause() }
        preparePlayers()
        val lagSec = report.estimatedLatencyMs / 1000.0
        var effectiveRef = refTimeSec

        if (mode == ReviewAudioMode.MINE && startPlaying) {
            val range = mineSongRange()
            if (range == null) {
                pausePlayback()
                playbackNotice = "未找到可播放的干声录音，可切换「听原唱」"
                return
            }
            if (!isTimeInsideMineRange(effectiveRef)) {
                if (fallbackToMineStartIfOutOfRange) {
                    val jumpT = max(minPlaybackTime, max(0.0, range.first))
                    effectiveRef = jumpT
                    playbackTime = jumpT
                    scrubBarTime = jumpT
                    focusTime = jumpT
                    playbackNotice = "原位置（${fmtClock(refTimeSec)}）未录到干声（已录 ${fmtClock(max(0.0, range.first))}–${fmtClock(range.second)}），已从干声起点播放"
                } else {
                    pausePlayback()
                    playbackNotice = "当前位置（${fmtClock(refTimeSec)}）超出你的干声范围（已录 ${fmtClock(max(0.0, range.first))}–${fmtClock(range.second)}），点 ▶ 从干声起点播放或切「听原唱」"
                    return
                }
            }
        }

        val op = origPlayer
        var mp = minePlayer

        // 暂停非目标音轨，防止后台静音轨耗电或状态漂移
        if (mode == ReviewAudioMode.MINE) runCatching { op?.pause() }
        if (mode == ReviewAudioMode.ORIGINAL) runCatching { mp?.pause() }

        if (op != null && mode != ReviewAudioMode.MINE) {
            val targetMs = (effectiveRef * 1000.0).toInt().coerceIn(0, max(0, op.duration - 50))
            runCatching { op.seekTo(targetMs) }
        }

        var mineStartableNow = false
        var mineDelayedInBoth = false
        if (mp != null && mode != ReviewAudioMode.ORIGINAL) {
            val alignedMineSec = (effectiveRef - effectiveAudioOffsetSec) / effectiveAudioRate + lagSec
            val durSec = runCatching { mp.duration / 1000.0 }.getOrDefault(0.0)
            if (alignedMineSec < -0.04 && mode == ReviewAudioMode.BOTH) {
                // 我+原唱合听：当前时间早于干声起唱点，先停在 0 等待原唱到达起唱点再无缝切入
                runCatching { mp.pause(); mp.seekTo(0) }
                pendingMineStartAtRefSec = effectiveAudioOffsetSec - lagSec
                mineDelayedInBoth = true
            } else if (alignedMineSec < max(0.0, durSec - 0.05)) {
                val targetMs = (max(0.0, alignedMineSec) * 1000.0).toInt().coerceIn(0, max(0, mp.duration - 50))
                runCatching { mp.seekTo(targetMs) }
                mineStartableNow = true
            } else {
                runCatching { mp.pause() }
            }
        }

        applyMixVolumes(mode)
        if (startPlaying) {
            when (mode) {
                ReviewAudioMode.MINE -> {
                    if (mineStartableNow && mp != null) {
                        var ok = runCatching { mp.start(); true }.getOrDefault(false)
                        if (!ok) {
                            // 若 MediaPlayer 处于异常态，自动重建并重播一次
                            preparePlayers(forceReloadMine = true)
                            mp = minePlayer
                            if (mp != null) {
                                val alignedMineSec = (effectiveRef - effectiveAudioOffsetSec) / effectiveAudioRate + lagSec
                                val targetMs = (max(0.0, alignedMineSec) * 1000.0).toInt().coerceIn(0, max(0, mp.duration - 50))
                                ok = runCatching { mp.seekTo(targetMs); applyMixVolumes(mode); mp.start(); true }.getOrDefault(false)
                            }
                        }
                        isPlaying = ok
                    } else {
                        isPlaying = false
                    }
                }
                ReviewAudioMode.ORIGINAL -> {
                    if (op != null) {
                        isPlaying = runCatching { op.start(); true }.getOrDefault(false)
                    } else {
                        isPlaying = false
                    }
                }
                else -> {
                    if (op != null || (mp != null && mineStartableNow)) {
                        val okOp = if (op != null) runCatching { op.start(); true }.getOrDefault(false) else false
                        val okMp = if (mineStartableNow && !mineDelayedInBoth && mp != null) runCatching { mp.start(); true }.getOrDefault(false) else false
                        isPlaying = okOp || okMp
                    } else {
                        isPlaying = false
                    }
                }
            }
        }
    }

    fun selectAudioMode(nextMode: ReviewAudioMode) {
        audioMode = nextMode
        playbackNotice = null
        if (isPlaying) {
            val mpPlaying = runCatching { minePlayer?.isPlaying == true }.getOrDefault(false)
            val opPlaying = runCatching { origPlayer?.isPlaying == true }.getOrDefault(false)
            val dpPlaying = runCatching { demoPlayer?.isPlaying == true }.getOrDefault(false)
            val canSeamless = when (nextMode) {
                ReviewAudioMode.MINE -> mpPlaying && isTimeInsideMineRange(playbackTime)
                ReviewAudioMode.ORIGINAL -> opPlaying
                ReviewAudioMode.BOTH -> {
                    val mineNeeded = minePlayer != null && isTimeInsideMineRange(playbackTime)
                    opPlaying && (!mineNeeded || mpPlaying)
                }
                ReviewAudioMode.GENERATED -> dpPlaying
            }
            if (canSeamless) {
                applyMixVolumes(nextMode)
                return
            }
        }
        syncPlayersTo(playbackTime, startPlaying = true, mode = nextMode, fallbackToMineStartIfOutOfRange = false)
    }

    fun seekTo(targetSec: Double, autoPlay: Boolean) {
        val clamped = targetSec.coerceIn(minPlaybackTime, max(minPlaybackTime, totalDuration - 0.1))
        playbackNotice = null
        playbackTime = clamped
        scrubBarTime = clamped
        if (autoPlay && canPlayAny) {
            syncPlayersTo(clamped, startPlaying = true, mode = audioMode, fallbackToMineStartIfOutOfRange = false)
        } else {
            syncPlayersTo(clamped, startPlaying = false, mode = audioMode, fallbackToMineStartIfOutOfRange = false)
        }
    }

    fun jumpToCompareAndPlay(targetSec: Double) {
        selectedTab = 0
        val nextMode = when {
            hasTempMine && origVocalsFile != null && !isSlowRecordedTake -> ReviewAudioMode.BOTH
            hasTempMine -> ReviewAudioMode.MINE
            else -> ReviewAudioMode.ORIGINAL
        }
        audioMode = nextMode
        val startT = max(minPlaybackTime, targetSec - 0.25)
        focusTime = startT
        seekTo(startT, autoPlay = canPlayAny)
    }

    LaunchedEffect(Unit) {
        preparePlayers()
    }

    LaunchedEffect(usePurifiedView, purifiedResult) {
        if (purifiedResult != null) {
            val wasPlaying = isPlaying
            val curT = playbackTime
            preparePlayers(forceReloadMine = true)
            syncPlayersTo(curT, startPlaying = wasPlaying, mode = audioMode)
        }
    }

    LaunchedEffect(isPlaying, audioMode) {
        var notPlayingStreak = 0
        while (isPlaying) {
            delay(33L)
            val lagSec = report.estimatedLatencyMs / 1000.0
            val activeMp = when (audioMode) {
                ReviewAudioMode.GENERATED -> demoPlayer
                ReviewAudioMode.MINE -> minePlayer
                else -> origPlayer ?: minePlayer
            }
            if (activeMp == null || !runCatching { activeMp.isPlaying }.getOrDefault(false)) {
                notPlayingStreak++
                if (notPlayingStreak >= 2) {
                    if (playbackTime >= totalDuration - 0.35) playbackTime = totalDuration
                    pausePlayback()
                    break
                }
                continue
            }
            notPlayingStreak = 0
            val rawSec = runCatching { activeMp.currentPosition / 1000.0 }.getOrDefault(playbackTime)
            val refSec = if (activeMp === minePlayer) rawSec * effectiveAudioRate + effectiveAudioOffsetSec - lagSec else rawSec
            if (!isScrubbingBar) {
                playbackTime = refSec.coerceIn(minPlaybackTime, totalDuration)
            }
            // 我+原唱合听中若干声起点晚于当前播放头，到达起唱点时精准自动起播干声
            val waitTarget = pendingMineStartAtRefSec
            if (audioMode == ReviewAudioMode.BOTH && waitTarget != null && refSec >= waitTarget - 0.02) {
                pendingMineStartAtRefSec = null
                runCatching {
                    val mp = minePlayer
                    if (mp != null && !mp.isPlaying) {
                        val ms = (max(0.0, (refSec - waitTarget) / effectiveAudioRate) * 1000.0).toInt()
                            .coerceIn(0, max(0, mp.duration - 50))
                        mp.seekTo(ms)
                        applyMixVolumes(ReviewAudioMode.BOTH)
                        mp.start()
                    }
                }
            }
            if (isSegmentMode && playbackTime >= totalDuration - 0.08) {
                pausePlayback()
                break
            }
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            runCatching { minePlayer?.stop(); minePlayer?.release() }
            runCatching { origPlayer?.stop(); origPlayer?.release() }
            runCatching { demoPlayer?.stop(); demoPlayer?.release() }
            minePlayer = null
            origPlayer = null
            demoPlayer = null
            isPlaying = false
            isPlayingDemo = false
            generatedDemo?.let { d ->
                if (d.vocalOnlyFile != resolvedUserWav) runCatching { d.vocalOnlyFile.delete() }
                runCatching { d.fullMixFile.delete() }
            }
        }
    }

    if (showDeleteAudioDialog) {
        AlertDialog(
            onDismissRequest = { showDeleteAudioDialog = false },
            title = { Text("删除本场干声录音？", fontWeight = FontWeight.Bold) },
            text = { Text("仅删除你的本场干声音频以释放空间（评分报告与双轨曲线仍会保留）。删除后将无法再回放「听我的」或重新生成音色版。") },
            confirmButton = {
                TextButton(onClick = {
                    pausePlayback()
                    runCatching { minePlayer?.stop(); minePlayer?.release() }
                    minePlayer = null
                    loadedMinePath = null
                    repo.deleteReportAudio(report.id)
                    purifiedResult = null
                    usePurifiedView = false
                    if (audioMode == ReviewAudioMode.MINE || audioMode == ReviewAudioMode.BOTH) {
                        audioMode = ReviewAudioMode.ORIGINAL
                    }
                    applyMixVolumes()
                    showDeleteAudioDialog = false
                }) { Text("删除干声", color = KTVColors.NeonRed) }
            },
            dismissButton = {
                TextButton(onClick = { showDeleteAudioDialog = false }) { Text("取消") }
            }
        )
    }

    if (showDebugLogDialog) {
        AlertDialog(
            onDismissRequest = { showDebugLogDialog = false },
            title = { Text("实测诊断日志", fontWeight = FontWeight.Bold) },
            text = {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(340.dp)
                        .clip(RoundedCornerShape(8.dp))
                        .background(Color(0xFF0A0F1E))
                        .verticalScroll(rememberScrollState())
                        .padding(10.dp)
                ) {
                    SelectionContainer {
                        Text(
                            debugLogText,
                            fontSize = 10.5.sp,
                            fontFamily = FontFamily.Monospace,
                            color = Color(0xFFDBEAFE),
                            lineHeight = 14.sp
                        )
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    cm?.setPrimaryClip(ClipData.newPlainText("VocalPitchStudioDebugLog", debugLogText))
                    copiedDebugLog = true
                }) { Text(if (copiedDebugLog) "✓ 已复制" else "一键复制", color = KTVColors.NeonCyan) }
            },
            dismissButton = {
                TextButton(onClick = { showDebugLogDialog = false }) { Text("关闭") }
            }
        )
    }

    if (showRulesDialog) {
        AlertDialog(
            onDismissRequest = { showRulesDialog = false },
            title = { Text("1000 分制六维评分规则", fontWeight = FontWeight.Bold) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("• 音准 (满分 300 分)：全局延迟对齐 + 跨八度适配 + ±18¢ 微颤容差，50¢=84 分、100¢=52 分，结合单句覆盖门控按句长加权。", fontSize = 12.sp)
                    Text("• 节奏 (满分 200 分)：70% 整句进拍毫秒差（±50ms 满分，区分抢拍与拖拍）+ 30% 句内音符发声/气口时值贴合度。", fontSize = 12.sp)
                    Text("• 感情 (满分 150 分)：30% 整曲动态跨度 (dB) + 25% 句内/句间强弱塑造 + 45% 原唱情感走势贴合度（兼容短段与主歌）。", fontSize = 12.sp)
                    Text("• 气息 (满分 150 分)：针对 ≥0.30s 长音抵消自然颤音后，综合 45% 中段稳音 + 30% 尾音撑住度 + 25% 声压平稳与不断气。", fontSize = 12.sp)
                    Text("• 吐字 (满分 100 分)：40% 字头起音分离度 + 35% 对数标定 2–6kHz 咬字明亮度 + 25% 快词/句尾防吞字率。", fontSize = 12.sp)
                    Text("• 技巧 (满分 100 分)：基础分 + 人声乐句内自然颤音 + 滑音/转音 + 有效音域跨度加分。", fontSize = 12.sp)
                    Text("总分 = 六维实得分直加（SSS ≥950 / SS ≥900 / S ≥850 / A ≥750 / B ≥650）；开口率低于 30% 时按比例封顶防虚高。", fontSize = 11.sp, color = Color.Gray)
                }
            },
            confirmButton = {
                TextButton(onClick = { showRulesDialog = false }) { Text("知道了") }
            }
        )
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(KTVColors.BackgroundBrush)
            .statusBarsPadding()
            .navigationBarsPadding()
            .padding(horizontal = 14.dp, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(9.dp)
    ) {
        // 顶部返回 + 紧凑总分摘要 + 评分公式入口
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(top = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(9.dp)
        ) {
            Text(
                "‹ 返回",
                fontSize = 15.sp,
                fontWeight = FontWeight.Bold,
                color = KTVColors.NeonCyan,
                modifier = Modifier
                    .clip(CircleShape)
                    .background(KTVColors.NeonCyan.copy(alpha = 0.14f))
                    .clickable { onBack() }
                    .padding(horizontal = 10.dp, vertical = 6.dp)
            )
            Column(modifier = Modifier.weight(1f)) {
                val deltaPts = activeReport.totalScore1000 - report.totalScore1000
                Row(verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                    Text(
                        "${activeReport.totalScore1000}",
                        fontSize = 24.sp,
                        fontWeight = FontWeight.Black,
                        color = KTVColors.NeonPink
                    )
                    Text("/1000", fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.TextSecondary)
                    Text(
                        activeReport.grade,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Black,
                        color = KTVColors.colorForGrade(activeReport.grade),
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(KTVColors.colorForGrade(activeReport.grade).copy(alpha = 0.2f))
                            .padding(horizontal = 6.dp, vertical = 1.dp)
                    )
                    if (usePurifiedView && deltaPts != 0) {
                        Text(
                            if (deltaPts > 0) "+$deltaPts ↑" else "$deltaPts",
                            fontSize = 10.5.sp,
                            fontWeight = FontWeight.ExtraBold,
                            color = if (deltaPts > 0) KTVColors.NeonGreen else KTVColors.NeonAmber
                        )
                    }
                }
                Text(
                    "${activeReport.title} · 完整度 ${activeReport.dimensions.completeness.toInt()}%${if (usePurifiedView) " · AI高精版" else ""}",
                    fontSize = 10.5.sp,
                    color = if (usePurifiedView) KTVColors.NeonGreen else KTVColors.TextSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(
                    "🪵 日志",
                    fontSize = 10.5.sp,
                    fontWeight = FontWeight.Bold,
                    color = KTVColors.NeonAmber,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(KTVColors.NeonAmber.copy(alpha = 0.16f))
                        .clickable {
                            val verLabel = runCatching {
                                val pi = context.packageManager.getPackageInfo(context.packageName, 0)
                                val buildNo = androidx.core.content.pm.PackageInfoCompat.getLongVersionCode(pi)
                                "v${pi.versionName ?: "2.4.0"} Build $buildNo"
                            }.getOrDefault("v2.4.4 Build 30")
                            debugLogText = VocalScoringEngine.buildDebugDiagnosticLog(activeReport, effectiveReference, verLabel)
                            copiedDebugLog = false
                            showDebugLogDialog = true
                        }
                        .padding(horizontal = 8.dp, vertical = 5.dp)
                )
                Text(
                    "ⓘ 规则",
                    fontSize = 10.5.sp,
                    fontWeight = FontWeight.Bold,
                    color = KTVColors.NeonCyan,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(KTVColors.NeonCyan.copy(alpha = 0.16f))
                        .clickable { showRulesDialog = true }
                        .padding(horizontal = 8.dp, vertical = 5.dp)
                )
            }
        }

        // v2.4 可选扩展：外放干声 AI 提纯重算与原版对比横幅
        if (!isLiveSegmentReport && !isSlowRecordedTake && extSettings.enableSpeakerPurifyExtension && rawUserWav != null && effectiveReference != null) {
            fun runPurify() {
                if (isPurifying) return
                isPurifying = true
                purifyError = null
                purifyProgress = SeparationProgress("正在准备 AI 干声提纯...", 0.05f)
                scope.launch {
                    runCatching {
                        VocalPurifyService.purifyAndReevaluate(
                            context = context,
                            originalReport = report,
                            reference = effectiveReference,
                            rawUserWav = rawUserWav,
                            aiModelFile = repo.aiModelManager.activeModelFileOrNull(),
                            settings = AIExtensionSettings.current
                        ) { p -> purifyProgress = p }
                    }.onSuccess { res ->
                        purifiedResult = res
                        usePurifiedView = true
                    }.onFailure { err ->
                        purifyError = "提纯失败：${err.message ?: err.javaClass.simpleName}"
                    }
                    isPurifying = false
                }
            }

            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(12.dp))
                    .background(Color.White.copy(alpha = 0.05f))
                    .border(0.9.dp, KTVColors.NeonCyan.copy(alpha = 0.34f), RoundedCornerShape(12.dp))
                    .padding(horizontal = 10.dp, vertical = 7.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                val res = purifiedResult
                when {
                    isPurifying -> {
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp, color = KTVColors.NeonCyan)
                                Text(purifyProgress.stage, fontSize = 11.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                            }
                            Text("${(purifyProgress.fraction * 100).toInt()}%", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                        }
                        LinearProgressIndicator(
                            progress = { purifyProgress.fraction.coerceIn(0f, 1f) },
                            modifier = Modifier.fillMaxWidth(),
                            color = KTVColors.NeonPink,
                            trackColor = Color.White.copy(alpha = 0.1f)
                        )
                    }
                    res != null -> {
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                            Text(
                                "✨ 伴奏串音 -${res.bleedReductionDb.toInt()}dB · ${res.pitchEngine}",
                                fontSize = 10.5.sp,
                                fontWeight = FontWeight.Bold,
                                color = KTVColors.NeonGreen
                            )
                            Text("重新提纯", fontSize = 10.sp, color = KTVColors.TextSecondary, modifier = Modifier.clickable { runPurify() })
                        }
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            Box(
                                modifier = Modifier
                                    .weight(1f)
                                    .clip(RoundedCornerShape(8.dp))
                                    .background(if (!usePurifiedView) KTVColors.NeonCyan.copy(alpha = 0.24f) else Color.White.copy(alpha = 0.06f))
                                    .clickable { usePurifiedView = false }
                                    .padding(vertical = 5.dp),
                                contentAlignment = Alignment.Center
                            ) {
                                Text("原始实时版 (${report.totalScore1000})", fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = if (!usePurifiedView) KTVColors.NeonCyan else KTVColors.TextSecondary)
                            }
                            Box(
                                modifier = Modifier
                                    .weight(1f)
                                    .clip(RoundedCornerShape(8.dp))
                                    .then(if (usePurifiedView) Modifier.background(KTVColors.AccentBrush) else Modifier.background(Color.White.copy(alpha = 0.06f)))
                                    .clickable { usePurifiedView = true }
                                    .padding(vertical = 5.dp),
                                contentAlignment = Alignment.Center
                            ) {
                                Text("✨ AI高精版 (${res.refinedReport.totalScore1000})", fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = if (usePurifiedView) Color.White else KTVColors.TextSecondary)
                            }
                        }
                        Text(
                            "音准 ${report.dimensions.pitch.toInt()}→${res.refinedReport.dimensions.pitch.toInt()} · 气息 ${report.dimensions.breathStability.toInt()}→${res.refinedReport.dimensions.breathStability.toInt()} · 覆盖 ${report.dimensions.completeness.toInt()}%→${res.refinedReport.dimensions.completeness.toInt()}%",
                            fontSize = 10.sp,
                            color = KTVColors.TextSecondary
                        )
                    }
                    else -> {
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                            Column(modifier = Modifier.weight(1f)) {
                                Text("✨ 外放干声 AI 提纯重算（可选扩展）", fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = Color.White)
                                Text("抠掉外放伴奏串音并重算高精分，保留原分随时对比", fontSize = 10.sp, color = KTVColors.TextSecondary)
                            }
                            Text(
                                "AI 提纯",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Bold,
                                color = Color.White,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(KTVColors.AccentBrush)
                                    .clickable { runPurify() }
                                    .padding(horizontal = 10.dp, vertical = 5.dp)
                            )
                        }
                    }
                }
                purifyError?.let { Text(it, fontSize = 10.5.sp, color = KTVColors.NeonRed) }
            }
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
            ReportTabPill("🎧 音高对比复盘", selectedTab == 0, Modifier.weight(1f)) { selectedTab = 0 }
            ReportTabPill("📊 六维雷达与诊断", selectedTab == 1, Modifier.weight(1f)) { selectedTab = 1 }
        }

        if (selectedTab == 0) {
            // === Tab 0：全曲连续播放 + 三模式秒切 + 可点可拖吸顶双轨曲线 ===
            val shownT = if (isScrubbingBar) scrubBarTime else playbackTime
            val activePhraseIdx = activeReport.phrases.firstOrNull { shownT in it.startTime..it.endTime }?.phraseIndex

            GlassCard(modifier = Modifier.fillMaxWidth()) {
                Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
                    if (canPlayAny) {
                        // 1. 三模式无缝秒切（播放中切不中断）
                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            AudioModeChip(
                                mode = ReviewAudioMode.MINE,
                                selected = audioMode == ReviewAudioMode.MINE,
                                enabled = hasTempMine,
                                tint = REPORT_ORANGE,
                                modifier = Modifier.weight(1f)
                            ) {
                                selectAudioMode(ReviewAudioMode.MINE)
                            }
                            AudioModeChip(
                                mode = ReviewAudioMode.ORIGINAL,
                                selected = audioMode == ReviewAudioMode.ORIGINAL,
                                enabled = origVocalsFile != null,
                                tint = KTVColors.NeonCyan,
                                modifier = Modifier.weight(1f)
                            ) {
                                selectAudioMode(ReviewAudioMode.ORIGINAL)
                            }
                            AudioModeChip(
                                mode = ReviewAudioMode.BOTH,
                                selected = audioMode == ReviewAudioMode.BOTH,
                                enabled = hasTempMine && origVocalsFile != null && !isSlowRecordedTake,
                                tint = REPORT_PURPLE,
                                modifier = Modifier.weight(1f)
                            ) {
                                selectAudioMode(ReviewAudioMode.BOTH)
                            }
                            if (generatedDemo != null) {
                                AudioModeChip(
                                    mode = ReviewAudioMode.GENERATED,
                                    selected = audioMode == ReviewAudioMode.GENERATED,
                                    enabled = true,
                                    tint = KTVColors.NeonGreen,
                                    modifier = Modifier.weight(1f)
                                ) {
                                    selectAudioMode(ReviewAudioMode.GENERATED)
                                }
                            }
                        }
                        if (isSlowRecordedTake && hasTempMine) {
                            Text(
                                "慢速 (${String.format("%.2gx", effectiveAudioRate)}) 扒唱录音：支持分别回放「听我的」与「听原唱」",
                                fontSize = 10.sp,
                                color = KTVColors.TextSecondary
                            )
                        }

                        // 2. 全曲连续播放控制条
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(7.dp)
                        ) {
                            Box(
                                modifier = Modifier
                                    .size(30.dp)
                                    .clip(CircleShape)
                                    .background(KTVColors.AccentBrush)
                                    .clickable {
                                        if (isPlaying) pausePlayback()
                                        else {
                                            val startT = if (playbackTime >= totalDuration - 0.25) minPlaybackTime else max(minPlaybackTime, playbackTime)
                                            syncPlayersTo(
                                                refTimeSec = startT,
                                                startPlaying = true,
                                                mode = audioMode,
                                                fallbackToMineStartIfOutOfRange = true
                                            )
                                        }
                                    },
                                contentAlignment = Alignment.Center
                            ) {
                                Text(if (isPlaying) "⏸" else "▶", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = Color.White)
                            }
                            Text(fmtClock(shownT), fontSize = 10.sp, color = Color.White.copy(alpha = 0.85f))
                            Slider(
                                value = shownT.toFloat().coerceIn(minPlaybackTime.toFloat(), max(minPlaybackTime.toFloat() + 0.5f, totalDuration.toFloat())),
                                onValueChange = { v ->
                                    if (!isScrubbingBar) {
                                        wasPlayingBeforeScrub = isPlaying
                                        isScrubbingBar = true
                                        pausePlayback()
                                    }
                                    scrubBarTime = v.toDouble()
                                    playbackTime = v.toDouble()
                                },
                                onValueChangeFinished = {
                                    isScrubbingBar = false
                                    seekTo(scrubBarTime, autoPlay = wasPlayingBeforeScrub)
                                },
                                valueRange = minPlaybackTime.toFloat()..max(minPlaybackTime.toFloat() + 0.5f, totalDuration.toFloat()),
                                modifier = Modifier.weight(1f).height(24.dp),
                                colors = SliderDefaults.colors(
                                    thumbColor = modeTint(audioMode),
                                    activeTrackColor = modeTint(audioMode)
                                )
                            )
                            Text(fmtClock(totalDuration), fontSize = 10.sp, color = KTVColors.TextSecondary)
                        }
                        playbackNotice?.let { msg ->
                            Text(
                                msg,
                                fontSize = 10.5.sp,
                                color = KTVColors.NeonAmber,
                                lineHeight = 14.sp
                            )
                        }
                    }

                    // 3. 曲线显隐 + 紧凑实时音高偏差条
                    val rf = findNearestVoiced(effectiveReference?.frames.orEmpty(), shownT)
                    val uf = findNearestVoiced(activeReport.userFrames, shownT)
                    val rName = rf?.let { PitchMath.midiToNoteName(it.midi) } ?: "--"
                    val uName = uf?.let { PitchMath.midiToNoteName(it.midi) } ?: "--"
                    val centStr = if (rf != null && uf != null) {
                        val diff = ((uf.midi - activeReport.octaveShiftSemitones) - rf.midi) * 100.0
                        String.format("%+.0f¢", diff)
                    } else "--"

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Row(horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                            TrackTogglePill(
                                label = if (showOriginal) "✓ 原唱" else "○ 原唱",
                                active = showOriginal,
                                color = KTVColors.NeonCyan
                            ) { showOriginal = !showOriginal }
                            TrackTogglePill(
                                label = if (showMine) "✓ 我的" else "○ 我的",
                                active = showMine,
                                color = REPORT_ORANGE
                            ) { showMine = !showMine }
                        }
                        Row(
                            horizontalArrangement = Arrangement.spacedBy(5.dp),
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(Color.Black.copy(alpha = 0.45f))
                                .padding(horizontal = 8.dp, vertical = 3.dp)
                        ) {
                            Text("原 $rName", fontSize = 10.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                            Text("我 $uName", fontSize = 10.sp, fontWeight = FontWeight.Bold, color = REPORT_ORANGE)
                            Text(centStr, fontSize = 10.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonAmber)
                        }
                    }

                    // 4. 可点击/可拖动连续定位的双轨时间轴
                    InteractivePitchTimeline(
                        frames = activeReport.userFrames,
                        referenceFrames = effectiveReference?.frames.orEmpty(),
                        referenceNotes = effectiveReference?.phrases?.flatMap { it.notes }.orEmpty(),
                        isLive = false,
                        octaveShiftSemitones = activeReport.octaveShiftSemitones,
                        focusTime = focusTime,
                        playbackTime = shownT,
                        showOriginal = showOriginal,
                        showMine = showMine,
                        keepScreenOn = isPlaying,
                        onScrubStart = {
                            wasPlayingBeforeScrub = isPlaying
                            pausePlayback()
                        },
                        onScrubChange = { targetT ->
                            playbackTime = targetT
                            scrubBarTime = targetT
                        },
                        onScrubEnd = { targetT ->
                            seekTo(targetT, autoPlay = wasPlayingBeforeScrub)
                        },
                        onTapSeek = { targetT ->
                            seekTo(targetT, autoPlay = canPlayAny)
                        },
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(200.dp)
                    )
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("点任意乐句跳转连续播 · 共 ${activeReport.phrases.size} 句", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                if (hasTempMine && !isLiveSegmentReport) {
                    val sz = repo.reportAudioSizeLabel(report.id)?.let { " ($it)" } ?: ""
                    Text(
                        "🗑 删干声$sz",
                        fontSize = 10.5.sp,
                        fontWeight = FontWeight.Bold,
                        color = KTVColors.NeonRed,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(KTVColors.NeonRed.copy(alpha = 0.16f))
                            .clickable { showDeleteAudioDialog = true }
                            .padding(horizontal = 8.dp, vertical = 2.dp)
                    )
                } else {
                    Text("仅原唱", fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                }
            }

            // 5. 独立滚动逐句快捷书签列表
            LazyColumn(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                items(activeReport.phrases, key = { it.phraseIndex }) { ph ->
                    val isCurrent = activePhraseIdx == ph.phraseIndex
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(13.dp))
                            .background(if (isCurrent) KTVColors.NeonAmber.copy(alpha = 0.12f) else KTVColors.CardBg)
                            .border(
                                1.dp,
                                if (isCurrent) KTVColors.NeonAmber.copy(alpha = 0.65f) else KTVColors.CardBorder,
                                RoundedCornerShape(13.dp)
                            )
                            .clickable {
                                val startT = max(0.0, ph.startTime - 0.15)
                                focusTime = startT
                                seekTo(startT, autoPlay = canPlayAny)
                            }
                            .padding(11.dp),
                        verticalArrangement = Arrangement.spacedBy(5.dp)
                    ) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Row(
                                modifier = Modifier.weight(1f),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp)
                            ) {
                                Text(
                                    if (isCurrent && isPlaying) "🔊" else "▶",
                                    fontSize = 11.sp,
                                    color = if (isCurrent) KTVColors.NeonAmber else KTVColors.NeonCyan
                                )
                                Text(
                                    if (ph.lyric.isBlank()) "第 ${ph.phraseIndex + 1} 乐句" else "${ph.phraseIndex + 1}. ${ph.lyric}",
                                    fontSize = 13.5.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = Color.White,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis
                                )
                            }
                            Text(
                                "${ph.score.roundToInt()} ${ph.rating}",
                                fontSize = 12.sp,
                                fontWeight = FontWeight.Bold,
                                color = KTVColors.colorForRating(ph.rating)
                            )
                        }
                        Text(
                            "${fmtClock(ph.startTime)}–${fmtClock(ph.endTime)} · 音准 ${String.format("%+.0f¢", ph.signedCentBias)} · 进唱 ${String.format("%+.0fms", ph.onsetOffsetMs)} · ${ph.feedback}",
                            fontSize = 10.5.sp,
                            color = if (ph.score < 75) KTVColors.NeonAmber else KTVColors.TextSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                }
            }
        } else {
            // === Tab 1：1000分制总分 + 六维雷达 + 分音区实测热力 + 逐曲数据诊断 ===
            val diag = activeReport.diagnostics
            val breakdown = activeReport.dimensions.scoreBreakdown1000()

            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                GlassCard(modifier = Modifier.fillMaxWidth()) {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Column {
                                Text(
                                    if (usePurifiedView) "综合唱功总分（AI 提纯高精版）" else "综合唱功总分",
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = if (usePurifiedView) KTVColors.NeonGreen else KTVColors.TextSecondary
                                )
                                Row(verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                                    Text("${activeReport.totalScore1000}", fontSize = 40.sp, fontWeight = FontWeight.Black, color = KTVColors.NeonPink)
                                    Text("/ 1000 分", fontSize = 13.sp, fontWeight = FontWeight.Bold, color = Color.White.copy(alpha = 0.72f))
                                }
                            }
                            Column(horizontalAlignment = Alignment.End) {
                                Text(activeReport.grade, fontSize = 30.sp, fontWeight = FontWeight.Black, color = KTVColors.colorForGrade(activeReport.grade))
                                Text("六维实得分直加", fontSize = 10.sp, color = KTVColors.TextSecondary)
                            }
                        }

                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            activeReport.personaTags.take(4).forEach { tag ->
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
                            MiniMetric("有效音域", "${activeReport.lowestNote ?: "--"}–${activeReport.highestNote ?: "--"}", Modifier.weight(1f))
                            MiniMetric("颤音/滑音", "${activeReport.vibratoCount}次 / ${activeReport.glissandoCount}次", Modifier.weight(1f))
                            MiniMetric("对齐/八度", "${activeReport.estimatedLatencyMs.toInt()}ms / ${activeReport.octaveShiftSemitones}", Modifier.weight(1f))
                        }
                    }
                }

                // 六维雷达图 + 1000分制分项实得分条
                GlassCard(modifier = Modifier.fillMaxWidth()) {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text("六维唱功能力雷达（满分 1000 分）", fontSize = 14.5.sp, fontWeight = FontWeight.Bold, color = Color.White)
                        RadarChart(dimensions = activeReport.dimensions, modifier = Modifier.fillMaxWidth().height(225.dp))
                        Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
                            breakdown.forEach { item ->
                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Text(item.label, fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = Color.White.copy(alpha = 0.9f), modifier = Modifier.width(34.dp))
                                    Box(
                                        modifier = Modifier
                                            .weight(1f)
                                            .height(7.dp)
                                            .clip(CircleShape)
                                            .background(Color.White.copy(alpha = 0.08f))
                                    ) {
                                        Box(
                                            modifier = Modifier
                                                .fillMaxWidth((item.score100 / 100.0).toFloat().coerceIn(0f, 1f))
                                                .height(7.dp)
                                                .clip(CircleShape)
                                                .background(KTVColors.AccentBrush)
                                        )
                                    }
                                    Text("${item.points}/${item.maxPoints}", fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan, modifier = Modifier.width(56.dp))
                                }
                            }
                        }
                    }
                }

                // 分音区实测热力卡 + 节奏与尾音吐字指标卡
                if (diag != null) {
                    GlassCard(modifier = Modifier.fillMaxWidth()) {
                        Column(verticalArrangement = Arrangement.spacedBy(9.dp)) {
                            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                Text("🎯 分音区实测音准", fontSize = 14.sp, fontWeight = FontWeight.Bold, color = Color.White)
                                Text("均差 ${diag.meanAbsCentError.toInt()}¢", fontSize = 11.sp, color = KTVColors.TextSecondary)
                            }
                            if (diag.registers.isNotEmpty()) {
                                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                                    diag.registers.forEach { reg ->
                                        val ab = abs(reg.signedCentBias)
                                        val col = when {
                                            ab >= 30.0 -> REPORT_ORANGE
                                            ab >= 18.0 -> KTVColors.NeonAmber
                                            else -> KTVColors.NeonGreen
                                        }
                                        Column(
                                            horizontalAlignment = Alignment.CenterHorizontally,
                                            modifier = Modifier
                                                .weight(1f)
                                                .clip(RoundedCornerShape(10.dp))
                                                .background(col.copy(alpha = 0.11f))
                                                .border(1.dp, col.copy(alpha = 0.42f), RoundedCornerShape(10.dp))
                                                .padding(vertical = 8.dp, horizontal = 4.dp)
                                        ) {
                                            Text(reg.label, fontSize = 10.sp, color = KTVColors.TextSecondary)
                                            Text(reg.noteRange, fontSize = 10.5.sp, fontWeight = FontWeight.Bold, color = Color.White.copy(alpha = 0.85f))
                                            Text(String.format("%+.0f¢", reg.signedCentBias), fontSize = 15.sp, fontWeight = FontWeight.Black, color = col)
                                        }
                                    }
                                }
                            }
                            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Column(
                                    modifier = Modifier
                                        .weight(1f)
                                        .clip(RoundedCornerShape(10.dp))
                                        .background(Color.Black.copy(alpha = 0.32f))
                                        .padding(9.dp),
                                    verticalArrangement = Arrangement.spacedBy(2.dp)
                                ) {
                                    Text("🥁 节奏分布", fontSize = 10.sp, color = KTVColors.TextSecondary)
                                    Text("准 ${diag.onBeatCount} · 抢 ${diag.earlyCount} · 拖 ${diag.lateCount}", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = Color.White)
                                    Text(diag.worstRhythmDetail, fontSize = 10.sp, color = Color.White.copy(alpha = 0.72f), maxLines = 2, overflow = TextOverflow.Ellipsis)
                                }
                                Column(
                                    modifier = Modifier
                                        .weight(1f)
                                        .clip(RoundedCornerShape(10.dp))
                                        .background(Color.Black.copy(alpha = 0.32f))
                                        .padding(9.dp),
                                    verticalArrangement = Arrangement.spacedBy(2.dp)
                                ) {
                                    Text("🫁 尾音与吐字", fontSize = 10.sp, color = KTVColors.TextSecondary)
                                    Text(
                                        if (diag.tailPitchDropCents < -18.0) "尾音掉 ${abs(diag.tailPitchDropCents).toInt()}¢"
                                        else "咬字明亮 ${diag.articulationBrightness.toInt()}%",
                                        fontSize = 12.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = if (diag.tailPitchDropCents < -18.0) REPORT_ORANGE else KTVColors.NeonCyan
                                    )
                                    Text(
                                        if (diag.tailPitchDropCents < -18.0) diag.tailDropSummary else diag.articulationSummary,
                                        fontSize = 10.sp,
                                        color = Color.White.copy(alpha = 0.72f),
                                        maxLines = 2,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                }
                            }
                        }
                    }

                    // 本场专属逐句实测诊断（支持一键跳转合听！）
                    GlassCard(modifier = Modifier.fillMaxWidth()) {
                        Column(verticalArrangement = Arrangement.spacedBy(9.dp)) {
                            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                Text("✨ 本场专属实测诊断", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                                Text("基于 ${report.phrases.size} 句实测", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                            }
                            diag.items.forEach { item ->
                                DiagnosisCardView(
                                    item = item,
                                    canJump = canPlayAny,
                                    onJump = { jt -> jumpToCompareAndPlay(jt) }
                                )
                            }
                        }
                    }
                } else {
                    GlassCard(modifier = Modifier.fillMaxWidth()) {
                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text("✨ 声乐诊断与提升建议", fontSize = 15.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                            report.summaryAdvice.forEach { tip ->
                                Text("• $tip", fontSize = 13.sp, color = Color.White.copy(alpha = 0.9f))
                            }
                        }
                    }
                }

                // 4.5 大模型 API：AI 声乐私教 1 对 1 点评（可选扩展，不配 Key 自动收纳）
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp))
                        .background(REPORT_PURPLE.copy(alpha = 0.11f))
                        .border(1.dp, REPORT_PURPLE.copy(alpha = 0.36f), RoundedCornerShape(14.dp))
                        .padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(9.dp)
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable { showCoachSection = !showCoachSection },
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text("🎓 AI 声乐私教 1 对 1 点评", fontSize = 14.sp, fontWeight = FontWeight.Bold, color = Color.White)
                        Text(
                            if (extSettings.isCoachConfigured) "${extSettings.coachProvider.displayName} ${if (showCoachSection) "▴" else "▾"}" else "未配置 API",
                            fontSize = 10.5.sp,
                            fontWeight = FontWeight.Bold,
                            color = REPORT_PURPLE,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(REPORT_PURPLE.copy(alpha = 0.22f))
                                .padding(horizontal = 8.dp, vertical = 3.dp)
                        )
                    }

                    if (showCoachSection) {
                        if (!extSettings.isCoachConfigured) {
                            Text(
                                "在底部「✨ AI扩展」中填入 DeepSeek / 通义千问 / Gemini / OpenAI API Key 即可基于本场实测数据生成专属私教复盘与多轮问答。",
                                fontSize = 11.sp,
                                color = KTVColors.TextSecondary
                            )
                        } else {
                            fun requestInitialReview() {
                                if (isCoachLoading) return
                                isCoachLoading = true
                                coachError = null
                                coachMessages = emptyList()
                                scope.launch {
                                    runCatching {
                                        AIVocalCoachService.generateInitialReview(activeReport, effectiveReference, AIExtensionSettings.current)
                                    }.onSuccess { text ->
                                        coachMessages = listOf(AICoachMessage(role = "assistant", content = text))
                                    }.onFailure { err ->
                                        coachError = err.message ?: "请求失败"
                                    }
                                    isCoachLoading = false
                                }
                            }

                            if (coachMessages.isEmpty() && !isCoachLoading) {
                                Box(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(11.dp))
                                        .background(KTVColors.AccentBrush)
                                        .clickable { requestInitialReview() }
                                        .padding(vertical = 10.dp),
                                    contentAlignment = Alignment.Center
                                ) {
                                    Text("✨ 生成本场 AI 声乐私教点评", fontSize = 12.5.sp, fontWeight = FontWeight.Bold, color = Color.White)
                                }
                            } else {
                                coachMessages.forEach { msg ->
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(12.dp))
                                            .background(if (msg.role == "assistant") Color.Black.copy(alpha = 0.38f) else KTVColors.NeonCyan.copy(alpha = 0.12f))
                                            .border(
                                                0.8.dp,
                                                if (msg.role == "assistant") REPORT_PURPLE.copy(alpha = 0.24f) else KTVColors.NeonCyan.copy(alpha = 0.26f),
                                                RoundedCornerShape(12.dp)
                                            )
                                            .padding(12.dp),
                                        verticalArrangement = Arrangement.spacedBy(8.dp)
                                    ) {
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            horizontalArrangement = Arrangement.SpaceBetween,
                                            verticalAlignment = Alignment.CenterVertically
                                        ) {
                                            Text(
                                                if (msg.role == "assistant") "🎓 声乐私教" else "我",
                                                fontSize = 11.5.sp,
                                                fontWeight = FontWeight.Bold,
                                                color = if (msg.role == "assistant") REPORT_PURPLE else KTVColors.NeonCyan
                                            )
                                            if (msg.role == "assistant") {
                                                Text(
                                                    if (copiedCoachMsgId == msg.id) "✓ 已复制" else "复制",
                                                    fontSize = 10.5.sp,
                                                    fontWeight = FontWeight.Bold,
                                                    color = if (copiedCoachMsgId == msg.id) KTVColors.NeonGreen else KTVColors.TextSecondary,
                                                    modifier = Modifier
                                                        .clip(CircleShape)
                                                        .background(Color.White.copy(alpha = 0.08f))
                                                        .clickable {
                                                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                                            cm?.setPrimaryClip(ClipData.newPlainText("AICoachReview", msg.content))
                                                            copiedCoachMsgId = msg.id
                                                        }
                                                        .padding(horizontal = 8.dp, vertical = 3.dp)
                                                )
                                            }
                                        }

                                        if (msg.role == "assistant") {
                                            AICoachMarkdownText(markdown = msg.content)
                                        } else {
                                            Text(msg.content, fontSize = 13.sp, color = Color.White.copy(alpha = 0.94f), lineHeight = 19.sp)
                                        }

                                        if (msg.role == "assistant") {
                                            val links = AIVocalCoachService.extractTimestampLinks(msg.content)
                                            if (links.isNotEmpty()) {
                                                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                                    Box(
                                                        modifier = Modifier
                                                            .fillMaxWidth()
                                                            .height(1.dp)
                                                            .background(Color.White.copy(alpha = 0.10f))
                                                    )
                                                    Text("🎯 点击跳回音高对比回听", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                                                    Row(
                                                        modifier = Modifier.horizontalScroll(rememberScrollState()),
                                                        horizontalArrangement = Arrangement.spacedBy(7.dp)
                                                    ) {
                                                        links.forEach { link ->
                                                            Text(
                                                                "▶ ${link.label}",
                                                                fontSize = 11.sp,
                                                                fontWeight = FontWeight.Bold,
                                                                color = KTVColors.NeonCyan,
                                                                modifier = Modifier
                                                                    .clip(CircleShape)
                                                                    .background(KTVColors.NeonCyan.copy(alpha = 0.18f))
                                                                    .border(0.8.dp, KTVColors.NeonCyan.copy(alpha = 0.45f), CircleShape)
                                                                    .clickable { jumpToCompareAndPlay(link.seconds) }
                                                                    .padding(horizontal = 9.dp, vertical = 5.dp)
                                                            )
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }

                                if (isCoachLoading) {
                                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                        CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp, color = REPORT_PURPLE)
                                        Text("私教正在结合实测音高与气息数据思考中…", fontSize = 11.sp, color = KTVColors.TextSecondary)
                                    }
                                }

                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    OutlinedTextField(
                                        value = coachQuestion,
                                        onValueChange = { coachQuestion = it },
                                        singleLine = true,
                                        placeholder = { Text("追问私教：如“高潮 A4 怎么不挤卡？”", fontSize = 11.sp, color = KTVColors.TextSecondary) },
                                        modifier = Modifier.weight(1f),
                                        colors = OutlinedTextFieldDefaults.colors(
                                            focusedTextColor = Color.White,
                                            unfocusedTextColor = Color.White,
                                            focusedBorderColor = REPORT_PURPLE,
                                            unfocusedBorderColor = Color.White.copy(alpha = 0.16f)
                                        )
                                    )
                                    Text(
                                        "发送",
                                        fontSize = 11.5.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = Color.White,
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(KTVColors.AccentBrush)
                                            .clickable(enabled = !isCoachLoading && coachQuestion.trim().isNotEmpty()) {
                                                val q = coachQuestion.trim()
                                                val prior = coachMessages
                                                coachMessages = coachMessages + AICoachMessage(role = "user", content = q)
                                                coachQuestion = ""
                                                isCoachLoading = true
                                                coachError = null
                                                scope.launch {
                                                    runCatching {
                                                        AIVocalCoachService.sendFollowUp(activeReport, effectiveReference, prior, q, AIExtensionSettings.current)
                                                    }.onSuccess { reply ->
                                                        coachMessages = coachMessages + AICoachMessage(role = "assistant", content = reply)
                                                    }.onFailure { err ->
                                                        coachError = err.message ?: "追问失败"
                                                    }
                                                    isCoachLoading = false
                                                }
                                            }
                                            .padding(horizontal = 12.dp, vertical = 9.dp)
                                    )
                                }

                                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                                    Text(
                                        "重新生成点评",
                                        fontSize = 10.5.sp,
                                        color = KTVColors.TextSecondary,
                                        modifier = Modifier.clickable(enabled = !isCoachLoading) { requestInitialReview() }
                                    )
                                }
                            }
                            coachError?.let { Text(it, fontSize = 11.sp, color = KTVColors.NeonRed) }
                        }
                    }
                }

                // 5. 低调折叠的实验室入口（放在报告最底部，不喧宾夺主）
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(11.dp))
                        .background(Color.White.copy(alpha = 0.04f))
                        .border(0.8.dp, Color.White.copy(alpha = 0.08f), RoundedCornerShape(11.dp))
                        .padding(horizontal = 11.dp, vertical = 9.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable { showTimbreLab = !showTimbreLab },
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text("🧪 实验室 · 我的音色满分版（含BGM）", fontSize = 11.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White.copy(alpha = 0.65f))
                        Text(if (showTimbreLab) "收起 ▾" else "试验 ▸", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                    }

                    if (showTimbreLab) {
                        Text(
                            "双引擎试验：点「离线修音+BGM」直接在手机本地按原唱音准/强弱自动修音并混入伴奏；填电脑 Seed-VC 地址可解锁 100% 还原原唱六维的 AI 音色替换。",
                            fontSize = 10.5.sp,
                            color = KTVColors.TextSecondary
                        )
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            OutlinedTextField(
                                value = seedVcUrl,
                                onValueChange = { seedVcUrl = it },
                                singleLine = true,
                                placeholder = { Text("http://192.168.1.8:7865", fontSize = 11.sp, color = KTVColors.TextSecondary) },
                                modifier = Modifier.weight(1f),
                                colors = OutlinedTextFieldDefaults.colors(
                                    focusedTextColor = Color.White,
                                    unfocusedTextColor = Color.White,
                                    focusedBorderColor = KTVColors.NeonCyan,
                                    unfocusedBorderColor = Color.White.copy(alpha = 0.16f)
                                )
                            )
                            Text(
                                "保存",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Bold,
                                color = KTVColors.NeonCyan,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(8.dp))
                                    .background(KTVColors.NeonCyan.copy(alpha = 0.2f))
                                    .clickable {
                                        VoiceDemoLabService.saveServerUrl(context, seedVcUrl)
                                        labStatus = "✓ 已保存服务地址"
                                    }
                                    .padding(horizontal = 9.dp, vertical = 8.dp)
                            )
                            Text(
                                "测试",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Bold,
                                color = KTVColors.NeonGreen,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(8.dp))
                                    .background(KTVColors.NeonGreen.copy(alpha = 0.2f))
                                    .clickable {
                                        VoiceDemoLabService.saveServerUrl(context, seedVcUrl)
                                        labStatus = "正在探测电脑服务…"
                                        scope.launch {
                                            labStatus = VoiceDemoLabService.pingServer(seedVcUrl)
                                        }
                                    }
                                    .padding(horizontal = 9.dp, vertical = 8.dp)
                            )
                        }

                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Box(
                                modifier = Modifier
                                    .weight(1f)
                                    .clip(RoundedCornerShape(9.dp))
                                    .background(KTVColors.NeonPink.copy(alpha = if (!isGeneratingDemo && hasTempMine && origVocalsFile != null && accBgmFile != null) 0.24f else 0.08f))
                                    .border(0.9.dp, KTVColors.NeonPink.copy(alpha = 0.5f), RoundedCornerShape(9.dp))
                                    .clickable(enabled = !isGeneratingDemo && hasTempMine && origVocalsFile != null && accBgmFile != null) {
                                        val uFile = resolvedUserWav ?: return@clickable
                                        val vFile = origVocalsFile ?: return@clickable
                                        val bFile = accBgmFile ?: return@clickable
                                        VoiceDemoLabService.saveServerUrl(context, seedVcUrl)
                                        pausePlayback()
                                        runCatching { demoPlayer?.stop(); demoPlayer?.release() }
                                        demoPlayer = null
                                        isPlayingDemo = false
                                        isGeneratingDemo = true
                                        labStatus = "准备上传至 Seed-VC 服务…"
                                        scope.launch {
                                            runCatching {
                                                VoiceDemoLabService.generateWithSeedVC(
                                                    cacheDir = context.cacheDir,
                                                    serverBaseUrl = seedVcUrl,
                                                    userVoiceFile = uFile,
                                                    originalVocalsFile = vFile,
                                                    accompanimentFile = bFile,
                                                    onStatus = { msg -> labStatus = msg }
                                                )
                                            }.onSuccess { res ->
                                                generatedDemo = res
                                                labStatus = "✓ 生成完成（点下方播放或保存到本地）"
                                            }.onFailure { err ->
                                                labStatus = err.message ?: "生成失败"
                                            }
                                            isGeneratingDemo = false
                                        }
                                    }
                                    .padding(vertical = 8.dp),
                                contentAlignment = Alignment.Center
                            ) {
                                Text(if (isGeneratingDemo) "生成中…" else "✨ AI音色替换+BGM", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonPink)
                            }

                            Box(
                                modifier = Modifier
                                    .clip(RoundedCornerShape(9.dp))
                                    .background(KTVColors.NeonCyan.copy(alpha = 0.20f))
                                    .border(0.9.dp, KTVColors.NeonCyan.copy(alpha = 0.45f), RoundedCornerShape(9.dp))
                                    .clickable(enabled = !isGeneratingDemo) {
                                        val uFile = resolvedUserWav
                                        val bFile = accBgmFile
                                        if (uFile == null) {
                                            labStatus = "本场干声已删除或为旧版未保留记录，新唱一曲后将自动保留干声。"
                                            return@clickable
                                        }
                                        if (bFile == null) {
                                            labStatus = "该歌曲缺少伴奏文件，无法离线混音。"
                                            return@clickable
                                        }
                                        pausePlayback()
                                        runCatching { demoPlayer?.stop(); demoPlayer?.release() }
                                        demoPlayer = null
                                        isPlayingDemo = false
                                        isGeneratingDemo = true
                                        labStatus = "手机离线正在按原唱音准与强弱修音 + 混入 BGM…"
                                        scope.launch {
                                            runCatching {
                                                VoiceDemoLabService.generateOfflineAutoTuneMix(
                                                    cacheDir = context.cacheDir,
                                                    userVoiceFile = uFile,
                                                    accompanimentFile = bFile,
                                                    userFrames = report.userFrames,
                                                    referenceFrames = reference?.frames.orEmpty(),
                                                    latencyMs = report.estimatedLatencyMs,
                                                    octaveShiftSemitones = report.octaveShiftSemitones
                                                )
                                            }.onSuccess { res ->
                                                generatedDemo = res
                                                labStatus = "✓ 已生成离线修音版（点下方播放按钮试听）"
                                            }.onFailure { err ->
                                                labStatus = "离线修音失败：${err.message}"
                                            }
                                            isGeneratingDemo = false
                                        }
                                    }
                                    .padding(horizontal = 10.dp, vertical = 8.dp),
                                contentAlignment = Alignment.Center
                            ) {
                                Text(if (isGeneratingDemo) "修音中…" else "🎛 离线修音+BGM", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                            }
                        }

                        if (!hasTempMine) {
                            Text("本场干声已删除或为旧版未保留记录，新唱一曲后将自动保留干声（可随时删除）。", fontSize = 10.sp, color = KTVColors.TextSecondary)
                        } else {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text("✓ 本场干声已保留，历史报告也可随时回放/生成", fontSize = 10.sp, color = KTVColors.NeonGreen.copy(alpha = 0.85f))
                                Text(
                                    "删除干声",
                                    fontSize = 10.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = KTVColors.NeonRed,
                                    modifier = Modifier.clickable { showDeleteAudioDialog = true }
                                )
                            }
                        }
                        labStatus?.let { st ->
                            Text(st, fontSize = 10.5.sp, color = KTVColors.NeonAmber)
                        }

                        generatedDemo?.let { demo ->
                            Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
                                Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
                                    Text(
                                        if (isPlayingDemo) "⏸ 暂停" else "▶ 播放 ${demo.engineLabel}",
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = KTVColors.NeonGreen,
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(KTVColors.NeonGreen.copy(alpha = 0.22f))
                                            .clickable {
                                                if (isPlayingDemo) {
                                                    runCatching { demoPlayer?.stop(); demoPlayer?.release() }
                                                    demoPlayer = null
                                                    isPlayingDemo = false
                                                } else {
                                                    pausePlayback()
                                                    val f = if (demoPlayWithBgm) demo.fullMixFile else demo.vocalOnlyFile
                                                    runCatching {
                                                        val mp = MediaPlayer().apply {
                                                            setAudioAttributes(mediaAttrs())
                                                            setDataSource(f.absolutePath)
                                                            prepare()
                                                            setOnCompletionListener { isPlayingDemo = false }
                                                            start()
                                                        }
                                                        demoPlayer = mp
                                                        isPlayingDemo = true
                                                    }.onFailure { err ->
                                                        labStatus = "播放失败：${err.message}"
                                                    }
                                                }
                                            }
                                            .padding(horizontal = 10.dp, vertical = 6.dp)
                                    )
                                    Text(
                                        if (demoPlayWithBgm) "🎵 含BGM" else "🎙 纯人声",
                                        fontSize = 10.5.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = Color.White.copy(alpha = 0.85f),
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(Color.White.copy(alpha = 0.1f))
                                            .clickable {
                                                demoPlayWithBgm = !demoPlayWithBgm
                                                runCatching { demoPlayer?.stop(); demoPlayer?.release() }
                                                demoPlayer = null
                                                isPlayingDemo = false
                                            }
                                            .padding(horizontal = 8.dp, vertical = 6.dp)
                                    )
                                }
                                Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
                                    Text(
                                        "📈 看音高图",
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = KTVColors.NeonCyan,
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(KTVColors.NeonCyan.copy(alpha = 0.22f))
                                            .border(0.8.dp, KTVColors.NeonCyan.copy(alpha = 0.45f), CircleShape)
                                            .clickable {
                                                runCatching { demoPlayer?.stop(); demoPlayer?.release() }
                                                demoPlayer = null
                                                isPlayingDemo = false
                                                selectedTab = 0
                                                audioMode = ReviewAudioMode.GENERATED
                                                val startT = max(0.0, (report.phrases.firstOrNull()?.startTime ?: 0.0) - 0.25)
                                                focusTime = startT
                                                seekTo(startT, autoPlay = true)
                                            }
                                            .padding(horizontal = 10.dp, vertical = 6.dp)
                                    )
                                    Text(
                                        "💾 保存到本地",
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = KTVColors.NeonPink,
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(KTVColors.NeonPink.copy(alpha = 0.22f))
                                            .border(0.8.dp, KTVColors.NeonPink.copy(alpha = 0.45f), CircleShape)
                                            .clickable {
                                                val safeTitle = report.title.replace("/", "-").replace(":", "-")
                                                val suffix = if (demoPlayWithBgm) "含BGM" else "纯人声"
                                                saveDemoLauncher.launch("${safeTitle}_${demo.engineLabel}_${suffix}.wav")
                                            }
                                            .padding(horizontal = 10.dp, vertical = 6.dp)
                                    )
                                }
                            }
                        }
                    }
                }
                Spacer(Modifier.height(12.dp))
            }
        }
    }
}

@Composable
private fun AudioModeChip(
    mode: ReviewAudioMode,
    selected: Boolean,
    enabled: Boolean,
    tint: Color,
    modifier: Modifier,
    onClick: () -> Unit
) {
    Box(
        modifier = modifier
            .clip(RoundedCornerShape(9.dp))
            .background(if (selected) tint.copy(alpha = 0.28f) else Color.White.copy(alpha = 0.07f))
            .border(if (selected) 1.2.dp else 0.8.dp, if (selected) tint else Color.White.copy(alpha = 0.10f), RoundedCornerShape(9.dp))
            .clickable(enabled = enabled) { onClick() }
            .padding(vertical = 7.dp),
        contentAlignment = Alignment.Center
    ) {
        Text(
            mode.label,
            fontSize = 11.sp,
            fontWeight = FontWeight.Bold,
            color = when {
                !enabled -> Color.White.copy(alpha = 0.3f)
                selected -> tint
                else -> Color.White.copy(alpha = 0.85f)
            }
        )
    }
}

@Composable
private fun DiagnosisCardView(item: DiagnosisItem, canJump: Boolean, onJump: (Double) -> Unit) {
    val accent = when (item.severity) {
        "warn" -> REPORT_ORANGE
        "amber" -> KTVColors.NeonAmber
        "good" -> KTVColors.NeonGreen
        else -> KTVColors.NeonCyan
    }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(11.dp))
            .background(Color.Black.copy(alpha = 0.34f))
            .border(1.dp, accent.copy(alpha = 0.35f), RoundedCornerShape(11.dp))
            .padding(10.dp),
        verticalArrangement = Arrangement.spacedBy(5.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(
                item.badge,
                fontSize = 11.sp,
                fontWeight = FontWeight.Bold,
                color = accent,
                modifier = Modifier
                    .clip(RoundedCornerShape(6.dp))
                    .background(accent.copy(alpha = 0.22f))
                    .padding(horizontal = 7.dp, vertical = 3.dp)
            )
            val jt = item.jumpTime
            val jl = item.jumpLabel
            if (jt != null && jl != null && canJump) {
                Text(
                    "▶ $jl",
                    fontSize = 10.5.sp,
                    fontWeight = FontWeight.Bold,
                    color = KTVColors.NeonCyan,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(KTVColors.NeonCyan.copy(alpha = 0.18f))
                        .border(0.9.dp, KTVColors.NeonCyan.copy(alpha = 0.45f), CircleShape)
                        .clickable { onJump(jt) }
                        .padding(horizontal = 9.dp, vertical = 4.dp)
                )
            }
        }
        Text(item.body, fontSize = 12.sp, color = Color.White.copy(alpha = 0.92f), lineHeight = 17.sp)
        if (!item.actionTip.isNullOrBlank()) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(7.dp))
                    .background(Color.White.copy(alpha = 0.05f))
                    .padding(7.dp)
            ) {
                Text("练法：", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                Text(item.actionTip, fontSize = 11.sp, color = Color.White.copy(alpha = 0.78f), lineHeight = 15.sp)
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
            .padding(horizontal = 8.dp, vertical = 3.dp)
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

private fun modeTint(mode: ReviewAudioMode): Color = when (mode) {
    ReviewAudioMode.MINE -> REPORT_ORANGE
    ReviewAudioMode.ORIGINAL -> KTVColors.NeonCyan
    ReviewAudioMode.BOTH -> REPORT_PURPLE
    ReviewAudioMode.GENERATED -> KTVColors.NeonGreen
}

private fun fmtClock(sec: Double): String {
    val s = sec.toInt().coerceAtLeast(0)
    return "${s / 60}:${String.format("%02d", s % 60)}"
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
