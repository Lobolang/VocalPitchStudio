package com.vocalpitchstudio.app.audio

import android.content.Context
import com.google.gson.JsonParser
import com.vocalpitchstudio.app.model.LRCLine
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
    KUWO("kuwo", "酷我"),
    JOOX("joox", "JOOX")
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
        count: Int = 25,
        page: Int = 1,
        useCustomApi: Boolean = false
    ): List<OnlineSongItem> {
        val q = keyword.trim()
        if (q.isEmpty()) return emptyList()
        val safePage = maxOf(1, page)
        val enc = URLEncoder.encode(q, "UTF-8")

        // 1. 网易云 / 酷我默认优先直连国内官方接口，支持每页 25 条翻页，零 TLS 报错
        if (source == OnlineMusicSource.NETEASE && !useCustomApi) {
            val offset = (safePage - 1) * count
            val direct = runCatching {
                val body = httpGetString("https://music.163.com/api/cloudsearch/pc?s=$enc&type=1&limit=$count&offset=$offset", 10_000)
                parseNeteaseCloudSearchJson(body)
            }.getOrDefault(emptyList())
            if (direct.isNotEmpty()) return direct
        }
        if (source == OnlineMusicSource.KUWO && !useCustomApi) {
            val kuwo = runCatching {
                val rn = maxOf(count + 6, 30)
                val pn = safePage - 1
                val body = httpGetString("https://search.kuwo.cn/r.s?all=$enc&ft=music&rformat=json&encoding=utf8&rn=$rn&pn=$pn", 10_000)
                parseKuwoSearchText(body).take(count)
            }.getOrDefault(emptyList())
            if (kuwo.isNotEmpty()) return kuwo
        }

        // 2. 自定义接口优先
        if (useCustomApi) {
            val sep = if (apiBase.contains("?")) "&" else "?"
            val reqUrl = if (isMetingStyle(apiBase)) {
                "$apiBase${sep}server=${source.apiValue}&type=search&id=$enc"
            } else {
                "$apiBase${sep}types=search&source=${source.apiValue}&name=$enc&count=$count&pages=$safePage"
            }
            val body = httpGetString(reqUrl, 12_000)
            return parseSearchJson(body, source.apiValue)
        }

        // 3. JOOX 或兜底走 GDStudio
        return try {
            val reqUrl = "$GDSTUDIO_API_URL?types=search&source=${source.apiValue}&name=$enc&count=$count&pages=$safePage"
            val body = httpGetString(reqUrl, 10_000)
            parseSearchJson(body, source.apiValue)
        } catch (e: Exception) {
            throw IllegalStateException("当前网络直连海外 ${source.displayName} 受限，请切换左侧「网易云 / 酷我」即可直接搜歌！")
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

    /** 解析酷我单引号 JSON 搜索结果，并自动过滤 <60s 彩铃片段与 HTML 实体 */
    fun parseKuwoSearchText(text: String): List<OnlineSongItem> {
        val markerIdx = text.indexOf("'abslist':[").takeIf { it >= 0 }
            ?: text.indexOf("\"abslist\":[").takeIf { it >= 0 }
            ?: return emptyList()
        val body = text.substring(markerIdx + 11)
        val items = ArrayList<OnlineSongItem>()
        var depth = 0
        var inSingleQuote = false
        var objStart = -1

        for (i in body.indices) {
            val ch = body[i]
            if (ch == '\'' && (i == 0 || body[i - 1] != '\\')) {
                inSingleQuote = !inSingleQuote
            } else if (!inSingleQuote) {
                when (ch) {
                    '{' -> {
                        if (depth == 0) objStart = i
                        depth++
                    }
                    '}' -> {
                        depth--
                        if (depth == 0 && objStart >= 0) {
                            val block = body.substring(objStart, i + 1)
                            parseKuwoItemBlock(block, items.size)?.let { items.add(it) }
                            objStart = -1
                        }
                    }
                    ']' -> if (depth == 0) break
                }
            }
        }
        return items
    }

    private fun parseKuwoItemBlock(block: String, index: Int): OnlineSongItem? {
        fun extractField(key: String): String {
            val token = "'$key':'"
            val start = block.indexOf(token)
            if (start < 0) return ""
            val valStart = start + token.length
            val sb = StringBuilder()
            var i = valStart
            while (i < block.length && block[i] != '\'') {
                sb.append(block[i])
                i++
            }
            return decodeHtmlEntities(sb.toString()).trim()
        }

        val name = extractField("NAME")
        if (name.isEmpty()) return null
        var rid = extractField("DC_TARGETID")
        if (rid.isEmpty()) rid = extractField("MUSICRID").removePrefix("MUSIC_")
        if (rid.isEmpty()) return null

        val dur = extractField("DURATION").toIntOrNull()
        if (dur != null && dur in 1..59) return null

        val artist = extractField("ARTIST").ifEmpty { "未知歌手" }
        val album = extractField("ALBUM")
        return OnlineSongItem("kuwo-$rid-$index", name, artist, album, rid, rid, "kuwo", null)
    }

    private fun decodeHtmlEntities(s: String): String =
        s.replace("&nbsp;", " ")
            .replace("&amp;", "&")
            .replace("&apos;", "'")
            .replace("&quot;", "\"")
            .replace("&#39;", "'")

    private fun resolveKuwoAudioUrls(rid: String): List<Pair<String, String>> {
        val out = ArrayList<Pair<String, String>>()
        for (br in listOf("320kmp3", "128kmp3")) {
            val req = "https://mobi.kuwo.cn/mobi.s?f=web&source=kwplayercar_ar_6.0.0.9_B_jiakong_vh.apk&from=pc&type=convert_url_with_sign&br=$br&rid=$rid"
            runCatching {
                val body = httpGetString(req, 8_000)
                val dataObj = JsonParser.parseString(body).asJsonObject.getAsJsonObject("data")
                val u = dataObj?.get("url")?.takeIf { !it.isJsonNull }?.asString?.trim().orEmpty()
                val dur = dataObj?.get("duration")?.takeIf { !it.isJsonNull }?.asInt ?: 120
                if (u.startsWith("http") && dur >= 45) {
                    out.add(u to inferExtension(u))
                }
            }
        }
        runCatching {
            val anti = "http://antiserver.kuwo.cn/anti.s?type=convert_url&rid=MUSIC_$rid&format=mp3&response=url"
            val u = httpGetString(anti, 8_000).trim()
            if (u.startsWith("http")) {
                out.add(u to inferExtension(u))
            }
        }
        return out
    }

    fun parseKuwoLyricJson(jsonStr: String): LRCLyrics? {
        return try {
            val list = JsonParser.parseString(jsonStr).asJsonObject
                .getAsJsonObject("data")?.getAsJsonArray("lrclist") ?: return null
            val lines = ArrayList<LRCLine>(list.size())
            for (elem in list) {
                val obj = elem.asJsonObject
                val t = obj.get("time")?.takeIf { !it.isJsonNull }?.asString?.toDoubleOrNull() ?: continue
                val txt = decodeHtmlEntities(obj.get("lineLyric")?.takeIf { !it.isJsonNull }?.asString ?: "").trim()
                if (txt.isNotEmpty()) lines.add(LRCLine(t, txt))
            }
            if (lines.isEmpty()) null else LRCLyrics(lines = lines.sortedBy { it.time })
        } catch (_: Exception) {
            null
        }
    }

    @Volatile
    private var activeConnection: HttpURLConnection? = null

    /** 立即断开正在进行的下载 HTTP 连接，确保点击「暂停保留」毫秒级生效不卡死 */
    fun abortActiveDownloads() {
        val conn = activeConnection
        activeConnection = null
        if (conn != null) {
            Thread { runCatching { conn.disconnect() } }.start()
        }
    }

    /** 多节点容灾下载高清完整音频（支持 HTTP Range 断点续传与字节进度；取消/断网时绝不删 `.part` 缓存！） */
    fun downloadBestAudio(
        apiBase: String,
        useCustomApi: Boolean,
        item: OnlineSongItem,
        dir: File,
        isCancelled: () -> Boolean = { Thread.currentThread().isInterrupted },
        onProgress: ((Long, Long?) -> Unit)? = null
    ): File {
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
        } else if (item.source == "kuwo") {
            candidates.addAll(resolveKuwoAudioUrls(item.urlId))
        }
        if ((item.source != "netease" && item.source != "kuwo") || candidates.isEmpty()) {
            resolveGDStudioUrl(GDSTUDIO_API_URL, item)?.let { candidates.add(it) }
        }

        var fallbackSmall: File? = null
        var fallbackSize = 0L

        for ((idx, pair) in candidates.withIndex()) {
            if (isCancelled()) throw kotlinx.coroutines.CancellationException("download cancelled")
            val (u, ext) = pair
            val part = File(dir, "cand_$idx.$ext.part")
            val tmp = File(dir, "cand_$idx.$ext")
            try {
                val (size, ok) = downloadSingleAudioResumable(u, tmp, part, isCancelled, onProgress)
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
                    part.delete()
                }
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (_: Throwable) {
                if (isCancelled()) throw kotlinx.coroutines.CancellationException("download cancelled")
                if (part.exists() && part.length() < 65_536L) part.delete()
                tmp.delete()
            }
        }

        if (isCancelled()) throw kotlinx.coroutines.CancellationException("download cancelled")

        if (fallbackSmall == null && item.source == "netease") {
            resolveGDStudioUrl(GDSTUDIO_API_URL, item)?.let { (u, ext) ->
                if (isCancelled()) throw kotlinx.coroutines.CancellationException("download cancelled")
                val part = File(dir, "cand_gd.$ext.part")
                val tmp = File(dir, "cand_gd.$ext")
                val res = try {
                    downloadSingleAudioResumable(u, tmp, part, isCancelled, onProgress)
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (_: Throwable) {
                    if (isCancelled()) throw kotlinx.coroutines.CancellationException("download cancelled")
                    null
                }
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
        if (item.source == "kuwo") {
            val kw = runCatching {
                val body = httpGetString("https://kuwo.cn/openapi/v1/www/lyric/getlyric?musicId=${URLEncoder.encode(item.lyricId, "UTF-8")}", 8_000)
                parseKuwoLyricJson(body)
            }.getOrNull()
            if (kw != null) return kw
        }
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

    fun downloadFile(
        urlStr: String,
        destFile: File,
        partFile: File = File(destFile.parentFile, "${destFile.name}.part"),
        isCancelled: () -> Boolean = { Thread.currentThread().isInterrupted },
        onProgress: ((Long, Long?) -> Unit)? = null
    ) {
        val (size, ok) = downloadSingleAudioResumable(urlStr, destFile, partFile, isCancelled, onProgress)
        if (!ok || size < 16_384L) {
            throw IllegalStateException("下载到的文件过小或并非有效音频，请切换音源重试")
        }
    }

    fun downloadSingleAudioResumable(
        urlStr: String,
        destFile: File,
        partFile: File,
        isCancelled: () -> Boolean = { Thread.currentThread().isInterrupted },
        onProgress: ((Long, Long?) -> Unit)? = null
    ): Pair<Long, Boolean> {
        if (isCancelled()) throw kotlinx.coroutines.CancellationException("download cancelled")
        val existing = if (partFile.exists()) partFile.length() else 0L
        val conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
            instanceFollowRedirects = true
            connectTimeout = 15_000
            readTimeout = 45_000
            setRequestProperty("User-Agent", "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36")
            if (existing > 0L) {
                setRequestProperty("Range", "bytes=$existing-")
            }
        }
        activeConnection = conn
        return try {
            val code = conn.responseCode
            if (isCancelled()) throw kotlinx.coroutines.CancellationException("download cancelled")
            val alreadyDone = (code == 416 && existing >= 16_384L)
            if (!alreadyDone) {
                if (code != 200 && code != 206) return 0L to false
                val ct = (conn.contentType ?: "").lowercase()
                if (ct.contains("text/html") || ct.contains("application/json")) {
                    partFile.delete()
                    return 0L to false
                }
                val isResuming = (code == 206 && existing > 0L)
                var totalExpected: Long? = if (conn.contentLengthLong > 0L) conn.contentLengthLong else null
                if (isResuming) {
                    val cr = conn.getHeaderField("Content-Range")
                    val slash = cr?.lastIndexOf('/') ?: -1
                    val parsedTotal = if (slash >= 0) cr!!.substring(slash + 1).trim().toLongOrNull() else null
                    totalExpected = when {
                        parsedTotal != null && parsedTotal > 0L -> parsedTotal
                        totalExpected != null -> existing + totalExpected
                        else -> null
                    }
                }
                var downloaded = if (isResuming) existing else 0L
                onProgress?.invoke(downloaded, totalExpected)
                conn.inputStream.use { input ->
                    java.io.FileOutputStream(partFile, isResuming).use { output ->
                        val buf = ByteArray(32768)
                        while (true) {
                            if (isCancelled()) throw kotlinx.coroutines.CancellationException("download cancelled")
                            val r = input.read(buf)
                            if (r <= 0) break
                            output.write(buf, 0, r)
                            downloaded += r
                            onProgress?.invoke(downloaded, totalExpected)
                        }
                    }
                }
            }
            val size = partFile.length()
            if (size < 16_384L) {
                partFile.delete()
                return size to false
            }
            val head = ByteArray(32)
            val read = partFile.inputStream().use { it.read(head) }
            if (read > 0) {
                val headStr = String(head, 0, read, Charsets.UTF_8).trimStart().lowercase()
                if (headStr.startsWith("<html") || headStr.startsWith("<!doctype") || headStr.startsWith("{")) {
                    partFile.delete()
                    return 0L to false
                }
            }
            if (destFile.exists()) destFile.delete()
            if (!partFile.renameTo(destFile)) {
                partFile.copyTo(destFile, overwrite = true)
                partFile.delete()
            }
            size to true
        } catch (ce: kotlinx.coroutines.CancellationException) {
            throw ce
        } catch (e: Throwable) {
            if (isCancelled()) throw kotlinx.coroutines.CancellationException("download cancelled")
            throw e
        } finally {
            if (activeConnection === conn) activeConnection = null
            runCatching { conn.disconnect() }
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
