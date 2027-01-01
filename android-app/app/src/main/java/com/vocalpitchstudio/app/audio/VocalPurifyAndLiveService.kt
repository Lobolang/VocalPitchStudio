package com.vocalpitchstudio.app.audio

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.SeparationProgress
import com.vocalpitchstudio.app.model.VocalReport
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import kotlin.coroutines.coroutineContext

// MARK: - 1. 外放录歌「AI 提纯干声 + 高精复盘」结果模型与服务

data class PurifiedReviewResult(
    val reportId: String,
    val refinedReport: VocalReport,
    val bleedReductionDb: Double,
    val separationEngine: String,
    val pitchEngine: String,
    val createdAtMs: Long = System.currentTimeMillis()
)

object VocalPurifyService {
    private val gson = Gson()

    private fun reportsDir(context: Context): File =
        File(context.filesDir, "reports").apply { mkdirs() }

    fun purifiedAudioFile(context: Context, reportId: String): File =
        File(reportsDir(context), "${reportId}_purified.wav")

    fun purifiedResultFile(context: Context, reportId: String): File =
        File(reportsDir(context), "${reportId}_purified_report.json")

    fun existingPurifiedAudioFile(context: Context, reportId: String): File? =
        purifiedAudioFile(context, reportId).takeIf { it.exists() && it.length() > 44L }

    fun loadCachedResult(context: Context, reportId: String): PurifiedReviewResult? {
        val f = purifiedResultFile(context, reportId)
        if (!f.exists()) return null
        return runCatching { gson.fromJson(f.readText(), PurifiedReviewResult::class.java) }.getOrNull()
    }

    fun deleteArtifacts(context: Context, reportId: String) {
        runCatching { purifiedAudioFile(context, reportId).delete() }
        runCatching { purifiedResultFile(context, reportId).delete() }
    }

    suspend fun purifyAndReevaluate(
        context: Context,
        originalReport: VocalReport,
        reference: ReferenceAnalysis,
        rawUserWav: File,
        aiModelFile: File?,
        settings: AIExtensionSnapshot,
        onProgress: (SeparationProgress) -> Unit
    ): PurifiedReviewResult = withContext(Dispatchers.IO) {
        val outVocalWav = purifiedAudioFile(context, originalReport.id)
        val tmpBleedWav = File(context.cacheDir, "bleed_${originalReport.id}.wav")
        try {
            val stem = SongSeparationService.separateAudioForExtension(
                sourceFile = rawUserWav,
                vocalsOutWav = outVocalWav,
                accOutWav = tmpBleedWav,
                originalOutWav = null,
                aiModelFile = aiModelFile
            ) { p ->
                onProgress(SeparationProgress(p.stage, p.fraction * 0.74f))
            }

            onProgress(SeparationProgress("正在提取提纯干声高精度音高曲线...", 0.76f))
            val hop = kotlin.math.max(1, (stem.sampleRate * 0.01).toInt())
            val gateDb = kotlin.math.max(-58.0, stem.adaptiveRmsDb - 4.0)

            val neuralFrames = if (settings.enableNeuralF0 && settings.useNeuralF0ForReview) {
                SwiftF0OnnxEngine.extractTrackFromWav(
                    wavFile = outVocalWav,
                    hopSamples = hop,
                    minFrequency = 72.0,
                    maxFrequency = 1200.0,
                    rmsDbThreshold = gateDb,
                    confidenceThreshold = 0.48
                ) { frac ->
                    onProgress(SeparationProgress("SwiftF0 神经音高提取 (${(frac * 100).toInt()}%)...", 0.76f + frac * 0.14f))
                }
            } else null

            val frames = neuralFrames ?: SongSeparationService.extractSimpleTrackFromWav(
                wavFile = outVocalWav,
                sampleRate = stem.sampleRate,
                hopSamples = hop,
                rmsDbThreshold = gateDb
            )
            val pitchEngineLabel = if (neuralFrames != null) "SwiftF0 神经 F0" else "SWIPE+MPM"

            onProgress(SeparationProgress("正在重算高精六维唱功报告...", 0.92f))
            val audioOffset = originalReport.userAudioOffsetSec ?: 0.0
            val alignedFrames = if (kotlin.math.abs(audioOffset) > 0.01) {
                frames.map { it.copy(time = it.time + audioOffset) }
            } else frames

            val refined = VocalScoringEngine.evaluatePerformance(
                reference = reference,
                userFrames = alignedFrames,
                config = ScoringConfig(allowOctaveShift = true, keyTransposeSemitones = 0.0)
            ).copy(
                segmentStartTime = originalReport.segmentStartTime,
                segmentEndTime = originalReport.segmentEndTime,
                userAudioOffsetSec = originalReport.userAudioOffsetSec,
                recordedPlaybackRate = originalReport.recordedPlaybackRate
            )
            val result = PurifiedReviewResult(
                reportId = originalReport.id,
                refinedReport = refined,
                bleedReductionDb = stem.bleedReductionDb,
                separationEngine = if (stem.usedAi) "Kim_Vocal_2 ONNX" else "DSP 提纯",
                pitchEngine = pitchEngineLabel
            )
            purifiedResultFile(context, originalReport.id).writeText(gson.toJson(result))
            onProgress(SeparationProgress("✓ AI 提纯重算完成", 1.0f))
            result
        } finally {
            runCatching { tmpBleedWav.delete() }
        }
    }
}

