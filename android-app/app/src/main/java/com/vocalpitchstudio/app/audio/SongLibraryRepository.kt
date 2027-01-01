package com.vocalpitchstudio.app.audio

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import com.google.gson.Gson
import com.vocalpitchstudio.app.model.LRCLyrics
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.SeparationProgress
import com.vocalpitchstudio.app.model.SongPackage
import com.vocalpitchstudio.app.model.VocalReport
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
import java.util.UUID
import kotlin.coroutines.coroutineContext

/**
 * 持久化未完成的在线下载/分离任务（存盘于 filesDir/pending_downloads/<id>/pending_job.json，切页/退出后完整保留）
 */
data class PendingImportJob(
    val id: String,
    val title: String,
    val artist: String,
    val source: String, // "netease" | "kuwo" | "joox" | "direct"
    val urlId: String,
    val lyricId: String,
    val directAudioUrl: String? = null,
    val downloadedAudioFilename: String? = null,
    val downloadedBytes: Long = 0L,
    val expectedBytes: Long = 0L,
    val stage: String = "downloading", // "downloading" | "downloaded"
    val updatedAtMs: Long = System.currentTimeMillis()
) {
    val isAudioReady: Boolean
        get() = stage == "downloaded" && !downloadedAudioFilename.isNullOrBlank()

    fun statusSummary(): String {
        if (isAudioReady) return "音频已下载就绪 · 点继续直接 AI 分离"
        if (downloadedBytes > 0L) {
            val dl = AIModelManager.formatMB(downloadedBytes)
            if (expectedBytes > downloadedBytes) {
                val tot = AIModelManager.formatMB(expectedBytes)
                val pct = ((downloadedBytes.toDouble() / expectedBytes.toDouble()) * 100.0).toInt()
                return "已缓存 $dl / $tot ($pct%) · 断点续传"
            }
            return "已缓存 $dl · 断点续传"
        }
        return "待继续下载"
    }

    companion object {
        fun makeJobId(source: String, urlId: String): String {
            val safeSrc = source.filter { it.isLetterOrDigit() || it == '_' }
            val safeId = urlId.filter { it.isLetterOrDigit() || it == '_' || it == '-' }
            return if (safeId.isNotEmpty()) "online_${safeSrc}_${safeId.take(48)}"
            else "online_${safeSrc}_${urlId.hashCode().toUInt()}"
        }

        fun makeDirectJobId(urlStr: String): String {
            var h = -3750763034362895579L // FNV-1a 64-bit
            for (b in urlStr.toByteArray(Charsets.UTF_8)) {
                h = h xor (b.toLong() and 0xFFL)
                h *= 1099511628211L
            }
            return String.format("direct_%016x", h)
        }
    }
}

/**
 * Android 本地离线曲库、LRC 歌词与历史唱功报告仓库（应用级作用域驱动下载/分离，切换 Tab 绝不中断，支持 HTTP Range 断点续传）。
 */
class SongLibraryRepository(private val context: Context) {
    private val gson = Gson()
    val aiModelManager = AIModelManager(context)
    private val repoScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    @Volatile private var activeImportJob: Job? = null
    @Volatile private var pauseRequested: Boolean = false

    private val _isPausingImport = MutableStateFlow(false)
    val isPausingImport: StateFlow<Boolean> = _isPausingImport.asStateFlow()

    private val songsRoot = File(context.filesDir, "songs").apply { mkdirs() }
    private val reportsRoot = File(context.filesDir, "reports").apply { mkdirs() }
    private val pendingDownloadsRoot = File(context.filesDir, "pending_downloads").apply { mkdirs() }

    private val _songs = MutableStateFlow<List<SongPackage>>(emptyList())
    val songs: StateFlow<List<SongPackage>> = _songs.asStateFlow()

    private val _reports = MutableStateFlow<List<VocalReport>>(emptyList())
    val reports: StateFlow<List<VocalReport>> = _reports.asStateFlow()

    private val _pendingImports = MutableStateFlow<List<PendingImportJob>>(emptyList())
    val pendingImports: StateFlow<List<PendingImportJob>> = _pendingImports.asStateFlow()

    private val _activeImportJobId = MutableStateFlow<String?>(null)
    val activeImportJobId: StateFlow<String?> = _activeImportJobId.asStateFlow()

    // v2.4.6 在线搜歌持久会话状态（关闭/下拉返回或切 Tab 后搜索结果不丢失！）
    private val _onlineSearchKeyword = MutableStateFlow("")
    val onlineSearchKeyword: StateFlow<String> = _onlineSearchKeyword.asStateFlow()

    private val _onlineSearchSource = MutableStateFlow(OnlineMusicSource.NETEASE)
    val onlineSearchSource: StateFlow<OnlineMusicSource> = _onlineSearchSource.asStateFlow()

    private val _onlineSearchResults = MutableStateFlow<List<OnlineSongItem>>(emptyList())
    val onlineSearchResults: StateFlow<List<OnlineSongItem>> = _onlineSearchResults.asStateFlow()

