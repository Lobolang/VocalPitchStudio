package com.vocalpitchstudio.app.ui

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
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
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
    val dateFmt = SimpleDateFormat("MM/dd HH:mm", Locale.getDefault())

    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Text("历史唱功报告", fontSize = 24.sp, fontWeight = FontWeight.Black, color = Color.White)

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
                    GlassCard(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable { onOpenReport(rep) }
                    ) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            Text(
                                rep.grade,
                                fontSize = 28.sp,
                                fontWeight = FontWeight.Black,
                                color = KTVColors.colorForGrade(rep.grade),
                                modifier = Modifier.width(64.dp)
                            )
                            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                Text(rep.title, fontSize = 16.sp, fontWeight = FontWeight.Bold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Text(
                                    "总分 ${rep.totalScore} · 音准 ${rep.dimensions.pitch.toInt()} · 节奏 ${rep.dimensions.rhythm.toInt()} · 气息 ${rep.dimensions.breathStability.toInt()}",
                                    fontSize = 12.sp,
                                    color = KTVColors.TextSecondary
                                )
                                Text(dateFmt.format(Date(rep.recordedAtMs)), fontSize = 11.sp, color = KTVColors.TextSecondary)
                            }
                        }
                    }
                }
            }
        }
    }
}
