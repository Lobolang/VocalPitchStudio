package com.vocalpitchstudio.app.audio

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import com.vocalpitchstudio.app.model.LRCLyrics
import com.vocalpitchstudio.app.model.NoteBlock
import com.vocalpitchstudio.app.model.PitchFrame
import com.vocalpitchstudio.app.model.PitchMath
import com.vocalpitchstudio.app.model.ReferenceAnalysis
import com.vocalpitchstudio.app.model.SeparationProgress
import com.vocalpitchstudio.app.model.VocalPhrase
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.round
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * Android 纯端侧离线歌曲解码、去伴奏分离与参考人声 F0 制谱引擎：
 * - 使用 Android 原生 MediaExtractor + MediaCodec 解码任意 mp3 / m4a / wav / flac
 * - STFT Mid/Side 软掩码分离出纯人声 vocals.wav 与纯伴奏 accompaniment.wav
 * - 自适应相对静音门限提取参考音高曲线、切分乐句、量化 MIDI 音符块并估算 BPM 与调性
 */
object SongSeparationService {
    private const val N_FFT = 2048
    private const val HOP_SIZE = 512

    fun processImportedSong(
        sourceFile: File,
        songId: String,
        title: String,
        outputDir: File,
        onProgress: (SeparationProgress) -> Unit
    ): Pair<ReferenceAnalysis, LRCLyrics?> {
        outputDir.mkdirs()

        onProgress(SeparationProgress("正在解码本地音频...", 0.08f))
        val (left, right, sampleRate) = decodeToStereoFloat(sourceFile)

        onProgress(SeparationProgress("正在离线过滤背景音乐提取人声...", 0.22f))
        val (vocL, vocR, accL, accR) = separateStereoSTFT(left, right, sampleRate) { frac ->
            onProgress(SeparationProgress("正在离线过滤背景音乐提取人声...", 0.22f + frac * 0.43f))
        }

        onProgress(SeparationProgress("正在保存纯人声与纯伴奏音轨...", 0.68f))
        writeStereoWav(File(outputDir, "vocals.wav"), vocL, vocR, sampleRate)
        writeStereoWav(File(outputDir, "accompaniment.wav"), accL, accR, sampleRate)

        onProgress(SeparationProgress("正在提取原唱参考音高曲线 (F0)...", 0.78f))
        val monoVocal = FloatArray(vocL.size) { i -> 0.5f * (vocL[i] + vocR[i]) }
        val f0Hop = max(1, (sampleRate * 0.01).roundToInt())
        val f0HopSec = f0Hop.toDouble() / sampleRate.toDouble()
        val adaptiveRms = computeAdaptiveVocalRmsThreshold(monoVocal, sampleRate)

        val tracker = RealtimePitchTracker(
            frameSize = 2048,
            clarityThreshold = 0.68,
            rmsDbThreshold = adaptiveRms
        )
        val frames = tracker.extractTrack(monoVocal, sampleRate.toDouble(), f0Hop)

        onProgress(SeparationProgress("正在切分乐句并解析 MP3 内嵌歌词...", 0.92f))
        val duration = vocL.size.toDouble() / sampleRate.toDouble()
        val rawPhrases = segmentPhrases(frames, f0HopSec, lrc = null)
        val embeddedLrc = LRCParser.extractEmbeddedLyricsFromMp3(sourceFile, rawPhrases, duration)
        val finalPhrases = if (embeddedLrc != null) {
            rawPhrases.map { ph -> ph.copy(lyric = embeddedLrc.lyricsInSpan(ph.startTime, ph.endTime)) }
        } else {
            rawPhrases
        }

        val analysis = ReferenceAnalysis(
            songId = songId,
            title = title,
            duration = round(duration * 1000.0) / 1000.0,
            sampleRate = sampleRate,
            hopSeconds = f0HopSec,
            estimatedBpm = estimateBpm(monoVocal, sampleRate),
            estimatedKey = estimateKey(frames),
            separationMode = "dsp_offline",
            frames = frames,
            phrases = finalPhrases
        )

        onProgress(SeparationProgress("制谱完成！", 1.0f))
        return analysis to embeddedLrc
    }