    private val _onlineSearchPage = MutableStateFlow(1)
    val onlineSearchPage: StateFlow<Int> = _onlineSearchPage.asStateFlow()

    private val _onlineSearchHasMore = MutableStateFlow(false)
    val onlineSearchHasMore: StateFlow<Boolean> = _onlineSearchHasMore.asStateFlow()

    private val _onlineSearchError = MutableStateFlow<String?>(null)
    val onlineSearchError: StateFlow<String?> = _onlineSearchError.asStateFlow()

    fun setOnlineSearchKeyword(value: String) { _onlineSearchKeyword.value = value }
    fun setOnlineSearchSource(value: OnlineMusicSource) { _onlineSearchSource.value = value }
    fun setOnlineSearchState(results: List<OnlineSongItem>, page: Int, hasMore: Boolean, error: String?) {
        _onlineSearchResults.value = results
        _onlineSearchPage.value = page
        _onlineSearchHasMore.value = hasMore
        _onlineSearchError.value = error
    }
    fun setOnlineSearchError(error: String?) { _onlineSearchError.value = error }
    fun clearOnlineSearch() {
        _onlineSearchResults.value = emptyList()
        _onlineSearchPage.value = 1
        _onlineSearchHasMore.value = false
        _onlineSearchError.value = null
    }

    private val _isImporting = MutableStateFlow(false)
    val isImporting: StateFlow<Boolean> = _isImporting.asStateFlow()

    private val _importingTitle = MutableStateFlow<String?>(null)
    val importingTitle: StateFlow<String?> = _importingTitle.asStateFlow()

    private val _importProgress = MutableStateFlow(SeparationProgress("", 0f))
    val importProgress: StateFlow<SeparationProgress> = _importProgress.asStateFlow()

    private val _errorMessage = MutableStateFlow<String?>(null)
    val errorMessage: StateFlow<String?> = _errorMessage.asStateFlow()

    private val _refiningSongId = MutableStateFlow<String?>(null)
    val refiningSongId: StateFlow<String?> = _refiningSongId.asStateFlow()

    private val _statusMessage = MutableStateFlow<String?>(null)
    val statusMessage: StateFlow<String?> = _statusMessage.asStateFlow()

    fun clearStatusMessage() {
        _statusMessage.value = null
    }

    private val _audioStoreVersion = MutableStateFlow(0)
    val audioStoreVersion: StateFlow<Int> = _audioStoreVersion.asStateFlow()

    init {
        reloadAll()
    }

    fun songDir(songId: String): File = File(songsRoot, songId)
    fun accompanimentFile(songId: String): File = File(songDir(songId), "accompaniment.wav")
    fun vocalsFile(songId: String): File = File(songDir(songId), "vocals.wav")
    fun lyricsFile(songId: String): File = File(songDir(songId), "lyrics.lrc")

    /** 报告专属持久化干声文件（支持历史报告随时回放与 AI 音色生成，且支持单独删除或随报告一并删除） */
    fun reportAudioFile(reportId: String): File = File(reportsRoot, "$reportId.wav")

    fun existingReportAudioFile(reportId: String): File? =
        reportAudioFile(reportId).takeIf { it.exists() && it.length() > 44L }

    fun hasReportAudio(reportId: String): Boolean = existingReportAudioFile(reportId) != null

    fun reportAudioSizeLabel(reportId: String): String? {
        val f = existingReportAudioFile(reportId) ?: return null
        val mb = f.length().toDouble() / 1_048_576.0
        return if (mb >= 0.1) String.format("%.1fMB", mb) else "${maxOf(1L, f.length() / 1024L)}KB"
    }

    fun saveReportAudio(tempFile: File?, reportId: String): File? {
        if (tempFile == null || !tempFile.exists() || tempFile.length() <= 44L) return null
        val dst = reportAudioFile(reportId)
        if (tempFile.canonicalPath == dst.canonicalPath) return dst
        return try {
            dst.delete()
            if (!tempFile.renameTo(dst)) {
                tempFile.copyTo(dst, overwrite = true)
                tempFile.delete()
            }
            _audioStoreVersion.value += 1
            dst
        } catch (_: Exception) {
            null
        }
    }

    fun deleteReportAudio(reportId: String) {
        runCatching { reportAudioFile(reportId).delete() }
        VocalPurifyService.deleteArtifacts(context, reportId)
        _audioStoreVersion.value += 1
    }

    fun temporaryReviewFile(takeId: String): File = File(context.cacheDir, "vps_review_$takeId.wav")

    fun deleteTemporaryReviewFile(file: File?) {
        if (file == null) return
        // 绝不误删已持久化在 reports/ 下的报告干声
        val inReports = runCatching { file.canonicalPath.startsWith(reportsRoot.canonicalPath) }.getOrDefault(false)
        if (inReports) return
        try { file.delete() } catch (_: Exception) {}
    }

