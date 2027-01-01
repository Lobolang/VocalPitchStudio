package com.vocalpitchstudio.app.audio

import android.content.Context
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import kotlin.coroutines.coroutineContext

/**
 * 免费开源离线 AI 人声分离模型管理器（Kim_Vocal_2 FP16 ONNX，约 31.9MB）：
 * - 应用级后台作用域 + HTTP Range 断点续传（切 Tab、退出 App 或断网均完整保留已下载 `.part` 字节，重新打开一键接着下）
 */
class AIModelManager(context: Context) {
    private val modelsDir = File(context.filesDir, "models").apply { mkdirs() }
    val modelFile: File = File(modelsDir, "Kim_Vocal_2_fp16.onnx")
    val partFile: File = File(modelsDir, "Kim_Vocal_2_fp16.onnx.part")
    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    @Volatile private var activeJob: Job? = null
    @Volatile private var activeConn: HttpURLConnection? = null
    @Volatile private var pauseRequested: Boolean = false

    private val downloadUrls = listOf(
        "https://github.com/Lobolang/VocalPitchStudio/releases/download/ai-models-v1/Kim_Vocal_2_fp16.onnx",
        "https://huggingface.co/seanghay/uvr_models/resolve/main/Kim_Vocal_2.onnx"
    )

    private val _isModelReady = MutableStateFlow(checkModelValid())
    val isModelReady: StateFlow<Boolean> = _isModelReady.asStateFlow()

    private val _useAiSeparation = MutableStateFlow(true)
    val useAiSeparation: StateFlow<Boolean> = _useAiSeparation.asStateFlow()

    private val _isDownloading = MutableStateFlow(false)
    val isDownloading: StateFlow<Boolean> = _isDownloading.asStateFlow()

    private val _downloadProgress = MutableStateFlow(0f)
    val downloadProgress: StateFlow<Float> = _downloadProgress.asStateFlow()

    private val _partialDownloadedBytes = MutableStateFlow(0L)
    val partialDownloadedBytes: StateFlow<Long> = _partialDownloadedBytes.asStateFlow()

    private val _statusMessage = MutableStateFlow<String?>(null)
    val statusMessage: StateFlow<String?> = _statusMessage.asStateFlow()

    private var expectedTotalBytes = 33_500_000L

    init {
        refreshPartialState()
    }

    private fun checkModelValid(): Boolean = modelFile.exists() && modelFile.length() > 20L * 1024L * 1024L

    fun refreshPartialState() {
        if (checkModelValid()) {
            _isModelReady.value = true
            _partialDownloadedBytes.value = 0L
            return
        }
        val existing = if (partFile.exists()) partFile.length() else 0L
        _partialDownloadedBytes.value = existing
        if (existing > 0L) {
            _downloadProgress.value = (existing.toFloat() / expectedTotalBytes.toFloat()).coerceIn(0f, 0.96f)
            _statusMessage.value = "已断点缓存 ${formatMB(existing)}，点「继续下载」接着下"
        }
    }

    fun toggleUseAi() {
        _useAiSeparation.value = !_useAiSeparation.value
    }

    fun activeModelFileOrNull(): File? =
        if (_useAiSeparation.value && checkModelValid()) modelFile else null

    /** 应用级启动/续传下载（切换 Tab 或离开曲库页不中断！） */
    fun startDownload() {
        if (_isDownloading.value) return
        pauseRequested = false
        activeJob?.cancel()
        activeJob = appScope.launch { downloadModel() }
    }

    /** 手动暂停下载（立即断开阻塞 socket 并完整保留 `.part` 断点字节） */
    fun pauseDownload() {
        if (!_isDownloading.value) return
        pauseRequested = true
        _statusMessage.value = "正在暂停并保留已下载数据..."
        activeJob?.cancel()
        val conn = activeConn
        activeConn = null
        if (conn != null) {
            Thread { runCatching { conn.disconnect() } }.start()
        }
    }