    private fun decodeToStereoFloat(file: File): Triple<FloatArray, FloatArray, Int> {
        val extractor = MediaExtractor()
        extractor.setDataSource(file.absolutePath)
        var trackIndex = -1
        var format: MediaFormat? = null
        for (i in 0 until extractor.trackCount) {
            val f = extractor.getTrackFormat(i)
            val mime = f.getString(MediaFormat.KEY_MIME) ?: continue
            if (mime.startsWith("audio/")) {
                trackIndex = i
                format = f
                break
            }
        }
        require(trackIndex >= 0 && format != null) { "未找到有效音频轨道" }
        extractor.selectTrack(trackIndex)

        val mime = format.getString(MediaFormat.KEY_MIME)!!
        var sampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        var channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)

        val codec = MediaCodec.createDecoderByType(mime)
        codec.configure(format, null, null, 0)
        codec.start()

        val pcmOut = ByteArrayOutputStream(1024 * 1024)
        val info = MediaCodec.BufferInfo()
        var sawInputEOS = false
        var sawOutputEOS = false

        try {
            while (!sawOutputEOS) {
                if (!sawInputEOS) {
                    val inIdx = codec.dequeueInputBuffer(10_000)
                    if (inIdx >= 0) {
                        val buf = codec.getInputBuffer(inIdx)!!
                        val sampleSize = extractor.readSampleData(buf, 0)
                        if (sampleSize < 0) {
                            codec.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            sawInputEOS = true
                        } else {
                            codec.queueInputBuffer(inIdx, 0, sampleSize, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }

                val outIdx = codec.dequeueOutputBuffer(info, 10_000)
                when {
                    outIdx >= 0 -> {
                        val outBuf = codec.getOutputBuffer(outIdx)
                        if (outBuf != null && info.size > 0) {
                            val chunk = ByteArray(info.size)
                            outBuf.position(info.offset)
                            outBuf.get(chunk)
                            pcmOut.write(chunk)
                        }
                        codec.releaseOutputBuffer(outIdx, false)
                        if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                            sawOutputEOS = true
                        }
                    }
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val of = codec.outputFormat
                        if (of.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                            sampleRate = of.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        }
                        if (of.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                            channels = of.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        }
                    }
                }
            }
        } finally {
            codec.stop()
            codec.release()
            extractor.release()
        }

        val rawBytes = pcmOut.toByteArray()
        val shortBuf = ByteBuffer.wrap(rawBytes).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        val totalShorts = shortBuf.remaining()
        val chCount = max(1, channels)
        val frames = totalShorts / chCount
        val left = FloatArray(frames)
        val right = FloatArray(frames)
        val scale = 1.0f / 32768.0f

        for (i in 0 until frames) {
            val l = shortBuf.get(i * chCount) * scale
            val r = if (chCount >= 2) shortBuf.get(i * chCount + 1) * scale else l
            left[i] = l
            right[i] = r
        }
        return Triple(left, right, sampleRate)
    }