    fun reloadAll() {
        val loadedSongs = songsRoot.listFiles()
            ?.mapNotNull { dir ->
                val meta = File(dir, "meta.json")
                if (meta.exists()) runCatching { gson.fromJson(meta.readText(), SongPackage::class.java) }.getOrNull() else null
            }
            ?.sortedByDescending { it.createdAtMs }
            ?: emptyList()
        _songs.value = loadedSongs

        val loadedReports = reportsRoot.listFiles()
            ?.filter { it.extension == "json" }
            ?.mapNotNull { f -> runCatching { gson.fromJson(f.readText(), VocalReport::class.java) }.getOrNull() }
            ?.sortedByDescending { it.recordedAtMs }
            ?: emptyList()
        _reports.value = loadedReports
        loadPendingImports()
    }

    fun pendingDir(jobId: String): File = File(pendingDownloadsRoot, jobId)

    fun loadPendingImports() {
        val loaded = pendingDownloadsRoot.listFiles()
            ?.mapNotNull { dir ->
                val meta = File(dir, "pending_job.json")
                if (!meta.exists()) return@mapNotNull null
                val raw = runCatching { gson.fromJson(meta.readText(), PendingImportJob::class.java) }.getOrNull()
                    ?: return@mapNotNull null
                val audioName = raw.downloadedAudioFilename
                if (!audioName.isNullOrBlank() && File(dir, audioName).exists()) {
                    val sz = File(dir, audioName).length()
                    raw.copy(downloadedBytes = maxOf(raw.downloadedBytes, sz), stage = "downloaded")
                } else {
                    val maxPart = dir.listFiles()?.filter { it.extension == "part" }?.maxOfOrNull { it.length() } ?: 0L
                    if (maxPart > 0L) raw.copy(downloadedBytes = maxOf(raw.downloadedBytes, maxPart)) else raw
                }
            }
            ?.sortedByDescending { it.updatedAtMs }
            ?: emptyList()
        _pendingImports.value = loaded
    }

    private fun savePendingJob(job: PendingImportJob) {
        val dir = pendingDir(job.id).apply { mkdirs() }
        runCatching { File(dir, "pending_job.json").writeText(gson.toJson(job)) }
        val cur = _pendingImports.value.toMutableList()
        val idx = cur.indexOfFirst { it.id == job.id }
        if (idx >= 0) cur[idx] = job else cur.add(0, job)
        _pendingImports.value = cur
    }

    fun discardPendingImport(job: PendingImportJob) {
        if (_activeImportJobId.value == job.id) {
            activeImportJob?.cancel()
        }
        runCatching { pendingDir(job.id).deleteRecursively() }
        _pendingImports.value = _pendingImports.value.filterNot { it.id == job.id }
    }

    fun pauseCurrentImport() {
        if (!_isImporting.value) return
        pauseRequested = true
        _isPausingImport.value = true
        _importProgress.value = SeparationProgress("正在暂停并保留断点数据...", _importProgress.value.fraction)
        activeImportJob?.cancel()
        OnlineMusicService.abortActiveDownloads()
    }

    /** 应用级启动下载与分离任务（切换底部 Tab 绝不取消！） */
    fun startImportSong(uri: Uri) {
        if (_isImporting.value) return
        pauseRequested = false
        _isPausingImport.value = false
        activeImportJob = repoScope.launch { importSong(uri) }
    }

    fun startImportOnlineSong(item: OnlineSongItem) {
        if (_isImporting.value) {
            _statusMessage.value = "当前有歌曲正在下载/分离，请等待完成或先点「暂停保留」"
            return
        }
        pauseRequested = false
        _isPausingImport.value = false
        activeImportJob = repoScope.launch { importOnlineSong(item) }
    }

    fun startImportDirectUrl(urlStr: String, customTitle: String = "") {
        if (_isImporting.value) {
            _statusMessage.value = "当前有歌曲正在下载/分离，请等待完成或先点「暂停保留」"
            return
        }
        pauseRequested = false
        _isPausingImport.value = false
        activeImportJob = repoScope.launch { importFromDirectUrl(urlStr, customTitle) }
    }

    fun startReseparateWithAi(song: SongPackage) {
        if (_isImporting.value) return
        pauseRequested = false
        _isPausingImport.value = false
        activeImportJob = repoScope.launch { reseparateWithAi(song) }
    }

    fun startReanalyzeSongFromSeparatedStems(song: SongPackage, showUserFeedback: Boolean = true) {
        if (_refiningSongId.value != null) return
        repoScope.launch { reanalyzeSongFromSeparatedStems(song, showUserFeedback) }
    }

