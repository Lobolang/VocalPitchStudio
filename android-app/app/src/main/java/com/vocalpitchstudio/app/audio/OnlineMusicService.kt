package com.vocalpitchstudio.app.audio

import android.content.Context
import com.google.gson.JsonParser
import com.vocalpitchstudio.app.model.LRCLyrics
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder

data class OnlineSongItem(
    val id: String,
    val name: String,
    val artist: String,
    val album: String,
    val urlId: String,
    val lyricId: String,
    val source: String,
    val directAudioUrl: String? = null
)

enum class OnlineMusicSource(val apiValue: String, val displayName: String) {
    NETEASE("netease", "网易云(国内直连)"),
    JOOX("joox", "JOOX(海外源)")
}

/**
 * Android v1.8.1 国内直连加固版在线搜歌与多节点容灾下载服务：
 * - 网易云模式默认直连国内官方 music.163.com 搜歌与拉歌词，彻底杜绝海外节点 TLS 连接失败；
 * - 音频下载自动按「国内 .cn Meting (320kbps) → 国内备用 Meting → GD音乐台」多节点容灾！
 */
object OnlineMusicService {
    const val DEFAULT_API_BASE_URL = "https://api.qijieya.cn/meting/"
    private const val FALLBACK_METING_URL = "https://api.injahow.cn/meting/"
    private const val GDSTUDIO_API_URL = "https://music-api.gdstudio.xyz/api.php"
    private const val PREFS_NAME = "vps_online_music_prefs"
    private const val KEY_API_URL = "api_base_url"

