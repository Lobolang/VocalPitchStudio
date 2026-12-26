"""
VocalPitchStudio algo-lab 自动化测试套件：
覆盖 LRC 解析、MPM 正弦波精度、DSP 人声分离、6 维唱功评分（完美演唱 / 跑调 / 抢拍 / 跨八度 / 颤音检测）。
"""

from __future__ import annotations

import math
import unittest

import numpy as np

from vocal_lab.cli import _synthesize_demo_tracks
from vocal_lab.lrc import parse_lrc
from vocal_lab.pitch import build_reference_analysis, extract_pitch_track, mpm_pitch_frame
from vocal_lab.scoring import ScoringConfig, evaluate_performance
from vocal_lab.separator import separate_with_dsp_fallback


class VocalLabPipelineTests(unittest.TestCase):
    def test_lrc_parser_multi_timestamp_and_offset(self) -> None:
        raw = """
        [ti:测试曲]
        [ar:歌手A]
        [offset:500]
        [00:01.00][00:10.50]你好世界
        [00:05.250]第二句歌词
        """
        lrc = parse_lrc(raw)
        self.assertEqual(lrc.title, "测试曲")
        self.assertEqual(len(lrc.lines), 3)
        # offset +500ms => 显示提前 0.5s
        self.assertAlmostEqual(lrc.lines[0].time, 0.5, places=2)
        self.assertEqual(lrc.line_at(5.0).text, "第二句歌词")

    def test_mpm_pure_sine_accuracy_under_2_cents(self) -> None:
        sr = 44100
        target_hz = 440.0  # A4
        t = np.arange(2048, dtype=np.float64) / sr
        sine = 0.5 * np.sin(2.0 * math.pi * target_hz * t)
        freq, conf, _, voiced = mpm_pitch_frame(sine, sr)
        self.assertTrue(voiced)
        self.assertGreater(conf, 0.95)
        cents_err = abs(1200.0 * math.log2(freq / target_hz))
        self.assertLess(cents_err, 2.0)

    def test_end_to_end_scoring_and_octave_adaptation(self) -> None:
        sr = 44100
        song_mix, user_take, lrc_text = _synthesize_demo_tracks(sr)
        sep = separate_with_dsp_fallback(song_mix, sr)
        lrc = parse_lrc(lrc_text)
        ref = build_reference_analysis("t1", "测试", sep.vocals, sr, sep.mode, lrc)
        self.assertGreaterEqual(len(ref.phrases), 2)

        hop_size = int(round(sr * ref.hop_seconds))
        user_frames = extract_pitch_track(user_take, sr, hop_size=hop_size)
        report = evaluate_performance(ref, user_frames)

        # 模拟演唱仅偏移 14 音分且自动消除 65ms 延迟，应获得高评级且检出颤音
        self.assertGreaterEqual(report.total_score, 85.0)
        self.assertIn(report.grade, {"SSS", "SS", "S"})
        self.assertGreaterEqual(report.vibrato_count, 1)

        # 测试跨低八度 (-12 半音) 自动容错
        octave_down_frames = []
        for fr in user_frames:
            from vocal_lab.models import PitchFrame

            octave_down_frames.append(
                PitchFrame(
                    time=fr.time,
                    frequency=fr.frequency * 0.5 if fr.is_voiced else 0.0,
                    midi=fr.midi - 12.0 if fr.is_voiced else 0.0,
                    confidence=fr.confidence,
                    rms_db=fr.rms_db,
                    is_voiced=fr.is_voiced,
                )
            )
        rep_oct = evaluate_performance(ref, octave_down_frames, ScoringConfig(allow_octave_shift=True))
        self.assertEqual(rep_oct.octave_shift_semitones, -12)
        self.assertGreaterEqual(rep_oct.total_score, 85.0)

        # 测试大跑调 (+2.5 半音) 明显拉低音准分
        off_pitch_frames = []
        for fr in user_frames:
            from vocal_lab.models import PitchFrame

            off_pitch_frames.append(
                PitchFrame(
                    time=fr.time,
                    frequency=fr.frequency * (2.0 ** (2.5 / 12.0)) if fr.is_voiced else 0.0,
                    midi=fr.midi + 2.5 if fr.is_voiced else 0.0,
                    confidence=fr.confidence,
                    rms_db=fr.rms_db,
                    is_voiced=fr.is_voiced,
                )
            )
        rep_bad = evaluate_performance(ref, off_pitch_frames, ScoringConfig(allow_octave_shift=False))
        self.assertLess(rep_bad.dimensions.pitch, 20.0)


if __name__ == "__main__":
    unittest.main()