    private fun separateStereoSTFT(
        left: FloatArray,
        right: FloatArray,
        sampleRate: Int,
        onProgress: (Float) -> Unit
    ): Array<FloatArray> {
        val total = min(left.size, right.size)
        val numFrames = max(1, (total - N_FFT) / HOP_SIZE + 1)
        val halfN = N_FFT / 2

        val window = DoubleArray(N_FFT) { i -> 0.5 * (1.0 - cos(2.0 * PI * i / (N_FFT - 1))) }
        val freqStep = sampleRate.toDouble() / N_FFT
        val bandWeight = DoubleArray(halfN + 1) { k ->
            val f = k * freqStep
            val inBand = if (f in 90.0..7500.0) 1.0 else 0.05
            val lowTaper = ((f - 85.0) / 80.0).coerceIn(0.0, 1.0)
            inBand * lowTaper
        }

        val outVocL = FloatArray(total)
        val outVocR = FloatArray(total)
        val outAccL = FloatArray(total)
        val outAccR = FloatArray(total)
        val norm = FloatArray(total)

        val reL = DoubleArray(N_FFT)
        val imL = DoubleArray(N_FFT)
        val reR = DoubleArray(N_FFT)
        val imR = DoubleArray(N_FFT)
        val vRe = DoubleArray(N_FFT)
        val vIm = DoubleArray(N_FFT)
        val aReL = DoubleArray(N_FFT)
        val aImL = DoubleArray(N_FFT)
        val aReR = DoubleArray(N_FFT)
        val aImR = DoubleArray(N_FFT)

        for (fIdx in 0 until numFrames) {
            val start = fIdx * HOP_SIZE
            for (i in 0 until N_FFT) {
                val pos = start + i
                reL[i] = if (pos < total) left[pos] * window[i] else 0.0
                reR[i] = if (pos < total) right[pos] * window[i] else 0.0
                imL[i] = 0.0
                imR[i] = 0.0
            }

            FFT.transform(reL, imL, inverse = false)
            FFT.transform(reR, imR, inverse = false)

            for (k in 0..halfN) {
                val midRe = 0.5 * (reL[k] + reR[k])
                val midIm = 0.5 * (imL[k] + imR[k])
                val sideRe = 0.5 * (reL[k] - reR[k])
                val sideIm = 0.5 * (imL[k] - imR[k])
                val magMid = hypot(midRe, midIm)
                val magSide = hypot(sideRe, sideIm)
                val centerRatio = magMid / (magMid + magSide + 1e-8)
                val rawMask = ((centerRatio - 0.58) / 0.36).coerceIn(0.0, 1.0)
                val mask = rawMask * rawMask * bandWeight[k]

                val vr = midRe * mask
                val vi = midIm * mask
                vRe[k] = vr; vIm[k] = vi
                aReL[k] = reL[k] - vr; aImL[k] = imL[k] - vi
                aReR[k] = reR[k] - vr; aImR[k] = imR[k] - vi

                if (k in 1 until halfN) {
                    val mirror = N_FFT - k
                    vRe[mirror] = vr; vIm[mirror] = -vi
                    aReL[mirror] = aReL[k]; aImL[mirror] = -aImL[k]
                    aReR[mirror] = aReR[k]; aImR[mirror] = -aImR[k]
                }
            }

            FFT.transform(vRe, vIm, inverse = true)
            FFT.transform(aReL, aImL, inverse = true)
            FFT.transform(aReR, aImR, inverse = true)

            val copyLen = min(N_FFT, total - start)
            for (i in 0 until copyLen) {
                val w = window[i].toFloat()
                val pos = start + i
                val vVal = vRe[i].toFloat() * w
                outVocL[pos] += vVal
                outVocR[pos] += vVal
                outAccL[pos] += aReL[i].toFloat() * w
                outAccR[pos] += aReR[i].toFloat() * w
                norm[pos] += w * w
            }

            if (fIdx % 60 == 0) onProgress(fIdx.toFloat() / numFrames)
        }

        for (i in 0 until total) {
            val d = max(norm[i], 1e-5f)
            outVocL[i] = (outVocL[i] / d).coerceIn(-1f, 1f)
            outVocR[i] = (outVocR[i] / d).coerceIn(-1f, 1f)
            outAccL[i] = (outAccL[i] / d).coerceIn(-1f, 1f)
            outAccR[i] = (outAccR[i] / d).coerceIn(-1f, 1f)
        }
        onProgress(1.0f)
        return arrayOf(outVocL, outVocR, outAccL, outAccR)
    }

    fun writeStereoWav(file: File, left: FloatArray, right: FloatArray, sampleRate: Int) {
        val count = min(left.size, right.size)
        val dataBytes = count * 4 // 2 channels * 16-bit
        FileOutputStream(file).use { fos ->
            fos.write(buildWavHeader(dataBytes, sampleRate, channels = 2))
            val chunkFrames = 4096
            val buf = ByteBuffer.allocate(chunkFrames * 4).order(ByteOrder.LITTLE_ENDIAN)
            var idx = 0
            while (idx < count) {
                buf.clear()
                val end = min(count, idx + chunkFrames)
                for (i in idx until end) {
                    buf.putShort((left[i].coerceIn(-1f, 1f) * 32767f).toInt().toShort())
                    buf.putShort((right[i].coerceIn(-1f, 1f) * 32767f).toInt().toShort())
                }
                fos.write(buf.array(), 0, (end - idx) * 4)
                idx = end
            }
        }
    }

