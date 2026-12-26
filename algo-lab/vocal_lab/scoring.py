"""
魅 KTV 式多维唱功评分引擎（与 iOS Swift VocalScoringEngine.swift 保持严格数学一致）：

6 大维度权重：
- 音准 (Pitch):            35%
- 节奏 (Rhythm):           20%
- 气息与稳音 (Breath):      15%
- 表现力与情感 (Expression): 10%
- 声乐技巧 (Techniques):    10%
- 完整度 (Completeness):    10%

内置预处理：
1. 自动硬件延迟与人声时间对齐（能量互相关 ±300ms）
2. 智能男女跨八度自适应（0 / +12 / -12 半音，可开关）
3. 颤音 (Vibrato 4.5-7.5Hz)、滑音 (Glissando)、音域统计、声音画像标签与逐句问题定位
"""

from __future__ import annotations

import math
from dataclasses import dataclass
from typing import List, Optional, Tuple

import numpy as np

from .models import (
    DimensionScores,
    PhraseEvaluation,
    PitchFrame,
    ReferenceAnalysis,
    TechniqueEvent,
    VocalPhrase,
    VocalReport,
)
from .pitch import midi_to_note_name


@dataclass
class ScoringConfig:
    allow_octave_shift: bool = True
    key_transpose_semitones: float = 0.0   # 若用户跟唱时手动升降调，同步叠加到参考音高
    max_latency_search_ms: float = 300.0
    transient_ignore_sec: float = 0.08     # 起音前 80ms 滑音瞬态不苛扣音准


def cent_error_to_score(abs_cents: float) -> float:
    """分段宽容音准映射曲线（完全符合人耳听觉宽容度）。"""
    if abs_cents <= 25.0:
        return 100.0
    if abs_cents <= 50.0:
        return 100.0 - (abs_cents - 25.0) * (20.0 / 25.0)  # 100 -> 80
    if abs_cents <= 100.0:
        return 80.0 - (abs_cents - 50.0) * (45.0 / 50.0)   # 80 -> 35
    if abs_cents <= 150.0:
        return 35.0 - (abs_cents - 100.0) * (35.0 / 50.0)  # 35 -> 0
    return 0.0


def score_to_grade(total: float) -> str:
    if total >= 95.0:
        return "SSS"
    if total >= 90.0:
        return "SS"
    if total >= 85.0:
        return "S"
    if total >= 75.0:
        return "A"
    if total >= 65.0:
        return "B"
    return "C"


def phrase_score_to_rating(score: float) -> str:
    if score >= 88.0:
        return "Perfect"
    if score >= 75.0:
        return "Great"
    if score >= 60.0:
        return "Good"
    return "Miss"


def _sample_track_at_times(
    frames: List[PitchFrame],
    times: np.ndarray,
) -> Tuple[np.ndarray, np.ndarray, np.ndarray]:
    """将帧序列重采样对齐到统一时间轴，返回 (midi, rms_db, is_voiced)。"""
    if not frames:
        n = len(times)
        return np.zeros(n), np.full(n, -90.0), np.zeros(n, dtype=bool)

    src_t = np.array([f.time for f in frames], dtype=np.float64)
    src_midi = np.array([f.midi for f in frames], dtype=np.float64)
    src_db = np.array([f.rms_db for f in frames], dtype=np.float64)
    src_voiced = np.array([1.0 if f.is_voiced else 0.0 for f in frames], dtype=np.float64)

    # 最近邻插值避免把静音 0Hz 与有声帧插出虚假中间音高
    idx = np.searchsorted(src_t, times, side="left")
    idx = np.clip(idx, 0, len(src_t) - 1)
    prev_idx = np.clip(idx - 1, 0, len(src_t) - 1)
    choose_prev = np.abs(times - src_t[prev_idx]) < np.abs(src_t[idx] - times)
    nearest = np.where(choose_prev, prev_idx, idx)

    dt = np.abs(times - src_t[nearest])
    in_bounds = dt <= 0.04
    voiced = (src_voiced[nearest] > 0.5) & in_bounds
    midi = np.where(voiced, src_midi[nearest], 0.0)
    db = np.where(in_bounds, src_db[nearest], -90.0)
    return midi, db, voiced


