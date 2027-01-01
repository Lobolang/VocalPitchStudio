package com.vocalpitchstudio.app.audio

import android.annotation.SuppressLint
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.media.PlaybackParams
import android.media.audiofx.AcousticEchoCanceler
import com.vocalpitchstudio.app.model.PitchFrame
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

enum class AndroidRoutingMode(val label: String) {
    HEADPHONE("耳机"),
    SPEAKER_AEC("防串音")
}

data class RecordedTakeSnapshot(
    val frames: List<PitchFrame>,
    val audioFile: File?,
    val startTimeSec: Double,
    val playbackRate: Double
)

private class AtomicWavPassWriter(private val sampleRate: Int) {
    private var raf: RandomAccessFile? = null
    private var writtenBytes: Int = 0
    private var currentFile: File? = null

    @Synchronized
    fun open(file: File?) {
        closeInternal()
        currentFile = file
        if (file == null) return
        runCatching {
            file.delete()
            val r = RandomAccessFile(file, "rw")
            r.write(SongSeparationService.buildWavHeader(0, sampleRate, channels = 1))
            raf = r
            writtenBytes = 0
        }.onFailure {
            raf = null
        }
    }

    @Synchronized
    fun writeShorts(buf: ShortArray, count: Int) {
        val r = raf ?: return
        val bb = ByteBuffer.allocate(count * 2).order(ByteOrder.LITTLE_ENDIAN)
        for (i in 0 until count) bb.putShort(buf[i])
        runCatching {
            r.write(bb.array())
            writtenBytes += count * 2
        }
    }

    @Synchronized
    fun writtenByteCount(): Int = writtenBytes

    @Synchronized
    fun close() {
        closeInternal()
    }

    private fun closeInternal() {
        val r = raf ?: return
        runCatching {
            r.seek(0)
            r.write(SongSeparationService.buildWavHeader(writtenBytes, sampleRate, channels = 1))
            r.close()
        }
        raf = null
    }
}

/**
 * Android v1.3 统一低延迟音频引擎：
 * - 练声仪模式：写入 cacheDir 临时文件供「当次即时回放」，同步驱动黄色播放头；清空/新录/退出即自动物理删除，绝不永久保存
 * - KTV 跟唱模式：IO 线程安全起播防止卡顿、USAGE_MEDIA 大音量通道、仅变速/变调时应用 PlaybackParams 防止进度条卡死
 */