    fun buildWavHeader(dataSize: Int, sampleRate: Int, channels: Int): ByteArray {
        val byteRate = sampleRate * channels * 2
        val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
        header.put("RIFF".toByteArray(Charsets.US_ASCII))
        header.putInt(36 + dataSize)
        header.put("WAVE".toByteArray(Charsets.US_ASCII))
        header.put("fmt ".toByteArray(Charsets.US_ASCII))
        header.putInt(16)
        header.putShort(1) // PCM
        header.putShort(channels.toShort())
        header.putInt(sampleRate)
        header.putInt(byteRate)
        header.putShort((channels * 2).toShort())
        header.putShort(16)
        header.put("data".toByteArray(Charsets.US_ASCII))
        header.putInt(dataSize)
        return header.array()
    }

    fun computeAdaptiveVocalRmsThreshold(mono: FloatArray, sampleRate: Int): Double {
        val win = max(1, (sampleRate * 0.04).toInt())
        val blocks = mono.size / win
        if (blocks < 5) return -45.0
        val dbs = DoubleArray(blocks)
        for (b in 0 until blocks) {
            var sumSq = 0.0
            val base = b * win
            for (j in 0 until win) {
                val s = mono[base + j].toDouble()
                sumSq += s * s
            }
            dbs[b] = 20.0 * log10(sqrt(sumSq / win + 1e-12) + 1e-12)
        }
        dbs.sort()
        val p95 = dbs[min(dbs.lastIndex, (dbs.size * 0.95).toInt())]
        return (p95 - 26.0).coerceIn(-45.0, -22.0)
    }

    fun quantizeNotes(
        phraseFrames: List<PitchFrame>,
        hopSeconds: Double,
        minNoteDuration: Double = 0.09,
        pitchMergeTolerance: Double = 0.65
    ): List<NoteBlock> {
        val notes = ArrayList<NoteBlock>()
        val bucket = ArrayList<PitchFrame>()

        fun flush() {
            if (bucket.isEmpty()) return
            val startT = bucket.first().time
            val endT = bucket.last().time + hopSeconds
            if (endT - startT >= minNoteDuration) {
                val sortedM = bucket.map { it.midi }.sorted()
                val medianM = sortedM[sortedM.size / 2]
                val meanConf = bucket.map { it.confidence }.average()
                notes.add(
                    NoteBlock(
                        startTime = round(startT * 1000.0) / 1000.0,
                        endTime = round(endT * 1000.0) / 1000.0,
                        midiPitch = round(medianM * 100.0) / 100.0,
                        confidence = round(meanConf * 1000.0) / 1000.0
                    )
                )
            }
            bucket.clear()
        }

        for (fr in phraseFrames) {
            if (!fr.isVoiced || fr.midi <= 0.0) {
                flush()
                continue
            }
            if (bucket.isEmpty()) {
                bucket.add(fr)
                continue
            }
            val recent = bucket.takeLast(5).map { it.midi }.sorted()
            val refM = recent[recent.size / 2]
            if (kotlin.math.abs(fr.midi - refM) <= pitchMergeTolerance) {
                bucket.add(fr)
            } else {
                flush()
                bucket.add(fr)
            }
        }
        flush()
        return notes
    }

