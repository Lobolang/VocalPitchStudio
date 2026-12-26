package com.vocalpitchstudio.app.audio

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL

/**
 * 免费开源离线 AI 人声分离模型管理器（Kim_Vocal_2 FP16 ONNX，约 31.9MB）：
 * - 下载一次永久缓存到应用私有目录，之后 100% 离线免费运行，零 API 费用
 */
class AIModelManager(context: Context) {
    private val modelsDir = File(context.filesDir, "models").apply { mkdirs() }
    val modelFile: File = File(modelsDir, "Kim_Vocal_2_fp16.onnx")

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

    private val _statusMessage = MutableStateFlow<String?>(null)
    val statusMessage: StateFlow<String?> = _statusMessage.asStateFlow()

    private fun checkModelValid(): Boolean = modelFile.exists() && modelFile.length() > 20L * 1024L * 1024L

    fun toggleUseAi() {
        _useAiSeparation.value = !_useAiSeparation.value
    }

    fun activeModelFileOrNull(): File? =
        if (_useAiSeparation.value && checkModelValid()) modelFile else null

    suspend fun downloadModel() = withContext(Dispatchers.IO) {
        if (_isDownloading.value) return@withContext
        _isDownloading.value = true
        _downloadProgress.value = 0f
        _statusMessage.value = "正在连接免费开源 AI 模型源..."

        val partFile = File(modelsDir, "Kim_Vocal_2_fp16.onnx.part")
        var lastError: String? = null

        for ((idx, urlStr) in downloadUrls.withIndex()) {
            try {
                _statusMessage.value = if (idx == 0) "正在下载 AI 模型 (约 32MB)..." else "主源较慢，自动切换备用源下载..."
                partFile.delete()

                val conn = openFollowingRedirects(urlStr)
                val totalBytes = conn.contentLengthLong.coerceAtLeast(31_800_000L)
                var downloaded = 0L

                conn.inputStream.use { ins ->
                    FileOutputStream(partFile).use { out ->
                        val buf = ByteArray(32768)
                        while (true) {
                            val r = ins.read(buf)
                            if (r <= 0) break
                            out.write(buf, 0, r)
                            downloaded += r
                            _downloadProgress.value = (downloaded.toFloat() / totalBytes.toFloat()).coerceIn(0f, 0.99f)
                        }
                    }
                }
                conn.disconnect()

                if (partFile.length() > 20L * 1024L * 1024L) {
                    if (modelFile.exists()) modelFile.delete()
                    partFile.renameTo(modelFile)
                    _downloadProgress.value = 1.0f
                    _isModelReady.value = true
                    _useAiSeparation.value = true
                    _statusMessage.value = "✓ AI 人声分离引擎已就绪（永久离线免费使用）"
                    _isDownloading.value = false
                    return@withContext
                } else {
                    lastError = "模型文件不完整，请重试"
                }
            } catch (e: Throwable) {
                lastError = e.message ?: "网络连接失败"
            } finally {
                runCatching { partFile.delete() }
            }
        }

        _isModelReady.value = checkModelValid()
        _statusMessage.value = "下载失败（$lastError），请检查网络后重试"
        _isDownloading.value = false
    }

    fun deleteModel() {
        runCatching { modelFile.delete() }
        _isModelReady.value = false
        _statusMessage.value = "已清理本地 AI 模型缓存"
    }

    private fun openFollowingRedirects(initialUrl: String): HttpURLConnection {
        var current = initialUrl
        repeat(6) {
            val conn = (URL(current).openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                connectTimeout = 15_000
                readTimeout = 30_000
                setRequestProperty("User-Agent", "VocalAssistant/1.5")
            }
            val code = conn.responseCode
            if (code in 300..399) {
                val loc = conn.getHeaderField("Location") ?: error("重定向缺少 Location")
                conn.disconnect()
                current = URL(URL(current), loc).toString()
            } else if (code == 200) {
                return conn
            } else {
                conn.disconnect()
                error("HTTP $code")
            }
        }
        error("重定向次数过多")
    }
}