    suspend fun downloadModel() = withContext(Dispatchers.IO) {
        if (_isDownloading.value) return@withContext
        _isDownloading.value = true
        val initialExisting = if (partFile.exists()) partFile.length() else 0L
        _partialDownloadedBytes.value = initialExisting
        _downloadProgress.value = if (initialExisting > 0L) (initialExisting.toFloat() / expectedTotalBytes.toFloat()).coerceIn(0f, 0.96f) else 0f
        _statusMessage.value = if (initialExisting > 0L) "正在从 ${formatMB(initialExisting)} 处断点续传 AI 模型..." else "正在连接免费开源 AI 模型源..."

        var lastError: String? = null

        for ((idx, urlStr) in downloadUrls.withIndex()) {
            var conn: HttpURLConnection? = null
            try {
                coroutineContext.ensureActive()
                val existing = if (partFile.exists()) partFile.length() else 0L
                val (opened, statusCode) = openFollowingRedirects(urlStr, rangeStart = existing)
                conn = opened
                activeConn = opened
                if (pauseRequested) throw CancellationException("paused by user")

                if (statusCode == 416 && existing > 20L * 1024L * 1024L) {
                    conn.disconnect()
                    if (modelFile.exists()) modelFile.delete()
                    partFile.renameTo(modelFile)
                    _partialDownloadedBytes.value = 0L
                    _downloadProgress.value = 1.0f
                    _isModelReady.value = true
                    _useAiSeparation.value = true
                    _statusMessage.value = "✓ AI 人声分离引擎已就绪（永久离线免费使用）"
                    _isDownloading.value = false
                    return@withContext
                }

                val isResuming = (statusCode == 206 && existing > 0L)
                var totalBytes = expectedTotalBytes
                if (isResuming) {
                    val cr = conn.getHeaderField("Content-Range")
                    val slash = cr?.lastIndexOf('/') ?: -1
                    val parsedTotal = if (slash >= 0) cr!!.substring(slash + 1).trim().toLongOrNull() else null
                    totalBytes = when {
                        parsedTotal != null && parsedTotal > 0L -> parsedTotal
                        conn.contentLengthLong > 0L -> existing + conn.contentLengthLong
                        else -> maxOf(expectedTotalBytes, existing + 1_000_000L)
                    }
                } else {
                    if (conn.contentLengthLong > 0L) totalBytes = conn.contentLengthLong
                }
                expectedTotalBytes = totalBytes.coerceAtLeast(31_800_000L)

                var downloaded = if (isResuming) existing else 0L
                _statusMessage.value = if (idx == 0) {
                    "正在下载 AI 模型 (${formatMB(downloaded)} / ${formatMB(expectedTotalBytes)})..."
                } else {
                    "主源较慢，切换备用源续传 (${formatMB(downloaded)} / ${formatMB(expectedTotalBytes)})..."
                }

                conn.inputStream.use { ins ->
                    FileOutputStream(partFile, isResuming).use { out ->
                        val buf = ByteArray(32768)
                        var lastUiBytes = downloaded
                        while (true) {
                            coroutineContext.ensureActive()
                            val r = ins.read(buf)
                            if (r <= 0) break
                            out.write(buf, 0, r)
                            downloaded += r
                            if (downloaded - lastUiBytes >= 131_072L) {
                                lastUiBytes = downloaded
                                _partialDownloadedBytes.value = downloaded
                                _downloadProgress.value = (downloaded.toFloat() / expectedTotalBytes.toFloat()).coerceIn(0f, 0.99f)
                                _statusMessage.value = "正在下载 AI 模型 (${formatMB(downloaded)} / ${formatMB(expectedTotalBytes)})..."
                            }
                        }
                    }
                }
                conn.disconnect()
                if (activeConn === conn) activeConn = null
                conn = null

                if (partFile.length() > 20L * 1024L * 1024L) {
                    if (modelFile.exists()) modelFile.delete()
                    partFile.renameTo(modelFile)
                    _partialDownloadedBytes.value = 0L
                    _downloadProgress.value = 1.0f
                    _isModelReady.value = true
                    _useAiSeparation.value = true
                    _statusMessage.value = "✓ AI 人声分离引擎已就绪（永久离线免费使用）"
                    _isDownloading.value = false
                    return@withContext
                } else {
                    lastError = "模型文件不完整，请重试"
                }
            } catch (e: CancellationException) {
                if (activeConn === conn) activeConn = null
                runCatching { conn?.disconnect() }
                val saved = if (partFile.exists()) partFile.length() else 0L
                _partialDownloadedBytes.value = saved
                _downloadProgress.value = if (saved > 0L) (saved.toFloat() / expectedTotalBytes.toFloat()).coerceIn(0f, 0.96f) else 0f
                _statusMessage.value = if (saved > 0L) "已暂停（已保留 ${formatMB(saved)}，点「继续下载」接着下）" else "已暂停下载"
                _isDownloading.value = false
                throw e
            } catch (e: Throwable) {
                if (activeConn === conn) activeConn = null
                runCatching { conn?.disconnect() }
                if (pauseRequested) {
                    val saved = if (partFile.exists()) partFile.length() else 0L
                    _partialDownloadedBytes.value = saved
                    _downloadProgress.value = if (saved > 0L) (saved.toFloat() / expectedTotalBytes.toFloat()).coerceIn(0f, 0.96f) else 0f
                    _statusMessage.value = if (saved > 0L) "已暂停（已保留 ${formatMB(saved)}，点「继续下载」接着下）" else "已暂停下载"
                    _isDownloading.value = false
                    throw CancellationException("paused by user")
                }
                lastError = e.message ?: "网络连接失败"
                // 绝不删 partFile，保留已下载进度供断点续传！
            }
        }

        val saved = if (partFile.exists()) partFile.length() else 0L
        _partialDownloadedBytes.value = saved
        _downloadProgress.value = if (saved > 0L) (saved.toFloat() / expectedTotalBytes.toFloat()).coerceIn(0f, 0.96f) else 0f
        _isModelReady.value = checkModelValid()
        _statusMessage.value = if (saved > 0L) {
            "下载中断（已保留 ${formatMB(saved)}，点「继续下载」续传：$lastError）"
        } else {
            "下载失败（$lastError），请检查网络后重试"
        }
        _isDownloading.value = false
    }