    fun resumePendingImport(job: PendingImportJob) {
        if (_isImporting.value) return
        if (job.source == "direct" && !job.directAudioUrl.isNullOrBlank()) {
            startImportDirectUrl(job.directAudioUrl, job.title)
        } else {
            val item = OnlineSongItem(
                id = job.id,
                name = job.title,
                artist = job.artist,
                album = "",
                urlId = job.urlId,
                lyricId = job.lyricId,
                source = job.source,
                directAudioUrl = job.directAudioUrl
            )
            startImportOnlineSong(item)
        }
    }

    suspend fun importSong(uri: Uri) = withContext(Dispatchers.IO) {
        _isImporting.value = true
        _errorMessage.value = null
        _importProgress.value = SeparationProgress("正在复制音频文件...", 0.03f)

        val songId = UUID.randomUUID().toString()
        val dir = songDir(songId).apply { mkdirs() }
        val displayName = queryDisplayName(uri) ?: "本地歌曲"
        val title = displayName.substringBeforeLast('.')
        _importingTitle.value = title
        val ext = displayName.substringAfterLast('.', "mp3")
        val localCopy = File(dir, "original.$ext")

        val currentJob = coroutineContext[Job]
        val isCancelCheck: () -> Boolean = { pauseRequested || currentJob?.isActive == false }

        try {
            context.contentResolver.openInputStream(uri)?.use { input ->
                localCopy.outputStream().use { output -> input.copyTo(output) }
            } ?: error("无法读取所选音频文件")

            val preEmbedded = LRCParser.extractEmbeddedLyrics(localCopy)
            val (analysis, embeddedLrc) = SongSeparationService.processImportedSong(
                sourceFile = localCopy,
                songId = songId,
                title = title,
                outputDir = dir,
                preEmbeddedLrc = preEmbedded,
                aiModelFile = aiModelManager.activeModelFileOrNull(),
                isCancelled = isCancelCheck
            ) { prog ->
                _importProgress.value = prog
            }

            File(dir, "reference_analysis.json").writeText(gson.toJson(analysis))
            var hasLyrics = false
            var artist = "本地导入"
            if (embeddedLrc != null && embeddedLrc.lines.isNotEmpty()) {
                hasLyrics = true
                if (!embeddedLrc.artist.isNullOrBlank()) artist = embeddedLrc.artist
                lyricsFile(songId).writeText(LRCParser.serialize(embeddedLrc))
            }

            val pkg = SongPackage(
                id = songId,
                title = title,
                artist = artist,
                duration = analysis.duration,
                estimatedBpm = analysis.estimatedBpm,
                estimatedKey = analysis.estimatedKey,
                separationMode = analysis.separationMode,
                hasLyrics = hasLyrics
            )
            File(dir, "meta.json").writeText(gson.toJson(pkg))
            reloadAll()
        } catch (ce: CancellationException) {
            dir.deleteRecursively()
            _statusMessage.value = "已取消导入「$title」"
            throw ce
        } catch (e: Throwable) {
            dir.deleteRecursively()
            if (pauseRequested) {
                _statusMessage.value = "已取消导入「$title」"
            } else {
                _errorMessage.value = "歌曲导入失败：${e.message ?: e::class.java.simpleName}"
            }
        } finally {
            pauseRequested = false
            _isPausingImport.value = false
            _importingTitle.value = null
            _isImporting.value = false
        }
    }