def _estimate_global_latency(
    ref_voiced: np.ndarray,
    ref_db: np.ndarray,
    user_voiced: np.ndarray,
    user_db: np.ndarray,
    hop_seconds: float,
    max_lag_ms: float,
) -> Tuple[int, float]:
    """利用有声掩码与响度包络互相关估算全局系统延迟 (lag_frames, lag_ms)。"""
    max_lag = max(1, int(round((max_lag_ms / 1000.0) / hop_seconds)))
    ref_env = np.where(ref_voiced, np.clip((ref_db + 60.0) / 60.0, 0.0, 1.0), 0.0)
    usr_env = np.where(user_voiced, np.clip((user_db + 60.0) / 60.0, 0.0, 1.0), 0.0)

    best_lag = 0
    best_corr = -1.0
    n = len(ref_env)

    for lag in range(-max_lag, max_lag + 1):
        # lag > 0 表示用户录音比参考晚 lag 帧（需要把用户帧向左移 lag）
        if lag >= 0:
            a = ref_env[: n - lag]
            b = usr_env[lag:]
        else:
            a = ref_env[-lag:]
            b = usr_env[: n + lag]
        if len(a) < 10:
            continue
        denom = float(np.linalg.norm(a) * np.linalg.norm(b)) + 1e-9
        corr = float(np.dot(a, b)) / denom
        if corr > best_corr:
            best_corr = corr
            best_lag = lag

    return best_lag, best_lag * hop_seconds * 1000.0


def _detect_octave_shift(
    ref_midi: np.ndarray,
    ref_voiced: np.ndarray,
    user_midi: np.ndarray,
    user_voiced: np.ndarray,
    allow_octave_shift: bool,
) -> int:
    """自动检测是否处于标准男女跨八度演唱（0 / +12 / -12 半音）。"""
    if not allow_octave_shift:
        return 0
    both = ref_voiced & user_voiced & (ref_midi > 0) & (user_midi > 0)
    if int(np.sum(both)) < 15:
        return 0

    candidates = [0, -12, 12]
    best_shift = 0
    best_err = 1e9
    for shift in candidates:
        err = float(np.median(np.abs((user_midi[both] - shift) - ref_midi[both])))
        # 同八度略微优先，避免边界误切
        penalty = 0.0 if shift == 0 else 0.35
        if err + penalty < best_err:
            best_err = err + penalty
            best_shift = shift
    return best_shift


