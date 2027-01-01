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
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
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
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vocalpitchstudio.app.audio.OnlineMusicService
import com.vocalpitchstudio.app.audio.OnlineMusicSource
import com.vocalpitchstudio.app.audio.OnlineSongItem
import com.vocalpitchstudio.app.audio.PendingImportJob
import com.vocalpitchstudio.app.audio.SongLibraryRepository
import com.vocalpitchstudio.app.model.SongPackage
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
fun SongLibraryScreen(
    repo: SongLibraryRepository,
    onOpenSingStudio: (SongPackage) -> Unit
) {
    val songs by repo.songs.collectAsState()
    val isImporting by repo.isImporting.collectAsState()
    val importingTitle by repo.importingTitle.collectAsState()
    val progress by repo.importProgress.collectAsState()
    val errorMsg by repo.errorMessage.collectAsState()
    val refiningSongId by repo.refiningSongId.collectAsState()
    KeepScreenOnEffect(enabled = isImporting || refiningSongId != null, reason = "song_import")
    val statusMsg by repo.statusMessage.collectAsState()
    val aiReady by repo.aiModelManager.isModelReady.collectAsState()
    val aiEnabled by repo.aiModelManager.useAiSeparation.collectAsState()
    val aiDownloading by repo.aiModelManager.isDownloading.collectAsState()
    val aiDownloadProg by repo.aiModelManager.downloadProgress.collectAsState()
    val aiPartialBytes by repo.aiModelManager.partialDownloadedBytes.collectAsState()
    val aiStatus by repo.aiModelManager.statusMessage.collectAsState()
    val pendingImports by repo.pendingImports.collectAsState()
    val activeImportJobId by repo.activeImportJobId.collectAsState()
    val isPausingImport by repo.isPausingImport.collectAsState()
    val scope = rememberCoroutineScope()

    var lrcTargetSong by remember { mutableStateOf<SongPackage?>(null) }
    var showOnlineSearch by remember { mutableStateOf(false) }

    val audioPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            repo.startImportSong(uri)
        }
    }

    val lrcPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        val target = lrcTargetSong
        if (uri != null && target != null) {
            scope.launch { repo.attachLrc(uri, target) }
        }
        lrcTargetSong = null
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text("离线曲库", fontSize = 24.sp, fontWeight = FontWeight.Black, color = Color.White)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    "🔍 搜歌",
                    fontSize = 12.5.sp,
                    fontWeight = FontWeight.Bold,
                    color = KTVColors.NeonPink,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(KTVColors.NeonPink.copy(alpha = 0.22f))
                        .clickable { showOnlineSearch = true }
                        .padding(horizontal = 12.dp, vertical = 7.dp)
                )
                Text(
                    "+ 导入",
                    fontSize = 12.5.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(KTVColors.AccentBrush)
                        .clickable(enabled = !isImporting) {
                            audioPicker.launch(arrayOf("audio/*", "audio/flac", "audio/x-flac", "application/octet-stream"))
                        }
                        .padding(horizontal = 12.dp, vertical = 7.dp)
                )
            }
        }

        // 离线免费 AI 人声分离引擎状态卡（Kim_Vocal_2 FP16 ONNX）
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            if (aiReady) "🧠 AI 人声分离引擎 · 已就绪" else "🧠 免费离线 AI 人声分离 (Kim_Vocal_2)",
                            fontSize = 13.sp,
                            fontWeight = FontWeight.Bold,
                            color = if (aiReady) KTVColors.NeonGreen else Color.White
                        )
                        Text(
                            aiStatus ?: if (aiReady) "99% 无痕消原声 · 永久离线零费用" else "下载一次 (~32MB) 永久离线使用，彻底消除背景原声",
                            fontSize = 10.5.sp,
                            color = KTVColors.TextSecondary
                        )
                    }
                    if (aiReady) {
                        Text(
                            if (aiEnabled) "AI已开启" else "快速DSP",
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold,
                            color = if (aiEnabled) Color.Black else Color.White,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(if (aiEnabled) KTVColors.NeonGreen else Color.White.copy(alpha = 0.14f))
                                .clickable { repo.aiModelManager.toggleUseAi() }
                                .padding(horizontal = 10.dp, vertical = 5.dp)
                        )
                    } else if (aiDownloading) {
                        Text(
                            "暂停 ${(aiDownloadProg * 100).toInt()}%",
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold,
                            color = KTVColors.NeonAmber,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(KTVColors.NeonAmber.copy(alpha = 0.20f))
                                .clickable { repo.aiModelManager.pauseDownload() }
                                .padding(horizontal = 10.dp, vertical = 5.dp)
                        )
                    } else {
                        Text(
                            if (aiPartialBytes > 0L) "继续下载" else "免费下载",
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold,
                            color = Color.White,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(KTVColors.AccentBrush)
                                .clickable { repo.aiModelManager.startDownload() }
                                .padding(horizontal = 11.dp, vertical = 5.dp)
                        )
                    }
                }
                if (aiDownloading || aiPartialBytes > 0L) {
                    LinearProgressIndicator(
                        progress = { aiDownloadProg.coerceIn(0f, 1f) },
                        modifier = Modifier.fillMaxWidth().height(5.dp).clip(CircleShape),
                        color = if (aiDownloading) KTVColors.NeonCyan else KTVColors.NeonAmber,
                        trackColor = Color.White.copy(alpha = 0.12f)
                    )
                }
            }
        }

        if (isImporting) {
            GlassCard(modifier = Modifier.fillMaxWidth()) {
                Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        val titleLabel = importingTitle?.takeIf { it.isNotBlank() }
                        Text(
                            if (titleLabel != null) "🎵 正在解析：《$titleLabel》" else "🎵 正在解析歌曲...",
                            fontSize = 13.5.sp,
                            fontWeight = FontWeight.Bold,
                            color = Color.White,
                            modifier = Modifier.weight(1f),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        Text(
                            "${(progress.fraction * 100).toInt()}%",
                            fontSize = 12.5.sp,
                            fontWeight = FontWeight.Bold,
                            color = KTVColors.NeonCyan,
                            modifier = Modifier.padding(start = 8.dp)
                        )
                    }
                    if (progress.stage.isNotBlank()) {
                        Text(
                            progress.stage,
                            fontSize = 11.5.sp,
                            fontWeight = FontWeight.Medium,
                            color = Color.White.copy(alpha = 0.82f),
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                    LinearProgressIndicator(
                        progress = { progress.fraction.coerceIn(0f, 1f) },
                        modifier = Modifier.fillMaxWidth().height(6.dp).clip(CircleShape),
                        color = KTVColors.NeonPink,
                        trackColor = Color.White.copy(alpha = 0.12f)
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text(
                            if (activeImportJobId != null) "切页或退出自动保留断点数据，随时续传。" else "可随时取消当前离线处理任务。",
                            fontSize = 11.sp,
                            color = KTVColors.TextSecondary,
                            modifier = Modifier.weight(1f)
                        )
                        Text(
                            when {
                                isPausingImport -> "暂停中..."
                                activeImportJobId != null -> "暂停保留"
                                else -> "取消"
                            },
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold,
                            color = if (isPausingImport) KTVColors.TextSecondary else KTVColors.NeonAmber,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(KTVColors.NeonAmber.copy(alpha = if (isPausingImport) 0.10f else 0.22f))
                                .clickable(enabled = !isPausingImport) { repo.pauseCurrentImport() }
                                .padding(horizontal = 11.dp, vertical = 5.dp)
                        )
                    }
                }
            }
        }

        val resumableJobs = pendingImports.filter { it.id != activeImportJobId }
        if (resumableJobs.isNotEmpty()) {
            GlassCard(modifier = Modifier.fillMaxWidth()) {
                Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
                    Text("↻ 未完成的下载（已保留断点数据）", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonAmber)
                    resumableJobs.forEach { job ->
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(10.dp))
                                .background(Color.Black.copy(alpha = 0.28f))
                                .padding(horizontal = 10.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(
                                    if (job.artist.isBlank()) job.title else "${job.artist} - ${job.title}",
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = Color.White,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis
                                )
                                Text(job.statusSummary(), fontSize = 10.5.sp, color = KTVColors.TextSecondary, maxLines = 1)
                            }
                            Text(
                                "▶ 继续",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Bold,
                                color = Color.White,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(KTVColors.AccentBrush)
                                    .clickable(enabled = !isImporting) { repo.resumePendingImport(job) }
                                    .padding(horizontal = 10.dp, vertical = 5.dp)
                            )
                            Text(
                                "✕",
                                fontSize = 12.sp,
                                color = KTVColors.TextSecondary,
                                modifier = Modifier.clickable { repo.discardPendingImport(job) }.padding(4.dp)
                            )
                        }
                    }
                }
            }
        }

        statusMsg?.let { msg ->
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(10.dp))
                    .background((if (refiningSongId != null) KTVColors.NeonCyan else KTVColors.NeonGreen).copy(alpha = 0.14f))
                    .padding(horizontal = 12.dp, vertical = 8.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    msg,
                    fontSize = 12.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = if (refiningSongId != null) KTVColors.NeonCyan else KTVColors.NeonGreen,
                    modifier = Modifier.weight(1f)
                )
                if (refiningSongId == null) {
                    Text(
                        "✕",
                        fontSize = 12.sp,
                        color = KTVColors.TextSecondary,
                        modifier = Modifier.clickable { repo.clearStatusMessage() }.padding(start = 8.dp)
                    )
                }
            }
        }

        errorMsg?.let {
            Text(it, fontSize = 12.sp, color = KTVColors.NeonRed)
        }

        if (songs.isEmpty() && !isImporting) {
            Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text("🎵", fontSize = 48.sp)
                    Text("导入一首你喜欢的歌曲", fontSize = 18.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    Text(
                        "支持 MP3 / M4A / WAV / FLAC\n离线过滤背景音乐提取人声音高，自动解析 MP3 内嵌歌词，也支持手动导入 .lrc",
                        fontSize = 13.sp,
                        color = KTVColors.TextSecondary
                    )
                    Spacer(Modifier.height(6.dp))
                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text(
                            "🔍 在线搜歌",
                            fontSize = 14.sp,
                            fontWeight = FontWeight.Bold,
                            color = Color.White,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(KTVColors.AccentBrush)
                                .clickable { showOnlineSearch = true }
                                .padding(horizontal = 20.dp, vertical = 12.dp)
                        )
                        Text(
                            "本地导入",
                            fontSize = 14.sp,
                            fontWeight = FontWeight.Bold,
                            color = Color.White,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(Color.White.copy(alpha = 0.14f))
                                .clickable { audioPicker.launch(arrayOf("audio/*", "audio/flac", "audio/x-flac", "application/octet-stream")) }
                                .padding(horizontal = 20.dp, vertical = 12.dp)
                        )
                    }
                }
            }
        } else {
            LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                items(songs, key = { it.id }) { song ->
                    SwipeToDeleteItem(
                        onDelete = { repo.deleteSong(song) },
                        deleteLabel = "删除歌曲"
                    ) {
                        GlassCard(modifier = Modifier.fillMaxWidth()) {
                            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(
                                            song.title,
                                            fontSize = 16.sp,
                                            fontWeight = FontWeight.Bold,
                                            color = Color.White,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis
                                        )
                                        val sec = song.duration.toInt().coerceAtLeast(0)
                                        Text(
                                            "${sec / 60}:${String.format("%02d", sec % 60)} · ${song.estimatedKey} · ${song.estimatedBpm.toInt()} BPM",
                                            fontSize = 12.sp,
                                            color = KTVColors.TextSecondary
                                        )
                                    }
                                    Text(
                                        "🎤 去唱",
                                        fontSize = 13.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = Color.White,
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(KTVColors.AccentBrush)
                                            .clickable { onOpenSingStudio(song) }
                                            .padding(horizontal = 16.dp, vertical = 8.dp)
                                    )
                                }

                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                        SmallTag(
                                            if (song.hasLyrics) "✓ 同步歌词就绪" else "无内嵌歌词",
                                            if (song.hasLyrics) KTVColors.NeonCyan else KTVColors.TextSecondary
                                        )
                                        SmallTag(
                                            if (song.separationMode == "ai_mdx") "🧠 AI无痕伴奏" else "DSP伴奏",
                                            if (song.separationMode == "ai_mdx") KTVColors.NeonGreen else KTVColors.NeonAmber
                                        )
                                    }
                                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                        if (aiReady && song.separationMode != "ai_mdx" && !isImporting) {
                                            Text(
                                                "AI重分离",
                                                fontSize = 12.sp,
                                                color = KTVColors.NeonPink,
                                                fontWeight = FontWeight.Bold,
                                                modifier = Modifier.clickable {
                                                    repo.startReseparateWithAi(song)
                                                }
                                            )
                                        } else if (song.separationMode == "ai_mdx" && !isImporting) {
                                            val isRefiningThis = (refiningSongId == song.id)
                                            Text(
                                                if (isRefiningThis) "精修中…" else "精修制谱",
                                                fontSize = 12.sp,
                                                color = KTVColors.NeonAmber,
                                                fontWeight = FontWeight.Bold,
                                                modifier = Modifier
                                                    .clip(CircleShape)
                                                    .background(KTVColors.NeonAmber.copy(alpha = 0.14f))
                                                    .clickable(enabled = refiningSongId == null) {
                                                        repo.startReanalyzeSongFromSeparatedStems(song, showUserFeedback = true)
                                                    }
                                                    .padding(horizontal = 8.dp, vertical = 3.dp)
                                            )
                                        }
                                        if (!song.hasLyrics) {
                                            Text(
                                                "搜歌词",
                                                fontSize = 12.sp,
                                                color = KTVColors.NeonGreen,
                                                fontWeight = FontWeight.SemiBold,
                                                modifier = Modifier.clickable {
                                                    scope.launch { repo.searchOnlineLyrics(song) }
                                                }
                                            )
                                        }
                                        Text(
                                            if (song.hasLyrics) "更换 LRC" else "导入 LRC",
                                            fontSize = 12.sp,
                                            color = KTVColors.NeonCyan,
                                            fontWeight = FontWeight.SemiBold,
                                            modifier = Modifier.clickable {
                                                lrcTargetSong = song
                                                lrcPicker.launch(arrayOf("*/*"))
                                            }
                                        )
                                        Text(
                                            "删除",
                                            fontSize = 12.sp,
                                            color = KTVColors.NeonRed,
                                            modifier = Modifier.clickable { repo.deleteSong(song) }
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if (showOnlineSearch) {
        OnlineSongSearchDialog(
            repo = repo,
            onDismiss = { showOnlineSearch = false },
            onPickSong = { item ->
                showOnlineSearch = false
                repo.startImportOnlineSong(item)
            },
            onImportDirectUrl = { url, title ->
                showOnlineSearch = false
                repo.startImportDirectUrl(url, title)
            }
        )
    }
}

@Composable
private fun OnlineSongSearchDialog(
    repo: SongLibraryRepository,
    onDismiss: () -> Unit,
    onPickSong: (OnlineSongItem) -> Unit,
    onImportDirectUrl: (String, String) -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val keyword by repo.onlineSearchKeyword.collectAsState()
    val selectedSource by repo.onlineSearchSource.collectAsState()
    val results by repo.onlineSearchResults.collectAsState()
    val currentPage by repo.onlineSearchPage.collectAsState()
    val hasMore by repo.onlineSearchHasMore.collectAsState()
    val errorText by repo.onlineSearchError.collectAsState()
    val isImporting by repo.isImporting.collectAsState()
    val pendingImports by repo.pendingImports.collectAsState()

    var isSearching by remember { mutableStateOf(false) }
    var isLoadingMore by remember { mutableStateOf(false) }
    var lastSearchMs by remember { mutableLongStateOf(0L) }

    var showSettings by remember { mutableStateOf(false) }
    var customApiText by remember { mutableStateOf(OnlineMusicService.getApiBaseUrl(context)) }
    var directUrlText by remember { mutableStateOf("") }
    var directTitleText by remember { mutableStateOf("") }
    var savedHint by remember { mutableStateOf<String?>(null) }

    fun doSearch(src: OnlineMusicSource = selectedSource) {
        val q = keyword.trim()
        if (q.isEmpty()) return
        val now = System.currentTimeMillis()
        if (now - lastSearchMs < 800L && isSearching) return
        lastSearchMs = now

        isSearching = true
        isLoadingMore = false
        repo.setOnlineSearchError(null)
        scope.launch {
            try {
                val apiBase = OnlineMusicService.getApiBaseUrl(context)
                val useCustom = OnlineMusicService.hasCustomApiUrl(context)
                val list = withContext(Dispatchers.IO) {
                    OnlineMusicService.searchSongs(apiBase, q, src, count = 25, page = 1, useCustomApi = useCustom)
                }
                val seen = HashSet<String>()
                val unique = list.filter { seen.add("${it.source}-${it.urlId}") }
                val err = if (unique.isEmpty()) "未找到「$q」，可切换「网易云 / 酷我」音源重试。" else null
                repo.setOnlineSearchState(unique, page = 1, hasMore = list.size >= 15, error = err)
            } catch (e: Throwable) {
                repo.setOnlineSearchError(e.message ?: "搜索失败")
            } finally {
                isSearching = false
            }
        }
    }

    fun loadMore() {
        val q = keyword.trim()
        if (q.isEmpty() || !hasMore || isSearching || isLoadingMore) return
        isLoadingMore = true
        val nextPage = currentPage + 1
        val src = selectedSource
        scope.launch {
            try {
                val apiBase = OnlineMusicService.getApiBaseUrl(context)
                val useCustom = OnlineMusicService.hasCustomApiUrl(context)
                val more = withContext(Dispatchers.IO) {
                    OnlineMusicService.searchSongs(apiBase, q, src, count = 25, page = nextPage, useCustomApi = useCustom)
                }
                val seen = results.map { "${it.source}-${it.urlId}" }.toHashSet()
                val fresh = more.mapIndexedNotNull { idx, item ->
                    if (!seen.add("${item.source}-${item.urlId}")) null
                    else item.copy(id = "${item.source}-${item.urlId}-p$nextPage-$idx")
                }
                if (fresh.isEmpty()) {
                    repo.setOnlineSearchState(results, page = currentPage, hasMore = false, error = errorText)
                } else {
                    repo.setOnlineSearchState(results + fresh, page = nextPage, hasMore = more.size >= 12, error = errorText)
                }
            } catch (_: Throwable) {
                repo.setOnlineSearchState(results, page = currentPage, hasMore = false, error = errorText)
            } finally {
                isLoadingMore = false
            }
        }
    }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false)
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .background(KTVColors.BackgroundBrush)
                .statusBarsPadding()
                .navigationBarsPadding()
                .padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(top = 4.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("在线搜歌导入", fontSize = 18.sp, fontWeight = FontWeight.Black, color = Color.White)
                Text(
                    "✕ 关闭",
                    fontSize = 13.sp,
                    fontWeight = FontWeight.Bold,
                    color = KTVColors.NeonCyan,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(KTVColors.NeonCyan.copy(alpha = 0.16f))
                        .clickable { onDismiss() }
                        .padding(horizontal = 12.dp, vertical = 6.dp)
                )
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                OutlinedTextField(
                    value = keyword,
                    onValueChange = { repo.setOnlineSearchKeyword(it) },
                    placeholder = { Text("输入歌名或歌手（如：周杰伦 晴天）", fontSize = 12.sp, color = KTVColors.TextSecondary) },
                    singleLine = true,
                    modifier = Modifier.weight(1f),
                    colors = OutlinedTextFieldDefaults.colors(
                        focusedTextColor = Color.White,
                        unfocusedTextColor = Color.White,
                        focusedBorderColor = KTVColors.NeonCyan,
                        unfocusedBorderColor = Color.White.copy(alpha = 0.22f)
                    )
                )
                Text(
                    if (isSearching) "搜中" else "搜索",
                    fontSize = 13.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White,
                    modifier = Modifier
                        .clip(RoundedCornerShape(10.dp))
                        .background(KTVColors.AccentBrush)
                        .clickable(enabled = !isSearching && keyword.isNotBlank()) { doSearch() }
                        .padding(horizontal = 14.dp, vertical = 12.dp)
                )
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OnlineMusicSource.entries.forEach { src ->
                        val active = (selectedSource == src)
                        Text(
                            src.displayName,
                            fontSize = 11.5.sp,
                            fontWeight = FontWeight.Bold,
                            color = if (active) KTVColors.NeonCyan else Color.White.copy(alpha = 0.78f),
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(if (active) KTVColors.NeonCyan.copy(alpha = 0.24f) else Color.White.copy(alpha = 0.08f))
                                .border(1.dp, if (active) KTVColors.NeonCyan else Color.Transparent, CircleShape)
                                .clickable {
                                    repo.setOnlineSearchSource(src)
                                    if (keyword.isNotBlank()) doSearch(src)
                                }
                                .padding(horizontal = 12.dp, vertical = 6.dp)
                        )
                    }
                }
                Text(
                    if (showSettings) "收起设置" else "⚙ 音源/直链",
                    fontSize = 11.5.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White.copy(alpha = 0.88f),
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.White.copy(alpha = 0.10f))
                        .clickable { showSettings = !showSettings }
                        .padding(horizontal = 10.dp, vertical = 6.dp)
                )
            }

            if (showSettings) {
                GlassCard(modifier = Modifier.fillMaxWidth()) {
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text("粘贴音频直链导入 (MP3 / FLAC / M4A)", fontSize = 11.5.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                        OutlinedTextField(
                            value = directUrlText,
                            onValueChange = { directUrlText = it },
                            placeholder = { Text("https://.../song.mp3", fontSize = 11.sp, color = KTVColors.TextSecondary) },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth(),
                            colors = OutlinedTextFieldDefaults.colors(focusedTextColor = Color.White, unfocusedTextColor = Color.White)
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                            OutlinedTextField(
                                value = directTitleText,
                                onValueChange = { directTitleText = it },
                                placeholder = { Text("歌曲名（可选）", fontSize = 11.sp, color = KTVColors.TextSecondary) },
                                singleLine = true,
                                modifier = Modifier.weight(1f),
                                colors = OutlinedTextFieldDefaults.colors(focusedTextColor = Color.White, unfocusedTextColor = Color.White)
                            )
                            Text(
                                "下载导入",
                                fontSize = 12.sp,
                                fontWeight = FontWeight.Bold,
                                color = Color.Black,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(8.dp))
                                    .background(KTVColors.NeonCyan)
                                    .clickable(enabled = directUrlText.isNotBlank()) {
                                        onImportDirectUrl(directUrlText, directTitleText)
                                    }
                                    .padding(horizontal = 12.dp, vertical = 10.dp)
                            )
                        }

                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            Text("搜歌接口（默认 GD音乐台，兼容 Meting）", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                            Text(
                                "恢复默认",
                                fontSize = 10.5.sp,
                                fontWeight = FontWeight.Bold,
                                color = KTVColors.NeonPink,
                                modifier = Modifier.clickable {
                                    OnlineMusicService.resetDefaultApiUrl(context)
                                    customApiText = OnlineMusicService.getApiBaseUrl(context)
                                    savedHint = "已恢复默认接口"
                                }
                            )
                        }
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                            OutlinedTextField(
                                value = customApiText,
                                onValueChange = { customApiText = it },
                                singleLine = true,
                                modifier = Modifier.weight(1f),
                                colors = OutlinedTextFieldDefaults.colors(focusedTextColor = Color.White, unfocusedTextColor = Color.White)
                            )
                            Text(
                                "保存",
                                fontSize = 12.sp,
                                fontWeight = FontWeight.Bold,
                                color = Color.White,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(8.dp))
                                    .background(Color.White.copy(alpha = 0.16f))
                                    .clickable {
                                        OnlineMusicService.setApiBaseUrl(context, customApiText)
                                        savedHint = "✓ 接口已保存"
                                    }
                                    .padding(horizontal = 12.dp, vertical = 10.dp)
                            )
                        }
                        savedHint?.let { Text(it, fontSize = 10.5.sp, color = KTVColors.NeonGreen) }
                    }
                }
            }

            errorText?.let { Text(it, fontSize = 12.sp, color = KTVColors.NeonAmber) }

            if (isSearching) {
                LinearProgressIndicator(modifier = Modifier.fillMaxWidth(), color = KTVColors.NeonCyan)
            }

            if (results.isEmpty() && !isSearching) {
                Box(modifier = Modifier.fillMaxWidth().weight(1f), contentAlignment = Alignment.Center) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text("🎵", fontSize = 40.sp)
                        Text("搜歌后一键下载 + 自动歌词 + AI 分离", fontSize = 14.sp, fontWeight = FontWeight.Bold, color = Color.White)
                        Text("支持切换「网易云 / 酷我 / JOOX」三源，也可点「⚙ 音源/直链」贴音频网址。", fontSize = 11.5.sp, color = KTVColors.TextSecondary)
                    }
                }
            } else {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("已保留 ${results.size} 条搜索结果（关闭返回不丢失）", fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                    Text(
                        "清空结果",
                        fontSize = 10.5.sp,
                        fontWeight = FontWeight.Bold,
                        color = KTVColors.TextSecondary,
                        modifier = Modifier.clickable { repo.clearOnlineSearch() }.padding(horizontal = 4.dp, vertical = 2.dp)
                    )
                }
                LazyColumn(
                    modifier = Modifier.fillMaxWidth().weight(1f),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    items(results, key = { it.id }) { item ->
                        val jobId = PendingImportJob.makeJobId(item.source, item.urlId)
                        val hasPending = pendingImports.any { it.id == jobId }
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(12.dp))
                                .background(Color.White.copy(alpha = 0.06f))
                                .padding(horizontal = 12.dp, vertical = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(item.name, fontSize = 14.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Text(
                                    if (item.album.isBlank()) item.artist else "${item.artist} · ${item.album}",
                                    fontSize = 11.sp,
                                    color = KTVColors.TextSecondary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis
                                )
                            }
                            Text(
                                if (hasPending) "▶ 续传分离" else "⬇ 下载分离",
                                fontSize = 11.5.sp,
                                fontWeight = FontWeight.Bold,
                                color = Color.White,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(KTVColors.AccentBrush)
                                    .clickable(enabled = !isImporting) { onPickSong(item) }
                                    .padding(horizontal = 11.dp, vertical = 7.dp)
                            )
                        }
                    }

                    item(key = "footer-load-more") {
                        Box(
                            modifier = Modifier.fillMaxWidth().padding(vertical = 10.dp),
                            contentAlignment = Alignment.Center
                        ) {
                            when {
                                isLoadingMore -> {
                                    Text("正在加载第 ${currentPage + 1} 页…", fontSize = 12.sp, color = KTVColors.TextSecondary)
                                }
                                hasMore -> {
                                    LaunchedEffect(results.size) { loadMore() }
                                    Text(
                                        "加载更多（已显示 ${results.size} 首）",
                                        fontSize = 12.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = KTVColors.NeonCyan,
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(KTVColors.NeonCyan.copy(alpha = 0.18f))
                                            .border(0.9.dp, KTVColors.NeonCyan.copy(alpha = 0.45f), CircleShape)
                                            .clickable { loadMore() }
                                            .padding(horizontal = 16.dp, vertical = 8.dp)
                                    )
                                }
                                else -> {
                                    Text("已显示全部搜索结果（共 ${results.size} 首）", fontSize = 11.sp, color = KTVColors.TextSecondary)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SmallTag(text: String, color: Color) {
    Text(
        text,
        fontSize = 10.sp,
        fontWeight = FontWeight.Bold,
        color = color,
        modifier = Modifier
            .clip(RoundedCornerShape(99.dp))
            .background(color.copy(alpha = 0.18f))
            .padding(horizontal = 8.dp, vertical = 3.dp)
    )
}