// MARK: - 2. 任意录音 / Live 视频「AI 拆音高 + 扒唱分析」存储与管理

data class LiveVocalProfile(
    val lowestNote: String,
    val highestNote: String,
    val spanSemitones: Double,
    val falsettoRatioPercent: Int,
    val vibratoCount: Int,
    val glissandoCount: Int,
    val dynamicRangeDb: Double,
    val separationEngine: String,
    val pitchEngine: String
)

data class LiveAnalysisItem(
    val id: String,
    val title: String,
    val sourceType: String, // "video" | "audio"
    val duration: Double,
    val createdAtMs: Long,
    val profile: LiveVocalProfile
)

class LiveAnalysisRepository(private val context: Context) {
    private val gson = Gson()
    private val rootDir = File(context.filesDir, "live_analyses").apply { mkdirs() }
    private val indexFile = File(rootDir, "index.json")

    private val _items = MutableStateFlow<List<LiveAnalysisItem>>(emptyList())
    val items: StateFlow<List<LiveAnalysisItem>> = _items.asStateFlow()

    private val _isAnalyzing = MutableStateFlow(false)
    val isAnalyzing: StateFlow<Boolean> = _isAnalyzing.asStateFlow()

    private val _analyzingTitle = MutableStateFlow<String?>(null)
    val analyzingTitle: StateFlow<String?> = _analyzingTitle.asStateFlow()

    private val _progress = MutableStateFlow(SeparationProgress("", 0f))
    val progress: StateFlow<SeparationProgress> = _progress.asStateFlow()

    private val _errorMessage = MutableStateFlow<String?>(null)
    val errorMessage: StateFlow<String?> = _errorMessage.asStateFlow()

    @Volatile
    private var currentJob: Job? = null

    init {
        reload()
    }

    fun itemDir(id: String): File = File(rootDir, id).apply { mkdirs() }
    fun originalFile(id: String): File = File(itemDir(id), "original.wav")
    fun vocalsFile(id: String): File = File(itemDir(id), "vocals.wav")
    fun accompanimentFile(id: String): File = File(itemDir(id), "accompaniment.wav")
    fun analysisFile(id: String): File = File(itemDir(id), "analysis.json")

    fun reload() {
        if (!indexFile.exists()) {
            _items.value = emptyList()
            return
        }
        val listType = object : TypeToken<List<LiveAnalysisItem>>() {}.type
        _items.value = runCatching { gson.fromJson<List<LiveAnalysisItem>>(indexFile.readText(), listType) }.getOrNull().orEmpty()
    }

    private fun persistIndex() {
        runCatching { indexFile.writeText(gson.toJson(_items.value)) }
    }

