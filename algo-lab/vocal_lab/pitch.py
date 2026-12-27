"""
高精度实时/离线音高追踪与乐句制谱模块（与 iOS RealtimePitchTracker.swift 数学等价）：
- 采用 McLeod Pitch Method (MPM) 基于 FFT 快速计算归一化平方差函数 (NSDF)
- 抛物线插值获得亚采样级基频精度（< 1 音分）
- VAD 门限 + 八度防跳变滤波 + 中值平滑
- 自动乐句切分 (Phrase Segmentation) 与 KTV 音符条块量化 (Note Quantization)
"""

from __future__ import annotations

import math
from typing import List, Optional, Tuple

import numpy as np

from .lrc import LRCLyrics
from .models import NoteBlock, PitchFrame, ReferenceAnalysis, VocalPhrase

NOTE_NAMES = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]


def freq_to_midi(freq: float) -> float:
    if freq <= 0.0:
        return 0.0
    return 69.0 + 12.0 * math.log2(freq / 440.0)


def midi_to_freq(midi: float) -> float:
    if midi <= 0.0:
        return 0.0
    return 440.0 * (2.0 ** ((midi - 69.0) / 12.0))


def midi_to_note_name(midi: float) -> str:
    if midi <= 0.0:
        return "--"
    rounded = int(round(midi))
    octave = (rounded // 12) - 1
    note = NOTE_NAMES[rounded % 12]
    return f"{note}{octave}"


def _parabolic_interpolation(array: np.ndarray, idx: int) -> Tuple[float, float]:
    """三点抛物线插值，精确定位峰值横纵坐标。"""
    if idx <= 0 or idx >= len(array) - 1:
        return float(idx), float(array[idx])
    y0, y1, y2 = float(array[idx - 1]), float(array[idx]), float(array[idx + 1])
    denom = y0 - 2.0 * y1 + y2
    if abs(denom) < 1e-12:
        return float(idx), y1
    delta = 0.5 * (y0 - y2) / denom
    delta = max(-0.5, min(0.5, delta))
    peak_x = idx + delta
    peak_y = y1 - 0.25 * (y0 - y2) * delta
    return peak_x, peak_y


def mpm_pitch_frame(
    frame: np.ndarray,
    sample_rate: int,
    min_freq: float = 75.0,
    max_freq: float = 1150.0,
    clarity_threshold: float = 0.72,
    rms_db_threshold: float = -45.0,
) -> Tuple[float, float, float, bool]:
    """
    对单帧单声道 PCM 执行 MPM 音高检测。
    返回: (frequency_hz, confidence, rms_db, is_voiced)
    """
    n = len(frame)
    rms = float(np.sqrt(np.mean(frame * frame) + 1e-12))
    rms_db = 20.0 * math.log10(rms + 1e-12)

    if rms_db < rms_db_threshold:
        return 0.0, 0.0, rms_db, False

    # 去直流分量
    x = frame - np.mean(frame)
    # 能量过低直接返回
    if float(np.dot(x, x)) < 1e-9:
        return 0.0, 0.0, rms_db, False

    # 利用 FFT 快速计算自相关 r(tau)
    n_fft = 1 << (2 * n - 1).bit_length()
    spec = np.fft.rfft(x, n=n_fft)
    acf = np.fft.irfft(spec * np.conj(spec), n=n_fft)[:n]

    # 计算累积能量和 m(tau) = sum(x[0..n-1-tau]^2) + sum(x[tau..n-1]^2)
    sq = x * x
    cumsum_sq = np.cumsum(sq)
    total_sq = cumsum_sq[-1]
    taus = np.arange(n)
    # tau=0 -> m=2*total_sq; tau>0 -> (total_sq - cumsum[tau-1]) + cumsum[n-1-tau]
    m = np.empty(n, dtype=np.float64)
    m[0] = 2.0 * total_sq
    m[1:] = (total_sq - cumsum_sq[:-1]) + cumsum_sq[n - 2 :: -1]

    nsdf = np.where(m > 1e-12, 2.0 * acf / m, 0.0)

    min_tau = max(2, int(sample_rate / max_freq))
    max_tau = min(n // 2, int(sample_rate / min_freq))
    if min_tau >= max_tau:
        return 0.0, 0.0, rms_db, False

    # 按 MPM 论文：从第一个负过零点之后收集每个正波瓣的最大峰 (Key Maxima)
    key_maxima: List[Tuple[int, float]] = []
    pos = False
    cur_max_idx = -1
    cur_max_val = -1.0

    # 先找到 tau >= 1 之后的第一个 <= 0 的点
    start_search = 1
    while start_search < max_tau and nsdf[start_search] > 0:
        start_search += 1

    for tau in range(max(start_search, 1), max_tau):
        val = float(nsdf[tau])
        if val > 0.0:
            if not pos:
                pos = True
                cur_max_idx = tau
                cur_max_val = val
            elif val > cur_max_val:
                cur_max_idx = tau
                cur_max_val = val
        elif pos:
            if cur_max_idx >= min_tau:
                key_maxima.append((cur_max_idx, cur_max_val))
            pos = False
            cur_max_idx = -1
            cur_max_val = -1.0

    if pos and cur_max_idx >= min_tau:
        key_maxima.append((cur_max_idx, cur_max_val))

    if not key_maxima:
        return 0.0, 0.0, rms_db, False

    # 选取 SWIPE + MPM 联合最高分主峰（同时抑制弱基频 +12 二次谐波与合唱/贝斯 -12/-19/-24 次谐波）
    n_max = max(val for _, val in key_maxima)
    if n_max < clarity_threshold:
        return 0.0, float(max(0.0, n_max)), rms_db, False

    bin_hz = sample_rate / float(n_fft)
    max_spec_bin = min(len(spec) - 1, int(4800.0 / bin_hz) + 2)
    amp_spec = np.abs(spec[: max_spec_bin + 1])
    min_spec_bin = max(1, int(min_freq / bin_hz))
    max_spec_amp = float(np.max(amp_spec[min_spec_bin:])) + 1e-12

    def peak_amp(freq_hz: float) -> float:
        if freq_hz <= 0.0 or freq_hz >= 4800.0:
            return 0.0
        center = freq_hz / bin_hz
        tol_bins = max(1.5, (freq_hz * 0.042) / bin_hz)
        lo = max(1, int(math.floor(center - tol_bins)))
        hi = min(max_spec_bin, int(math.ceil(center + tol_bins)))
        if lo > hi:
            return 0.0
        return float(np.max(amp_spec[lo : hi + 1])) / max_spec_amp

    h_weights = (1.00, 0.68, 0.52, 0.42, 0.35, 0.30)
    hh_weights = (0.95, 0.65, 0.48)

    def swipe_score(f_hz: float) -> float:
        num_h = den_h = 0.0
        h_amps = [0.0] * 6
        for idx, w in enumerate(h_weights):
            hf = (idx + 1) * f_hz
            if hf >= 4600.0:
                break
            a = peak_amp(hf)
            h_amps[idx] = a
            num_h += w * a
            den_h += w
        harm = num_h / max(1e-9, den_h)

        a1, a2, a3, a4, a5, a6 = h_amps
        odd_sum = a1 + a3 + a5
        even_sum = a2 + a4 + a6
        phantom_penalty = 0.0
        if even_sum > 0.35 and a1 < 0.26 * max(a2, 1e-6):
            odd_even_ratio = odd_sum / max(even_sum, 1e-6)
            if odd_even_ratio < 0.32 and not (a3 >= 0.15 and a5 >= 0.10):
                phantom_penalty = 0.28 + (0.32 - odd_even_ratio) * 0.85
        elif a1 < 0.06 and not (a3 >= 0.12 and a5 >= 0.10):
            phantom_penalty = 0.25

        hh_vals = [0.0] * 3
        num_hh = den_hh = 0.0
        for idx, w in enumerate(hh_weights):
            hhf = (idx + 0.5) * f_hz
            if hhf < min_freq * 0.6 or hhf >= 4600.0:
                continue
            a = peak_amp(hhf)
            hh_vals[idx] = a
            num_hh += w * a
            den_hh += w
        half_harm = (num_hh / den_hh) if den_hh > 0.0 else 0.0
        if hh_vals[0] < 0.18 * max(a1, 0.5) and not (hh_vals[1] >= 0.15 and hh_vals[2] >= 0.10):
            half_harm *= 0.20
        return harm - 0.55 * half_harm - phantom_penalty

    anchor = next((p for p in key_maxima if p[1] >= 0.84 * n_max), key_maxima[0])
    best_peak = max(key_maxima, key=lambda x: x[1])
    cand_map = {anchor[0]: anchor, best_peak[0]: best_peak}
    for p in key_maxima:
        if p[1] >= 0.72 * n_max:
            cand_map[p[0]] = p
    for base in (anchor, best_peak):
        for mult in (0.25, 1.0 / 3.0, 0.5, 2.0):
            t_tau = base[0] * mult
            if min_tau <= t_tau < max_tau:
                tol = max(2, round(t_tau * 0.065))
                near = [p for p in key_maxima if abs(p[0] - t_tau) <= tol and p[1] >= 0.58 * n_max]
                if near:
                    best_n = max(near, key=lambda x: x[1])
                    cand_map[best_n[0]] = best_n

    chosen_idx, chosen_val = anchor
    best_total = -1e9
    for c_tau, c_val in cand_map.values():
        f_c = sample_rate / float(c_tau)
        if f_c < min_freq or f_c > max_freq:
            continue
        total = 0.42 * (c_val / n_max) + 0.58 * swipe_score(f_c)
        if total > best_total:
            best_total = total
            chosen_idx, chosen_val = c_tau, c_val

    refined_tau, refined_clarity = _parabolic_interpolation(nsdf, chosen_idx)
    if refined_tau <= 0:
        return 0.0, 0.0, rms_db, False

    freq = float(sample_rate / refined_tau)
    if freq < min_freq or freq > max_freq:
        return 0.0, float(refined_clarity), rms_db, False
    if freq > 880.0 and refined_clarity < max(0.62, clarity_threshold + 0.14):
        return 0.0, float(refined_clarity), rms_db, False

    return freq, float(min(1.0, max(0.0, refined_clarity))), rms_db, True


def _suppress_octave_jumps_and_smooth(frames: List[PitchFrame]) -> List[PitchFrame]:
    """抑制偶发单帧八度跳变并做 3 帧中值滤波，输出平滑稳定的音高曲线。"""
    n = len(frames)
    if n < 3:
        return frames

    # Step 1: 八度跳变纠偏
    prev_midi: Optional[float] = None
    unvoiced_gap = 0
    for fr in frames:
        if not fr.is_voiced or fr.midi <= 0:
            unvoiced_gap += 1
            if unvoiced_gap > 6:
                prev_midi = None
            continue

        if prev_midi is not None and unvoiced_gap <= 4:
            diff = fr.midi - prev_midi
            if abs(diff - 12.0) < 1.2 and fr.confidence < 0.95:
                fr.midi -= 12.0
                fr.frequency = midi_to_freq(fr.midi)
            elif abs(diff + 12.0) < 1.2 and fr.confidence < 0.95:
                fr.midi += 12.0
                fr.frequency = midi_to_freq(fr.midi)

        prev_midi = fr.midi
        unvoiced_gap = 0

    # Step 2: 3 帧中值滤波（仅在相邻均为有声帧时）
    smoothed = [fr.midi for fr in frames]
    for i in range(1, n - 1):
        if frames[i - 1].is_voiced and frames[i].is_voiced and frames[i + 1].is_voiced:
            tri = sorted([frames[i - 1].midi, frames[i].midi, frames[i + 1].midi])
            smoothed[i] = tri[1]

    for i, fr in enumerate(frames):
        if fr.is_voiced:
            fr.midi = smoothed[i]
            fr.frequency = midi_to_freq(fr.midi)

    return frames


def extract_pitch_track(
    audio: np.ndarray,
    sample_rate: int,
    frame_size: int = 2048,
    hop_size: int = 441,
    min_freq: float = 75.0,
    max_freq: float = 1150.0,
    clarity_threshold: float = 0.72,
    rms_db_threshold: float = -45.0,
) -> List[PitchFrame]:
    """对整段音频提取逐帧 F0 曲线（默认 44.1kHz 下 hop=441 即严格 10ms 一帧）。"""
    if audio.ndim == 2:
        mono = np.mean(audio, axis=1).astype(np.float64)
    else:
        mono = audio.astype(np.float64)

    frames: List[PitchFrame] = []
    num_samples = len(mono)
    if num_samples < frame_size:
        mono = np.pad(mono, (0, frame_size - num_samples))
        num_samples = len(mono)

    for start in range(0, num_samples - frame_size + 1, hop_size):
        seg = mono[start : start + frame_size]
        center_time = (start + frame_size * 0.5) / float(sample_rate)
        freq, conf, rms_db, voiced = mpm_pitch_frame(
            seg,
            sample_rate=sample_rate,
            min_freq=min_freq,
            max_freq=max_freq,
            clarity_threshold=clarity_threshold,
            rms_db_threshold=rms_db_threshold,
        )
        midi = freq_to_midi(freq) if voiced else 0.0
        frames.append(
            PitchFrame(
                time=center_time,
                frequency=freq,
                midi=midi,
                confidence=conf,
                rms_db=rms_db,
                is_voiced=voiced,
            )
        )

    return _suppress_octave_jumps_and_smooth(frames)


def quantize_notes_in_phrase(
    phrase_frames: List[PitchFrame],
    hop_seconds: float,
    min_note_duration: float = 0.09,
    pitch_merge_tolerance: float = 0.65,
) -> List[NoteBlock]:
    """将乐句内连续 F0 帧聚类拟合为平稳的 KTV 音符条块。"""
    notes: List[NoteBlock] = []
    cur_frames: List[PitchFrame] = []

    def flush() -> None:
        if not cur_frames:
            return
        start_t = cur_frames[0].time
        end_t = cur_frames[-1].time + hop_seconds
        if end_t - start_t >= min_note_duration:
            midis = [f.midi for f in cur_frames]
            median_midi = float(np.median(midis))
            mean_conf = float(np.mean([f.confidence for f in cur_frames]))
            notes.append(
                NoteBlock(
                    start_time=round(start_t, 4),
                    end_time=round(end_t, 4),
                    midi_pitch=round(median_midi, 2),
                    confidence=round(mean_conf, 3),
                )
            )
        cur_frames.clear()

    for fr in phrase_frames:
        if not fr.is_voiced or fr.midi <= 0:
            flush()
            continue
        if not cur_frames:
            cur_frames.append(fr)
            continue
        ref_midi = float(np.median([f.midi for f in cur_frames[-5:]]))
        if abs(fr.midi - ref_midi) <= pitch_merge_tolerance:
            cur_frames.append(fr)
        else:
            flush()
            cur_frames.append(fr)

    flush()
    return notes


def segment_phrases(
    frames: List[PitchFrame],
    hop_seconds: float,
    lrc: Optional[LRCLyrics] = None,
    min_silence_gap: float = 0.35,
    min_phrase_duration: float = 0.45,
) -> List[VocalPhrase]:
    """根据静音间隔（> 350ms）自动切分乐句，并可关联 .lrc 歌词字幕。"""
    phrases: List[VocalPhrase] = []
    cur_bucket: List[PitchFrame] = []
    silence_frames = 0
    gap_threshold_frames = max(1, int(round(min_silence_gap / hop_seconds)))

    def finalize_bucket() -> None:
        # 去除首尾静音帧
        voiced_indices = [i for i, f in enumerate(cur_bucket) if f.is_voiced]
        if not voiced_indices:
            cur_bucket.clear()
            return
        trimmed = cur_bucket[voiced_indices[0] : voiced_indices[-1] + 1]
        start_t = trimmed[0].time
        end_t = trimmed[-1].time + hop_seconds
        if end_t - start_t >= min_phrase_duration:
            notes = quantize_notes_in_phrase(trimmed, hop_seconds=hop_seconds)
            if notes:
                lyric_text = lrc.lyrics_for_span(start_t, end_t) if lrc else ""
                phrases.append(
                    VocalPhrase(
                        index=len(phrases),
                        start_time=round(start_t, 4),
                        end_time=round(end_t, 4),
                        lyric=lyric_text,
                        notes=notes,
                    )
                )
        cur_bucket.clear()

    for fr in frames:
        if fr.is_voiced:
            cur_bucket.append(fr)
            silence_frames = 0
        else:
            if cur_bucket:
                cur_bucket.append(fr)
                silence_frames += 1
                if silence_frames >= gap_threshold_frames:
                    finalize_bucket()
                    silence_frames = 0

    if cur_bucket:
        finalize_bucket()

    return phrases


def estimate_key_from_frames(frames: List[PitchFrame]) -> str:
    """使用简化 Krumhansl-Schmuckler 音级轮廓估算歌曲主调。"""
    voiced_midis = [f.midi for f in frames if f.is_voiced and f.midi > 0]
    if len(voiced_midis) < 10:
        return "Unknown"

    hist = np.zeros(12, dtype=np.float64)
    for m in voiced_midis:
        pc = int(round(m)) % 12
        hist[pc] += 1.0
    hist /= np.sum(hist) + 1e-12

    major_profile = np.array([6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88])
    minor_profile = np.array([6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17])

    best_score = -1e9
    best_label = "C Major"
    for root in range(12):
        maj_corr = float(np.corrcoef(hist, np.roll(major_profile, root))[0, 1])
        if maj_corr > best_score:
            best_score = maj_corr
            best_label = f"{NOTE_NAMES[root]} Major"
        min_corr = float(np.corrcoef(hist, np.roll(minor_profile, root))[0, 1])
        if min_corr > best_score:
            best_score = min_corr
            best_label = f"{NOTE_NAMES[root]} Minor"

    return best_label


def estimate_bpm_from_audio(audio: np.ndarray, sample_rate: int) -> float:
    """轻量级能量包络自相关 BPM 估算（无外部 librosa 依赖也可运行）。"""
    mono = np.mean(audio, axis=1) if audio.ndim == 2 else audio
    hop = max(1, int(sample_rate * 0.01))  # 10ms
    num_frames = len(mono) // hop
    if num_frames < 200:
        return 120.0

    trimmed = mono[: num_frames * hop].reshape(num_frames, hop)
    env = np.sqrt(np.mean(trimmed * trimmed, axis=1) + 1e-12)
    onset = np.maximum(0.0, np.diff(env, prepend=env[0]))
    onset -= np.mean(onset)
    if float(np.dot(onset, onset)) < 1e-9:
        return 120.0

    acf = np.correlate(onset, onset, mode="full")[len(onset) - 1 :]
    # 搜寻 60 - 180 BPM -> 对应 lag 0.333s - 1.0s
    fps = 100.0
    min_lag = int(fps * 60.0 / 180.0)
    max_lag = min(len(acf) - 1, int(fps * 60.0 / 60.0))
    if min_lag >= max_lag:
        return 120.0
    best_lag = int(min_lag + np.argmax(acf[min_lag:max_lag]))
    return round(60.0 * fps / max(1, best_lag), 1)


def build_reference_analysis(
    song_id: str,
    title: str,
    vocal_audio: np.ndarray,
    sample_rate: int,
    separation_mode: str = "dsp_fallback",
    lrc: Optional[LRCLyrics] = None,
) -> ReferenceAnalysis:
    """从纯人声轨生成完整的参考音高、乐句切分与 MIDI 音符块结构。"""
    hop_size = max(1, int(round(sample_rate * 0.01)))  # 10ms
    hop_seconds = hop_size / float(sample_rate)
    duration = len(vocal_audio) / float(sample_rate)

    # 自适应相对静音门限：过滤去伴奏后静音间奏处比主唱低 >26dB 的残余伴奏泄漏
    mono = np.mean(vocal_audio, axis=1) if vocal_audio.ndim == 2 else vocal_audio
    win = max(1, int(sample_rate * 0.04))
    num_blocks = len(mono) // win
    if num_blocks >= 5:
        blocks = mono[: num_blocks * win].reshape(num_blocks, win)
        block_db = 20.0 * np.log10(np.sqrt(np.mean(blocks * blocks, axis=1) + 1e-12) + 1e-12)
        p95_db = float(np.percentile(block_db, 95))
        adaptive_rms_db = max(-45.0, min(-22.0, p95_db - 26.0))
    else:
        adaptive_rms_db = -45.0

    frames = extract_pitch_track(
        vocal_audio,
        sample_rate=sample_rate,
        frame_size=2048,
        hop_size=hop_size,
        rms_db_threshold=adaptive_rms_db,
    )
    phrases = segment_phrases(frames, hop_seconds=hop_seconds, lrc=lrc)
    est_key = estimate_key_from_frames(frames)
    est_bpm = estimate_bpm_from_audio(vocal_audio, sample_rate)

    return ReferenceAnalysis(
        song_id=song_id,
        title=title,
        duration=round(duration, 3),
        sample_rate=sample_rate,
        hop_seconds=round(hop_seconds, 5),
        estimated_bpm=est_bpm,
        estimated_key=est_key,
        separation_mode=separation_mode,
        frames=frames,
        phrases=phrases,
    )
