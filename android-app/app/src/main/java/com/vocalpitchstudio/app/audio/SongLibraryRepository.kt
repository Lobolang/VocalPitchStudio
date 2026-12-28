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
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext
import java.io.File
import java.util.UUID

/**
 * Android 本地离线曲库、LRC 歌词与历史唱功报告仓库（用户个人干声仅放临时 cacheDir，退出报告即销毁）。
 */
class SongLibraryRepository(private val context: Context) {
    private val gson = Gson()
    val aiModelManager = AIModelManager(context)
    private val songsRoot = File(context.filesDir, "songs").apply { mkdirs() }
    private val reportsRoot = File(context.filesDir, "reports").apply { mkdirs() }

    private val _songs = MutableStateFlow<List<SongPackage>>(emptyList())
    val songs: StateFlow<List<SongPackage>> = _songs.asStateFlow()

    private val _reports = MutableStateFlow<List<VocalReport>>(emptyList())
    val reports: StateFlow<List<VocalReport>> = _reports.asStateFlow()

    private val _isImporting = MutableStateFlow(false)
    val isImporting: StateFlow<Boolean> = _isImporting.asStateFlow()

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
    }

    suspend fun importSong(uri: Uri) = withContext(Dispatchers.IO) {
        _isImporting.value = true
        _errorMessage.value = null
        _importProgress.value = SeparationProgress("正在复制音频文件...", 0.03f)

        val songId = UUID.randomUUID().toString()
        val dir = songDir(songId).apply { mkdirs() }
        val displayName = queryDisplayName(uri) ?: "本地歌曲"
        val title = displayName.substringBeforeLast('.')
        val ext = displayName.substringAfterLast('.', "mp3")
        val localCopy = File(dir, "original.$ext")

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
                aiModelFile = aiModelManager.activeModelFileOrNull()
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
        } catch (e: Throwable) {
            dir.deleteRecursively()
            _errorMessage.value = "歌曲导入失败：${e.message ?: e::class.java.simpleName}"
        } finally {
            _isImporting.value = false
        }
    }

    suspend fun importOnlineSong(item: OnlineSongItem) = withContext(Dispatchers.IO) {
        if (_isImporting.value) return@withContext
        _isImporting.value = true
        _errorMessage.value = null
        _importProgress.value = SeparationProgress("正在解析音频下载链接...", 0.04f)

        val songId = UUID.randomUUID().toString()
        val dir = songDir(songId).apply { mkdirs() }
        val displayTitle = if (item.artist.isBlank() || item.artist == "未知歌手") item.name else "${item.artist} - ${item.name}"
        val apiBase = OnlineMusicService.getApiBaseUrl(context)
        val useCustom = OnlineMusicService.hasCustomApiUrl(context)

        try {
            _importProgress.value = SeparationProgress("正在高速下载高清音频 (${item.name})...", 0.10f)
            val localCopy = OnlineMusicService.downloadBestAudio(apiBase, useCustom, item, dir)

            _importProgress.value = SeparationProgress("正在获取官方同步歌词...", 0.24f)
            val fetchedLrc = OnlineMusicService.fetchLyrics(apiBase, useCustom, item)

            runSeparationAndSave(localCopy, songId, displayTitle, item.artist, dir, fetchedLrc)
        } catch (e: Throwable) {
            dir.deleteRecursively()
            _errorMessage.value = "在线导入失败：${e.message ?: e::class.java.simpleName}"
        } finally {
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
        _importProgress.value = SeparationProgress("正在下载音频直链...", 0.08f)

        val songId = UUID.randomUUID().toString()
        val dir = songDir(songId).apply { mkdirs() }
        val ext = OnlineMusicService.inferExtension(trimmed)
        val inferred = customTitle.trim().ifEmpty {
            trimmed.substringBefore('?').substringAfterLast('/').substringBeforeLast('.').ifBlank { "在线音频" }
        }

        try {
            val localCopy = File(dir, "original.$ext")
            OnlineMusicService.downloadFile(trimmed, localCopy)
            runSeparationAndSave(localCopy, songId, inferred, "在线直链", dir, null)
        } catch (e: Throwable) {
            dir.deleteRecursively()
            _errorMessage.value = "直链导入失败：${e.message ?: e::class.java.simpleName}"
        } finally {
            _isImporting.value = false
        }
    }

    private fun runSeparationAndSave(
        localCopy: File,
        songId: String,
        title: String,
        defaultArtist: String,
        dir: File,
        preFetchedLrc: LRCLyrics?
    ) {
        val embedded = LRCParser.extractEmbeddedLyrics(localCopy)
        val initialLrc = if (preFetchedLrc != null && preFetchedLrc.lines.isNotEmpty()) preFetchedLrc else embedded
        val (analysis, finalLrc) = SongSeparationService.processImportedSong(
            sourceFile = localCopy,
            songId = songId,
            title = title,
            outputDir = dir,
            preEmbeddedLrc = initialLrc,
            aiModelFile = aiModelManager.activeModelFileOrNull()
        ) { prog ->
            _importProgress.value = SeparationProgress(prog.stage, 0.25f + prog.fraction * 0.73f)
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
        _errorMessage.value = null
        try {
            val existingLrc = loadLyrics(song.id)
            val (analysis, lrc) = SongSeparationService.processImportedSong(
                sourceFile = original,
                songId = song.id,
                title = song.title,
                outputDir = dir,
                preEmbeddedLrc = existingLrc,
                aiModelFile = aiFile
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
        } catch (e: Throwable) {
            _errorMessage.value = "AI 重分离失败：${e.message}"
        } finally {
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
