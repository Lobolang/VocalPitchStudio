package com.vocalpitchstudio.app.ui

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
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
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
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
import com.vocalpitchstudio.app.model.SongPackage
import kotlinx.coroutines.launch

@Composable
fun SongLibraryScreen(
    repo: SongLibraryRepository,
    onOpenSingStudio: (SongPackage) -> Unit
) {
    val songs by repo.songs.collectAsState()
    val isImporting by repo.isImporting.collectAsState()
    val progress by repo.importProgress.collectAsState()
    val errorMsg by repo.errorMessage.collectAsState()
    val aiReady by repo.aiModelManager.isModelReady.collectAsState()
    val aiEnabled by repo.aiModelManager.useAiSeparation.collectAsState()
    val aiDownloading by repo.aiModelManager.isDownloading.collectAsState()
    val aiDownloadProg by repo.aiModelManager.downloadProgress.collectAsState()
    val aiStatus by repo.aiModelManager.statusMessage.collectAsState()
    val scope = rememberCoroutineScope()

    var lrcTargetSong by remember { mutableStateOf<SongPackage?>(null) }

    val audioPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            scope.launch { repo.importSong(uri) }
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
            Text(
                "+ 导入歌曲",
                fontSize = 13.sp,
                fontWeight = FontWeight.Bold,
                color = Color.White,
                modifier = Modifier
                    .clip(CircleShape)
                    .background(KTVColors.AccentBrush)
                    .clickable(enabled = !isImporting) {
                        audioPicker.launch(arrayOf("audio/*", "audio/flac", "audio/x-flac", "application/octet-stream"))
                    }
                    .padding(horizontal = 14.dp, vertical = 7.dp)
            )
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
                    } else if (!aiDownloading) {
                        Text(
                            "免费下载",
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold,
                            color = Color.White,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(KTVColors.AccentBrush)
                                .clickable { scope.launch { repo.aiModelManager.downloadModel() } }
                                .padding(horizontal = 11.dp, vertical = 5.dp)
                        )
                    }
                }
                if (aiDownloading) {
                    LinearProgressIndicator(
                        progress = { aiDownloadProg.coerceIn(0f, 1f) },
                        modifier = Modifier.fillMaxWidth().height(5.dp).clip(CircleShape),
                        color = KTVColors.NeonCyan,
                        trackColor = Color.White.copy(alpha = 0.12f)
                    )
                }
            }
        }

        if (isImporting) {
            GlassCard(modifier = Modifier.fillMaxWidth()) {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                        Text(progress.stage, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                        Text("${(progress.fraction * 100).toInt()}%", fontSize = 12.sp, color = KTVColors.NeonCyan)
                    }
                    LinearProgressIndicator(
                        progress = { progress.fraction.coerceIn(0f, 1f) },
                        modifier = Modifier.fillMaxWidth().height(6.dp).clip(CircleShape),
                        color = KTVColors.NeonPink,
                        trackColor = Color.White.copy(alpha = 0.12f)
                    )
                    Text("自动在手机本地过滤背景音乐、提取原唱音高线并解析 MP3 内嵌歌词。", fontSize = 11.sp, color = KTVColors.TextSecondary)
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
                    Text(
                        "从手机文件导入歌曲",
                        fontSize = 14.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.White,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(KTVColors.AccentBrush)
                            .clickable { audioPicker.launch(arrayOf("audio/*", "audio/flac", "audio/x-flac", "application/octet-stream")) }
                            .padding(horizontal = 24.dp, vertical = 12.dp)
                    )
                }
            }
        } else {
            LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                items(songs, key = { it.id }) { song ->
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
                                                scope.launch { repo.reseparateWithAi(song) }
                                            }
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