def _detect_vibrato_and_glissando(
    times: np.ndarray,
    user_midi: np.ndarray,
    user_voiced: np.ndarray,
    hop_seconds: float,
) -> Tuple[List[TechniqueEvent], int, int]:
    """
    检测用户演唱中的声乐技巧：
    1. 颤音 (Vibrato): 连续发声 >= 350ms，去趋势后存在 4.5-7.5 Hz 周期波动且振幅在 25-120 音分；
    2. 滑音 (Glissando / Scoop): 起音 150ms 内单调平滑过渡 >= 1.5 半音并稳定落音。
    """
    events: List[TechniqueEvent] = []
    vibrato_count = 0
    glissando_count = 0

    n = len(times)
    fps = 1.0 / hop_seconds

    # 找出所有连续有声段
    segments: List[Tuple[int, int]] = []
    start = -1
    for i in range(n):
        if user_voiced[i] and user_midi[i] > 0:
            if start < 0:
                start = i
        else:
            if start >= 0:
                segments.append((start, i))
                start = -1
    if start >= 0:
        segments.append((start, n))

    min_vib_frames = max(12, int(round(0.35 * fps)))
    gliss_frames = max(6, int(round(0.15 * fps)))

    for seg_s, seg_e in segments:
        seg_len = seg_e - seg_s
        seg_midi = user_midi[seg_s:seg_e]

        # 1. 滑音检测（起音段单调爬升或下滑 >= 1.5 半音）
        if seg_len >= gliss_frames + 8:
            onset_slice = seg_midi[:gliss_frames]
            diffs = np.diff(onset_slice)
            total_delta = float(onset_slice[-1] - onset_slice[0])
            monotonic_ratio = float(
                np.mean(diffs >= -0.05) if total_delta > 0 else np.mean(diffs <= 0.05)
            )
            tail_std = float(np.std(seg_midi[gliss_frames : gliss_frames + 8]))
            if 1.4 <= abs(total_delta) <= 7.0 and monotonic_ratio >= 0.78 and tail_std <= 0.35:
                glissando_count += 1
                direction = "上滑音" if total_delta > 0 else "下滑音"
                events.append(
                    TechniqueEvent(
                        kind="glissando",
                        start_time=round(float(times[seg_s]), 3),
                        end_time=round(float(times[seg_s + gliss_frames]), 3),
                        detail=f"{direction} {abs(total_delta):.1f} 半音",
                        value=round(abs(total_delta), 2),
                    )
                )

        # 2. 颤音检测（滑动窗口做线性去趋势 + FFT 频谱峰值检验）
        if seg_len >= min_vib_frames:
            win = min(seg_len, int(round(0.75 * fps)))
            step = max(1, int(round(0.25 * fps)))
            last_vib_end = -1
            for offset in range(0, seg_len - min_vib_frames + 1, step):
                w_end = min(seg_len, offset + win)
                sub = seg_midi[offset:w_end]
                if len(sub) < min_vib_frames:
                    continue
                # 线性去趋势转为音分残差
                x_axis = np.arange(len(sub), dtype=np.float64)
                slope, intercept = np.polyfit(x_axis, sub, 1)
                residual_cents = (sub - (slope * x_axis + intercept)) * 100.0
                # 振幅（近似峰-峰值的一半：sqrt(2) * std）
                amp_cents = float(math.sqrt(2.0) * np.std(residual_cents))
                if not (22.0 <= amp_cents <= 130.0):
                    continue

                # FFT 检测调制主频
                n_fft = 256
                windowed = residual_cents * np.hanning(len(residual_cents))
                spec = np.abs(np.fft.rfft(windowed, n=n_fft))
                freqs = np.fft.rfftfreq(n_fft, d=hop_seconds)
                vib_band = (freqs >= 4.2) & (freqs <= 7.8)
                total_energy = float(np.sum(spec[1:] ** 2)) + 1e-9
                band_spec = spec * vib_band
                peak_idx = int(np.argmax(band_spec))
                peak_freq = float(freqs[peak_idx])
                band_ratio = float(np.sum((spec[vib_band]) ** 2)) / total_energy

                if 4.4 <= peak_freq <= 7.6 and band_ratio >= 0.45:
                    abs_start = seg_s + offset
                    abs_end = seg_s + w_end - 1
                    if abs_start > last_vib_end:
                        vibrato_count += 1
                        last_vib_end = abs_end
                        events.append(
                            TechniqueEvent(
                                kind="vibrato",
                                start_time=round(float(times[abs_start]), 3),
                                end_time=round(float(times[abs_end]), 3),
                                detail=f"自然颤音 {peak_freq:.1f}Hz · 幅度 ±{amp_cents:.0f} 音分",
                                value=round(peak_freq, 2),
                            )
                        )

    return events, vibrato_count, glissando_count