    suspend fun importOnlineSong(item: OnlineSongItem) = withContext(Dispatchers.IO) {
        if (_isImporting.value) return@withContext
        _isImporting.value = true
        _errorMessage.value = null

        val jobId = PendingImportJob.makeJobId(item.source, item.urlId)
        _activeImportJobId.value = jobId
        val pDir = pendingDir(jobId).apply { mkdirs() }
        val displayTitle = if (item.artist.isBlank() || item.artist == "未知歌手") item.name else "${item.artist} - ${item.name}"
        _importingTitle.value = displayTitle
        val apiBase = OnlineMusicService.getApiBaseUrl(context)
        val useCustom = OnlineMusicService.hasCustomApiUrl(context)

        var job = _pendingImports.value.firstOrNull { it.id == jobId } ?: PendingImportJob(
            id = jobId,
            title = item.name,
            artist = item.artist,
            source = item.source,
            urlId = item.urlId,
            lyricId = item.lyricId,
            directAudioUrl = item.directAudioUrl
        )
        job = job.copy(updatedAtMs = System.currentTimeMillis())
        savePendingJob(job)

        val songId = UUID.randomUUID().toString()
        val dir = songDir(songId)
        val currentJob = coroutineContext[Job]
        val isCancelCheck: () -> Boolean = { pauseRequested || currentJob?.isActive == false }

        try {
            val cachedAudioFile: File = if (!job.downloadedAudioFilename.isNullOrBlank() && File(pDir, job.downloadedAudioFilename!!).exists()) {
                _importProgress.value = SeparationProgress("已命中断点缓存音频，直接开始离线分离...", 0.24f)
                File(pDir, job.downloadedAudioFilename!!)
            } else {
                val hint = if (job.downloadedBytes > 0L) {
                    "正在从 ${AIModelManager.formatMB(job.downloadedBytes)} 处断点续传 (${item.name})..."
                } else {
                    "正在下载高清音频 (${item.name})..."
                }
                _importProgress.value = SeparationProgress(hint, 0.06f)
                var lastSaved = job.downloadedBytes
                val downloaded = OnlineMusicService.downloadBestAudio(
                    apiBase = apiBase,
                    useCustomApi = useCustom,
                    item = item,
                    dir = pDir,
                    isCancelled = isCancelCheck,
                    onProgress = { dlBytes, totBytes ->
                        val frac = if (totBytes != null && totBytes > 0L) {
                            (0.06f + (dlBytes.toFloat() / totBytes.toFloat()) * 0.16f).coerceIn(0.06f, 0.22f)
                        } else {
                            (0.06f + (dlBytes.toFloat() / 8_000_000f) * 0.14f).coerceIn(0.06f, 0.20f)
                        }
                        val msg = if (totBytes != null && totBytes > 0L) {
                            "正在下载 ${item.name} (${AIModelManager.formatMB(dlBytes)} / ${AIModelManager.formatMB(totBytes)})..."
                        } else {
                            "正在下载 ${item.name} (${AIModelManager.formatMB(dlBytes)})..."
                        }
                        if (!pauseRequested) {
                            _importProgress.value = SeparationProgress(msg, frac)
                        }
                        if (dlBytes - lastSaved >= 131_072L) {
                            lastSaved = dlBytes
                            job = job.copy(
                                downloadedBytes = dlBytes,
                                expectedBytes = maxOf(job.expectedBytes, totBytes ?: 0L),
                                updatedAtMs = System.currentTimeMillis()
                            )
                            savePendingJob(job)
                        }
                    }
                )
                val finalSz = downloaded.length()
                job = job.copy(
                    downloadedAudioFilename = downloaded.name,
                    downloadedBytes = finalSz,
                    expectedBytes = maxOf(job.expectedBytes, finalSz),
                    stage = "downloaded",
                    updatedAtMs = System.currentTimeMillis()
                )
                savePendingJob(job)
                downloaded
            }

            if (isCancelCheck()) throw CancellationException("paused by user")
            coroutineContext.ensureActive()

            val pendingLrcFile = File(pDir, "lyrics.lrc")
            val fetchedLrc = if (pendingLrcFile.exists()) {
                runCatching { LRCParser.parse(pendingLrcFile.readText()) }.getOrNull()?.takeIf { it.lines.isNotEmpty() }
            } else {
                _importProgress.value = SeparationProgress("正在获取官方同步歌词...", 0.24f)
                val remote = OnlineMusicService.fetchLyrics(apiBase, useCustom, item)
                if (remote != null && remote.lines.isNotEmpty()) {
                    runCatching { pendingLrcFile.writeText(LRCParser.serialize(remote)) }
                }
                remote
            }

            if (isCancelCheck()) throw CancellationException("paused by user")
            coroutineContext.ensureActive()

            dir.mkdirs()
            val localCopy = File(dir, cachedAudioFile.name)
            cachedAudioFile.copyTo(localCopy, overwrite = true)

            runSeparationAndSave(localCopy, songId, displayTitle, item.artist, dir, fetchedLrc, isCancelCheck)

            pDir.deleteRecursively()
            _pendingImports.value = _pendingImports.value.filterNot { it.id == jobId }
            _statusMessage.value = "✓ 已完成「$displayTitle」下载与离线分离"
        } catch (e: CancellationException) {
            dir.deleteRecursively()
            loadPendingImports()
            _statusMessage.value = "已暂停「${item.name}」，已下载数据已完整保留，随时点「继续」恢复"
            throw e
        } catch (e: Throwable) {
            dir.deleteRecursively()
            loadPendingImports()
            if (pauseRequested) {
                _statusMessage.value = "已暂停「${item.name}」，已下载数据已完整保留，随时点「继续」恢复"
            } else {
                val cur = _pendingImports.value.firstOrNull { it.id == jobId }
                _errorMessage.value = if (cur != null && (cur.downloadedBytes > 0L || cur.isAudioReady)) {
                    "导入中断（已保留断点数据，可点下方「继续」恢复）：${e.message ?: e::class.java.simpleName}"
                } else {
                    "在线导入失败：${e.message ?: e::class.java.simpleName}"
                }
            }
        } finally {
            pauseRequested = false
            _isPausingImport.value = false
            _activeImportJobId.value = null
            _importingTitle.value = null
            _isImporting.value = false
        }
    }

