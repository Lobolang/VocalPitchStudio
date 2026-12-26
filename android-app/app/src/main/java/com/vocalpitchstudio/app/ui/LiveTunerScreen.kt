package com.vocalpitchstudio.app.ui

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
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vocalpitchstudio.app.audio.AudioEngineController
import com.vocalpitchstudio.app.model.PitchMath
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

@Composable
fun LiveTunerScreen(
    audio: AudioEngineController,
    onRequestMicAndStart: () -> Unit
) {
    val isRunning by audio.isRunning.collectAsState()
    val isPlayingSong by audio.isPlayingSong.collectAsState()
    val hasLiveRec by audio.hasLiveRecording.collectAsState()
    val isPlayingLive by audio.isPlayingLiveRecording.collectAsState()
    val livePlayTime by audio.livePlaybackTime.collectAsState()
    val frame by audio.currentFrame.collectAsState()
    val history by audio.pitchHistory.collectAsState()
    val errorMsg by audio.errorMessage.collectAsState()

    var minMidi by remember { mutableStateOf<Double?>(null) }
    var maxMidi by remember { mutableStateOf<Double?>(null) }

    LaunchedEffect(frame) {
        if (frame.isVoiced && frame.midi > 0.0) {
            minMidi = minMidi?.let { min(it, frame.midi) } ?: frame.midi
            maxMidi = maxMidi?.let { max(it, frame.midi) } ?: frame.midi
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            if (audio.isRunning.value && !audio.isPlayingSong.value) {
                audio.stop()
            }
            audio.stopLiveRecordingPlayback()
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        // 顶部标题栏
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text("声乐小助手", fontSize = 24.sp, fontWeight = FontWeight.Black, color = Color.White)
            Text(
                "退出即删 · 不留存录音",
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = KTVColors.NeonGreen,
                modifier = Modifier
                    .clip(CircleShape)
                    .background(KTVColors.NeonGreen.copy(alpha = 0.18f))
                    .padding(horizontal = 10.dp, vertical = 4.dp)
            )
        }

        // 1. 实时音高大仪表盘
        GlassCard(modifier = Modifier.fillMaxWidth()) {
            Column(
                modifier = Modifier.fillMaxWidth(),
                horizontalAlignment = Alignment.CenterHorizontally
            ) {
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text(
                        when {
                            isRunning -> "● 实时监听中 · 10ms 低延迟"
                            isPlayingLive -> "▶ 正在回放本次录音 · 曲线同步追踪"
                            else -> "点击下方按钮开始识音"
                        },
                        fontSize = 12.sp,
                        color = when {
                            isRunning -> KTVColors.NeonGreen
                            isPlayingLive -> KTVColors.NeonAmber
                            else -> KTVColors.TextSecondary
                        }
                    )
                    if (frame.isVoiced) {
                        Text(
                            String.format("%.1f Hz", frame.frequency),
                            fontSize = 12.sp,
                            fontFamily = FontFamily.Monospace,
                            color = KTVColors.NeonCyan
                        )
                    }
                }
                Spacer(Modifier.height(4.dp))
                val noteName = if (frame.isVoiced) PitchMath.midiToNoteName(frame.midi) else "--"
                val cents = if (frame.isVoiced) PitchMath.centsFromNearestSemitone(frame.midi) else 0.0
                Text(
                    noteName,
                    fontSize = 62.sp,
                    fontWeight = FontWeight.Black,
                    color = if (frame.isVoiced) KTVColors.NeonCyan else Color.White.copy(alpha = 0.25f)
                )

                // 音分指示条
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(22.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(8.dp)
                            .clip(CircleShape)
                            .background(Color.White.copy(alpha = 0.10f))
                    )
                    Box(
                        modifier = Modifier
                            .fillMaxWidth(0.26f)
                            .height(8.dp)
                            .clip(CircleShape)
                            .background(KTVColors.NeonGreen.copy(alpha = 0.45f))
                    )
                    if (frame.isVoiced) {
                        val norm = (cents.coerceIn(-50.0, 50.0) / 50.0).toFloat()
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 8.dp),
                            contentAlignment = Alignment.Center
                        ) {
                            Box(
                                modifier = Modifier
                                    .align(Alignment.Center)
                                    .padding(
                                        start = if (norm > 0) (norm * 240).dp else 0.dp,
                                        end = if (norm < 0) (-norm * 240).dp else 0.dp
                                    )
                                    .size(14.dp)
                                    .clip(CircleShape)
                                    .background(KTVColors.colorForCentError(abs(cents)))
                            )
                        }
                    }
                }

                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("-50¢ 偏低", fontSize = 11.sp, color = KTVColors.TextSecondary)
                    Text(
                        if (frame.isVoiced) String.format("%+.0f 音分", cents) else "标准 0¢",
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Bold,
                        color = if (frame.isVoiced) KTVColors.colorForCentError(abs(cents)) else KTVColors.TextSecondary
                    )
                    Text("偏高 +50¢", fontSize = 11.sp, color = KTVColors.TextSecondary)
                }
            }
        }

        // 2. 全音名 C D E F G A B 双向自由拖动音高时间轴 + 回放播放头联动
        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column {
                    Text("音高时间轴 (C–D–E–F–G–A–B)", fontSize = 14.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    Text("上下拖动看全音域 · 左右拖动看时间 · 支持本次临时回放", fontSize = 11.sp, color = KTVColors.TextSecondary)
                }
                if (!isRunning && history.isNotEmpty()) {
                    Text(
                        "清空",
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Bold,
                        color = KTVColors.NeonRed,
                        modifier = Modifier.clickable {
                            audio.clearHistory()
                            minMidi = null
                            maxMidi = null
                        }
                    )
                }
            }

            InteractivePitchTimeline(
                frames = history,
                isLive = isRunning,
                playbackTime = livePlayTime,
                modifier = Modifier
                    .fillMaxWidth()
                    .height(250.dp)
            )
        }

        // 3. 底部等高三卡
        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            TunerStatCard(
                title = "本次最低音",
                value = minMidi?.let { PitchMath.midiToNoteName(it) } ?: "--",
                valueColor = KTVColors.NeonCyan,
                modifier = Modifier.weight(1f)
            )
            TunerStatCard(
                title = "本次最高音",
                value = maxMidi?.let { PitchMath.midiToNoteName(it) } ?: "--",
                valueColor = KTVColors.NeonPink,
                modifier = Modifier.weight(1f)
            )
            TunerStatCard(
                title = "音量 dBFS",
                value = String.format("%.0f dB", frame.rmsDb),
                valueColor = Color.White,
                modifier = Modifier.weight(1f)
            )
        }

        errorMsg?.let {
            Text(it, fontSize = 12.sp, color = KTVColors.NeonRed)
        }

        // 4. 底部操作按钮：当次临时回放 + 启动/停止收音
        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            if (!isRunning && hasLiveRec) {
                val playColor = if (isPlayingLive) KTVColors.NeonAmber else KTVColors.NeonCyan
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .clip(RoundedCornerShape(16.dp))
                        .background(playColor.copy(alpha = 0.22f))
                        .border(1.2.dp, playColor, RoundedCornerShape(16.dp))
                        .clickable { audio.toggleLiveRecordingPlayback() }
                        .padding(vertical = 15.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        if (isPlayingLive) "■ 停止回放" else "▶ 回放本次",
                        fontSize = 15.sp,
                        fontWeight = FontWeight.Bold,
                        color = playColor
                    )
                }
            }

            Box(
                modifier = Modifier
                    .weight(1.2f)
                    .clip(RoundedCornerShape(16.dp))
                    .background(
                        if (isRunning && !isPlayingSong) {
                            androidx.compose.ui.graphics.SolidColor(KTVColors.NeonRed)
                        } else {
                            KTVColors.AccentBrush
                        }
                    )
                    .clickable {
                        if (isRunning && !isPlayingSong) {
                            audio.stop()
                        } else {
                            minMidi = null
                            maxMidi = null
                            onRequestMicAndStart()
                        }
                    }
                    .padding(vertical = 15.dp),
                contentAlignment = Alignment.Center
            ) {
                Text(
                    if (isRunning && !isPlayingSong) "■ 停止收音" else "🎤 开始实时识音",
                    fontSize = 15.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White
                )
            }
        }
    }
}

@Composable
private fun TunerStatCard(title: String, value: String, valueColor: Color, modifier: Modifier) {
    GlassCard(modifier = modifier) {
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(title, fontSize = 11.sp, color = KTVColors.TextSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(value, fontSize = 19.sp, fontWeight = FontWeight.Black, color = valueColor, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}