class AudioEngineController(private val cacheDir: File? = null) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    private val _isRunning = MutableStateFlow(false)
    val isRunning: StateFlow<Boolean> = _isRunning.asStateFlow()

    private val _isPlayingSong = MutableStateFlow(false)
    val isPlayingSong: StateFlow<Boolean> = _isPlayingSong.asStateFlow()

    private val _isPaused = MutableStateFlow(false)
    val isPaused: StateFlow<Boolean> = _isPaused.asStateFlow()

    private val _currentTime = MutableStateFlow(0.0)
    val currentTime: StateFlow<Double> = _currentTime.asStateFlow()

    private val _songDuration = MutableStateFlow(0.0)
    val songDuration: StateFlow<Double> = _songDuration.asStateFlow()

    private val _currentFrame = MutableStateFlow(PitchFrame(0.0, 0.0, 0.0, 0.0, -90.0, false))
    val currentFrame: StateFlow<PitchFrame> = _currentFrame.asStateFlow()

    private val _pitchHistory = MutableStateFlow<List<PitchFrame>>(emptyList())
    val pitchHistory: StateFlow<List<PitchFrame>> = _pitchHistory.asStateFlow()

    // 练声仪当次临时回放状态（v1.8 支持暂停、继续与竖线拖动定位）
    private val _hasLiveRecording = MutableStateFlow(false)
    val hasLiveRecording: StateFlow<Boolean> = _hasLiveRecording.asStateFlow()

    private val _isPlayingLiveRecording = MutableStateFlow(false)
    val isPlayingLiveRecording: StateFlow<Boolean> = _isPlayingLiveRecording.asStateFlow()

    private val _livePlaybackTime = MutableStateFlow<Double?>(null)
    val livePlaybackTime: StateFlow<Double?> = _livePlaybackTime.asStateFlow()

    private val _liveRecordingDuration = MutableStateFlow(0.0)
    val liveRecordingDuration: StateFlow<Double> = _liveRecordingDuration.asStateFlow()

    private val _routingMode = MutableStateFlow(AndroidRoutingMode.SPEAKER_AEC)
    val routingMode: StateFlow<AndroidRoutingMode> = _routingMode.asStateFlow()

    private val _isAccompanimentEnabled = MutableStateFlow(true)
    val isAccompanimentEnabled: StateFlow<Boolean> = _isAccompanimentEnabled.asStateFlow()

    private val _isGuideVocalEnabled = MutableStateFlow(false)
    val isGuideVocalEnabled: StateFlow<Boolean> = _isGuideVocalEnabled.asStateFlow()

    private val _accompanimentVolume = MutableStateFlow(1.0f)
    val accompanimentVolume: StateFlow<Float> = _accompanimentVolume.asStateFlow()

    private val _guideVocalVolume = MutableStateFlow(0.65f)
    val guideVocalVolume: StateFlow<Float> = _guideVocalVolume.asStateFlow()

    private val _pitchShiftSemitones = MutableStateFlow(0f)
    val pitchShiftSemitones: StateFlow<Float> = _pitchShiftSemitones.asStateFlow()

    private val _playbackRate = MutableStateFlow(1.0f)
    val playbackRate: StateFlow<Float> = _playbackRate.asStateFlow()

    // v2.0 扒唱 A–B 区间循环状态
    private val _isABLoopEnabled = MutableStateFlow(false)
    val isABLoopEnabled: StateFlow<Boolean> = _isABLoopEnabled.asStateFlow()

    private val _loopPointA = MutableStateFlow(0.0)
    val loopPointA: StateFlow<Double> = _loopPointA.asStateFlow()

    private val _loopPointB = MutableStateFlow(0.0)
    val loopPointB: StateFlow<Double> = _loopPointB.asStateFlow()

    private val _loopIterationCount = MutableStateFlow(1)
    val loopIterationCount: StateFlow<Int> = _loopIterationCount.asStateFlow()

    private val _errorMessage = MutableStateFlow<String?>(null)
    val errorMessage: StateFlow<String?> = _errorMessage.asStateFlow()

    private var hasAppliedCustomPlaybackParams = false

    private val sampleRate = 44_100
    private val frameSize = 2048
    private val hopSize = 512

    private var recordJob: Job? = null
    private var timerJob: Job? = null
    private var startJob: Job? = null
    private var livePlayJob: Job? = null
    private var accPlayer: MediaPlayer? = null
    private var vocalPlayer: MediaPlayer? = null
    private var livePlayer: MediaPlayer? = null
    private val pausedFlag = AtomicBoolean(false)
    private val seekGeneration = AtomicInteger(0)
    private val capturedFrames = ArrayList<PitchFrame>()

    // v2.4.2 扒唱 A–B 分遍双缓冲录音与最新完整遍快照
    private val wavPassWriter = AtomicWavPassWriter(sampleRate)
    @Volatile private var primaryReviewWavFile: File? = null
    @Volatile private var altReviewWavFile: File? = null
    @Volatile private var activeAudioSlot: Int = 0
    @Volatile private var currentTakeStartTime: Double = 0.0
    @Volatile private var currentTakePlaybackRate: Double = 1.0
    private val abTakeLock = Any()
    private var lastCompletedABFrames: List<PitchFrame> = emptyList()
    private var lastCompletedABAudioFile: File? = null
    private var lastCompletedABStartTime: Double = 0.0
    private var lastCompletedABRate: Double = 1.0

    private fun activeTakeAudioFile(): File? =
        if (activeAudioSlot == 0) primaryReviewWavFile else altReviewWavFile

    fun currentCapturedFramesSnapshot(): List<PitchFrame> =
        synchronized(capturedFrames) { capturedFrames.toList() }

    private val liveTempWavFile: File?
        get() = cacheDir?.let { File(it, "vps_live_tuner_session.wav") }

    private fun mediaAttributes(): AudioAttributes =
        AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()

    fun setRoutingMode(mode: AndroidRoutingMode) {
        _routingMode.value = mode
    }

    fun toggleAccompaniment() {
        val next = !_isAccompanimentEnabled.value
        _isAccompanimentEnabled.value = next
        if (next && _accompanimentVolume.value < 0.05f) {
            _accompanimentVolume.value = 0.85f
        }
        applyVolumes()
    }

    fun toggleGuideVocal() {
        val next = !_isGuideVocalEnabled.value
        _isGuideVocalEnabled.value = next
        if (next && _guideVocalVolume.value < 0.05f) {
            _guideVocalVolume.value = 0.65f
        }
        applyVolumes()
    }

    fun setAccompanimentVolume(vol: Float) {
        val v = vol.coerceIn(0f, 1f)
        _accompanimentVolume.value = v
        _isAccompanimentEnabled.value = v > 0.01f
        applyVolumes()
    }

    fun setGuideVocalVolume(vol: Float) {
        val v = vol.coerceIn(0f, 1f)
        _guideVocalVolume.value = v
        _isGuideVocalEnabled.value = v > 0.01f
        applyVolumes()
    }

    fun setPitchShift(semitones: Float) {
        _pitchShiftSemitones.value = semitones.coerceIn(-6f, 6f)
        applyPlaybackParams()
    }

    fun setPlaybackRate(rate: Float) {
        _playbackRate.value = rate.coerceIn(0.65f, 1.25f)
        applyPlaybackParams()
    }

    fun setABLoop(a: Double, b: Double, enabled: Boolean) {
        val dur = max(1.0, if (_songDuration.value > 0) _songDuration.value else max(b, 8.0))
        val clampedA = a.coerceIn(0.0, max(0.0, dur - 0.8))
        val clampedB = b.coerceIn(clampedA + 0.8, max(clampedA + 0.8, dur))
        val changed = abs(_loopPointA.value - clampedA) > 0.15 || abs(_loopPointB.value - clampedB) > 0.15 || _isABLoopEnabled.value != enabled
        _loopPointA.value = clampedA
        _loopPointB.value = clampedB
        _isABLoopEnabled.value = enabled
        if (changed) {
            _loopIterationCount.value = 1
            synchronized(abTakeLock) {
                lastCompletedABFrames = emptyList()
                lastCompletedABAudioFile = null
            }
        }
    }

    fun clearABLoop() {
        _isABLoopEnabled.value = false
        _loopIterationCount.value = 1
        synchronized(abTakeLock) {
            lastCompletedABFrames = emptyList()
            lastCompletedABAudioFile = null
        }
    }

    fun clearHistory() {
        deleteLiveTempRecording()
        synchronized(capturedFrames) { capturedFrames.clear() }
        _pitchHistory.value = emptyList()
    }

    private fun applyVolumes() {
        val accVol = if (_isAccompanimentEnabled.value) _accompanimentVolume.value else 0f
        val vocVol = if (_isGuideVocalEnabled.value) _guideVocalVolume.value else 0f
        runCatching { accPlayer?.setVolume(accVol, accVol) }
        runCatching { vocalPlayer?.setVolume(vocVol, vocVol) }
    }

    private fun applyPlaybackParams() {
        val needParams = abs(_pitchShiftSemitones.value) > 0.01f || abs(_playbackRate.value - 1.0f) > 0.01f
        if (!needParams && !hasAppliedCustomPlaybackParams) return
        val pitchFactor = 2.0.pow(_pitchShiftSemitones.value / 12.0).toFloat().coerceIn(0.5f, 2.0f)
        val speedFactor = _playbackRate.value.coerceIn(0.5f, 2.0f)
        listOfNotNull(accPlayer, vocalPlayer).forEach { mp ->
            runCatching {
                if (mp.isPlaying) {
                    mp.playbackParams = PlaybackParams().setPitch(pitchFactor).setSpeed(speedFactor)
                    hasAppliedCustomPlaybackParams = needParams
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    fun startLiveTuner() {
        stopLiveRecordingPlayback()
        stop()
        clearHistory()
        _errorMessage.value = null
        pausedFlag.set(false)
        _isPaused.value = false
        _hasLiveRecording.value = false
        _isRunning.value = true
        _isPlayingSong.value = false
        startMicCapture(tempWavFile = liveTempWavFile)
    }

    fun toggleLiveRecordingPlayback() {
        if (_isPlayingLiveRecording.value) {
            pauseLiveRecordingPlayback()
            return
        }
        val cur = _livePlaybackTime.value ?: 0.0
        val dur = _liveRecordingDuration.value
        val startT = if (dur > 0.2 && cur < dur - 0.15) cur.coerceAtLeast(0.0) else 0.0
        startLiveRecordingPlayback(startT)
    }

    fun startLiveRecordingPlayback(fromSeconds: Double) {
        val wav = liveTempWavFile ?: return
        if (_isRunning.value || !wav.exists() || wav.length() <= 44) {
            _hasLiveRecording.value = false
            return
        }

        try {
            val mp = livePlayer ?: MediaPlayer().apply {
                setAudioAttributes(mediaAttributes())
                setDataSource(wav.absolutePath)
                setVolume(1.0f, 1.0f)
                prepare()
            }.also {
                livePlayer = it
                val d = max(it.duration / 1000.0, _pitchHistory.value.lastOrNull()?.time ?: 0.0)
                _liveRecordingDuration.value = d
            }
            val targetMs = (fromSeconds * 1000.0).toInt().coerceIn(0, max(0, mp.duration - 50))
            mp.seekTo(targetMs)
            mp.start()
            _isPlayingLiveRecording.value = true
            _livePlaybackTime.value = targetMs / 1000.0

            livePlayJob?.cancel()
            livePlayJob = scope.launch {
                while (isActive && _isPlayingLiveRecording.value) {
                    val p = livePlayer
                    if (p == null || !runCatching { p.isPlaying }.getOrDefault(false)) {
                        val cur = _livePlaybackTime.value ?: 0.0
                        if (cur >= _liveRecordingDuration.value - 0.25) {
                            _livePlaybackTime.value = _liveRecordingDuration.value
                        }
                        pauseLiveRecordingPlayback()
                        break
                    }
                    _livePlaybackTime.value = runCatching { p.currentPosition / 1000.0 }.getOrDefault(_livePlaybackTime.value ?: 0.0)
                    delay(33L)
                }
            }
        } catch (e: Exception) {
            _errorMessage.value = "回放失败：${e.message}"
            stopLiveRecordingPlayback()
        }
    }

    fun pauseLiveRecordingPlayback() {
        livePlayJob?.cancel()
        livePlayJob = null
        runCatching { livePlayer?.pause() }
        _isPlayingLiveRecording.value = false
    }

    fun previewLivePlaybackTime(targetSeconds: Double) {
        val maxD = max(_liveRecordingDuration.value, _pitchHistory.value.lastOrNull()?.time ?: 0.0)
        _livePlaybackTime.value = targetSeconds.coerceIn(0.0, max(0.0, maxD))
    }

    fun seekLiveRecording(targetSeconds: Double, resume: Boolean) {
        val maxD = max(_liveRecordingDuration.value, _pitchHistory.value.lastOrNull()?.time ?: 0.0)
        val clamped = targetSeconds.coerceIn(0.0, max(0.0, maxD))
        _livePlaybackTime.value = clamped
        if (resume) {
            startLiveRecordingPlayback(clamped)
        } else {
            livePlayer?.let { mp ->
                val ms = (clamped * 1000.0).toInt().coerceIn(0, max(0, mp.duration - 50))
                runCatching { mp.seekTo(ms) }
            }
        }
    }

    fun stopLiveRecordingPlayback() {
        livePlayJob?.cancel()
        livePlayJob = null
        runCatching { livePlayer?.stop(); livePlayer?.release() }
        livePlayer = null
        _isPlayingLiveRecording.value = false
        _livePlaybackTime.value = if (_hasLiveRecording.value) 0.0 else null
    }

    fun deleteLiveTempRecording() {
        stopLiveRecordingPlayback()
        runCatching { liveTempWavFile?.delete() }
        _hasLiveRecording.value = false
        _liveRecordingDuration.value = 0.0
        _livePlaybackTime.value = null
    }

    @SuppressLint("MissingPermission")
    fun startSingAlong(
        accompanimentFile: File,
        vocalGuideFile: File?,
        tempReviewWavFile: File?,
        initialStartTime: Double = 0.0
    ) {
        stopLiveRecordingPlayback()
        stop()
        clearHistory()
        _errorMessage.value = null
        pausedFlag.set(false)
        _isPaused.value = false

        startJob = scope.launch(Dispatchers.IO) {
            try {
                val acc = MediaPlayer().apply {
                    setAudioAttributes(mediaAttributes())
                    setDataSource(accompanimentFile.absolutePath)
                    prepare()
                }
                val voc = if (vocalGuideFile != null && vocalGuideFile.exists()) {
                    MediaPlayer().apply {
                        setAudioAttributes(mediaAttributes())
                        setDataSource(vocalGuideFile.absolutePath)
                        prepare()
                    }
                } else {
                    null
                }

                accPlayer = acc
                vocalPlayer = voc
                hasAppliedCustomPlaybackParams = false
                val dur = acc.duration / 1000.0
                _songDuration.value = dur
                val clampedStart = initialStartTime.coerceIn(0.0, max(0.0, dur - 0.25))
                _currentTime.value = clampedStart

                primaryReviewWavFile = tempReviewWavFile
                altReviewWavFile = tempReviewWavFile?.let { File(it.parentFile, "${it.nameWithoutExtension}_alt.wav") }
                runCatching { altReviewWavFile?.delete() }
                activeAudioSlot = 0
                currentTakeStartTime = clampedStart
                currentTakePlaybackRate = _playbackRate.value.toDouble()
                synchronized(abTakeLock) {
                    lastCompletedABFrames = emptyList()
                    lastCompletedABAudioFile = null
                }

                if (clampedStart > 0.05) {
                    val startMs = (clampedStart * 1000.0).toInt()
                    runCatching { acc.seekTo(startMs) }
                    runCatching { voc?.seekTo(startMs) }
                }

                applyVolumes()
                acc.start()
                voc?.start()
                applyPlaybackParams()

                _isRunning.value = true
                _isPlayingSong.value = true

                startMicCapture(tempWavFile = tempReviewWavFile)
                val wallStart = System.currentTimeMillis()
                timerJob = scope.launch {
                    while (isActive && _isPlayingSong.value) {
                        if (!pausedFlag.get()) {
                            val posMs = runCatching { accPlayer?.currentPosition ?: -1 }.getOrDefault(-1)
                            val t = if (posMs >= 0) {
                                posMs / 1000.0
                            } else {
                                clampedStart + min((System.currentTimeMillis() - wallStart) / 1000.0, 0.25)
                            }
                            val clampedT = t.coerceIn(0.0, _songDuration.value)
                            _currentTime.value = clampedT

                            // v2.0 扒唱 A–B 区间自动无缝循环回跳（v2.4.2 同步保存本遍完整帧与双缓冲干声）
                            val b = _loopPointB.value
                            val a = _loopPointA.value
                            if (_isABLoopEnabled.value && b > a + 0.6 && clampedT >= b - 0.04) {
                                captureCompletedABPassAndRotateAudio(a, b)
                                _loopIterationCount.value = _loopIterationCount.value + 1
                                seekSingAlong(a, resetAudioTake = false)
                            }
                        }
                        delay(16L)
                    }
                }
            } catch (e: Throwable) {
                _errorMessage.value = "启动跟唱失败：${e.message}"
                stop()
            }
        }
    }

    private fun captureCompletedABPassAndRotateAudio(a: Double, b: Double) {
        val passFrames = synchronized(capturedFrames) {
            capturedFrames.filter { it.time in (a - 0.40)..(b + 0.40) }
        }
        val voicedCount = passFrames.count { it.isVoiced && it.midi > 0 }
        if (voicedCount >= 6) {
            synchronized(abTakeLock) {
                lastCompletedABFrames = passFrames
                lastCompletedABAudioFile = activeTakeAudioFile()
                lastCompletedABStartTime = currentTakeStartTime
                lastCompletedABRate = currentTakePlaybackRate
            }
            if (primaryReviewWavFile != null && altReviewWavFile != null) {
                activeAudioSlot = 1 - activeAudioSlot
            }
        }
        wavPassWriter.open(activeTakeAudioFile())
        currentTakeStartTime = a
        currentTakePlaybackRate = _playbackRate.value.toDouble()
    }

    fun pauseSingAlong() {
        if (!_isPlayingSong.value || _isPaused.value) return
        pausedFlag.set(true)
        _isPaused.value = true
        runCatching { accPlayer?.pause() }
        runCatching { vocalPlayer?.pause() }
    }

    fun resumeSingAlong() {
        if (!_isPlayingSong.value || !_isPaused.value) return
        pausedFlag.set(false)
        _isPaused.value = false
        runCatching { accPlayer?.start() }
        runCatching { vocalPlayer?.start() }
        applyVolumes()
        applyPlaybackParams()
    }

    /** KTV 跟唱实时拖动进度条 / 音高卷帘横滑跳转（双轨同步跳转并重置时间戳避免倒跳卡死，支持重开当前遍干声） */
    fun seekSingAlong(targetSeconds: Double, resetAudioTake: Boolean = false) {
        val dur = if (_songDuration.value > 0) _songDuration.value else max(targetSeconds + 1.0, 1.0)
        val clamped = targetSeconds.coerceIn(0.0, max(0.0, dur - 0.1))
        val prevTime = _currentTime.value
        val targetMs = (clamped * 1000.0).toInt()

        if (resetAudioTake && _isPlayingSong.value) {
            wavPassWriter.open(activeTakeAudioFile())
            currentTakeStartTime = clamped
            currentTakePlaybackRate = _playbackRate.value.toDouble()
        }

        runCatching { accPlayer?.seekTo(targetMs) }
        runCatching { vocalPlayer?.seekTo(targetMs) }
        _currentTime.value = clamped

        if (clamped < prevTime) {
            val pruned = synchronized(capturedFrames) {
                capturedFrames.removeAll { it.time > clamped }
                capturedFrames.toList()
            }
            _pitchHistory.value = pruned
        }
        seekGeneration.incrementAndGet()
    }

    fun stopAndCollectTake(preferABRange: Pair<Double, Double>? = null): RecordedTakeSnapshot {
        val curAudio = activeTakeAudioFile()
        val curStart = currentTakeStartTime
        val curRate = currentTakePlaybackRate
        val prevFrames: List<PitchFrame>
        val prevAudio: File?
        val prevStart: Double
        val prevRate: Double
        synchronized(abTakeLock) {
            prevFrames = lastCompletedABFrames
            prevAudio = lastCompletedABAudioFile
            prevStart = lastCompletedABStartTime
            prevRate = lastCompletedABRate
        }

        val curFrames = stop()

        if (preferABRange != null) {
            val (a, b) = preferABRange
            val span = max(0.8, b - a)
            val curInRange = curFrames.filter { it.time in (a - 0.35)..(b + 0.35) }
            val curVoiced = curInRange.count { it.isVoiced && it.midi > 0 }
            val curCovered = if (curInRange.isNotEmpty()) curInRange.last().time - curInRange.first().time else 0.0

            val prevInRange = prevFrames.filter { it.time in (a - 0.35)..(b + 0.35) }
            val prevVoiced = prevInRange.count { it.isVoiced && it.midi > 0 }

            val shouldUsePrev = prevVoiced > 0 && (curCovered < span * 0.42 || curVoiced < 12) && prevVoiced > curVoiced
            if (shouldUsePrev) {
                if (curAudio != null && curAudio != prevAudio) runCatching { curAudio.delete() }
                return RecordedTakeSnapshot(prevInRange, prevAudio, prevStart, prevRate)
            }
            if (prevAudio != null && prevAudio != curAudio) runCatching { prevAudio.delete() }
            return RecordedTakeSnapshot(curInRange.ifEmpty { curFrames }, curAudio, curStart, curRate)
        }

        if (prevAudio != null && prevAudio != curAudio) runCatching { prevAudio.delete() }
        return RecordedTakeSnapshot(curFrames, curAudio, curStart, curRate)
    }

    fun stop(): List<PitchFrame> {
        val wasLive = _isRunning.value && !_isPlayingSong.value
        _isRunning.value = false
        _isPlayingSong.value = false
        _isPaused.value = false
        pausedFlag.set(false)

        startJob?.cancel()
        startJob = null
        recordJob?.cancel()
        recordJob = null
        timerJob?.cancel()
        timerJob = null

        runCatching { accPlayer?.stop(); accPlayer?.release() }
        runCatching { vocalPlayer?.stop(); vocalPlayer?.release() }
        accPlayer = null
        vocalPlayer = null
        wavPassWriter.close()

        if (wasLive) {
            val wav = liveTempWavFile
            val exists = wav != null && wav.exists() && wav.length() > 44
            _hasLiveRecording.value = exists
            if (exists) {
                val dur = _pitchHistory.value.lastOrNull()?.time ?: ((wav!!.length() - 44).toDouble() / (sampleRate * 2.0))
                _liveRecordingDuration.value = max(0.2, dur)
                _livePlaybackTime.value = 0.0
            } else {
                _liveRecordingDuration.value = 0.0
                _livePlaybackTime.value = null
            }
        }

        return synchronized(capturedFrames) { capturedFrames.toList() }
    }

    @SuppressLint("MissingPermission")
    private fun startMicCapture(tempWavFile: File?) {
        recordJob = scope.launch {
            val minBuf = AudioRecord.getMinBufferSize(
                sampleRate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT
            )
            val bufSize = max(minBuf * 2, frameSize * 4)
            // v1.9 彻底避开通话级 VOICE_COMMUNICATION / 硬件降噪（通话降噪会把唱稳的长音与准音误判为噪音直接静音！）
            val audioSource = MediaRecorder.AudioSource.MIC

            val recorder = try {
                AudioRecord(
                    audioSource,
                    sampleRate,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    bufSize
                )
            } catch (e: Exception) {
                _errorMessage.value = "无法打开麦克风：${e.message}"
                _isRunning.value = false
                return@launch
            }

            val aec: AcousticEchoCanceler? = null

            wavPassWriter.open(tempWavFile)

            fun buildAdaptiveTracker(): RealtimePitchTracker {
                val outVol = if (_isPlayingSong.value) {
                    max(
                        if (_isAccompanimentEnabled.value) _accompanimentVolume.value else 0f,
                        if (_isGuideVocalEnabled.value) _guideVocalVolume.value else 0f
                    )
                } else 0f
                val isSpeaker = _routingMode.value == AndroidRoutingMode.SPEAKER_AEC && _isPlayingSong.value
                val softGate = isSpeaker && AIExtensionSettings.current.enableSoftVoiceSpeakerGate
                // 默认保持 -41..-34dB；仅当用户主动开启「外放轻声/气声友好门限」扩展时放宽 10dB
                val gate = if (isSpeaker) (-41.0 + outVol * 7.0 + if (softGate) -10.0 else 0.0) else -56.0
                val clarity = if (isSpeaker) (if (softGate) 0.44 else 0.52) else 0.42
                val minFreq = if (isSpeaker) 90.0 else 60.0
                return RealtimePitchTracker(
                    frameSize = frameSize,
                    minFrequency = minFreq,
                    maxFrequency = 1180.0,
                    clarityThreshold = clarity,
                    rmsDbThreshold = gate,
                    requireStableOnset = isSpeaker && !softGate
                )
            }

            var tracker = buildAdaptiveTracker()
            var lastVolSig = -1
            val readShortBuf = ShortArray(512)
            val ring = FloatArray(frameSize * 4)
            var ringCount = 0
            var totalSamples = 0L
            var lastTs = -1.0
            var localSeekGen = seekGeneration.get()
            val hopSec = hopSize.toDouble() / sampleRate.toDouble()
            val window = FloatArray(frameSize)
            var lastUiEmitMs = 0L

            try {
                recorder.startRecording()
                while (isActive && _isRunning.value) {
                    val read = recorder.read(readShortBuf, 0, readShortBuf.size)
                    if (read <= 0) continue
                    if (pausedFlag.get()) continue

                    val curSeekGen = seekGeneration.get()
                    if (curSeekGen != localSeekGen) {
                        localSeekGen = curSeekGen
                        tracker.resetState()
                        ringCount = 0
                        lastTs = _currentTime.value - 0.01
                    }
                    val volSig = ((if (_isAccompanimentEnabled.value) _accompanimentVolume.value else 0f) * 20).toInt() * 100 +
                        ((if (_isGuideVocalEnabled.value) _guideVocalVolume.value else 0f) * 20).toInt()
                    if (lastVolSig >= 0 && volSig != lastVolSig) {
                        tracker = buildAdaptiveTracker()
                    }
                    lastVolSig = volSig

                    wavPassWriter.writeShorts(readShortBuf, read)

                    if (ringCount + read > ring.size) ringCount = 0
                    for (i in 0 until read) ring[ringCount++] = readShortBuf[i] / 32768.0f

                    if (ringCount >= frameSize) {
                        val numFrames = (ringCount - frameSize) / hopSize + 1
                        val rateScale = _playbackRate.value.toDouble().coerceIn(0.5, 1.5)
                        val songHopSec = hopSec * rateScale
                        val anchor = max(0.0, _currentTime.value - 0.04 * rateScale)
                        for (k in 0 until numFrames) {
                            System.arraycopy(ring, 0, window, 0, frameSize)
                            val remaining = ringCount - hopSize
                            System.arraycopy(ring, hopSize, ring, 0, remaining)
                            ringCount = remaining
                            totalSamples += hopSize

                            val ts = if (_isPlayingSong.value) {
                                val cand = max(0.0, anchor - (numFrames - 1 - k) * songHopSec)
                                max(lastTs + 0.004, cand)
                            } else {
                                totalSamples.toDouble() / sampleRate.toDouble()
                            }
                            lastTs = ts

                            val frame = tracker.processRealtimeFrame(window, sampleRate.toDouble(), ts)
                            _currentFrame.value = frame
                            synchronized(capturedFrames) { capturedFrames.add(frame) }
                        }

                        val now = System.currentTimeMillis()
                        if (now - lastUiEmitMs >= 16L) {
                            lastUiEmitMs = now
                            _pitchHistory.value = synchronized(capturedFrames) { capturedFrames.toList() }
                        }
                    }
                }
            } catch (e: Exception) {
                _errorMessage.value = "音频采集异常：${e.message}"
            } finally {
                runCatching { recorder.stop() }
                runCatching { recorder.release() }
                runCatching { aec?.release() }
                val writtenBytes = wavPassWriter.writtenByteCount()
                wavPassWriter.close()
                if (tempWavFile != null && tempWavFile == liveTempWavFile && writtenBytes > 0) {
                    _hasLiveRecording.value = true
                    _liveRecordingDuration.value = max(writtenBytes.toDouble() / (sampleRate * 2.0), _pitchHistory.value.lastOrNull()?.time ?: 0.0)
                    if (_livePlaybackTime.value == null) _livePlaybackTime.value = 0.0
                }
                _pitchHistory.value = synchronized(capturedFrames) { capturedFrames.toList() }
            }
        }
    }
}