    fun deleteModel() {
        pauseRequested = true
        activeJob?.cancel()
        activeConn?.let { c -> Thread { runCatching { c.disconnect() } }.start() }
        activeConn = null
        MdxNetSeparator.releaseCachedSession()
        runCatching { modelFile.delete() }
        runCatching { partFile.delete() }
        _partialDownloadedBytes.value = 0L
        _downloadProgress.value = 0f
        _isModelReady.value = false
        _statusMessage.value = "已清理本地 AI 模型缓存"
    }

    private fun openFollowingRedirects(initialUrl: String, rangeStart: Long): Pair<HttpURLConnection, Int> {
        var current = initialUrl
        repeat(6) {
            val conn = (URL(current).openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                connectTimeout = 15_000
                readTimeout = 30_000
                setRequestProperty("User-Agent", "VocalAssistant/2.4")
                if (rangeStart > 0L) {
                    setRequestProperty("Range", "bytes=$rangeStart-")
                }
            }
            val code = conn.responseCode
            if (code in 300..399) {
                val loc = conn.getHeaderField("Location") ?: error("重定向缺少 Location")
                conn.disconnect()
                current = URL(URL(current), loc).toString()
            } else if (code == 200 || code == 206 || code == 416) {
                return conn to code
            } else {
                conn.disconnect()
                error("HTTP $code")
            }
        }
        error("重定向次数过多")
    }

    companion object {
        fun formatMB(bytes: Long): String {
            val mb = bytes.coerceAtLeast(0L).toDouble() / 1_048_576.0
            return if (mb >= 0.1) String.format("%.1fMB", mb) else "${maxOf(1L, bytes / 1024L)}KB"
        }
    }
}