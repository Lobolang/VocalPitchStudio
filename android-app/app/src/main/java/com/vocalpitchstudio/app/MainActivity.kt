package com.vocalpitchstudio.app

import android.Manifest
import android.content.pm.PackageManager
import android.graphics.Color as AndroidColor
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Assessment
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.GraphicEq
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat
import com.vocalpitchstudio.app.audio.AIExtensionSettings
import com.vocalpitchstudio.app.audio.AudioEngineController
import com.vocalpitchstudio.app.audio.LiveAnalysisItem
import com.vocalpitchstudio.app.audio.LiveAnalysisRepository
import com.vocalpitchstudio.app.audio.MdxNetSeparator
import com.vocalpitchstudio.app.audio.SongLibraryRepository
import com.vocalpitchstudio.app.audio.SwiftF0OnnxEngine
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.SongPackage
import com.vocalpitchstudio.app.model.VocalReport
import com.vocalpitchstudio.app.ui.AIExtensionsHubScreen
import com.vocalpitchstudio.app.ui.HistoryScreen
import com.vocalpitchstudio.app.ui.KeepScreenOnEffect
import com.vocalpitchstudio.app.ui.KTVColors
import com.vocalpitchstudio.app.ui.LiveAnalysisScreen
import com.vocalpitchstudio.app.ui.LiveTunerScreen
import com.vocalpitchstudio.app.ui.SingStudioScreen
import com.vocalpitchstudio.app.ui.SongLibraryScreen
import com.vocalpitchstudio.app.ui.VocalReportScreen
import java.io.File

class MainActivity : ComponentActivity() {
    private val audioController by lazy { AudioEngineController(applicationContext.cacheDir) }
    private val libraryRepo by lazy { SongLibraryRepository(applicationContext) }
    private val liveRepo by lazy { LiveAnalysisRepository(applicationContext) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.dark(AndroidColor.TRANSPARENT),
            navigationBarStyle = SystemBarStyle.dark(AndroidColor.TRANSPARENT)
        )
        AIExtensionSettings.init(applicationContext)
        SwiftF0OnnxEngine.init(applicationContext)
        MdxNetSeparator.init(applicationContext)
        setContent {
            VocalAssistantApp(audioController, libraryRepo, liveRepo)
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        audioController.stop()
        audioController.deleteLiveTempRecording()
    }
}

private data class ActiveReportState(
    val report: VocalReport,
    val reference: ReferenceAnalysis?,
    val tempWavFile: File?,
    val userAudioOffsetSec: Double = 0.0,
    val isLiveSegmentReport: Boolean = false
)