def _evaluate_single_phrase(
    phrase: VocalPhrase,
    times: np.ndarray,
    ref_midi: np.ndarray,
    ref_voiced: np.ndarray,
    ref_db: np.ndarray,
    user_midi: np.ndarray,
    user_voiced: np.ndarray,
    user_db: np.ndarray,
    hop_seconds: float,
    transient_ignore_sec: float,
) -> PhraseEvaluation:
    """对单个乐句进行音准、节奏、稳音和覆盖率评估并生成人性化诊断反馈。"""
    mask = (times >= phrase.start_time) & (times <= phrase.end_time)
    p_times = times[mask]
    p_ref_m = ref_midi[mask]
    p_ref_v = ref_voiced[mask]
    p_usr_m = user_midi[mask]
    p_usr_v = user_voiced[mask]
    p_usr_db = user_db[mask]

    ref_voiced_count = int(np.sum(p_ref_v))
    if ref_voiced_count == 0:
        return PhraseEvaluation(
            phrase_index=phrase.index,
            start_time=phrase.start_time,
            end_time=phrase.end_time,
            lyric=phrase.lyric,
            score=0.0,
            rating="Miss",
            pitch_score=0.0,
            rhythm_score=0.0,
            stability_score=0.0,
            mean_cent_error=0.0,
            signed_cent_bias=0.0,
            onset_offset_ms=0.0,
            coverage=0.0,
            feedback="本句无有效参考音高",
        )

    both = p_ref_v & p_usr_v
    coverage = float(np.sum(both)) / float(ref_voiced_count)

    # 1. 音准（剔除起音瞬态前 80ms）
    non_transient = p_times >= (phrase.start_time + transient_ignore_sec)
    eval_mask = both & non_transient
    if int(np.sum(eval_mask)) < 3:
        eval_mask = both

    if int(np.sum(eval_mask)) > 0:
        signed_cents = (p_usr_m[eval_mask] - p_ref_m[eval_mask]) * 100.0
        abs_cents = np.abs(signed_cents)
        frame_scores = [cent_error_to_score(float(c)) for c in abs_cents]
        pitch_score = float(np.mean(frame_scores))
        mean_cent_error = float(np.mean(abs_cents))
        signed_cent_bias = float(np.mean(signed_cents))
    else:
        pitch_score = 0.0
        mean_cent_error = 200.0
        signed_cent_bias = 0.0

    # 2. 节奏进唱偏移（在乐句前后 ±0.35s 窗口寻找用户实际起音时间）
    ext_mask = (times >= phrase.start_time - 0.35) & (times <= phrase.end_time + 0.2)
    ext_t = times[ext_mask]
    ext_u = user_voiced[ext_mask]
    ref_onset = float(p_times[np.argmax(p_ref_v)])
    usr_indices = np.where(ext_u)[0]
    if len(usr_indices) > 0:
        usr_onset = float(ext_t[usr_indices[0]])
        onset_offset_ms = (usr_onset - ref_onset) * 1000.0
        abs_ms = abs(onset_offset_ms)
        if abs_ms <= 60.0:
            rhythm_score = 100.0
        elif abs_ms <= 220.0:
            rhythm_score = 100.0 - (abs_ms - 60.0) * (65.0 / 160.0)
        else:
            rhythm_score = max(0.0, 35.0 - (abs_ms - 220.0) * 0.15)
    else:
        onset_offset_ms = 0.0
        rhythm_score = 0.0

    # 3. 稳音与气息（检查乐句内每个 >= 0.35s 音符块上的漂移）
    stabilities: List[float] = []
    for note in phrase.notes:
        if note.end_time - note.start_time < 0.30:
            continue
        n_mask = (p_times >= note.start_time + 0.05) & (p_times <= note.end_time - 0.04) & p_usr_v
        if int(np.sum(n_mask)) < 6:
            continue
        vals = p_usr_m[n_mask]
        # 5 帧移动平均滤除正常颤音，仅衡量核心基频漂移
        if len(vals) >= 7:
            kernel = np.ones(5) / 5.0
            trend = np.convolve(vals, kernel, mode="valid")
            drift_cents = float(np.std(trend) * 100.0)
        else:
            drift_cents = float(np.std(vals) * 100.0)
        # <= 18 音分漂移满分，> 90 音分趋近 0
        s_note = max(0.0, min(100.0, 100.0 - max(0.0, drift_cents - 18.0) * (100.0 / 72.0)))
        stabilities.append(s_note)

    if stabilities:
        stability_score = float(np.mean(stabilities))
    elif coverage > 0.25:
        # 句内无长音时以响度平稳性辅助估计
        valid_db = p_usr_db[p_usr_v]
        db_std = float(np.std(valid_db)) if len(valid_db) > 3 else 12.0
        stability_score = max(40.0, min(95.0, 100.0 - max(0.0, db_std - 4.0) * 5.0))
    else:
        stability_score = 0.0

    # 综合句分（覆盖率过低按比例折减）
    raw_score = 0.55 * pitch_score + 0.25 * rhythm_score + 0.20 * stability_score
    cov_factor = min(1.0, coverage / 0.72) if coverage < 0.72 else 1.0
    phrase_score = round(raw_score * cov_factor, 1)

    # 生成可读诊断建议
    tips: List[str] = []
    if coverage < 0.45:
        tips.append("漏唱较多")
    else:
        if mean_cent_error <= 25.0:
            tips.append("音准精准")
        elif signed_cent_bias > 28.0:
            tips.append(f"音高偏高约 {abs(signed_cent_bias):.0f} 音分")
        elif signed_cent_bias < -28.0:
            tips.append(f"音高偏低约 {abs(signed_cent_bias):.0f} 音分")
        else:
            tips.append("音高波动略大")

        if onset_offset_ms < -85.0:
            tips.append(f"进唱抢拍 {abs(onset_offset_ms):.0f}ms")
        elif onset_offset_ms > 85.0:
            tips.append(f"进唱拖拍 {abs(onset_offset_ms):.0f}ms")

        if stability_score < 68.0:
            tips.append("长音气息略晃")

    return PhraseEvaluation(
        phrase_index=phrase.index,
        start_time=phrase.start_time,
        end_time=phrase.end_time,
        lyric=phrase.lyric,
        score=phrase_score,
        rating=phrase_score_to_rating(phrase_score),
        pitch_score=round(pitch_score, 1),
        rhythm_score=round(rhythm_score, 1),
        stability_score=round(stability_score, 1),
        mean_cent_error=round(mean_cent_error, 1),
        signed_cent_bias=round(signed_cent_bias, 1),
        onset_offset_ms=round(onset_offset_ms, 1),
        coverage=round(coverage, 3),
        feedback="，".join(tips) if tips else "表现稳定",
    )


