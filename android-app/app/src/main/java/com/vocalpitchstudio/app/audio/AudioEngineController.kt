package com.vocalpitchstudio.app.audio

import android.annotation.SuppressLint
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
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

enum class AndroidRoutingMode(val label: String) {
    HEADPHONE("耳机高保真"),
    SPEAKER_AEC("外放防串音")
}

/**
 * Android 统一低延迟音频引擎：
 * - 练声仪模式：仅实时内存分析音高，绝不写入任何录音文件
 * - KTV 跟唱模式：MediaPlayer 双轨同步播放纯伴奏 + 可选原唱（支持背景音乐开关、原唱引导开关、升降调、语速、⏸暂停/▶继续），
 *   干声仅写入系统 cacheDir 临时文件供当场复盘对比，退出报告页立即物理删除！
 */
class AudioEngineController {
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

    private val _routingMode = MutableStateFlow(AndroidRoutingMode.HEADPHONE)
    val routingMode: StateFlow<AndroidRoutingMode> = _routingMode.asStateFlow()

    private val _isAccompanimentEnabled = MutableStateFlow(true)
    val isAccompanimentEnabled: StateFlow<Boolean> = _isAccompanimentEnabled.asStateFlow()

    private val _isGuideVocalEnabled = MutableStateFlow(false)
    val isGuideVocalEnabled: StateFlow<Boolean> = _isGuideVocalEnabled.asStateFlow()

    private val _accompanimentVolume = MutableStateFlow(0.85f)
    val accompanimentVolume: StateFlow<Float> = _accompanimentVolume.asStateFlow()

    private val _pitchShiftSemitones = MutableStateFlow(0f)
    val pitchShiftSemitones: StateFlow<Float> = _pitchShiftSemitones.asStateFlow()

    private val _playbackRate = MutableStateFlow(1.0f)
    val playbackRate: StateFlow<Float> = _playbackRate.asStateFlow()

    private val _errorMessage = MutableStateFlow<String?>(null)
    val errorMessage: StateFlow<String?> = _errorMessage.asStateFlow()

    private val sampleRate = 44_100
    private val frameSize = 2048
    private val hopSize = 512

    private var recordJob: Job? = null
    private var timerJob: Job? = null
    private var accPlayer: MediaPlayer? = null
    private var vocalPlayer: MediaPlayer? = null
    private val pausedFlag = AtomicBoolean(false)
    private val capturedFrames = ArrayList<PitchFrame>()

    fun setRoutingMode(mode: AndroidRoutingMode) {
        _routingMode.value = mode
    }

    fun toggleAccompaniment() {
        _isAccompanimentEnabled.value = !_isAccompanimentEnabled.value
        applyVolumes()
    }

    fun toggleGuideVocal() {
        _isGuideVocalEnabled.value = !_isGuideVocalEnabled.value
        applyVolumes()
    }

    fun setAccompanimentVolume(vol: Float) {
        _accompanimentVolume.value = vol.coerceIn(0f, 1f)
        applyVolumes()
    }

    fun setPitchShift(semitones: Float) {
        _pitchShiftSemitones.value = semitones.coerceIn(-6f, 6f)
        applyPlaybackParams()
    }

    fun setPlaybackRate(rate: Float) {
        _playbackRate.value = rate.coerceIn(0.75f, 1.25f)
        applyPlaybackParams()
    }

    fun clearHistory() {
        synchronized(capturedFrames) { capturedFrames.clear() }
        _pitchHistory.value = emptyList()
    }

    private fun applyVolumes() {
        val accVol = if (_isAccompanimentEnabled.value) _accompanimentVolume.value else 0f
        val vocVol = if (_isGuideVocalEnabled.value) 0.65f else 0f
        accPlayer?.setVolume(accVol, accVol)
        vocalPlayer?.setVolume(vocVol, vocVol)
    }

    private fun applyPlaybackParams() {
        val pitchFactor = 2.0.pow(_pitchShiftSemitones.value / 12.0).toFloat().coerceIn(0.5f, 2.0f)
        val speedFactor = _playbackRate.value.coerceIn(0.5f, 2.0f)
        listOfNotNull(accPlayer, vocalPlayer).forEach { mp ->
            try {
                if (mp.isPlaying) {
                    val params = PlaybackParams().setPitch(pitchFactor).setSpeed(speedFactor)
                    mp.playbackParams = params
                }
            } catch (_: Exception) {
            }
        }
    }

    @SuppressLint("MissingPermission")
    fun startLiveTuner() {
        stop()
        clearHistory()
        _errorMessage.value = null
        pausedFlag.set(false)
        _isPaused.value = false
        _isRunning.value = true
        _isPlayingSong.value = false
        startMicCapture(tempWavFile = null)
    }

    @SuppressLint("MissingPermission")
    fun startSingAlong(
        accompanimentFile: File,
        vocalGuideFile: File?,
        tempReviewWavFile: File?
    ) {
        stop()
        clearHistory()
        _errorMessage.value = null
        pausedFlag.set(false)
        _isPaused.value = false

        try {
            val acc = MediaPlayer().apply {
                setDataSource(accompanimentFile.absolutePath)
                prepare()
            }
            val voc = if (vocalGuideFile != null && vocalGuideFile.exists()) {
                MediaPlayer().apply {
                    setDataSource(vocalGuideFile.absolutePath)
                    prepare()
                }
            } else {
                null
            }

            accPlayer = acc
            vocalPlayer = voc
            _songDuration.value = acc.duration / 1000.0
            _currentTime.value = 0.0

            applyVolumes()
            acc.start()
            voc?.start()
            applyPlaybackParams()

            _isRunning.value = true
            _isPlayingSong.value = true

            startMicCapture(tempWavFile = tempReviewWavFile)
            timerJob = scope.launch {
                while (isActive && _isPlayingSong.value) {
                    if (!pausedFlag.get()) {
                        val posMs = try { accPlayer?.currentPosition ?: 0 } catch (_: Exception) { 0 }
                        _currentTime.value = min(_songDuration.value, posMs / 1000.0)
                    }
                    delay(16L)
                }
            }
        } catch (e: Exception) {
            _errorMessage.value = "启动跟唱失败：${e.message}"
            stop()
        }
    }