@Composable
private fun VocalAssistantApp(
    audio: AudioEngineController,
    repo: SongLibraryRepository,
    liveRepo: LiveAnalysisRepository
) {
    val context = LocalContext.current
    val isAudioRunning by audio.isRunning.collectAsState()
    val isAudioPaused by audio.isPaused.collectAsState()
    val isPlayingLiveRec by audio.isPlayingLiveRecording.collectAsState()
    KeepScreenOnEffect(
        enabled = (isAudioRunning && !isAudioPaused) || isPlayingLiveRec,
        reason = "audio_engine"
    )

    var selectedTab by remember { mutableIntStateOf(0) }
    var activeSingSong by remember { mutableStateOf<SongPackage?>(null) }
    var activeReport by remember { mutableStateOf<ActiveReportState?>(null) }
    var activeLiveItem by remember { mutableStateOf<LiveAnalysisItem?>(null) }
    var pendingMicAction by remember { mutableStateOf<(() -> Unit)?>(null) }

    val micPermLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) {
            pendingMicAction?.invoke()
        }
        pendingMicAction = null
    }

    fun withMicPermission(action: () -> Unit) {
        val granted = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        if (granted) {
            action()
        } else {
            pendingMicAction = action
            micPermLauncher.launch(Manifest.permission.RECORD_AUDIO)
        }
    }

    // 全屏报告页优先展示
    activeReport?.let { state ->
        VocalReportScreen(
            report = state.report,
            reference = state.reference,
            repo = repo,
            tempUserWavFile = state.tempWavFile,
            userAudioOffsetSec = state.userAudioOffsetSec,
            isLiveSegmentReport = state.isLiveSegmentReport,
            onBack = { activeReport = null }
        )
        return
    }

    // 全屏 Live 视频 / 录音 AI 扒唱分析页
    activeLiveItem?.let { liveItem ->
        LiveAnalysisScreen(
            item = liveItem,
            liveRepo = liveRepo,
            songRepo = repo,
            onBack = { activeLiveItem = null },
            onOpenMatchedReport = { rep, ref, vocalsFile, audioOffsetSec ->
                activeLiveItem = null
                activeReport = ActiveReportState(
                    report = rep,
                    reference = ref,
                    tempWavFile = vocalsFile,
                    userAudioOffsetSec = audioOffsetSec,
                    isLiveSegmentReport = true
                )
            }
        )
        return
    }

    // 全屏 KTV 跟唱工作台
    activeSingSong?.let { song ->
        SingStudioScreen(
            song = song,
            audio = audio,
            repo = repo,
            onRequestMicAndRun = { action -> withMicPermission(action) },
            onClose = { activeSingSong = null },
            onFinishedReport = { report, ref, tempWav ->
                activeSingSong = null
                activeReport = ActiveReportState(report, ref, tempWav)
            }
        )
        return
    }

    // 主 3 Tab 导航
    Scaffold(
        containerColor = Color.Transparent,
        bottomBar = {
            NavigationBar(containerColor = Color(0xFF0C1222)) {
                val itemColors = NavigationBarItemDefaults.colors(
                    selectedIconColor = KTVColors.NeonPink,
                    selectedTextColor = KTVColors.NeonPink,
                    unselectedIconColor = KTVColors.TextSecondary,
                    unselectedTextColor = KTVColors.TextSecondary,
                    indicatorColor = KTVColors.NeonPink.copy(alpha = 0.16f)
                )
                NavigationBarItem(
                    selected = selectedTab == 0,
                    onClick = { selectedTab = 0 },
                    icon = { Icon(Icons.Default.GraphicEq, contentDescription = "练声仪") },
                    label = { Text("练声仪") },
                    colors = itemColors
                )
                NavigationBarItem(
                    selected = selectedTab == 1,
                    onClick = { selectedTab = 1 },
                    icon = { Icon(Icons.Default.Mic, contentDescription = "曲库K歌") },
                    label = { Text("曲库K歌") },
                    colors = itemColors
                )
                NavigationBarItem(
                    selected = selectedTab == 2,
                    onClick = { selectedTab = 2 },
                    icon = { Icon(Icons.Default.Assessment, contentDescription = "唱功报告") },
                    label = { Text("唱功报告") },
                    colors = itemColors
                )
                NavigationBarItem(
                    selected = selectedTab == 3,
                    onClick = { selectedTab = 3 },
                    icon = { Icon(Icons.Default.AutoAwesome, contentDescription = "AI扩展") },
                    label = { Text("AI扩展") },
                    colors = itemColors
                )
            }
        }
    ) { innerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(KTVColors.BackgroundBrush)
                .padding(innerPadding)
        ) {
            when (selectedTab) {
                0 -> LiveTunerScreen(
                    audio = audio,
                    onRequestMicAndStart = { withMicPermission { audio.startLiveTuner() } }
                )
                1 -> SongLibraryScreen(
                    repo = repo,
                    onOpenSingStudio = { song -> activeSingSong = song }
                )
                2 -> HistoryScreen(
                    repo = repo,
                    onOpenReport = { rep ->
                        activeReport = ActiveReportState(rep, repo.loadAnalysis(rep.songId), repo.existingReportAudioFile(rep.id))
                    }
                )
                else -> AIExtensionsHubScreen(
                    repo = repo,
                    liveRepo = liveRepo,
                    onOpenLiveItem = { item -> activeLiveItem = item }
                )
            }
        }
    }
}
