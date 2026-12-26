"""
VocalPitchStudio algo-lab 命令行工具：
1. analyze-song   导入歌曲 -> 去伴奏提取纯人声与纯伴奏 -> 提取参考 F0 与音符块 -> 导出 SongPackage
2. score          将用户干声录音与参考分析对比 -> 生成 6 维唱功评分 JSON 与交互式 HTML 报告
3. demo-synthetic 无需外部歌曲，自动合成一段含立体声伴奏+旋律+颤音+滑音的测试曲，一键跑通全流程！
"""

from __future__ import annotations

import argparse
import json
import math
import uuid
from pathlib import Path
from typing import List, Optional, Tuple

import numpy as np

from .lrc import parse_lrc
from .models import ReferenceAnalysis
from .pitch import build_reference_analysis, extract_pitch_track, midi_to_freq
from .report_html import render_html_report
from .scoring import ScoringConfig, evaluate_performance
from .separator import load_audio_stereo, save_audio_wav, separate_song


def _synthesize_demo_tracks(sample_rate: int = 44100) -> Tuple[np.ndarray, np.ndarray, str]:
    """合成一段 10 秒的立体声混合歌曲（人声居中 + 立体声和弦伴奏）以及近似真人的演唱测试干声。"""
    duration = 10.0
    n = int(duration * sample_rate)
    t = np.arange(n, dtype=np.float64) / sample_rate

    # 3 个乐句的音符序列 (start, end, midi, has_vibrato, scoop_from)
    notes = [
        # 句 1: C4 - D4 - E4 - G4 (长音带颤音)
        (0.50, 1.10, 60.0, False, None),
        (1.15, 1.75, 62.0, False, None),
        (1.80, 2.40, 64.0, False, None),
        (2.45, 3.35, 67.0, True, None),
        # 句 2: A4 (带滑音) - G4 - E4
        (4.10, 5.10, 69.0, True, 66.5),
        (5.15, 5.85, 67.0, False, None),
        (5.90, 6.65, 64.0, False, None),
        # 句 3: D4 - E4 - C4 (长音稳音)
        (7.35, 7.95, 62.0, False, None),
        (8.00, 8.60, 64.0, False, None),
        (8.65, 9.60, 60.0, True, None),
    ]

    def render_vocal(pitch_jitter_cents: float, latency_sec: float, octave_shift: int = 0) -> np.ndarray:
        sig = np.zeros(n, dtype=np.float64)
        for idx, (s, e, midi, vib, scoop) in enumerate(notes):
            s_i = max(0, int((s + latency_sec) * sample_rate))
            e_i = min(n, int((e + latency_sec) * sample_rate))
            if e_i <= s_i:
                continue
            lt = np.arange(e_i - s_i, dtype=np.float64) / sample_rate
            cur_midi = np.full_like(lt, midi + octave_shift + pitch_jitter_cents / 100.0)
            if scoop is not None:
                scoop_len = min(len(lt), int(0.14 * sample_rate))
                cur_midi[:scoop_len] = np.linspace(scoop + octave_shift, midi + octave_shift, scoop_len)
            if vib:
                # 5.8 Hz 自然颤音，幅度 ±45 音分
                cur_midi += 0.45 * np.sin(2.0 * math.pi * 5.8 * lt)
            freqs = 440.0 * (2.0 ** ((cur_midi - 69.0) / 12.0))
            phase = 2.0 * math.pi * np.cumsum(freqs) / sample_rate
            # 含泛音的模拟人声
            wave = 0.65 * np.sin(phase) + 0.25 * np.sin(2.0 * phase) + 0.10 * np.sin(3.0 * phase)
            # 柔和包络
            env = np.ones_like(lt)
            att = min(len(lt) // 4, int(0.03 * sample_rate))
            rel = min(len(lt) // 4, int(0.05 * sample_rate))
            if att > 0:
                env[:att] = np.linspace(0.0, 1.0, att)
            if rel > 0:
                env[-rel:] = np.linspace(1.0, 0.0, rel)
            # 句 2 略强以形成动态层次
            dyn = 0.85 if idx >= 4 else 0.62
            sig[s_i:e_i] += wave * env * dyn
        return sig.astype(np.float32)

    ref_vocal_mono = render_vocal(pitch_jitter_cents=0.0, latency_sec=0.0)
    # 模拟宽声场伴奏（左右声道反相和弦垫底，居中放置人声）
    chord_l = 0.18 * np.sin(2.0 * math.pi * midi_to_freq(48) * t) + 0.14 * np.sin(2.0 * math.pi * midi_to_freq(55) * t)
    chord_r = -0.18 * np.sin(2.0 * math.pi * midi_to_freq(52) * t) - 0.14 * np.sin(2.0 * math.pi * midi_to_freq(55) * t)
    song_mix = np.stack([ref_vocal_mono + chord_l, ref_vocal_mono + chord_r], axis=1).astype(np.float32)

    # 模拟用户演唱：带 +65ms 蓝牙延迟、轻微 +14 音分偏差
    user_take = render_vocal(pitch_jitter_cents=14.0, latency_sec=0.065)

    lrc_text = """[ti:合成测试曲 - 星光练唱]
[ar:VocalPitchStudio]
[00:00.45]清晨微风轻轻吹过窗台
[00:04.05]星光落在银河的另一端
[00:07.30]唱出心中最清澈的节拍
"""
    return song_mix, user_take, lrc_text


def cmd_analyze_song(args: argparse.Namespace) -> None:
    song_path = Path(args.song)
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)

    print(f"[1/3] 正在加载音频: {song_path}")
    audio, sr = load_audio_stereo(song_path, target_sr=44100)

    print("[2/3] 正在执行去伴奏人声分离...")
    sep = separate_song(audio, sr, prefer_ai=not args.dsp_only)
    save_audio_wav(out_dir / "vocals.wav", sep.vocals, sr)
    save_audio_wav(out_dir / "accompaniment.wav", sep.accompaniment, sr)
    print(f"      分离模式: {sep.mode} -> 已输出 vocals.wav / accompaniment.wav")

    lrc = None
    if args.lrc:
        lrc = parse_lrc(Path(args.lrc).read_text(encoding="utf-8"))

    print("[3/3] 正在提取纯人声参考 F0 与自动切分乐句...")
    analysis = build_reference_analysis(
        song_id=str(uuid.uuid4()),
        title=args.title or song_path.stem,
        vocal_audio=sep.vocals,
        sample_rate=sr,
        separation_mode=sep.mode,
        lrc=lrc,
    )
    analysis_path = out_dir / "reference_analysis.json"
    analysis_path.write_text(
        json.dumps(analysis.to_dict(), ensure_ascii=False, indent=2),
        encoding="utf-8",
    )
    print(
        f"完成! BPM={analysis.estimated_bpm}, Key={analysis.estimated_key}, "
        f"共切分 {len(analysis.phrases)} 个乐句 -> {analysis_path}"
    )


def cmd_score(args: argparse.Namespace) -> None:
    ref_dict = json.loads(Path(args.reference).read_text(encoding="utf-8"))
    # 反序列化 ReferenceAnalysis
    from .models import NoteBlock, PitchFrame, VocalPhrase

    frames = [PitchFrame(**f) for f in ref_dict["frames"]]
    phrases = [
        VocalPhrase(
            index=p["index"],
            start_time=p["start_time"],
            end_time=p["end_time"],
            lyric=p.get("lyric", ""),
            notes=[NoteBlock(**n) for n in p.get("notes", [])],
        )
        for p in ref_dict["phrases"]
    ]
    ref = ReferenceAnalysis(
        song_id=ref_dict["song_id"],
        title=ref_dict["title"],
        duration=ref_dict["duration"],
        sample_rate=ref_dict["sample_rate"],
        hop_seconds=ref_dict["hop_seconds"],
        estimated_bpm=ref_dict["estimated_bpm"],
        estimated_key=ref_dict["estimated_key"],
        separation_mode=ref_dict["separation_mode"],
        frames=frames,
        phrases=phrases,
    )

    user_audio, sr = load_audio_stereo(Path(args.user_vocal), target_sr=ref.sample_rate)
    hop_size = max(1, int(round(sr * ref.hop_seconds)))
    user_frames = extract_pitch_track(user_audio, sample_rate=sr, hop_size=hop_size)

    cfg = ScoringConfig(
        allow_octave_shift=not args.strict_octave,
        key_transpose_semitones=args.transpose,
    )
    report = evaluate_performance(ref, user_frames, cfg)

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    json_path = out_dir / "report.json"
    html_path = out_dir / "report.html"
    json_path.write_text(json.dumps(report.to_dict(), ensure_ascii=False, indent=2), encoding="utf-8")
    render_html_report(ref, user_frames, report, html_path)

    print(f"=== 唱功评测完成: {report.grade} ({report.total_score:.1f} 分) ===")
    print(
        f"音准 {report.dimensions.pitch} | 节奏 {report.dimensions.rhythm} | "
        f"气息 {report.dimensions.breath_stability} | 表现力 {report.dimensions.expression} | "
        f"技巧 {report.dimensions.techniques} | 完整度 {report.dimensions.completeness}"
    )
    print(f"标签: {', '.join(report.persona_tags)}")
    print(f"HTML 报告已生成: {html_path}")


def cmd_demo_synthetic(args: argparse.Namespace) -> None:
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    sr = 44100

    print("[1/4] 合成测试歌曲（人声 + 立体声伴奏）与模拟跟唱干声...")
    song_mix, user_take, lrc_text = _synthesize_demo_tracks(sr)
    save_audio_wav(out_dir / "demo_song_mix.wav", song_mix, sr)
    save_audio_wav(out_dir / "demo_user_take.wav", np.stack([user_take, user_take], axis=1), sr)
    (out_dir / "demo.lrc").write_text(lrc_text, encoding="utf-8")

    print("[2/4] 执行歌曲去伴奏人声分离...")
    sep = separate_song(song_mix, sr, prefer_ai=not args.dsp_only)
    save_audio_wav(out_dir / "vocals.wav", sep.vocals, sr)
    save_audio_wav(out_dir / "accompaniment.wav", sep.accompaniment, sr)

    print("[3/4] 提取参考音高、切分乐句并绑定 LRC 歌词...")
    lrc = parse_lrc(lrc_text)
    ref = build_reference_analysis(
        song_id="demo-synthetic-001",
        title="合成测试曲 - 星光练唱",
        vocal_audio=sep.vocals,
        sample_rate=sr,
        separation_mode=sep.mode,
        lrc=lrc,
    )
    (out_dir / "reference_analysis.json").write_text(
        json.dumps(ref.to_dict(), ensure_ascii=False, indent=2), encoding="utf-8"
    )

    print("[4/4] 提取用户音高并运行魅KTV式 6 维唱功评估...")
    user_frames = extract_pitch_track(user_take, sample_rate=sr, hop_size=int(round(sr * ref.hop_seconds)))
    report = evaluate_performance(ref, user_frames)
    (out_dir / "report.json").write_text(
        json.dumps(report.to_dict(), ensure_ascii=False, indent=2), encoding="utf-8"
    )
    html_path = render_html_report(ref, user_frames, report, out_dir / "report.html")

    print(f"\nDemo 跑通! 综合评级: {report.grade} ({report.total_score:.1f} 分)")
    print(f"延迟自动校准: {report.estimated_latency_ms:+.1f} ms | 检出颤音: {report.vibrato_count} 次 | 滑音: {report.glissando_count} 次")
    print(f"请在浏览器打开查看可视化报告: {html_path}")


def main() -> None:
    parser = argparse.ArgumentParser(description="VocalPitchStudio 算法沙盒 CLI")
    sub = parser.add_subparsers(dest="command", required=True)

    p_an = sub.add_parser("analyze-song", help="导入歌曲去伴奏并提取参考音高")
    p_an.add_argument("--song", required=True, help="输入歌曲路径 (wav/mp3/m4a/flac)")
    p_an.add_argument("--lrc", default=None, help="可选 .lrc 歌词路径")
    p_an.add_argument("--title", default=None, help="歌曲名称")
    p_an.add_argument("--out", required=True, help="输出目录")
    p_an.add_argument("--dsp-only", action="store_true", help="强制使用 DSP 分离（跳过 Demucs）")
    p_an.set_defaults(func=cmd_analyze_song)

    p_sc = sub.add_parser("score", help="对用户干声录音执行 6 维唱功评分")
    p_sc.add_argument("--reference", required=True, help="reference_analysis.json 路径")
    p_sc.add_argument("--user-vocal", required=True, help="用户演唱干声路径")
    p_sc.add_argument("--out", required=True, help="报告输出目录")
    p_sc.add_argument("--strict-octave", action="store_true", help="关闭男女跨八度自动容错")
    p_sc.add_argument("--transpose", type=float, default=0.0, help="跟唱时使用的升降调半音数")
    p_sc.set_defaults(func=cmd_score)

    p_dm = sub.add_parser("demo-synthetic", help="零素材一键运行合成端到端演示")
    p_dm.add_argument("--out", default="./demo_output", help="演示输出目录")
    p_dm.add_argument("--dsp-only", action="store_true", help="仅使用 DSP 分离演示")
    p_dm.set_defaults(func=cmd_demo_synthetic)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
