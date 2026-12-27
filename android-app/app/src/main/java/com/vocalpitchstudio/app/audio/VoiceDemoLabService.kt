package com.vocalpitchstudio.app.audio

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.DataOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 试验功能服务：用「我的音色」生成原唱唱功满分示范版（含原曲 BGM 混音回放）
 * - 主引擎：连接本机/局域网/云端开源 Seed-VC 服务（POST /convert），100% 保留原唱六维唱功并替换为你的音色，再本地混入纯 BGM。
 * - 离线快捷备选：无服务器时可在本地将本次录音延迟对齐并混入原曲纯 BGM 试听。
 */
object VoiceDemoLabService {
    private const val PREF_NAME = "vps_lab_prefs"
    private const val KEY_SERVER_URL = "seedvc_server_url_v1"

    data class GeneratedDemo(
        val vocalOnlyFile: File,
        val fullMixFile: File,
        val engineLabel: String
    )

    fun loadServerUrl(context: Context): String =
        context.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
            .getString(KEY_SERVER_URL, "")
            .orEmpty()

    fun saveServerUrl(context: Context, url: String) {
        context.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_SERVER_URL, url.trim())
            .apply()
    }

    suspend fun generateWithSeedVC(
        cacheDir: File,
        serverBaseUrl: String,
        userVoiceFile: File,
        originalVocalsFile: File,
        accompanimentFile: File,
        onStatus: (String) -> Unit
    ): GeneratedDemo = withContext(Dispatchers.IO) {
        var base = serverBaseUrl.trim()
        if (base.isEmpty()) {
            throw IllegalArgumentException("请先设置 Seed-VC 服务地址（例如 http://192.168.1.8:7865）")
        }
        if (!base.startsWith("http://") && !base.startsWith("https://")) {
            base = "http://$base"
        }
        base = base.trimEnd('/')

        onStatus("上传音色样本与原唱干声至 Seed-VC…")
        val boundary = "Boundary-${UUID.randomUUID()}"
        val conn = (URL("$base/convert").openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            connectTimeout = 15_000
            readTimeout = 300_000
            doOutput = true
            setRequestProperty("Content-Type", "multipart/form-data; boundary=$boundary")
        }

        DataOutputStream(conn.outputStream).use { out ->
            fun writeFilePart(fieldName: String, file: File, mime: String) {
                out.writeBytes("--$boundary\r\n")
                out.writeBytes("Content-Disposition: form-data; name=\"$fieldName\"; filename=\"${file.name}\"\r\n")
                out.writeBytes("Content-Type: $mime\r\n\r\n")
                FileInputStream(file).use { it.copyTo(out) }
                out.writeBytes("\r\n")
            }
            fun writeTextPart(name: String, value: String) {
                out.writeBytes("--$boundary\r\n")
                out.writeBytes("Content-Disposition: form-data; name=\"$name\"\r\n\r\n")
                out.writeBytes("$value\r\n")
            }

            writeFilePart("ref_audio", userVoiceFile, "audio/wav")
            writeFilePart("source_audio", originalVocalsFile, "audio/wav")
            writeTextPart("f0_condition", "true")
            writeTextPart("auto_f0_adjust", "false")
            writeTextPart("diffusion_steps", "25")
            out.writeBytes("--$boundary--\r\n")
            out.flush()
        }

        onStatus("RTX GPU 正在用你的音色重唱原曲（约 15–45 秒）…")
        val code = conn.responseCode
        if (code !in 200..299) {
            val err = runCatching { conn.errorStream?.bufferedReader()?.readText()?.take(220) }.getOrNull() ?: "HTTP $code"
            conn.disconnect()
            throw RuntimeException("Seed-VC 转换失败：$err")
        }

        val vocalOut = File(cacheDir, "vps_lab_svc_vocal_${UUID.randomUUID()}.wav")
        conn.inputStream.use { input ->
            FileOutputStream(vocalOut).use { output -> input.copyTo(output) }
        }
        conn.disconnect()
        if (vocalOut.length() <= 1024) {
            throw RuntimeException("服务端未返回有效 WAV 音频")
        }

        onStatus("正在将你的 AI 满分人声与原曲 BGM 混音…")
        val mixOut = File(cacheDir, "vps_lab_svc_mix_${UUID.randomUUID()}.wav")
        mixWavFiles(
            vocalWav = vocalOut,
            bgmWav = accompanimentFile,
            vocalOffsetSec = 0.0,
            vocalGain = 1.05f,
            bgmGain = 0.78f,
            outputWav = mixOut
        )
        GeneratedDemo(vocalOut, mixOut, "Seed-VC AI 音色满分版")
    }

    suspend fun generateOfflineBgmMix(
        cacheDir: File,
        userVoiceFile: File,
        accompanimentFile: File,
        latencyMs: Double
    ): GeneratedDemo = withContext(Dispatchers.IO) {
        val mixOut = File(cacheDir, "vps_lab_offline_mix_${UUID.randomUUID()}.wav")
        mixWavFiles(
            vocalWav = userVoiceFile,
            bgmWav = accompanimentFile,
            vocalOffsetSec = -latencyMs / 1000.0,
            vocalGain = 1.15f,
            bgmGain = 0.72f,
            outputWav = mixOut
        )
        GeneratedDemo(userVoiceFile, mixOut, "离线延迟对齐+BGM混音")
    }

    /** 混音两份标准 16-bit PCM WAV（自动兼容单声道/立体声与常见采样率，纯本地零依赖） */
    fun mixWavFiles(
        vocalWav: File,
        bgmWav: File,
        vocalOffsetSec: Double,
        vocalGain: Float,
        bgmGain: Float,
        outputWav: File
    ) {
        val bgm = readWavStereo44k(bgmWav)
        val voc = readWavStereo44k(vocalWav)
        val sampleRate = 44_100
        val totalFrames = max(bgm.first.size, voc.first.size)
        val offsetFrames = (vocalOffsetSec * sampleRate).roundToInt()

        val outL = FloatArray(totalFrames)
        val outR = FloatArray(totalFrames)
        var peak = 0.001f

        for (i in 0 until totalFrames) {
            var l = if (i < bgm.first.size) bgm.first[i] * bgmGain else 0f
            var r = if (i < bgm.second.size) bgm.second[i] * bgmGain else 0f
            val vi = i - offsetFrames
            if (vi in voc.first.indices) {
                l += voc.first[vi] * vocalGain
                r += voc.second[vi] * vocalGain
            }
            outL[i] = l
            outR[i] = r
            val a = max(abs(l), abs(r))
            if (a > peak) peak = a
        }

        val scale = if (peak > 0.92f) 0.92f / peak else 1.0f
        val dataBytes = totalFrames * 4
        FileOutputStream(outputWav).use { fos ->
            fos.write(SongSeparationService.buildWavHeader(dataBytes, sampleRate, channels = 2))
            val chunkFrames = 8192
            val bb = ByteBuffer.allocate(chunkFrames * 4).order(ByteOrder.LITTLE_ENDIAN)
            var idx = 0
            while (idx < totalFrames) {
                val n = minOf(chunkFrames, totalFrames - idx)
                bb.clear()
                for (k in 0 until n) {
                    val sL = (outL[idx + k] * scale * 32767f).roundToInt().coerceIn(-32768, 32767).toShort()
                    val sR = (outR[idx + k] * scale * 32767f).roundToInt().coerceIn(-32768, 32767).toShort()
                    bb.putShort(sL)
                    bb.putShort(sR)
                }
                fos.write(bb.array(), 0, n * 4)
                idx += n
            }
        }
    }

    private fun readWavStereo44k(file: File): Pair<FloatArray, FloatArray> {
        val bytes = file.readBytes()
        if (bytes.size <= 44) return Pair(FloatArray(0), FloatArray(0))
        val bb = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)

        // 解析 RIFF/fmt/data chunk（容错任意扩展头）
        var pos = 12
        var channels = 1
        var srcRate = 44_100
        var bitsPerSample = 16
        var dataOffset = 44
        var dataSize = bytes.size - 44

        while (pos + 8 <= bytes.size) {
            val tag = String(bytes, pos, 4)
            val chunkSize = bb.getInt(pos + 4).coerceAtLeast(0)
            val payload = pos + 8
            if (tag == "fmt " && payload + 16 <= bytes.size) {
                channels = bb.getShort(payload + 2).toInt().coerceIn(1, 2)
                srcRate = bb.getInt(payload + 4).coerceAtLeast(8000)
                bitsPerSample = bb.getShort(payload + 14).toInt().coerceAtLeast(16)
            } else if (tag == "data") {
                dataOffset = payload
                dataSize = minOf(chunkSize, bytes.size - payload)
                break
            }
            pos = payload + chunkSize + (chunkSize and 1)
        }

        val bytesPerSample = (bitsPerSample / 8).coerceAtLeast(2)
        val frameBytes = bytesPerSample * channels
        val srcFrames = max(0, dataSize / frameBytes)
        val rawL = FloatArray(srcFrames)
        val rawR = FloatArray(srcFrames)

        for (i in 0 until srcFrames) {
            val off = dataOffset + i * frameBytes
            val l = if (bitsPerSample == 16) bb.getShort(off) / 32768f else bb.getFloat(off)
            val r = if (channels >= 2) {
                if (bitsPerSample == 16) bb.getShort(off + bytesPerSample) / 32768f else bb.getFloat(off + bytesPerSample)
            } else l
            rawL[i] = l
            rawR[i] = r
        }

        if (srcRate == 44_100 || srcFrames == 0) return Pair(rawL, rawR)
        val dstFrames = (srcFrames.toDouble() * 44_100.0 / srcRate.toDouble()).roundToInt().coerceAtLeast(1)
        val outL = FloatArray(dstFrames)
        val outR = FloatArray(dstFrames)
        val ratio = srcRate.toDouble() / 44_100.0
        for (i in 0 until dstFrames) {
            val sp = i * ratio
            val i0 = sp.toInt().coerceIn(0, srcFrames - 1)
            val i1 = minOf(srcFrames - 1, i0 + 1)
            val frac = (sp - i0).toFloat()
            outL[i] = rawL[i0] * (1f - frac) + rawL[i1] * frac
            outR[i] = rawR[i0] * (1f - frac) + rawR[i1] * frac
        }
        return Pair(outL, outR)
    }
}
