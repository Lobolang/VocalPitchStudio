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
    NETEASE("netease", "网易云"),
    JOOX("joox", "JOOX华语")
}

/**
 * Android 在线搜歌、320kbps 音频直链解析与官方 LRC 歌词服务：
 * - 默认接入 GD音乐台公开聚合接口（支持网易云 / JOOX 双源）
 * - 支持在 App 内自定义替换 Meting API 网址或直接粘贴 MP3/FLAC/M4A 音频直链
 */
object OnlineMusicService {
    const val DEFAULT_API_BASE_URL = "https://music-api.gdstudio.xyz/api.php"
    private const val PREFS_NAME = "vps_online_music_prefs"
    private const val KEY_API_URL = "api_base_url"

    fun getApiBaseUrl(context: Context): String {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val saved = prefs.getString(KEY_API_URL, null)?.trim()
        return if (!saved.isNullOrEmpty()) saved else DEFAULT_API_BASE_URL
    }

    fun setApiBaseUrl(context: Context, url: String) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val trimmed = url.trim()
        if (trimmed.isEmpty()) {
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

    fun searchSongs(apiBase: String, keyword: String, source: OnlineMusicSource, count: Int = 15): List<OnlineSongItem> {
        val q = keyword.trim()
        if (q.isEmpty()) return emptyList()
        val enc = URLEncoder.encode(q, "UTF-8")
        val sep = if (apiBase.contains("?")) "&" else "?"
        val reqUrl = if (isMetingStyle(apiBase)) {
            "$apiBase${sep}server=${source.apiValue}&type=search&id=$enc"
        } else {
            "$apiBase${sep}types=search&source=${source.apiValue}&name=$enc&count=$count&pages=1"
        }
        val body = httpGetString(reqUrl, 12_000)
        return parseSearchJson(body, source.apiValue)
    }

    fun resolveAudioUrl(apiBase: String, item: OnlineSongItem): Pair<String, String> {
        if (!item.directAudioUrl.isNullOrBlank()) {
            return item.directAudioUrl to inferExtension(item.directAudioUrl)
        }
        val sep = if (apiBase.contains("?")) "&" else "?"
        if (isMetingStyle(apiBase)) {
            return "$apiBase${sep}server=${item.source}&type=url&id=${URLEncoder.encode(item.urlId, "UTF-8")}" to "mp3"
        }

        for (br in intArrayOf(320, 192, 128)) {
            val reqUrl = "$apiBase${sep}types=url&source=${item.source}&id=${URLEncoder.encode(item.urlId, "UTF-8")}&br=$br"
            try {
                val body = httpGetString(reqUrl, 12_000)
                val obj = JsonParser.parseString(body).asJsonObject
                val u = obj.get("url")?.takeIf { !it.isJsonNull }?.asString?.trim()
                if (!u.isNullOrEmpty() && (u.startsWith("http://") || u.startsWith("https://"))) {
                    return u to inferExtension(u)
                }
            } catch (e: RateLimitException) {
                throw e
            } catch (_: Exception) {
                continue
            }
        }
        throw IllegalStateException("该歌曲暂无可下载的免费音频直链，可尝试切换另一音源（网易云 / JOOX）或其他版本。")
    }

    fun fetchLyrics(apiBase: String, item: OnlineSongItem): LRCLyrics? {
        return try {
            val sep = if (apiBase.contains("?")) "&" else "?"
            val reqUrl = if (isMetingStyle(apiBase)) {
                "$apiBase${sep}server=${item.source}&type=lrc&id=${URLEncoder.encode(item.lyricId, "UTF-8")}"
            } else {
                "$apiBase${sep}types=lyric&source=${item.source}&id=${URLEncoder.encode(item.lyricId, "UTF-8")}"
            }
            val body = httpGetString(reqUrl, 8_000)
            val lrcText = if (body.trimStart().startsWith("{")) {
                val obj = JsonParser.parseString(body).asJsonObject
                obj.get("lyric")?.takeIf { !it.isJsonNull }?.asString
                    ?: obj.get("lrc")?.takeIf { !it.isJsonNull }?.asString
                    ?: ""
            } else {
                body
            }
            if (lrcText.isBlank()) return null
            val parsed = LRCParser.parse(lrcText)
            if (parsed.lines.isEmpty()) null else parsed
        } catch (_: Exception) {
            null
        }
    }

    fun downloadFile(urlStr: String, destFile: File) {
        val conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
            instanceFollowRedirects = true
            connectTimeout = 20_000
            readTimeout = 60_000
            setRequestProperty("User-Agent", "VocalPitchStudio/1.8 (Android)")
        }
        try {
            val code = conn.responseCode
            if (code !in 200..299) throw IllegalStateException("音频下载失败 (HTTP $code)")
            conn.inputStream.use { input ->
                destFile.outputStream().use { output -> input.copyTo(output) }
            }
            if (!destFile.exists() || destFile.length() < 16_384L) {
                throw IllegalStateException("下载到的文件过小或并非有效音频，请切换音源重试")
            }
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
            setRequestProperty("User-Agent", "VocalPitchStudio/1.8 (Android)")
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