    suspend fun importFromDirectUrl(urlStr: String, customTitle: String = "") = withContext(Dispatchers.IO) {
        if (_isImporting.value) return@withContext
        val trimmed = urlStr.trim()
        if (!trimmed.startsWith("http://") && !trimmed.startsWith("https://")) {
            _errorMessage.value = "请输入有效的 http / https 音频直链地址"
            return@withContext
        }
        _isImporting.value = true
        _errorMessage.value = null

        val ext = OnlineMusicService.inferExtension(trimmed)
        val inferred = customTitle.trim().ifEmpty {
            trimmed.substringBefore('?').substringAfterLast('/').substringBeforeLast('.').ifBlank { "在线音频" }
        }
        _importingTitle.value = inferred
        val jobId = PendingImportJob.makeDirectJobId(trimmed)
        _activeImportJobId.value = jobId
        val pDir = pendingDir(jobId).apply { mkdirs() }
        var job = _pendingImports.value.firstOrNull { it.id == jobId } ?: PendingImportJob(
            id = jobId,
            title = inferred,
            artist = "在线直链",
            source = "direct",
            urlId = trimmed,
            lyricId = "",
            directAudioUrl = trimmed
        )
        job = job.copy(updatedAtMs = System.currentTimeMillis())
        savePendingJob(job)

        val songId = UUID.randomUUID().toString()
        val dir = songDir(songId)
        val currentJob = coroutineContext[Job]
        val isCancelCheck: () -> Boolean = { pauseRequested || currentJob?.isActive == false }

        try {
            val cachedAudioFile: File = if (!job.downloadedAudioFilename.isNullOrBlank() && File(pDir, job.downloadedAudioFilename!!).exists()) {
                _importProgress.value = SeparationProgress("已命中断点缓存音频，直接开始离线分离...", 0.24f)
                File(pDir, job.downloadedAudioFilename!!)
            } else {
                _importProgress.value = SeparationProgress("正在下载音频直链...", 0.08f)
                val targetFile = File(pDir, "original.$ext")
                val partFile = File(pDir, "original.$ext.part")
                var lastSaved = job.downloadedBytes
                OnlineMusicService.downloadFile(
                    urlStr = trimmed,
                    destFile = targetFile,
                    partFile = partFile,
                    isCancelled = isCancelCheck,
                    onProgress = { dlBytes, totBytes ->
                        val frac = if (totBytes != null && totBytes > 0L) {
                            (0.06f + (dlBytes.toFloat() / totBytes.toFloat()) * 0.16f).coerceIn(0.06f, 0.22f)
                        } else {
                            (0.06f + (dlBytes.toFloat() / 8_000_000f) * 0.14f).coerceIn(0.06f, 0.20f)
                        }
                        if (!pauseRequested) {
                            _importProgress.value = SeparationProgress("正在下载直链 (${AIModelManager.formatMB(dlBytes)})...", frac)
                        }
                        if (dlBytes - lastSaved >= 131_072L) {
                            lastSaved = dlBytes
                            job = job.copy(
                                downloadedBytes = dlBytes,
                                expectedBytes = maxOf(job.expectedBytes, totBytes ?: 0L),
                                updatedAtMs = System.currentTimeMillis()
                            )
                            savePendingJob(job)
                        }
                    }
                )
                val finalSz = targetFile.length()
                job = job.copy(
                    downloadedAudioFilename = targetFile.name,
                    downloadedBytes = finalSz,
                    expectedBytes = maxOf(job.expectedBytes, finalSz),
                    stage = "downloaded",
                    updatedAtMs = System.currentTimeMillis()
                )
                savePendingJob(job)
                targetFile
            }

            if (isCancelCheck()) throw CancellationException("paused by user")
            coroutineContext.ensureActive()
            dir.mkdirs()
            val localCopy = File(dir, cachedAudioFile.name)
            cachedAudioFile.copyTo(localCopy, overwrite = true)

            runSeparationAndSave(localCopy, songId, inferred, "在线直链", dir, null, isCancelCheck)

            pDir.deleteRecursively()
            _pendingImports.value = _pendingImports.value.filterNot { it.id == jobId }
            _statusMessage.value = "✓ 已完成「$inferred」下载与离线分离"
        } catch (e: CancellationException) {
            dir.deleteRecursively()
            loadPendingImports()
            _statusMessage.value = "已暂停「$inferred」，已下载数据已完整保留，随时点「继续」恢复"
            throw e
        } catch (e: Throwable) {
            dir.deleteRecursively()
            loadPendingImports()
            if (pauseRequested) {
                _statusMessage.value = "已暂停「$inferred」，已下载数据已完整保留，随时点「继续」恢复"
            } else {
                _errorMessage.value = "直链导入失败（已保留断点缓存）：${e.message ?: e::class.java.simpleName}"
            }
        } finally {
            pauseRequested = false
            _isPausingImport.value = false
            _activeImportJobId.value = null
            _importingTitle.value = null
            _isImporting.value = false
        }
    }