    fun segmentPhrases(
        frames: List<PitchFrame>,
        hopSeconds: Double,
        lrc: LRCLyrics? = null,
        minSilenceGap: Double = 0.35,
        minPhraseDuration: Double = 0.45
    ): List<VocalPhrase> {
        val phrases = ArrayList<VocalPhrase>()
        val bucket = ArrayList<PitchFrame>()
        var silenceCount = 0
        val gapFrames = max(1, (minSilenceGap / hopSeconds).roundToInt())

        fun finalizeBucket() {
            val firstV = bucket.indexOfFirst { it.isVoiced }
            val lastV = bucket.indexOfLast { it.isVoiced }
            if (firstV < 0 || lastV < 0) {
                bucket.clear()
                return
            }
            val trimmed = bucket.subList(firstV, lastV + 1)
            val startT = trimmed.first().time
            val endT = trimmed.last().time + hopSeconds
            if (endT - startT >= minPhraseDuration) {
                val notes = quantizeNotes(trimmed, hopSeconds)
                if (notes.isNotEmpty()) {
                    phrases.add(
                        VocalPhrase(
                            index = phrases.size,
                            startTime = round(startT * 1000.0) / 1000.0,
                            endTime = round(endT * 1000.0) / 1000.0,
                            lyric = lrc?.lyricsInSpan(startT, endT) ?: "",
                            notes = notes
                        )
                    )
                }
            }
            bucket.clear()
        }

        for (fr in frames) {
            if (fr.isVoiced) {
                bucket.add(fr)
                silenceCount = 0
            } else if (bucket.isNotEmpty()) {
                bucket.add(fr)
                silenceCount++
                if (silenceCount >= gapFrames) {
                    finalizeBucket()
                    silenceCount = 0
                }
            }
        }
        if (bucket.isNotEmpty()) finalizeBucket()
        return phrases
    }

    fun estimateKey(frames: List<PitchFrame>): String {
        val midis = frames.filter { it.isVoiced && it.midi > 0.0 }.map { it.midi }
        if (midis.size < 10) return "Unknown"
        val hist = DoubleArray(12)
        for (m in midis) {
            val pc = ((m.roundToInt() % 12) + 12) % 12
            hist[pc] += 1.0
        }
        val sum = hist.sum() + 1e-12
        for (i in 0 until 12) hist[i] /= sum

        val major = doubleArrayOf(6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88)
        val minor = doubleArrayOf(6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17)

        fun corr(a: DoubleArray, b: DoubleArray): Double {
            val ma = a.average(); val mb = b.average()
            var num = 0.0; var da = 0.0; var db = 0.0
            for (i in a.indices) {
                val xa = a[i] - ma; val xb = b[i] - mb
                num += xa * xb; da += xa * xa; db += xb * xb
            }
            return num / (sqrt(da * db) + 1e-12)
        }

        var best = Double.NEGATIVE_INFINITY
        var label = "C Major"
        for (root in 0 until 12) {
            val rMaj = DoubleArray(12) { major[(it - root + 12) % 12] }
            val cMaj = corr(hist, rMaj)
            if (cMaj > best) { best = cMaj; label = "${PitchMath.noteNames[root]} Major" }
            val rMin = DoubleArray(12) { minor[(it - root + 12) % 12] }
            val cMin = corr(hist, rMin)
            if (cMin > best) { best = cMin; label = "${PitchMath.noteNames[root]} Minor" }
        }
        return label
    }

    fun estimateBpm(mono: FloatArray, sampleRate: Int): Double {
        val hop = max(1, (sampleRate * 0.01).toInt())
        val count = mono.size / hop
        if (count < 200) return 120.0
        val env = DoubleArray(count)
        for (i in 0 until count) {
            var s2 = 0.0
            val base = i * hop
            for (j in 0 until hop) {
                val v = mono[base + j].toDouble()
                s2 += v * v
            }
            env[i] = sqrt(s2 / hop + 1e-12)
        }
        val onset = DoubleArray(count)
        for (i in 1 until count) onset[i] = max(0.0, env[i] - env[i - 1])
        val mean = onset.average()
        for (i in 0 until count) onset[i] -= mean

        val fps = 100.0
        val minLag = (fps * 60.0 / 180.0).toInt()
        val maxLag = min(count / 2, (fps * 60.0 / 60.0).toInt())
        if (minLag >= maxLag) return 120.0

        var bestLag = minLag
        var bestVal = Double.NEGATIVE_INFINITY
        for (lag in minLag until maxLag) {
            var dot = 0.0
            for (i in 0 until (count - lag)) dot += onset[i] * onset[i + lag]
            if (dot > bestVal) { bestVal = dot; bestLag = lag }
        }
        return round((60.0 * fps / max(1, bestLag)) * 10.0) / 10.0
    }
}
