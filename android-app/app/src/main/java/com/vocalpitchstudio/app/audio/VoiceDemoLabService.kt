package com.vocalpitchstudio.app.audio

import android.content.Context
import com.vocalpitchstudio.app.model.PitchFrame
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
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
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.tanh

/**
 * 试验功能服务（双引擎）：用「我的音色」生成原唱唱功满分示范版（含原曲 BGM 混音回放）
 * 1. 100%还原（Seed-VC AI 音色替换 + BGM）：连接你电脑 RTX 显卡免费跑的开源 Seed-VC，100% 保留原唱六维唱功并替换为你的音色。
 * 2. 手机离线百万修音 + BGM（0 依赖纯端侧）：延迟对齐 + 逐帧对照原唱音高曲线平滑自动修音 + 原唱强弱包络贴合 + 立体声混响 + 混入原曲 BGM。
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

    suspend fun pingServer(serverBaseUrl: String): String = withContext(Dispatchers.IO) {
        var base = serverBaseUrl.trim()
        if (base.isEmpty()) return@withContext "请先填写电脑局域网地址（如 http://192.168.0.47:7865）"
        if (!base.startsWith("http://") && !base.startsWith("https://")) base = "http://$base"
        base = base.trimEnd('/')
        try {
            val conn = (URL("$base/health").openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = 5_000
                readTimeout = 5_000
            }
            val code = conn.responseCode
            val body = runCatching { conn.inputStream.bufferedReader().readText() }.getOrDefault("")
            conn.disconnect()
            if (code in 200..299) {
                val obj = runCatching { com.google.gson.JsonParser.parseString(body).asJsonObject }.getOrNull()
                val gpu = obj?.get("gpu")?.takeIf { !it.isJsonNull }?.asString ?: "GPU"
                val ready = obj?.get("seed_vc_ready")?.takeIf { !it.isJsonNull }?.asBoolean ?: true
                if (!ready) return@withContext "⚠ 已连上服务，但 Seed-VC 权重未初始化"
                val loadedEl = obj?.get("models_loaded")?.takeIf { !it.isJsonNull }
                if (loadedEl != null) {
                    val stateStr = if (loadedEl.asBoolean) "显存已就绪" else "正在预加载模型…"
                    "✓ 已连通电脑服务（$gpu · $stateStr）"
                } else {
                    "✓ 已连通电脑服务（$gpu）"
                }
            } else {
                "服务响应异常 (HTTP $code)"
            }
        } catch (e: Exception) {
            "未连上电脑：请确认已运行 start_seedvc_windows.bat 且手机与电脑在同一 Wi-Fi（${e.message ?: "连接超时"}）"
        }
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
            throw IllegalArgumentException("请先填入电脑 Seed-VC 地址（如 http://192.168.1.8:7865），或点右侧「离线修音+BGM」")
        }
        if (!base.startsWith("http://") && !base.startsWith("https://")) {
            base = "http://$base"
        }
        base = base.trimEnd('/')

        onStatus("上传音色样本与原唱干声至电脑 Seed-VC…")
        fun uploadMultipart(urlStr: String, readTimeoutMs: Int): Pair<Int, HttpURLConnection> {
            val boundary = "Boundary-${UUID.randomUUID()}"
            val conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = 15_000
                readTimeout = readTimeoutMs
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
                writeTextPart("diffusion_steps", "20")
                out.writeBytes("--$boundary--\r\n")
                out.flush()
            }
            return Pair(conn.responseCode, conn)
        }

        val vocalOut = File(cacheDir, "vps_lab_svc_vocal_${UUID.randomUUID()}.wav")
        val (submitCode, submitConn) = uploadMultipart("$base/convert_async", 120_000)
        if (submitCode in 200..299) {
            val submitBody = runCatching { submitConn.inputStream.bufferedReader().readText() }.getOrDefault("")
            submitConn.disconnect()
            val jobId = runCatching {
                com.google.gson.JsonParser.parseString(submitBody).asJsonObject.get("job_id")?.asString
            }.getOrNull() ?: throw RuntimeException("服务端未返回有效 job_id")

            onStatus("已提交 RTX GPU，正在实时跟踪进度…")
            var pollErrors = 0
            val deadlineMs = System.currentTimeMillis() + 600_000L
            while (true) {
                if (System.currentTimeMillis() > deadlineMs) {
                    throw RuntimeException("GPU 转换超过 10 分钟仍未结束，请查看电脑终端日志")
                }
                delay(1_200L)
                val pollRes = runCatching {
                    val pConn = (URL("$base/jobs/$jobId").openConnection() as HttpURLConnection).apply {
                        requestMethod = "GET"
                        connectTimeout = 8_000
                        readTimeout = 10_000
                    }
                    val pCode = pConn.responseCode
                    val pText = if (pCode in 200..299) pConn.inputStream.bufferedReader().readText() else ""
                    pConn.disconnect()
                    Pair(pCode, pText)
                }.getOrNull()

                if (pollRes == null || pollRes.first !in 200..299) {
                    pollErrors += 1
                    if (pollErrors >= 6) throw RuntimeException("查询电脑进度失败，请确认 Seed-VC 服务仍在运行")
                    continue
                }
                pollErrors = 0
                val obj = runCatching { com.google.gson.JsonParser.parseString(pollRes.second).asJsonObject }.getOrNull()
                val st = obj?.get("status")?.takeIf { !it.isJsonNull }?.asString ?: "running"
                val msg = obj?.get("message")?.takeIf { !it.isJsonNull }?.asString ?: "RTX GPU 正在处理中…"
                onStatus(msg)
                if (st == "done") break
                if (st == "error") {
                    val errDetail = obj?.get("error")?.takeIf { !it.isJsonNull }?.asString ?: msg
                    throw RuntimeException("Seed-VC 转换失败：$errDetail")
                }
            }

            onStatus("GPU 已算完，正在拉取成品人声 WAV…")
            val rConn = (URL("$base/jobs/$jobId/result").openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = 15_000
                readTimeout = 120_000
            }
            val rCode = rConn.responseCode
            if (rCode !in 200..299) {
                rConn.disconnect()
                throw RuntimeException("下载成品 WAV 失败 (HTTP $rCode)")
            }
            rConn.inputStream.use { input ->
                FileOutputStream(vocalOut).use { output -> input.copyTo(output) }
            }
            rConn.disconnect()
        } else if (submitCode == 404) {
            submitConn.disconnect()
            onStatus("RTX GPU 正在用你的音色重唱原曲（约 25–60 秒）…")
            val (code, conn) = uploadMultipart("$base/convert", 600_000)
            if (code !in 200..299) {
                val err = runCatching { conn.errorStream?.bufferedReader()?.readText()?.take(220) }.getOrNull() ?: "HTTP $code"
                conn.disconnect()
                throw RuntimeException("Seed-VC 转换失败：$err")
            }
            conn.inputStream.use { input ->
                FileOutputStream(vocalOut).use { output -> input.copyTo(output) }
            }
            conn.disconnect()
        } else {
            val err = runCatching { submitConn.errorStream?.bufferedReader()?.readText()?.take(220) }.getOrNull() ?: "HTTP $submitCode"
            submitConn.disconnect()
            throw RuntimeException("Seed-VC 提交失败：$err")
        }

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
        GeneratedDemo(vocalOut, mixOut, "100%还原(AI音色)")
    }

    suspend fun generateOfflineAutoTuneMix(
        cacheDir: File,
        userVoiceFile: File,
        accompanimentFile: File,
        userFrames: List<PitchFrame>,
        referenceFrames: List<PitchFrame>,
        latencyMs: Double,
        octaveShiftSemitones: Int
    ): GeneratedDemo = withContext(Dispatchers.IO) {
        val raw = readWavStereo44k(userVoiceFile)
        val n = raw.first.size
        if (n < 1000) throw IllegalStateException("未检测到有效录音内容，请唱完几句后再点击离线修音")
        val mono = FloatArray(n) { i -> 0.5f * (raw.first[i] + raw.second[i]) }

        val (tunedL, tunedR) = processOfflineAutoTuneVocal(
            mono = mono,
            sampleRate = 44_100.0,
            userFrames = userFrames,
            referenceFrames = referenceFrames,
            latencySec = latencyMs / 1000.0,
            octaveShiftSemitones = octaveShiftSemitones
        )

        val vocalOut = File(cacheDir, "vps_lab_tuned_vocal_${UUID.randomUUID()}.wav")
        writeStereoWav44k(tunedL, tunedR, vocalOut)

        val bgm = readWavStereo44k(accompanimentFile)
        val limit = min(bgm.first.size, n + 44_100 * 2)
        val totalFrames = max(tunedL.size, limit)
        val offsetFrames = ((-latencyMs / 1000.0) * 44_100.0).roundToInt()
        val outL = FloatArray(totalFrames)
        val outR = FloatArray(totalFrames)
        for (i in 0 until totalFrames) {
            var l = if (i < limit) bgm.first[i] * 0.76f else 0f
            var r = if (i < limit) bgm.second[i] * 0.76f else 0f
            val vi = i - offsetFrames
            if (vi in tunedL.indices) {
                l += tunedL[vi] * 1.15f
                r += tunedR[vi] * 1.15f
            }
            outL[i] = l
            outR[i] = r
        }

        val mixOut = File(cacheDir, "vps_lab_tuned_mix_${UUID.randomUUID()}.wav")
        writeStereoWav44k(outL, outR, mixOut)
        GeneratedDemo(vocalOut, mixOut, "离线修音版")
    }

    /** 核心纯 DSP 百万修音处理（双抽头 Hann 窗平滑变调 + 原唱响度包络贴合 + 柔和压缩 + 录音棚立体声混响） */
    fun processOfflineAutoTuneVocal(
        mono: FloatArray,
        sampleRate: Double,
        userFrames: List<PitchFrame>,
        referenceFrames: List<PitchFrame>,
        latencySec: Double,
        octaveShiftSemitones: Int
    ): Pair<FloatArray, FloatArray> {
        val n = mono.size
        if (n == 0) return Pair(FloatArray(0), FloatArray(0))

        val refMedDb = median(referenceFrames.filter { it.isVoiced && it.midi > 0 }.map { it.rmsDb })
        val usrMedDb = median(userFrames.filter { it.isVoiced && it.midi > 0 }.map { it.rmsDb })

        val winLen = 1024
        val delayBufSize = 4096
        val delayMask = delayBufSize - 1
        val delayBuf = FloatArray(delayBufSize)
        var writeIdx = 0
        var phase = 0.0
        var smoothRatio = 1.0
        var smoothGain = 1.0

        val tuned = FloatArray(n)
        val ctrlHop = 256
        var targetRatio = 1.0
        var targetGain = 1.0

        for (i in 0 until n) {
            if (i % ctrlHop == 0) {
                val usrTime = i.toDouble() / sampleRate
                val refTime = usrTime - latencySec
                val uFr = nearestVoicedFrame(userFrames, usrTime)
                val rFr = nearestVoicedFrame(referenceFrames, refTime)
                if (uFr != null && rFr != null) {
                    val targetMidi = rFr.midi + octaveShiftSemitones.toDouble()
                    val rawDelta = targetMidi - uFr.midi
                    targetRatio = if (abs(rawDelta) <= 4.5) 2.0.pow((rawDelta * 0.82) / 12.0) else 1.0
                    val dbDiff = ((rFr.rmsDb - refMedDb) - (uFr.rmsDb - usrMedDb)) * 0.45
                    targetGain = 10.0.pow(dbDiff.coerceIn(-4.5, 4.5) / 20.0)
                } else {
                    targetRatio = 1.0
                    targetGain = 1.0
                }
            }

            smoothRatio += (targetRatio - smoothRatio) * 0.0045
            smoothGain += (targetGain - smoothGain) * 0.0012

            val x = mono[i]
            delayBuf[writeIdx] = x

            val rate = 1.0 - smoothRatio
            phase += rate / winLen.toDouble()
            if (phase >= 1.0) phase -= floor(phase)
            else if (phase < 0.0) phase += ceil(-phase)

            val ph1 = phase
            val ph2 = if (ph1 >= 0.5) ph1 - 0.5 else ph1 + 0.5
            val d1 = ph1 * winLen.toDouble()
            val d2 = ph2 * winLen.toDouble()
            val w1 = (0.5 - 0.5 * cos(2.0 * PI * ph1)).toFloat()
            val w2 = (0.5 - 0.5 * cos(2.0 * PI * ph2)).toFloat()

            val s1 = readDelayLinear(delayBuf, writeIdx, d1, delayMask)
            val s2 = readDelayLinear(delayBuf, writeIdx, d2, delayMask)

            val wetAmt = min(1.0, abs(smoothRatio - 1.0) / 0.012).toFloat()
            val pitched = s1 * w1 + s2 * w2
            val blended = x * (1f - wetAmt) + pitched * wetAmt
            val gained = blended * smoothGain.toFloat()
            tuned[i] = (tanh((gained * 1.15f).toDouble()) / 1.15).toFloat()

            writeIdx = (writeIdx + 1) and delayMask
        }

        // 轻量立体声录音棚混响 (wet=14%)
        val combDelaysL = intArrayOf(1116, 1188, 1277, 1356)
        val combDelaysR = intArrayOf(1139, 1211, 1300, 1379)
        val combFb = 0.72f
        val combsL = Array(4) { FloatArray(combDelaysL[it]) }
        val combsR = Array(4) { FloatArray(combDelaysR[it]) }
        val idxL = IntArray(4)
        val idxR = IntArray(4)
        val dampL = FloatArray(4)
        val dampR = FloatArray(4)

        val outL = FloatArray(n)
        val outR = FloatArray(n)
        var hpPrevX = 0f
        var hpPrevY = 0f

        for (i in 0 until n) {
            val dry = tuned[i]
            val hp = 0.965f * (hpPrevY + dry - hpPrevX)
            hpPrevX = dry
            hpPrevY = hp
            val bright = dry + 0.14f * hp

            var revL = 0f
            var revR = 0f
            for (c in 0 until 4) {
                val yL = combsL[c][idxL[c]]
                dampL[c] = yL * 0.78f + dampL[c] * 0.22f
                combsL[c][idxL[c]] = bright + dampL[c] * combFb
                idxL[c] = (idxL[c] + 1) % combDelaysL[c]
                revL += yL

                val yR = combsR[c][idxR[c]]
                dampR[c] = yR * 0.78f + dampR[c] * 0.22f
                combsR[c][idxR[c]] = bright + dampR[c] * combFb
                idxR[c] = (idxR[c] + 1) % combDelaysR[c]
                revR += yR
            }
            outL[i] = bright * 0.88f + (revL * 0.25f) * 0.14f
            outR[i] = bright * 0.88f + (revR * 0.25f) * 0.14f
        }

        return Pair(outL, outR)
    }

    private fun readDelayLinear(buf: FloatArray, writeIdx: Int, delay: Double, mask: Int): Float {
        val dInt = floor(delay).toInt()
        val frac = (delay - dInt).toFloat()
        val i0 = (writeIdx - dInt) and mask
        val i1 = (i0 - 1) and mask
        return buf[i0] * (1f - frac) + buf[i1] * frac
    }

    private fun nearestVoicedFrame(frames: List<PitchFrame>, time: Double): PitchFrame? {
        if (frames.isEmpty()) return null
        var lo = 0
        var hi = frames.lastIndex
        while (lo < hi) {
            val mid = (lo + hi) ushr 1
            if (frames[mid].time < time) lo = mid + 1 else hi = mid
        }
        var best: PitchFrame? = null
        var bestDist = 0.08
        for (idx in max(0, lo - 1)..min(frames.lastIndex, lo + 1)) {
            val fr = frames[idx]
            val d = abs(fr.time - time)
            if (fr.isVoiced && fr.midi > 0.0 && d < bestDist) {
                bestDist = d
                best = fr
            }
        }
        return best
    }

    private fun median(values: List<Double>): Double {
        if (values.isEmpty()) return -24.0
        val s = values.sorted()
        return s[s.size / 2]
    }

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
        }
        writeStereoWav44k(outL, outR, outputWav)
    }

    private fun writeStereoWav44k(outL: FloatArray, outR: FloatArray, outputWav: File) {
        val totalFrames = min(outL.size, outR.size)
        var peak = 0.001f
        for (i in 0 until totalFrames) {
            val a = max(abs(outL[i]), abs(outR[i]))
            if (a > peak) peak = a
        }
        val scale = if (peak > 0.92f) 0.92f / peak else 1.0f
        val dataBytes = totalFrames * 4
        FileOutputStream(outputWav).use { fos ->
            fos.write(SongSeparationService.buildWavHeader(dataBytes, 44_100, channels = 2))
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