    private fun runSeparationAndSave(
        localCopy: File,
        songId: String,
        title: String,
        defaultArtist: String,
        dir: File,
        preFetchedLrc: LRCLyrics?,
        isCancelled: () -> Boolean
    ) {
        val embedded = LRCParser.extractEmbeddedLyrics(localCopy)
        val initialLrc = if (preFetchedLrc != null && preFetchedLrc.lines.isNotEmpty()) preFetchedLrc else embedded
        val (analysis, finalLrc) = SongSeparationService.processImportedSong(
            sourceFile = localCopy,
            songId = songId,
            title = title,
            outputDir = dir,
            preEmbeddedLrc = initialLrc,
            aiModelFile = aiModelManager.activeModelFileOrNull(),
            isCancelled = isCancelled
        ) { prog ->
            if (!pauseRequested) {
                _importProgress.value = SeparationProgress(prog.stage, 0.25f + prog.fraction * 0.73f)
            }
        }

        File(dir, "reference_analysis.json").writeText(gson.toJson(analysis))
        var hasLyrics = false
        var artist = defaultArtist.ifBlank { "在线导入" }
        if (finalLrc != null && finalLrc.lines.isNotEmpty()) {
            hasLyrics = true
            if (!finalLrc.artist.isNullOrBlank() && artist == "在线导入") artist = finalLrc.artist
            lyricsFile(songId).writeText(LRCParser.serialize(finalLrc))
        }

        val pkg = SongPackage(
            id = songId,
            title = title,
            artist = artist,
            duration = analysis.duration,
            estimatedBpm = analysis.estimatedBpm,
            estimatedKey = analysis.estimatedKey,
            separationMode = analysis.separationMode,
            hasLyrics = hasLyrics
        )
        File(dir, "meta.json").writeText(gson.toJson(pkg))
        reloadAll()
    }

    suspend fun attachLrc(uri: Uri, song: SongPackage) = withContext(Dispatchers.IO) {
        try {
            val rawBytes = context.contentResolver.openInputStream(uri)?.use { it.readBytes() }
                ?: error("无法读取 LRC 歌词文件")
            val content = LRCParser.decodeSmartBytes(rawBytes)
            val lrc = LRCParser.parse(content)
            lyricsFile(song.id).writeText(LRCParser.serialize(lrc))

            loadAnalysis(song.id)?.let { analysis ->
                val updatedPhrases = SongSeparationService.filterPhrasesWithLyrics(
                    analysis.phrases, lrc, analysis.duration, isAiSeparated = analysis.separationMode == "ai_mdx"
                )
                val updated = analysis.copy(phrases = updatedPhrases)
                File(songDir(song.id), "reference_analysis.json").writeText(gson.toJson(updated))
            }

            val updatedPkg = song.copy(
                hasLyrics = true,
                artist = lrc.artist?.takeIf { it.isNotBlank() } ?: song.artist
            )
            File(songDir(song.id), "meta.json").writeText(gson.toJson(updatedPkg))
            reanalyzeSongFromSeparatedStems(updatedPkg)
            reloadAll()
        } catch (e: Exception) {
            _errorMessage.value = "导入 LRC 失败：${e.message}"
        }
    }

    suspend fun reanalyzeSongFromSeparatedStems(song: SongPackage, showUserFeedback: Boolean = false): ReferenceAnalysis? = withContext(Dispatchers.IO) {
        val dir = songDir(song.id)
        if (!vocalsFile(song.id).exists() || !accompanimentFile(song.id).exists()) {
            if (showUserFeedback) {
                _errorMessage.value = "未找到「${song.title}」的分离音轨，请先点击「AI重分离」或重新导入。"
            }
            return@withContext loadAnalysis(song.id)
        }
        if (showUserFeedback) {
            _refiningSongId.value = song.id
            _errorMessage.value = null
            _statusMessage.value = "正在精修制谱「${song.title}」…"
        }
        try {
            val existingLrc = loadLyrics(song.id)
            val result = SongSeparationService.reanalyzeFromSeparatedStems(
                songId = song.id,
                title = song.title,
                outputDir = dir,
                separationMode = song.separationMode,
                lrc = existingLrc
            )
            File(dir, "reference_analysis.json").writeText(gson.toJson(result))
            val updatedPkg = song.copy(
                estimatedKey = result.estimatedKey,
                estimatedBpm = result.estimatedBpm
            )
            File(dir, "meta.json").writeText(gson.toJson(updatedPkg))
            reloadAll()
            if (showUserFeedback) {
                val noteCount = result.phrases.sumOf { it.notes.size }
                _statusMessage.value = "✓ 「${song.title}」精修完成：共 ${result.phrases.size} 句 · $noteCount 个音符（${result.estimatedKey}）"
            }
            result
        } catch (e: Throwable) {
            if (showUserFeedback) {
                _statusMessage.value = null
                _errorMessage.value = "精修制谱失败：${e.message ?: e::class.java.simpleName}"
            }
            null
        } finally {
            if (showUserFeedback && _refiningSongId.value == song.id) {
                _refiningSongId.value = null
            }
        }
    }