def evaluate_performance(
    reference: ReferenceAnalysis,
    user_frames: List[PitchFrame],
    config: Optional[ScoringConfig] = None,
) -> VocalReport:
    """运行完整的魅 KTV 式多维唱功评估，输出 6 维雷达图分数与逐句复盘报告。"""
    cfg = config or ScoringConfig()
    hop = reference.hop_seconds if reference.hop_seconds > 0 else 0.01
    duration = max(reference.duration, 0.5)
    times = np.arange(0.0, duration, hop, dtype=np.float64)

    ref_midi_raw, ref_db, ref_voiced = _sample_track_at_times(reference.frames, times)
    usr_midi_raw, usr_db_raw, usr_voiced_raw = _sample_track_at_times(user_frames, times)

    # 叠加用户手动升降调偏移到参考音高
    ref_midi = np.where(ref_voiced, ref_midi_raw + cfg.key_transpose_semitones, 0.0)

    # 1. 全局延迟对齐
    lag_frames, lag_ms = _estimate_global_latency(
        ref_voiced, ref_db, usr_voiced_raw, usr_db_raw, hop, cfg.max_latency_search_ms
    )
    if lag_frames != 0:
        shifted_times = times + lag_frames * hop
        usr_midi_aligned, usr_db, usr_voiced = _sample_track_at_times(user_frames, shifted_times)
    else:
        usr_midi_aligned, usr_db, usr_voiced = usr_midi_raw, usr_db_raw, usr_voiced_raw

    # 2. 智能八度自适应
    octave_shift = _detect_octave_shift(
        ref_midi, ref_voiced, usr_midi_aligned, usr_voiced, cfg.allow_octave_shift
    )
    usr_midi_eval = np.where(usr_voiced, usr_midi_aligned - octave_shift, 0.0)

    # 3. 逐句评估
    phrases = reference.phrases
    if not phrases:
        phrases = [
            VocalPhrase(
                index=0,
                start_time=0.0,
                end_time=duration,
                lyric="",
                notes=[],
            )
        ]

    phrase_evals = [
        _evaluate_single_phrase(
            ph,
            times,
            ref_midi,
            ref_voiced,
            ref_db,
            usr_midi_eval,
            usr_voiced,
            usr_db,
            hop,
            cfg.transient_ignore_sec,
        )
        for ph in phrases
    ]

    # 4. 聚合 6 大维度分数
    # (a) 完整度 Completeness
    total_ref_voiced = int(np.sum(ref_voiced))
    total_both_voiced = int(np.sum(ref_voiced & usr_voiced))
    completeness_ratio = float(total_both_voiced) / max(1, total_ref_voiced)
    completeness_score = round(min(100.0, (completeness_ratio / 0.85) * 100.0), 1)

    # (b) 音准 Pitch (按乐句时长加权)
    weights = np.array([max(0.2, p.end_time - p.start_time) for p in phrase_evals], dtype=np.float64)
    pitch_dim = float(np.average([p.pitch_score for p in phrase_evals], weights=weights))

    # (c) 节奏 Rhythm
    rhythm_dim = float(np.average([p.rhythm_score for p in phrase_evals], weights=weights))

    # (d) 气息与稳音 Breath & Stability
    breath_dim = float(np.average([p.stability_score for p in phrase_evals], weights=weights))

    # (e) 表现力与情感 Expression（响度包络相关性 + 动态对比范围）
    both_mask = ref_voiced & usr_voiced
    if int(np.sum(both_mask)) >= 20:
        r_env = ref_db[both_mask]
        u_env = usr_db[both_mask]
        if float(np.std(r_env)) > 0.5 and float(np.std(u_env)) > 0.5:
            corr = float(np.corrcoef(r_env, u_env)[0, 1])
            corr_score = max(0.0, min(100.0, (corr + 0.2) / 1.0 * 100.0))
        else:
            corr_score = 70.0
        dyn_range = float(np.percentile(u_env, 95) - np.percentile(u_env, 10))
        # 理想动态范围 8 ~ 24 dB
        dyn_score = max(30.0, min(100.0, 50.0 + (dyn_range / 16.0) * 50.0))
        expression_dim = 0.60 * corr_score + 0.40 * dyn_score
    else:
        expression_dim = 0.0

    # (f) 声乐技巧 Techniques（颤音 + 滑音 + 音域达标）
    tech_events, vibrato_count, glissando_count = _detect_vibrato_and_glissando(
        times, usr_midi_aligned, usr_voiced, hop
    )
    voiced_user_midis = usr_midi_aligned[usr_voiced & (usr_midi_aligned > 0)]
    if len(voiced_user_midis) >= 10:
        low_midi = float(np.percentile(voiced_user_midis, 2))
        high_midi = float(np.percentile(voiced_user_midis, 98))
        lowest_note = midi_to_note_name(low_midi)
        highest_note = midi_to_note_name(high_midi)
        span_semitones = high_midi - low_midi
        tech_events.append(
            TechniqueEvent(
                kind="high_note",
                start_time=0.0,
                end_time=duration,
                detail=f"有效音域 {lowest_note} - {highest_note}（跨度 {span_semitones:.1f} 半音）",
                value=round(high_midi, 2),
            )
        )
    else:
        lowest_note = None
        highest_note = None
        span_semitones = 0.0

    if completeness_ratio < 0.15:
        techniques_dim = 0.0
    else:
        # 基础分 62 + 颤音/滑音/音域跨度加分，上限 100
        vib_bonus = min(18.0, vibrato_count * 4.5)
        gliss_bonus = min(10.0, glissando_count * 3.5)
        range_bonus = min(10.0, max(0.0, (span_semitones - 8.0) * 1.25))
        techniques_dim = min(100.0, 62.0 + vib_bonus + gliss_bonus + range_bonus)

    dimensions = DimensionScores(
        pitch=round(pitch_dim, 1),
        rhythm=round(rhythm_dim, 1),
        breath_stability=round(breath_dim, 1),
        expression=round(expression_dim, 1),
        techniques=round(techniques_dim, 1),
        completeness=round(completeness_score, 1),
    )

    # 加权总分 + 低完整度防刷分封顶
    weighted_total = (
        0.35 * dimensions.pitch
        + 0.20 * dimensions.rhythm
        + 0.15 * dimensions.breath_stability
        + 0.10 * dimensions.expression
        + 0.10 * dimensions.techniques
        + 0.10 * dimensions.completeness
    )
    if completeness_ratio < 0.30:
        weighted_total = min(weighted_total, completeness_ratio * 180.0)
    total_score = round(max(0.0, min(100.0, weighted_total)), 1)
    grade = score_to_grade(total_score)

    # 5. 生成声音画像标签与改进建议
    persona_tags: List[str] = []
    if dimensions.pitch >= 92.0:
        persona_tags.append("行走的CD")
    elif dimensions.pitch >= 82.0:
        persona_tags.append("音准稳健派")
    if dimensions.rhythm >= 90.0:
        persona_tags.append("人体节拍器")
    if vibrato_count >= 2:
        persona_tags.append("颤音大师")
    if glissando_count >= 2:
        persona_tags.append("丝滑转音")
    if dimensions.breath_stability >= 88.0:
        persona_tags.append("丹田稳如松")
    if dimensions.expression >= 85.0:
        persona_tags.append("情感爆发力")
    if octave_shift != 0:
        persona_tags.append("跨八度适配")
    if not persona_tags:
        persona_tags.append("潜力新声")

    advice: List[str] = []
    avg_bias = float(np.mean([p.signed_cent_bias for p in phrase_evals if p.coverage > 0.3] or [0.0]))
    avg_onset = float(np.mean([p.onset_offset_ms for p in phrase_evals if p.coverage > 0.3] or [0.0]))
    if dimensions.pitch < 80.0:
        if avg_bias < -20.0:
            advice.append(f"整体音高略偏低（约 {abs(avg_bias):.0f} 音分），建议发声位置靠前、抬高软腭。")
        elif avg_bias > 20.0:
            advice.append(f"整体音高略偏高（约 {abs(avg_bias):.0f} 音分），唱高音时注意放松喉位避免挤卡。")
        else:
            advice.append("部分乐句音准波动较大，建议开启 0.85x 慢速跟唱逐句校准音高条。")
    if dimensions.rhythm < 80.0:
        if avg_onset < -70.0:
            advice.append("进唱普遍偏快（抢拍），建议多听伴奏底鼓与前奏重拍再开口。")
        elif avg_onset > 70.0:
            advice.append("进唱略有拖拍，可在换气点提前半拍做好气息准备。")
    if dimensions.breath_stability < 78.0:
        advice.append("长音尾段有轻微抖动或断气，建议用「练声仪」每天练 3 分钟长音稳音。")
    if not advice:
        advice.append("整体唱功非常出色！可尝试关闭八度容错或升调 +1~2 半音挑战更高难度。")

    # 6. Top 3 亮眼乐句 & Top 3 扣分痛点
    sorted_desc = sorted(phrase_evals, key=lambda p: p.score, reverse=True)
    sorted_asc = sorted(phrase_evals, key=lambda p: p.score)
    highlights = sorted_desc[:3]
    weak_spots = [p for p in sorted_asc[:3] if p.score < 88.0]

    return VocalReport(
        song_id=reference.song_id,
        title=reference.title,
        total_score=total_score,
        grade=grade,
        dimensions=dimensions,
        estimated_latency_ms=round(lag_ms, 1),
        octave_shift_semitones=octave_shift,
        lowest_note=lowest_note,
        highest_note=highest_note,
        vibrato_count=vibrato_count,
        glissando_count=glissando_count,
        persona_tags=persona_tags,
        summary_advice=advice,
        techniques=tech_events,
        phrases=phrase_evals,
        highlights=highlights,
        weak_spots=weak_spots,
    )