    fun loadAnalysis(id: String): ReferenceAnalysis? {
        val f = analysisFile(id)
        if (!f.exists()) return null
        return runCatching { gson.fromJson(f.readText(), ReferenceAnalysis::class.java) }.getOrNull()
    }

    fun deleteItem(item: LiveAnalysisItem) {
        runCatching { itemDir(item.id).deleteRecursively() }
        _items.value = _items.value.filterNot { it.id == item.id }
        persistIndex()
    }

    fun cancelCurrentAnalysis() {
        currentJob?.cancel()
        currentJob = null
        _isAnalyzing.value = false
        _analyzingTitle.value = null
        _progress.value = SeparationProgress("", 0f)
        _errorMessage.value = "已取消解析"
    }

    suspend fun analyzeMediaUri(uri: Uri, aiModelFile: File?): LiveAnalysisItem? = withContext(Dispatchers.IO) {
        if (_isAnalyzing.value) return@withContext null
        currentJob = coroutineContext[Job]
        _isAnalyzing.value = true
        _errorMessage.value = null
        _progress.value = SeparationProgress("正在准备读取所选媒体文件...", 0.02f)

        val mime = context.contentResolver.getType(uri).orEmpty()
        val (displayName, fileSizeBytes) = resolveDisplayNameAndSize(uri)
        val isVideo = mime.startsWith("video/") || displayName.lowercase().let {
            it.endsWith(".mp4") || it.endsWith(".mov") || it.endsWith(".mkv") || it.endsWith(".3gp")
        }
        val title = displayName.substringBeforeLast('.').ifBlank { if (isVideo) "Live现场视频" else "音频扒唱" }
        _analyzingTitle.value = title
        _progress.value = SeparationProgress(if (isVideo) "正在打开视频音轨..." else "正在读取音频文件...", 0.04f)

        val id = UUID.randomUUID().toString()
        val dir = itemDir(id)
        val ext = displayName.substringAfterLast('.', if (isVideo) "mp4" else "m4a")
        val staging = File(context.cacheDir, "live_in_$id.$ext")

        val activeJob = coroutineContext[Job]
        val isCancelCheck: () -> Boolean = { activeJob?.isActive == false }
        try {
            val settings = AIExtensionSettings.current
            var pairResult: Pair<ReferenceAnalysis, LiveVocalProfile>? = null

            // 大视频优先零拷贝 ParcelFileDescriptor 直接抽音，避免把几百 MB 视频先完整复制到 cacheDir
            if (isVideo) {
                val pfd = runCatching { context.contentResolver.openFileDescriptor(uri, "r") }.getOrNull()
                if (pfd != null) {
                    pairResult = try {
                        pfd.use { descriptor ->
                            SongSeparationService.analyzeLiveMediaForExtension(
                                sourceFile = null,
                                sourceFd = descriptor.fileDescriptor,
                                itemId = id,
                                title = title,
                                originalOutWav = originalFile(id),
                                vocalsOutWav = vocalsFile(id),
                                accOutWav = accompanimentFile(id),
                                aiModelFile = aiModelFile,
                                useNeuralF0 = settings.enableNeuralF0,
                                isCancelled = isCancelCheck
                            ) { p ->
                                _progress.value = SeparationProgress(p.stage, 0.04f + p.fraction * 0.94f)
                            }
                        }
                    } catch (ce: CancellationException) {
                        throw ce
                    } catch (_: Throwable) {
                        if (isCancelCheck()) throw CancellationException("Live analysis cancelled")
                        null
                    }
                }
            }

            // 音频或无法直读的云端视频：带实时字节进度的分块流拷贝（大文件也能清晰看到 MB/百分比进度）
            if (pairResult == null) {
                coroutineContext.ensureActive()
                copyUriWithProgress(uri, staging, fileSizeBytes) { copiedBytes, totalBytes ->
                    val frac = if (totalBytes > 0L) (copiedBytes.toFloat() / totalBytes.toFloat()).coerceIn(0f, 1f) else 0.5f
                    val mbDone = copiedBytes / (1024.0 * 1024.0)
                    val label = if (totalBytes > 0L) {
                        val mbTotal = totalBytes / (1024.0 * 1024.0)
                        String.format("正在读取媒体文件 (%.1f / %.1f MB)...", mbDone, mbTotal)
                    } else {
                        String.format("正在读取媒体文件 (%.1f MB)...", mbDone)
                    }
                    _progress.value = SeparationProgress(label, 0.04f + frac * 0.14f)
                }
                coroutineContext.ensureActive()
                pairResult = SongSeparationService.analyzeLiveMediaForExtension(
                    sourceFile = staging,
                    sourceFd = null,
                    itemId = id,
                    title = title,
                    originalOutWav = originalFile(id),
                    vocalsOutWav = vocalsFile(id),
                    accOutWav = accompanimentFile(id),
                    aiModelFile = aiModelFile,
                    useNeuralF0 = settings.enableNeuralF0,
                    isCancelled = isCancelCheck
                ) { p ->
                    _progress.value = SeparationProgress(p.stage, 0.18f + p.fraction * 0.80f)
                }
            }

            coroutineContext.ensureActive()
            val (analysis, profile) = pairResult
            analysisFile(id).writeText(gson.toJson(analysis))
            val item = LiveAnalysisItem(
                id = id,
                title = title,
                sourceType = if (isVideo) "video" else "audio",
                duration = analysis.duration,
                createdAtMs = System.currentTimeMillis(),
                profile = profile
            )
            _items.value = listOf(item) + _items.value
            persistIndex()
            _progress.value = SeparationProgress("✓ 扒唱分析完成", 1.0f)
            item
        } catch (ce: CancellationException) {
            runCatching { dir.deleteRecursively() }
            throw ce
        } catch (t: Throwable) {
            runCatching { dir.deleteRecursively() }
            _errorMessage.value = "扒唱分析失败：${t.message ?: t.javaClass.simpleName}"
            null
        } finally {
            runCatching { staging.delete() }
            currentJob = null
            _analyzingTitle.value = null
            _isAnalyzing.value = false
        }
    }