    fun hasCustomApiUrl(context: Context): Boolean {
        val saved = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_API_URL, null)?.trim().orEmpty()
        return saved.isNotEmpty() && saved != DEFAULT_API_BASE_URL && saved != GDSTUDIO_API_URL
    }

    fun getApiBaseUrl(context: Context): String {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val saved = prefs.getString(KEY_API_URL, null)?.trim().orEmpty()
        return if (saved.isEmpty() || saved == GDSTUDIO_API_URL) DEFAULT_API_BASE_URL else saved
    }

    fun setApiBaseUrl(context: Context, url: String) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val trimmed = url.trim()
        if (trimmed.isEmpty() || trimmed == DEFAULT_API_BASE_URL) {
            prefs.edit().remove(KEY_API_URL).apply()
        } else {
            prefs.edit().putString(KEY_API_URL, trimmed).apply()
        }
    }

    fun resetDefaultApiUrl(context: Context) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit().remove(KEY_API_URL).apply()
    }

    private fun isMetingStyle(apiBase: String): Boolean {
        val lower = apiBase.lowercase()
        return lower.contains("meting") && !lower.contains("gdstudio")
    }

    fun searchSongs(
        apiBase: String,
        keyword: String,
        source: OnlineMusicSource,
        count: Int = 15,
        useCustomApi: Boolean = false
    ): List<OnlineSongItem> {
        val q = keyword.trim()
        if (q.isEmpty()) return emptyList()
        val enc = URLEncoder.encode(q, "UTF-8")

        // 1. 网易云默认优先直连国内官方 music.163.com，零 TLS 报错
        if (source == OnlineMusicSource.NETEASE && !useCustomApi) {
            val direct = runCatching {
                val body = httpGetString("https://music.163.com/api/cloudsearch/pc?s=$enc&type=1&limit=$count", 10_000)
                parseNeteaseCloudSearchJson(body)
            }.getOrDefault(emptyList())
            if (direct.isNotEmpty()) return direct
        }

        // 2. 自定义接口优先
        if (useCustomApi) {
            val sep = if (apiBase.contains("?")) "&" else "?"
            val reqUrl = if (isMetingStyle(apiBase)) {
                "$apiBase${sep}server=${source.apiValue}&type=search&id=$enc"
            } else {
                "$apiBase${sep}types=search&source=${source.apiValue}&name=$enc&count=$count&pages=1"
            }
            val body = httpGetString(reqUrl, 12_000)
            return parseSearchJson(body, source.apiValue)
        }

        // 3. JOOX 或兜底走 GDStudio
        return try {
            val reqUrl = "$GDSTUDIO_API_URL?types=search&source=${source.apiValue}&name=$enc&count=$count&pages=1"
            val body = httpGetString(reqUrl, 10_000)
            parseSearchJson(body, source.apiValue)
        } catch (e: Exception) {
            throw IllegalStateException("当前网络直连海外 ${source.displayName} 受限，请切换左侧「网易云(国内直连)」即可直接搜歌！")
        }
    }

    fun parseNeteaseCloudSearchJson(jsonStr: String): List<OnlineSongItem> {
        return try {
            val root = JsonParser.parseString(jsonStr).asJsonObject
            val songs = root.getAsJsonObject("result")?.getAsJsonArray("songs") ?: return emptyList()
            val out = ArrayList<OnlineSongItem>(songs.size())
            songs.forEachIndexed { idx, elem ->
                val obj = elem.asJsonObject
                val name = obj.get("name")?.takeIf { !it.isJsonNull }?.asString ?: return@forEachIndexed
                if (name.isBlank()) return@forEachIndexed
                val id = obj.get("id")?.takeIf { !it.isJsonNull }?.asString ?: idx.toString()
                val arArr = obj.getAsJsonArray("ar") ?: obj.getAsJsonArray("artists")
                val artist = arArr?.mapNotNull { it.asJsonObject.get("name")?.takeIf { n -> !n.isJsonNull }?.asString }
                    ?.joinToString(" / ")?.ifBlank { "未知歌手" } ?: "未知歌手"
                val album = (obj.getAsJsonObject("al") ?: obj.getAsJsonObject("album"))
                    ?.get("name")?.takeIf { !it.isJsonNull }?.asString ?: ""
                out.add(OnlineSongItem("netease-$id-$idx", name, artist, album, id, id, "netease", null))
            }
            out
        } catch (_: Exception) {
            emptyList()
        }
    }

    /** 多节点容灾下载高清完整音频（国内 .cn 320kbps 优先，自动跳过 HTML 404 或试听短片） */
    fun downloadBestAudio(apiBase: String, useCustomApi: Boolean, item: OnlineSongItem, dir: File): File {
        val candidates = ArrayList<Pair<String, String>>()
        if (!item.directAudioUrl.isNullOrBlank()) {
            candidates.add(item.directAudioUrl to inferExtension(item.directAudioUrl))
        }
        val encId = URLEncoder.encode(item.urlId, "UTF-8")
        if (useCustomApi) {
            val sep = if (apiBase.contains("?")) "&" else "?"
            if (isMetingStyle(apiBase)) {
                candidates.add("$apiBase${sep}server=${item.source}&type=url&id=$encId" to "mp3")
            } else {
                resolveGDStudioUrl(apiBase, item)?.let { candidates.add(it) }
            }
        }
        if (item.source == "netease") {
            candidates.add("${DEFAULT_API_BASE_URL}?server=netease&type=url&id=$encId" to "mp3")
            candidates.add("${FALLBACK_METING_URL}?server=netease&type=url&id=$encId" to "mp3")
        }
        if (item.source != "netease" || candidates.isEmpty()) {
            resolveGDStudioUrl(GDSTUDIO_API_URL, item)?.let { candidates.add(it) }
        }

        var fallbackSmall: File? = null
        var fallbackSize = 0L

        for ((idx, pair) in candidates.withIndex()) {
            val (u, ext) = pair
            val tmp = File(dir, "cand_$idx.$ext")
            try {
                val (size, ok) = downloadSingleAudio(u, tmp)
                if (ok && size >= 450_000L) {
                    fallbackSmall?.delete()
                    val finalFile = File(dir, "original.$ext")
                    if (finalFile.exists()) finalFile.delete()
                    tmp.renameTo(finalFile)
                    return finalFile
                } else if (ok && size >= 80_000L && size > fallbackSize) {
                    fallbackSmall?.delete()
                    fallbackSmall = tmp
                    fallbackSize = size
                } else {
                    tmp.delete()
                }
            } catch (_: Throwable) {
                tmp.delete()
            }
        }

        if (fallbackSmall == null && item.source == "netease") {
            resolveGDStudioUrl(GDSTUDIO_API_URL, item)?.let { (u, ext) ->
                val tmp = File(dir, "cand_gd.$ext")
                val res = runCatching { downloadSingleAudio(u, tmp) }.getOrNull()
                if (res != null && res.second && res.first >= 80_000L) {
                    val finalFile = File(dir, "original.$ext")
                    if (finalFile.exists()) finalFile.delete()
                    tmp.renameTo(finalFile)
                    return finalFile
                }
                tmp.delete()
            }
        }

        if (fallbackSmall != null) {
            val finalFile = File(dir, "original.${fallbackSmall.extension}")
            if (finalFile.exists()) finalFile.delete()
            fallbackSmall.renameTo(finalFile)
            return finalFile
        }
        throw IllegalStateException("该歌曲暂无免费完整音频直链（可能为版权VIP专享），建议换搜其他版本/Live版，或粘贴直链导入。")
    }

    private fun resolveGDStudioUrl(apiBase: String, item: OnlineSongItem): Pair<String, String>? {
        val sep = if (apiBase.contains("?")) "&" else "?"
        val encId = URLEncoder.encode(item.urlId, "UTF-8")
        for (br in intArrayOf(320, 192, 128)) {
            val reqUrl = "$apiBase${sep}types=url&source=${item.source}&id=$encId&br=$br"
            val url = runCatching {
                val body = httpGetString(reqUrl, 8_000)
                JsonParser.parseString(body).asJsonObject.get("url")?.takeIf { !it.isJsonNull }?.asString?.trim()
            }.getOrNull()
            if (!url.isNullOrEmpty() && (url.startsWith("http://") || url.startsWith("https://"))) {
                return url to inferExtension(url)
            }
        }
        return null
    }

    fun fetchLyrics(apiBase: String, useCustomApi: Boolean, item: OnlineSongItem): LRCLyrics? {
        if (item.source == "netease") {
            val direct = runCatching {
                val body = httpGetString("https://music.163.com/api/song/lyric?id=${URLEncoder.encode(item.lyricId, "UTF-8")}&lv=1&tv=-1", 8_000)
                val lrcText = JsonParser.parseString(body).asJsonObject
                    .getAsJsonObject("lrc")?.get("lyric")?.takeIf { !it.isJsonNull }?.asString ?: ""
                if (lrcText.isNotBlank()) LRCParser.parse(lrcText).takeIf { it.lines.isNotEmpty() } else null
            }.getOrNull()
            if (direct != null) return direct
        }

        return try {
            val base = if (useCustomApi) apiBase else GDSTUDIO_API_URL
            val sep = if (base.contains("?")) "&" else "?"
            val encId = URLEncoder.encode(item.lyricId, "UTF-8")
            val reqUrl = if (isMetingStyle(base)) {
                "$base${sep}server=${item.source}&type=lrc&id=$encId"
            } else {
                "$base${sep}types=lyric&source=${item.source}&id=$encId"
            }
            val body = httpGetString(reqUrl, 8_000)
            val lrcText = if (body.trimStart().startsWith("{")) {
                val obj = JsonParser.parseString(body).asJsonObject
                obj.get("lyric")?.takeIf { !it.isJsonNull }?.asString
                    ?: obj.get("lrc")?.takeIf { !it.isJsonNull }?.asString
                    ?: ""
            } else body
            if (lrcText.isBlank()) null else LRCParser.parse(lrcText).takeIf { it.lines.isNotEmpty() }
        } catch (_: Exception) {
            null
        }
    }

    fun downloadFile(urlStr: String, destFile: File) {
        val (size, ok) = downloadSingleAudio(urlStr, destFile)
        if (!ok || size < 16_384L) {
            throw IllegalStateException("下载到的文件过小或并非有效音频，请切换音源重试")
        }
    }

    private fun downloadSingleAudio(urlStr: String, destFile: File): Pair<Long, Boolean> {
        val conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
            instanceFollowRedirects = true
            connectTimeout = 15_000
            readTimeout = 45_000
            setRequestProperty("User-Agent", "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36")
        }
        return try {
            val code = conn.responseCode
            if (code !in 200..299) return 0L to false
            val ct = (conn.contentType ?: "").lowercase()
            if (ct.contains("text/html") || ct.contains("application/json")) return 0L to false
            conn.inputStream.use { input ->
                destFile.outputStream().use { output -> input.copyTo(output) }
            }
            val size = destFile.length()
            if (size < 16_384L) return size to false
            val head = ByteArray(32)
            val read = destFile.inputStream().use { it.read(head) }
            if (read > 0) {
                val headStr = String(head, 0, read, Charsets.UTF_8).trimStart().lowercase()
                if (headStr.startsWith("<html") || headStr.startsWith("<!doctype") || headStr.startsWith("{")) {
                    return 0L to false
                }
            }
            size to true
        } finally {
            conn.disconnect()
        }
    }

    fun parseSearchJson(jsonStr: String, defaultSource: String): List<OnlineSongItem> {
        return try {
            val root = JsonParser.parseString(jsonStr)
            if (!root.isJsonArray) return emptyList()
            val arr = root.asJsonArray
            val out = ArrayList<OnlineSongItem>(arr.size())
            arr.forEachIndexed { idx, elem ->
                if (!elem.isJsonObject) return@forEachIndexed
                val obj = elem.asJsonObject
                val name = obj.get("name")?.takeIf { !it.isJsonNull }?.asString
                    ?: obj.get("title")?.takeIf { !it.isJsonNull }?.asString
                    ?: return@forEachIndexed
                if (name.isBlank()) return@forEachIndexed

                val artistElem = obj.get("artist") ?: obj.get("author")
                val artist = when {
                    artistElem == null || artistElem.isJsonNull -> "未知歌手"
                    artistElem.isJsonArray -> artistElem.asJsonArray.mapNotNull {
                        if (it.isJsonNull) null else it.asString
                    }.joinToString(" / ").ifBlank { "未知歌手" }
                    else -> artistElem.asString.ifBlank { "未知歌手" }
                }

                val album = obj.get("album")?.takeIf { !it.isJsonNull }?.asString ?: ""
                val id = obj.get("id")?.takeIf { !it.isJsonNull }?.asString ?: idx.toString()
                val urlId = obj.get("url_id")?.takeIf { !it.isJsonNull }?.asString ?: id
                val lyricId = obj.get("lyric_id")?.takeIf { !it.isJsonNull }?.asString ?: id
                val src = obj.get("source")?.takeIf { !it.isJsonNull }?.asString ?: defaultSource
                val directUrl = obj.get("url")?.takeIf { !it.isJsonNull }?.asString

                out.add(OnlineSongItem("$src-$id-$idx", name, artist, album, urlId, lyricId, src, directUrl))
            }
            out
        } catch (_: Exception) {
            emptyList()
        }
    }

    fun inferExtension(urlStr: String): String {
        val clean = urlStr.substringBefore('?').substringBefore('#')
        val ext = clean.substringAfterLast('.', "").lowercase()
        return if (ext in setOf("mp3", "m4a", "flac", "wav", "aac", "ogg")) ext else "mp3"
    }

    class RateLimitException : IllegalStateException("公共接口当前限流，请稍等几秒重试，或点「⚙ 音源/直链」切换音源。")

    private fun httpGetString(urlStr: String, timeoutMs: Int): String {
        val conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
            instanceFollowRedirects = true
            connectTimeout = timeoutMs
            readTimeout = timeoutMs
            setRequestProperty("User-Agent", "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36")
        }
        return try {
            val code = conn.responseCode
            if (code == 429 || code == 503) throw RateLimitException()
            val stream = if (code in 200..299) conn.inputStream else conn.errorStream
            val text = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() } ?: ""
            if (text.contains("error code: 1015")) throw RateLimitException()
            if (code !in 200..299) throw IllegalStateException("接口请求失败 (HTTP $code)")
            text
        } finally {
            conn.disconnect()
        }
    }
}