    fun pauseSingAlong() {
        if (!_isPlayingSong.value || _isPaused.value) return
        pausedFlag.set(true)
        _isPaused.value = true
        try {
            accPlayer?.pause()
            vocalPlayer?.pause()
        } catch (_: Exception) {
        }
    }

    fun resumeSingAlong() {
        if (!_isPlayingSong.value || !_isPaused.value) return
        pausedFlag.set(false)
        _isPaused.value = false
        try {
            accPlayer?.start()
            vocalPlayer?.start()
            applyVolumes()
            applyPlaybackParams()
        } catch (_: Exception) {
        }
    }

    fun stop(): List<PitchFrame> {
        _isRunning.value = false
        _isPlayingSong.value = false
        _isPaused.value = false
        pausedFlag.set(false)

        recordJob?.cancel()
        recordJob = null
        timerJob?.cancel()
        timerJob = null

        try { accPlayer?.stop(); accPlayer?.release() } catch (_: Exception) {}
        try { vocalPlayer?.stop(); vocalPlayer?.release() } catch (_: Exception) {}
        accPlayer = null
        vocalPlayer = null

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
            val audioSource = if (_routingMode.value == AndroidRoutingMode.SPEAKER_AEC) {
                MediaRecorder.AudioSource.VOICE_COMMUNICATION
            } else {
                MediaRecorder.AudioSource.MIC
            }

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

            var aec: AcousticEchoCanceler? = null
            if (_routingMode.value == AndroidRoutingMode.SPEAKER_AEC && AcousticEchoCanceler.isAvailable()) {
                try {
                    aec = AcousticEchoCanceler.create(recorder.audioSessionId)
                    aec?.enabled = true
                } catch (_: Exception) {
                }
            }

            var wavRaf: RandomAccessFile? = null
            var writtenDataBytes = 0
            if (tempWavFile != null) {
                try {
                    tempWavFile.delete()
                    wavRaf = RandomAccessFile(tempWavFile, "rw")
                    wavRaf.write(SongSeparationService.buildWavHeader(0, sampleRate, channels = 1))
                } catch (_: Exception) {
                    wavRaf = null
                }
            }

            val tracker = RealtimePitchTracker(frameSize = frameSize)
            val readShortBuf = ShortArray(1024)
            val ring = FloatArray(frameSize * 4)
            var ringCount = 0
            var totalSamples = 0L
            val window = FloatArray(frameSize)
            var lastUiEmitMs = 0L

            try {
                recorder.startRecording()
                while (isActive && _isRunning.value) {
                    val read = recorder.read(readShortBuf, 0, readShortBuf.size)
                    if (read <= 0) continue
                    if (pausedFlag.get()) continue

                    if (wavRaf != null) {
                        val bb = ByteBuffer.allocate(read * 2).order(ByteOrder.LITTLE_ENDIAN)
                        for (i in 0 until read) bb.putShort(readShortBuf[i])
                        wavRaf.write(bb.array())
                        writtenDataBytes += read * 2
                    }

                    // 写入环形缓冲
                    if (ringCount + read > ring.size) {
                        ringCount = 0
                    }
                    for (i in 0 until read) {
                        ring[ringCount++] = readShortBuf[i] / 32768.0f
                    }

                    while (ringCount >= frameSize) {
                        System.arraycopy(ring, 0, window, 0, frameSize)
                        val remaining = ringCount - hopSize
                        System.arraycopy(ring, hopSize, ring, 0, remaining)
                        ringCount = remaining
                        totalSamples += hopSize

                        val ts = if (_isPlayingSong.value) {
                            max(0.0, _currentTime.value - 0.04)
                        } else {
                            totalSamples.toDouble() / sampleRate.toDouble()
                        }

                        val frame = tracker.processRealtimeFrame(window, sampleRate.toDouble(), ts)
                        _currentFrame.value = frame
                        synchronized(capturedFrames) {
                            capturedFrames.add(frame)
                        }

                        val now = System.currentTimeMillis()
                        if (now - lastUiEmitMs >= 33L) {
                            lastUiEmitMs = now
                            _pitchHistory.value = synchronized(capturedFrames) { capturedFrames.toList() }
                        }
                    }
                }
            } catch (e: Exception) {
                _errorMessage.value = "音频采集异常：${e.message}"
            } finally {
                try { recorder.stop() } catch (_: Exception) {}
                try { recorder.release() } catch (_: Exception) {}
                try { aec?.release() } catch (_: Exception) {}
                if (wavRaf != null) {
                    try {
                        wavRaf.seek(0)
                        wavRaf.write(SongSeparationService.buildWavHeader(writtenDataBytes, sampleRate, channels = 1))
                        wavRaf.close()
                    } catch (_: Exception) {
                    }
                }
                _pitchHistory.value = synchronized(capturedFrames) { capturedFrames.toList() }
            }
        }
    }
}
