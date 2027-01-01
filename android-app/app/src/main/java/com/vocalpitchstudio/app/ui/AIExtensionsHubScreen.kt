package com.vocalpitchstudio.app.ui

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
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vocalpitchstudio.app.audio.AICoachProviderPreset
import com.vocalpitchstudio.app.audio.AIExtensionSettings
import com.vocalpitchstudio.app.audio.AIVocalCoachService
import com.vocalpitchstudio.app.audio.LiveAnalysisItem
import com.vocalpitchstudio.app.audio.LiveAnalysisRepository
import com.vocalpitchstudio.app.audio.SongLibraryRepository
import com.vocalpitchstudio.app.audio.SwiftF0OnnxEngine
import kotlinx.coroutines.launch

/**
 * 第 4 个独立扩展 Tab：「✨ AI 扩展工坊」（Android 1:1 对齐 iOS）
 * 集中管理 4 大可选 AI 扩展，所有开关独立隔离，关闭后 100% 不影响原有三页体验。
 */
@Composable
fun AIExtensionsHubScreen(
    repo: SongLibraryRepository,
    liveRepo: LiveAnalysisRepository,
    onOpenLiveItem: (LiveAnalysisItem) -> Unit
) {
    val settings by AIExtensionSettings.state.collectAsState()
    val aiReady by repo.aiModelManager.isModelReady.collectAsState()
    val aiDownloading by repo.aiModelManager.isDownloading.collectAsState()
    val aiProg by repo.aiModelManager.downloadProgress.collectAsState()

    val liveItems by liveRepo.items.collectAsState()
    val isAnalyzing by liveRepo.isAnalyzing.collectAsState()
    val analyzingTitle by liveRepo.analyzingTitle.collectAsState()
    val analyzeProgress by liveRepo.progress.collectAsState()
    val analyzeError by liveRepo.errorMessage.collectAsState()
    val scope = rememberCoroutineScope()

    KeepScreenOnEffect(enabled = isAnalyzing, reason = "live_analysis")

    var showCoachDialog by remember { mutableStateOf(false) }
    var testResult by remember { mutableStateOf<String?>(null) }
    var isTesting by remember { mutableStateOf(false) }

    val mediaPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            scope.launch {
                val item = liveRepo.analyzeMediaUri(uri, repo.aiModelManager.activeModelFileOrNull())
                if (item != null) onOpenLiveItem(item)
            }
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text("✨ AI 扩展工坊", fontSize = 21.sp, fontWeight = FontWeight.Black, color = Color.White)
        }

        // 1. 端侧离线 AI 模型中心
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("🧠 端侧离线 AI 模型", fontSize = 14.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    Text(
                        "本地加速 · 零费用",
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        color = KTVColors.NeonCyan,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(KTVColors.NeonCyan.copy(alpha = 0.2f))
                            .padding(horizontal = 8.dp, vertical = 3.dp)
                    )
                }

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Kim_Vocal_2 人声分离", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                        Text(
                            if (aiReady) "已部署 ONNX · 负责伴奏分离与外放干声提纯"
                            else "未下载（约 35MB），下载后解锁最高精度分离与提纯",
                            fontSize = 10.5.sp,
                            color = KTVColors.TextSecondary
                        )
                    }
                    Spacer(Modifier.width(8.dp))
                    when {
                        aiReady -> Text(
                            "✓ 已就绪",
                            fontSize = 10.sp,
                            fontWeight = FontWeight.Bold,
                            color = KTVColors.NeonGreen,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(KTVColors.NeonGreen.copy(alpha = 0.2f))
                                .padding(horizontal = 8.dp, vertical = 4.dp)
                        )
                        aiDownloading -> Text(
                            "${(aiProg * 100).toInt()}%",
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold,
                            color = KTVColors.NeonCyan
                        )
                        else -> Text(
                            "下载/续传",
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

                HorizontalDivider(color = Color.White.copy(alpha = 0.1f))

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text("SwiftF0 轻量神经音高", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                            Text(
                                if (SwiftF0OnnxEngine.isAvailable) "内置 ${SwiftF0OnnxEngine.modelSizeKB}KB" else "未就绪",
                                fontSize = 9.5.sp,
                                fontWeight = FontWeight.Bold,
                                color = KTVColors.NeonPink,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(KTVColors.NeonPink.copy(alpha = 0.22f))
                                    .padding(horizontal = 6.dp, vertical = 2.dp)
                            )
                        }
                        Text(
                            "端侧神经 F0 · 轻声气声、强混嘶吼与和声干扰下更稳，随时可关回 SWIPE+MPM",
                            fontSize = 10.5.sp,
                            color = KTVColors.TextSecondary
                        )
                    }
                    Switch(
                        checked = settings.enableNeuralF0,
                        onCheckedChange = { AIExtensionSettings.setEnableNeuralF0(it) },
                        colors = SwitchDefaults.colors(checkedTrackColor = KTVColors.NeonGreen)
                    )
                }

                if (settings.enableNeuralF0) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        ExtSubChip("用于离线精修制谱", settings.useNeuralF0ForReference) {
                            AIExtensionSettings.setUseNeuralF0ForReference(!settings.useNeuralF0ForReference)
                        }
                        ExtSubChip("用于复盘高精重算", settings.useNeuralF0ForReview) {
                            AIExtensionSettings.setUseNeuralF0ForReview(!settings.useNeuralF0ForReview)
                        }
                    }
                }
            }
        }

        // 2. 任意录音 / Live 视频 AI 扒唱分析
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("🎬 Live 视频 / 录音 AI 扒唱", fontSize = 14.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    Text(
                        "独立工具",
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        color = KTVColors.NeonPink,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(KTVColors.NeonPink.copy(alpha = 0.2f))
                            .padding(horizontal = 8.dp, vertical = 3.dp)
                    )
                }
                Text(
                    "导入手机里的演唱会/KTV 录像（MP4/MOV）或任意翻唱音频，自动用本地 AI 剥离乐队掌声、提取神经音高轨迹与唱法画像，并可关联曲库原曲打 1000 分。",
                    fontSize = 11.sp,
                    color = KTVColors.TextSecondary
                )

                if (isAnalyzing) {
                    Column(
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(10.dp))
                            .background(Color.White.copy(alpha = 0.06f))
                            .padding(10.dp)
                    ) {
                        analyzingTitle?.takeIf { it.isNotBlank() }?.let { t ->
                            Text(
                                "🎬 正在解析：《$t》",
                                fontSize = 12.5.sp,
                                fontWeight = FontWeight.Bold,
                                color = Color.White,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Row(
                                modifier = Modifier.weight(1f),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp, color = KTVColors.NeonCyan)
                                Text(
                                    analyzeProgress.stage.ifBlank { "正在准备解析..." },
                                    fontSize = 11.5.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = KTVColors.NeonCyan,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis
                                )
                            }
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                Text("${(analyzeProgress.fraction * 100).toInt()}%", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = Color.White.copy(alpha = 0.85f))
                                Text(
                                    "取消",
                                    fontSize = 10.5.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = Color.White.copy(alpha = 0.85f),
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .background(Color.White.copy(alpha = 0.12f))
                                        .clickable { liveRepo.cancelCurrentAnalysis() }
                                        .padding(horizontal = 8.dp, vertical = 3.dp)
                                )
                            }
                        }
                        LinearProgressIndicator(
                            progress = { analyzeProgress.fraction.coerceIn(0f, 1f) },
                            modifier = Modifier.fillMaxWidth(),
                            color = KTVColors.NeonPink,
                            trackColor = Color.White.copy(alpha = 0.1f)
                        )
                    }
                } else {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .clip(RoundedCornerShape(11.dp))
                                .background(KTVColors.AccentBrush)
                                .clickable { mediaPicker.launch(arrayOf("video/*")) }
                                .padding(vertical = 10.dp),
                            contentAlignment = Alignment.Center
                        ) {
                            Text("🎬 导入现场视频", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = Color.White)
                        }
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .clip(RoundedCornerShape(11.dp))
                                .background(Color.White.copy(alpha = 0.10f))
                                .border(1.dp, Color.White.copy(alpha = 0.18f), RoundedCornerShape(11.dp))
                                .clickable { mediaPicker.launch(arrayOf("audio/*", "video/*", "audio/flac")) }
                                .padding(vertical = 10.dp),
                            contentAlignment = Alignment.Center
                        ) {
                            Text("🎵 导入音频/录像", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = Color.White)
                        }
                    }
                }

                analyzeError?.let {
                    Text(it, fontSize = 11.sp, color = KTVColors.NeonRed)
                }

                if (liveItems.isNotEmpty()) {
                    HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
                    Text("已扒唱记录（${liveItems.size} · 左右滑可删）", fontSize = 11.sp, fontWeight = FontWeight.Bold, color = KTVColors.TextSecondary)
                    liveItems.forEach { item ->
                        key(item.id) {
                            SwipeToDeleteItem(
                                onDelete = { liveRepo.deleteItem(item) },
                                cornerRadius = 10.dp,
                                deleteLabel = "删除记录"
                            ) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(10.dp))
                                        .background(Color.White.copy(alpha = 0.05f))
                                        .padding(9.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                                ) {
                                    Text(if (item.sourceType == "video") "🎬" else "🎵", fontSize = 15.sp)
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(item.title, fontSize = 12.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                        Text(
                                            "${item.profile.lowestNote}–${item.profile.highestNote} · 假声 ${item.profile.falsettoRatioPercent}% · 颤音 ${item.profile.vibratoCount}次",
                                            fontSize = 10.sp,
                                            color = KTVColors.TextSecondary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis
                                        )
                                    }
                                    Text(
                                        "查看",
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = KTVColors.NeonCyan,
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(KTVColors.NeonCyan.copy(alpha = 0.22f))
                                            .clickable { onOpenLiveItem(item) }
                                            .padding(horizontal = 10.dp, vertical = 5.dp)
                                    )
                                    Text(
                                        "删",
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = KTVColors.NeonRed,
                                        modifier = Modifier
                                            .clickable { liveRepo.deleteItem(item) }
                                            .padding(horizontal = 4.dp, vertical = 4.dp)
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        // 3. 外放录歌 AI 提纯干声与轻声门限
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(9.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("🎙 外放录歌 AI 提纯干声", fontSize = 14.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    Switch(
                        checked = settings.enableSpeakerPurifyExtension,
                        onCheckedChange = { AIExtensionSettings.setEnableSpeakerPurifyExtension(it) },
                        colors = SwitchDefaults.colors(checkedTrackColor = KTVColors.NeonGreen)
                    )
                }
                Text(
                    "开启后在唱功复盘页显示「✨ AI 提纯重算」：用 Kim_Vocal_2 剥离外放伴奏并重算高精分，与原版成绩随时切换对比，绝不覆写原分。",
                    fontSize = 11.sp,
                    color = KTVColors.TextSecondary
                )
                HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("外放轻声 / 气声友好门限", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                        Text(
                            "默认关闭；开启后将外放收音门限放宽 10dB，轻声更易录进（推荐搭配唱后 AI 提纯）",
                            fontSize = 10.5.sp,
                            color = KTVColors.TextSecondary
                        )
                    }
                    Switch(
                        checked = settings.enableSoftVoiceSpeakerGate,
                        onCheckedChange = { AIExtensionSettings.setEnableSoftVoiceSpeakerGate(it) },
                        colors = SwitchDefaults.colors(checkedTrackColor = KTVColors.NeonAmber)
                    )
                }
            }
        }

        // 4. 大模型 API 声乐私教配置
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(verticalArrangement = Arrangement.spacedBy(9.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("🎓 AI 声乐私教 API", fontSize = 14.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    Text(
                        if (settings.isCoachConfigured) "● 已配置" else "未配置",
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        color = if (settings.isCoachConfigured) KTVColors.NeonGreen else KTVColors.TextSecondary,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background((if (settings.isCoachConfigured) KTVColors.NeonGreen else Color.White).copy(alpha = 0.16f))
                            .padding(horizontal = 8.dp, vertical = 3.dp)
                    )
                }
                Text(
                    "OpenAI 兼容协议（DeepSeek / 通义千问 / Gemini / OpenAI / 自定义），Key 仅存手机本地。配置后可在复盘页一键生成 1 对 1 私教点评与多轮追问。",
                    fontSize = 11.sp,
                    color = KTVColors.TextSecondary
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column {
                        Text("${settings.coachProvider.displayName} · ${settings.coachModelName}", fontSize = 12.sp, fontWeight = FontWeight.Bold, color = KTVColors.NeonCyan)
                        Text(settings.maskedApiKey, fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                    }
                    Text(
                        "配置 API ›",
                        fontSize = 11.5.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.White,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(Color(0xFF9333EA).copy(alpha = 0.45f))
                            .border(1.dp, Color(0xFFC084FC).copy(alpha = 0.6f), CircleShape)
                            .clickable {
                                testResult = null
                                showCoachDialog = true
                            }
                            .padding(horizontal = 12.dp, vertical = 6.dp)
                    )
                }
            }
        }
        Spacer(Modifier.height(10.dp))
    }

    if (showCoachDialog) {
        val fieldColors = OutlinedTextFieldDefaults.colors(
            focusedTextColor = Color.White,
            unfocusedTextColor = Color.White,
            focusedBorderColor = KTVColors.NeonCyan,
            unfocusedBorderColor = Color.White.copy(alpha = 0.25f)
        )
        AlertDialog(
            onDismissRequest = { showCoachDialog = false },
            containerColor = Color(0xFF12182B),
            titleContentColor = Color.White,
            title = { Text("AI 声乐私教 API 配置", fontSize = 16.sp, fontWeight = FontWeight.Bold) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Row(
                        modifier = Modifier.horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        AICoachProviderPreset.entries.forEach { preset ->
                            val on = settings.coachProvider == preset
                            Text(
                                preset.displayName,
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Bold,
                                color = if (on) KTVColors.NeonCyan else Color.White,
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(if (on) KTVColors.NeonCyan.copy(alpha = 0.26f) else Color.White.copy(alpha = 0.08f))
                                    .clickable {
                                        AIExtensionSettings.selectProviderPreset(preset)
                                        testResult = null
                                    }
                                    .padding(horizontal = 10.dp, vertical = 5.dp)
                            )
                        }
                    }

                    OutlinedTextField(
                        value = settings.coachBaseUrl,
                        onValueChange = { AIExtensionSettings.setCoachBaseUrl(it) },
                        label = { Text("Base URL", fontSize = 11.sp, color = KTVColors.TextSecondary) },
                        singleLine = true,
                        colors = fieldColors,
                        modifier = Modifier.fillMaxWidth()
                    )
                    OutlinedTextField(
                        value = settings.coachModelName,
                        onValueChange = { AIExtensionSettings.setCoachModelName(it) },
                        label = { Text("模型名 (如 deepseek-chat)", fontSize = 11.sp, color = KTVColors.TextSecondary) },
                        singleLine = true,
                        colors = fieldColors,
                        modifier = Modifier.fillMaxWidth()
                    )
                    OutlinedTextField(
                        value = settings.coachApiKey,
                        onValueChange = { AIExtensionSettings.setCoachApiKey(it) },
                        label = { Text("API Key (仅存本地)", fontSize = 11.sp, color = KTVColors.TextSecondary) },
                        singleLine = true,
                        visualTransformation = PasswordVisualTransformation(),
                        colors = fieldColors,
                        modifier = Modifier.fillMaxWidth()
                    )

                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(
                            if (isTesting) "测试中..." else "⚡ 测试连通性",
                            fontSize = 11.5.sp,
                            fontWeight = FontWeight.Bold,
                            color = KTVColors.NeonCyan,
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(KTVColors.NeonCyan.copy(alpha = 0.2f))
                                .clickable(enabled = !isTesting) {
                                    isTesting = true
                                    testResult = null
                                    scope.launch {
                                        testResult = runCatching {
                                            AIVocalCoachService.testConnection(AIExtensionSettings.current)
                                        }.getOrElse { "✗ ${it.message}" }
                                        isTesting = false
                                    }
                                }
                                .padding(horizontal = 11.dp, vertical = 6.dp)
                        )
                    }
                    testResult?.let {
                        Text(it, fontSize = 11.sp, color = if (it.startsWith("✓")) KTVColors.NeonGreen else KTVColors.NeonRed)
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { showCoachDialog = false }) {
                    Text("完成", color = KTVColors.NeonCyan, fontWeight = FontWeight.Bold)
                }
            }
        )
    }
}

@Composable
private fun ExtSubChip(title: String, active: Boolean, onClick: () -> Unit) {
    Text(
        (if (active) "✓ " else "○ ") + title,
        fontSize = 10.5.sp,
        fontWeight = FontWeight.Bold,
        color = if (active) KTVColors.NeonCyan else KTVColors.TextSecondary,
        modifier = Modifier
            .clip(CircleShape)
            .background(if (active) KTVColors.NeonCyan.copy(alpha = 0.22f) else Color.White.copy(alpha = 0.08f))
            .clickable { onClick() }
            .padding(horizontal = 9.dp, vertical = 5.dp)
    )
}