    private suspend fun copyUriWithProgress(
        uri: Uri,
        dst: File,
        totalBytes: Long,
        onProgress: (Long, Long) -> Unit
    ) {
        val ins = context.contentResolver.openInputStream(uri) ?: error("无法读取所选媒体文件")
        ins.use { input ->
            FileOutputStream(dst).use { out ->
                val buf = ByteArray(128 * 1024)
                var copied = 0L
                var lastEmit = 0L
                while (true) {
                    coroutineContext.ensureActive()
                    val r = input.read(buf)
                    if (r <= 0) break
                    out.write(buf, 0, r)
                    copied += r
                    if (copied - lastEmit >= 256 * 1024L || (totalBytes > 0 && copied >= totalBytes)) {
                        lastEmit = copied
                        onProgress(copied, totalBytes)
                    }
                }
            }
        }
    }

    fun scoreAgainstSong(item: LiveAnalysisItem, reference: ReferenceAnalysis): VocalReport? {
        val liveRef = loadAnalysis(item.id) ?: return null
        return VocalScoringEngine.evaluatePerformance(
            reference = reference,
            userFrames = liveRef.frames,
            config = ScoringConfig(allowOctaveShift = true, keyTransposeSemitones = 0.0)
        )
    }

    private fun resolveDisplayNameAndSize(uri: Uri): Pair<String, Long> {
        var name: String? = null
        var size = -1L
        runCatching {
            context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val nameIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    val sizeIdx = c.getColumnIndex(OpenableColumns.SIZE)
                    if (nameIdx >= 0) name = c.getString(nameIdx)
                    if (sizeIdx >= 0 && !c.isNull(sizeIdx)) size = c.getLong(sizeIdx)
                }
            }
        }
        val finalName = name ?: uri.lastPathSegment?.substringAfterLast('/') ?: "live_media"
        return finalName to size
    }
}