    fun loadAnalysis(songId: String): ReferenceAnalysis? {
        val f = File(songDir(songId), "reference_analysis.json")
        if (!f.exists()) return null
        return runCatching { gson.fromJson(f.readText(), ReferenceAnalysis::class.java) }.getOrNull()
    }

    fun loadLyrics(songId: String): LRCLyrics? {
        val f = lyricsFile(songId)
        if (!f.exists()) return null
        return runCatching { LRCParser.parse(f.readText()) }.getOrNull()
    }

    fun saveReport(report: VocalReport) {
        File(reportsRoot, "${report.id}.json").writeText(gson.toJson(report))
        reloadAll()
    }

    fun deleteSong(song: SongPackage) {
        songDir(song.id).deleteRecursively()
        reloadAll()
    }

    fun deleteReport(report: VocalReport) {
        File(reportsRoot, "${report.id}.json").delete()
        reportAudioFile(report.id).delete()
        VocalPurifyService.deleteArtifacts(context, report.id)
        _audioStoreVersion.value += 1
        reloadAll()
    }

    suspend fun reseparateWithAi(song: SongPackage) = withContext(Dispatchers.IO) {
        val aiFile = aiModelManager.activeModelFileOrNull()
        if (aiFile == null) {
            _errorMessage.value = "请先点击顶部按钮下载免费离线 AI 人声分离模型"
            return@withContext
        }
        val dir = songDir(song.id)
        val original = dir.listFiles()?.firstOrNull { it.name.startsWith("original.") }
        if (original == null) {
            _errorMessage.value = "未找到原音频文件，请重新导入该歌曲"
            return@withContext
        }
        _isImporting.value = true
        _importingTitle.value = song.title
        _errorMessage.value = null
        val currentJob = coroutineContext[Job]
        val isCancelCheck: () -> Boolean = { pauseRequested || currentJob?.isActive == false }
        try {
            val existingLrc = loadLyrics(song.id)
            val (analysis, lrc) = SongSeparationService.processImportedSong(
                sourceFile = original,
                songId = song.id,
                title = song.title,
                outputDir = dir,
                preEmbeddedLrc = existingLrc,
                aiModelFile = aiFile,
                isCancelled = isCancelCheck
            ) { prog -> _importProgress.value = prog }

            File(dir, "reference_analysis.json").writeText(gson.toJson(analysis))
            var hasLrc = song.hasLyrics
            if (lrc != null && lrc.lines.isNotEmpty()) {
                hasLrc = true
                lyricsFile(song.id).writeText(LRCParser.serialize(lrc))
            }
            val updated = song.copy(
                separationMode = analysis.separationMode,
                hasLyrics = hasLrc,
                estimatedKey = analysis.estimatedKey,
                estimatedBpm = analysis.estimatedBpm
            )
            File(dir, "meta.json").writeText(gson.toJson(updated))
            reloadAll()
        } catch (ce: CancellationException) {
            _statusMessage.value = "已取消「${song.title}」AI 重分离"
            throw ce
        } catch (e: Throwable) {
            if (pauseRequested) {
                _statusMessage.value = "已取消「${song.title}」AI 重分离"
            } else {
                _errorMessage.value = "AI 重分离失败：${e.message}"
            }
        } finally {
            pauseRequested = false
            _isPausingImport.value = false
            _importingTitle.value = null
            _isImporting.value = false
        }
    }

    fun deleteAllReports() {
        reportsRoot.listFiles()?.filter { it.extension == "json" || it.extension == "wav" || it.extension == "m4a" }?.forEach { it.delete() }
        _audioStoreVersion.value += 1
        reloadAll()
    }

    suspend fun searchOnlineLyrics(song: SongPackage): Boolean = withContext(Dispatchers.IO) {
        val lrc = LRCParser.fetchOnlineLyrics(song.title, song.duration)
        if (lrc == null || lrc.lines.isEmpty()) return@withContext false
        lyricsFile(song.id).writeText(LRCParser.serialize(lrc))
        val updatedPkg = song.copy(
            hasLyrics = true,
            artist = lrc.artist?.takeIf { it.isNotBlank() } ?: song.artist
        )
        File(songDir(song.id), "meta.json").writeText(gson.toJson(updatedPkg))
        if (reanalyzeSongFromSeparatedStems(updatedPkg) == null) {
            loadAnalysis(song.id)?.let { analysis ->
                val isAi = analysis.separationMode == "ai_mdx" || analysis.separationMode == "coreml_mdx"
                val updatedPhrases = SongSeparationService.filterPhrasesWithLyrics(
                    analysis.phrases, lrc, analysis.duration, isAiSeparated = isAi
                )
                val synced = SongSeparationService.syncFramesWithPhrases(analysis.frames, updatedPhrases)
                File(songDir(song.id), "reference_analysis.json").writeText(
                    gson.toJson(analysis.copy(frames = synced, phrases = updatedPhrases))
                )
            }
        }
        reloadAll()
        true
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) c.getString(0) else null
            }
        } catch (_: Exception) {
            null
        }
    }
}
