package com.vocalpitchstudio.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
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
import com.vocalpitchstudio.app.model.VocalReport
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

@Composable
fun HistoryScreen(
    repo: SongLibraryRepository,
    onOpenReport: (VocalReport) -> Unit
) {
    val reports by repo.reports.collectAsState()
    val audioVer by repo.audioStoreVersion.collectAsState()
    val dateFmt = remember { SimpleDateFormat("MM/dd HH:mm", Locale.getDefault()) }
    var showClearAllDialog by remember { mutableStateOf(false) }

    if (showClearAllDialog) {
        AlertDialog(
            onDismissRequest = { showClearAllDialog = false },
            title = { Text("确认清空全部历史报告？") },
            text = { Text("删除后将无法恢复已保存的评分记录（不会影响曲库歌曲）。") },
            confirmButton = {
                TextButton(onClick = {
                    repo.deleteAllReports()
                    showClearAllDialog = false
                }) {
                    Text("全部删除", color = KTVColors.NeonRed)
                }
            },
            dismissButton = {
                TextButton(onClick = { showClearAllDialog = false }) {
                    Text("取消")
                }
            }
        )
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
            Text("历史唱功报告", fontSize = 24.sp, fontWeight = FontWeight.Black, color = Color.White)
            if (reports.isNotEmpty()) {
                Text(
                    "清空全部",
                    fontSize = 12.sp,
                    fontWeight = FontWeight.Bold,
                    color = KTVColors.NeonRed,
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(KTVColors.NeonRed.copy(alpha = 0.16f))
                        .clickable { showClearAllDialog = true }
                        .padding(horizontal = 11.dp, vertical = 5.dp)
                )
            }
        }

        if (reports.isEmpty()) {
            Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("📊", fontSize = 46.sp)
                    Text("暂无历史唱功报告", fontSize = 17.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    Text("去「曲库K歌」唱完一首歌后，这里会保存你的每一次 6 维评分与双轨曲线复盘。", fontSize = 13.sp, color = KTVColors.TextSecondary)
                }
            }
        } else {
            LazyColumn(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                items(reports, key = { it.id }) { rep ->
                    SwipeToDeleteItem(
                        onDelete = { repo.deleteReport(rep) },
                        deleteLabel = "删除报告"
                    ) {
                        GlassCard(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { onOpenReport(rep) }
                        ) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                Text(
                                    rep.grade,
                                    fontSize = 28.sp,
                                    fontWeight = FontWeight.Black,
                                    color = KTVColors.colorForGrade(rep.grade),
                                    modifier = Modifier.width(56.dp)
                                )
                                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                    Text(rep.title, fontSize = 15.5.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text(
                                        "总分 ${rep.totalScore1000} / 1000 · 音准 ${rep.dimensions.pitch.toInt()} · 节奏 ${rep.dimensions.rhythm.toInt()} · 吐字 ${rep.dimensions.effectiveArticulation.toInt()}",
                                        fontSize = 11.5.sp,
                                        color = KTVColors.TextSecondary
                                    )
                                    val sizeLbl = remember(audioVer, rep.id) { repo.reportAudioSizeLabel(rep.id) }
                                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                                        Text(dateFmt.format(Date(rep.recordedAtMs)), fontSize = 10.5.sp, color = KTVColors.TextSecondary)
                                        if (rep.isSegmentReport) {
                                            Text(
                                                "🔁 片段",
                                                fontSize = 9.5.sp,
                                                fontWeight = FontWeight.Bold,
                                                color = KTVColors.NeonCyan,
                                                modifier = Modifier
                                                    .clip(CircleShape)
                                                    .background(KTVColors.NeonCyan.copy(alpha = 0.18f))
                                                    .padding(horizontal = 6.dp, vertical = 1.dp)
                                            )
                                        }
                                        if (sizeLbl != null) {
                                            Text(
                                                "🎙 含干声 $sizeLbl",
                                                fontSize = 9.5.sp,
                                                fontWeight = FontWeight.Bold,
                                                color = KTVColors.NeonGreen,
                                                modifier = Modifier
                                                    .clip(CircleShape)
                                                    .background(KTVColors.NeonGreen.copy(alpha = 0.16f))
                                                    .padding(horizontal = 6.dp, vertical = 1.dp)
                                            )
                                        }
                                    }
                                }
                                Column(
                                    verticalArrangement = Arrangement.spacedBy(5.dp),
                                    horizontalAlignment = Alignment.End
                                ) {
                                    val hasAudio = remember(audioVer, rep.id) { repo.hasReportAudio(rep.id) }
                                    if (hasAudio) {
                                        Text(
                                            "删干声",
                                            fontSize = 10.5.sp,
                                            fontWeight = FontWeight.Bold,
                                            color = KTVColors.NeonAmber,
                                            modifier = Modifier
                                                .clip(RoundedCornerShape(8.dp))
                                                .background(KTVColors.NeonAmber.copy(alpha = 0.16f))
                                                .clickable { repo.deleteReportAudio(rep.id) }
                                                .padding(horizontal = 8.dp, vertical = 4.dp)
                                        )
                                    }
                                    Text(
                                        "删除",
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = KTVColors.NeonRed,
                                        modifier = Modifier
                                            .clip(RoundedCornerShape(8.dp))
                                            .background(KTVColors.NeonRed.copy(alpha = 0.16f))
                                            .clickable { repo.deleteReport(rep) }
                                            .padding(horizontal = 10.dp, vertical = 5.dp)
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