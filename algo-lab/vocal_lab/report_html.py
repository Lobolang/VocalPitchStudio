"""
生成魅 KTV 风格交互式离线 HTML 唱功诊断报告（零前端外部 CDN 依赖，双击即可在浏览器查看）：
- 综合评级卡片 (SSS~C) + 声音画像标签
- SVG 6 维唱功能力雷达图
- SVG 双轨音高曲线对比图（参考原唱音高条 vs 你的实时音高轨迹）
- 逐句评分、偏差明细与声乐改进建议
"""

from __future__ import annotations

import html
import math
from pathlib import Path
from typing import List

from .models import PitchFrame, ReferenceAnalysis, VocalReport


def _build_radar_svg(report: VocalReport) -> str:
    d = report.dimensions
    axes = [
        ("音准", d.pitch),
        ("节奏", d.rhythm),
        ("气息稳音", d.breath_stability),
        ("表现力", d.expression),
        ("声乐技巧", d.techniques),
        ("完整度", d.completeness),
    ]
    cx, cy, radius = 170.0, 165.0, 112.0
    n = len(axes)

    def pt(idx: int, ratio: float) -> tuple[float, float]:
        angle = -math.pi / 2.0 + (2.0 * math.pi * idx / n)
        return cx + radius * ratio * math.cos(angle), cy + radius * ratio * math.sin(angle)

    grid_polys = []
    for level in (0.25, 0.5, 0.75, 1.0):
        pts = " ".join(f"{pt(i, level)[0]:.1f},{pt(i, level)[1]:.1f}" for i in range(n))
        grid_polys.append(
            f'<polygon points="{pts}" fill="none" stroke="rgba(255,255,255,0.14)" stroke-width="1"/>'
        )

    spokes = []
    labels = []
    for i, (name, val) in enumerate(axes):
        x, y = pt(i, 1.0)
        spokes.append(
            f'<line x1="{cx:.1f}" y1="{cy:.1f}" x2="{x:.1f}" y2="{y:.1f}" stroke="rgba(255,255,255,0.16)" stroke-width="1"/>'
        )
        lx, ly = pt(i, 1.32)
        labels.append(
            f'<text x="{lx:.1f}" y="{ly:.1f}" text-anchor="middle" dominant-baseline="middle" fill="#e2e8f0" font-size="12" font-weight="600">'
            f'{html.escape(name)} {val:.0f}</text>'
        )

    data_pts = " ".join(
        f"{pt(i, max(0.05, val / 100.0))[0]:.1f},{pt(i, max(0.05, val / 100.0))[1]:.1f}"
        for i, (_, val) in enumerate(axes)
    )
    dots = "".join(
        f'<circle cx="{pt(i, max(0.05, val / 100.0))[0]:.1f}" cy="{pt(i, max(0.05, val / 100.0))[1]:.1f}" '
        f'r="4" fill="#38bdf8" stroke="#ffffff" stroke-width="1.5"/>'
        for i, (_, val) in enumerate(axes)
    )

    return f"""
    <svg viewBox="-26 -6 392 342" width="340" height="310" xmlns="http://www.w3.org/2000/svg">
      <defs>
        <linearGradient id="radarFill" x1="0%" y1="0%" x2="100%" y2="100%">
          <stop offset="0%" stop-color="#ec4899" stop-opacity="0.55"/>
          <stop offset="100%" stop-color="#38bdf8" stop-opacity="0.45"/>
        </linearGradient>
      </defs>
      {"".join(grid_polys)}
      {"".join(spokes)}
      <polygon points="{data_pts}" fill="url(#radarFill)" stroke="#38bdf8" stroke-width="2.5"/>
      {dots}
      {"".join(labels)}
    </svg>
    """


def _build_pitch_curve_svg(
    reference: ReferenceAnalysis,
    user_frames: List[PitchFrame],
    report: VocalReport,
) -> str:
    width, height = 920.0, 260.0
    pad_l, pad_r, pad_t, pad_b = 46.0, 18.0, 18.0, 28.0
    plot_w = width - pad_l - pad_r
    plot_h = height - pad_t - pad_b

    duration = max(reference.duration, 1.0)
    ref_midis = [f.midi for f in reference.frames if f.is_voiced and f.midi > 0]
    usr_midis = [
        f.midi - report.octave_shift_semitones
        for f in user_frames
        if f.is_voiced and f.midi > 0
    ]
    all_midis = ref_midis + usr_midis
    min_m = (min(all_midis) - 3.0) if all_midis else 48.0
    max_m = (max(all_midis) + 3.0) if all_midis else 76.0
    if max_m - min_m < 10.0:
        max_m = min_m + 10.0

    def tx(t: float) -> float:
        return pad_l + (t / duration) * plot_w

    def ty(m: float) -> float:
        return pad_t + (1.0 - (m - min_m) / (max_m - min_m)) * plot_h

    # 音符条块（参考）
    note_rects = []
    for ph in reference.phrases:
        for nb in ph.notes:
            x1 = tx(nb.start_time)
            w = max(2.0, tx(nb.end_time) - x1)
            y = ty(nb.midi_pitch) - 4.0
            note_rects.append(
                f'<rect x="{x1:.1f}" y="{y:.1f}" width="{w:.1f}" height="8" rx="4" fill="rgba(56,189,248,0.48)"/>'
            )

    # 用户音高连续折线（遇到静音断开）
    def frames_to_paths(frames: List[PitchFrame], shift_semitone: float, shift_sec: float, color: str, stroke_w: float) -> str:
        paths = []
        cur = []
        for fr in frames:
            if fr.is_voiced and fr.midi > 0:
                t = fr.time - shift_sec
                if 0.0 <= t <= duration:
                    cur.append(f"{tx(t):.1f},{ty(fr.midi - shift_semitone):.1f}")
            else:
                if len(cur) >= 2:
                    paths.append(
                        f'<polyline fill="none" stroke="{color}" stroke-width="{stroke_w}" '
                        f'stroke-linecap="round" points="{" ".join(cur)}"/>'
                    )
                cur = []
        if len(cur) >= 2:
            paths.append(
                f'<polyline fill="none" stroke="{color}" stroke-width="{stroke_w}" '
                f'stroke-linecap="round" points="{" ".join(cur)}"/>'
            )
        return "".join(paths)

    ref_path = frames_to_paths(reference.frames, 0.0, 0.0, "rgba(148,163,184,0.65)", 1.5)
    usr_path = frames_to_paths(
        user_frames,
        float(report.octave_shift_semitones),
        report.estimated_latency_ms / 1000.0,
        "#f472b6",
        2.3,
    )

    # 横向音高网格
    grid_lines = []
    for midi_tick in range(int(min_m) // 4 * 4, int(max_m) + 1, 4):
        if min_m <= midi_tick <= max_m:
            y = ty(float(midi_tick))
            grid_lines.append(
                f'<line x1="{pad_l}" y1="{y:.1f}" x2="{width - pad_r}" y2="{y:.1f}" stroke="rgba(255,255,255,0.08)"/>'
                f'<text x="8" y="{y + 4:.1f}" fill="#94a3b8" font-size="11">M{midi_tick}</text>'
            )

    return f"""
    <svg viewBox="0 0 {int(width)} {int(height)}" width="100%" xmlns="http://www.w3.org/2000/svg">
      {"".join(grid_lines)}
      {"".join(note_rects)}
      {ref_path}
      {usr_path}
      <text x="{pad_l}" y="{height - 6}" fill="#94a3b8" font-size="11">0.0s</text>
      <text x="{width - pad_r - 45}" y="{height - 6}" fill="#94a3b8" font-size="11">{duration:.1f}s</text>
    </svg>
    """


def render_html_report(
    reference: ReferenceAnalysis,
    user_frames: List[PitchFrame],
    report: VocalReport,
    output_path: Path,
) -> Path:
    """渲染并写入完整 HTML 唱功诊断报告。"""
    radar_svg = _build_radar_svg(report)
    curve_svg = _build_pitch_curve_svg(reference, user_frames, report)

    tags_html = "".join(
        f'<span class="tag">{html.escape(t)}</span>' for t in report.persona_tags
    )
    advice_html = "".join(
        f"<li>{html.escape(a)}</li>" for a in report.summary_advice
    )

    phrase_rows = []
    for p in report.phrases:
        badge_cls = p.rating.lower()
        lyric = html.escape(p.lyric or f"第 {p.phrase_index + 1} 句")
        phrase_rows.append(
            f"""
            <tr>
              <td>#{p.phrase_index + 1}</td>
              <td>{p.start_time:.1f}s – {p.end_time:.1f}s</td>
              <td>{lyric}</td>
              <td><strong>{p.score:.1f}</strong> <span class="badge {badge_cls}">{p.rating}</span></td>
              <td>{p.pitch_score:.0f} ({p.signed_cent_bias:+.0f}¢)</td>
              <td>{p.rhythm_score:.0f} ({p.onset_offset_ms:+.0f}ms)</td>
              <td>{p.stability_score:.0f}</td>
              <td>{html.escape(p.feedback)}</td>
            </tr>
            """
        )

    doc = f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1.0"/>
<title>{html.escape(report.title)} - 魅KTV式多维唱功报告</title>
<style>
  body {{
    margin: 0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", sans-serif;
    background: radial-gradient(circle at top right, #1e1b4b, #090d16 65%);
    color: #f8fafc; padding: 28px;
  }}
  .container {{ max-width: 1020px; margin: 0 auto; }}
  .hero {{
    display: grid; grid-template-columns: 1.2fr 1fr; gap: 20px;
    background: rgba(15, 23, 42, 0.78); border: 1px solid rgba(148,163,184,0.18);
    border-radius: 20px; padding: 24px; backdrop-filter: blur(12px);
  }}
  .grade {{
    font-size: 64px; font-weight: 900; line-height: 1;
    background: linear-gradient(135deg, #f472b6, #38bdf8);
    -webkit-background-clip: text; -webkit-text-fill-color: transparent;
  }}
  .score-num {{ font-size: 24px; font-weight: 700; color: #e2e8f0; margin-left: 12px; white-space: nowrap; }}
  .tag {{
    display: inline-block; padding: 4px 12px; margin: 6px 6px 0 0; border-radius: 999px;
    background: rgba(236,72,153,0.18); border: 1px solid rgba(244,114,182,0.4);
    color: #fbcfe8; font-size: 13px;
  }}
  .meta-grid {{
    display: grid; grid-template-columns: repeat(3, 1fr); gap: 10px; margin-top: 16px;
  }}
  .meta-box {{
    background: rgba(30,41,59,0.7); border-radius: 12px; padding: 10px 12px; font-size: 13px;
  }}
  .meta-box span {{ display: block; color: #94a3b8; font-size: 11px; }}
  .card {{
    margin-top: 20px; background: rgba(15,23,42,0.78);
    border: 1px solid rgba(148,163,184,0.18); border-radius: 18px; padding: 20px;
  }}
  h2 {{ margin: 0 0 12px 0; font-size: 18px; color: #e2e8f0; }}
  table {{ width: 100%; border-collapse: collapse; font-size: 13px; }}
  th, td {{ padding: 10px 8px; border-bottom: 1px solid rgba(148,163,184,0.14); text-align: left; }}
  th {{ color: #94a3b8; font-weight: 600; }}
  .badge {{ padding: 2px 8px; border-radius: 999px; font-size: 11px; font-weight: 700; }}
  .badge.perfect {{ background: rgba(16,185,129,0.22); color: #6ee7b7; }}
  .badge.great {{ background: rgba(56,189,248,0.22); color: #7dd3fc; }}
  .badge.good {{ background: rgba(245,158,11,0.22); color: #fcd34d; }}
  .badge.miss {{ background: rgba(239,68,68,0.22); color: #fca5a5; }}
  .legend {{ font-size: 12px; color: #94a3b8; margin-bottom: 8px; }}
  .dot-ref {{ color: #38bdf8; }} .dot-usr {{ color: #f472b6; }}
</style>
</head>
<body>
<div class="container">
  <div class="hero">
    <div>
      <div style="color:#94a3b8;font-size:13px;">VocalPitchStudio · 魅KTV式多维唱功诊断报告</div>
      <h1 style="margin:6px 0 12px 0;font-size:26px;">{html.escape(report.title)}</h1>
      <div style="display:flex;align-items:baseline;">
        <span class="grade">{report.grade}</span>
        <span class="score-num">{report.total_score:.1f} / 100</span>
      </div>
      <div style="margin-top:8px;">{tags_html}</div>
      <div class="meta-grid">
        <div class="meta-box"><span>有效音域</span><strong>{report.lowest_note or "--"} ~ {report.highest_note or "--"}</strong></div>
        <div class="meta-box"><span>颤音 / 滑音</span><strong>{report.vibrato_count} 次 / {report.glissando_count} 次</strong></div>
        <div class="meta-box"><span>延迟补偿 / 八度</span><strong>{report.estimated_latency_ms:+.0f}ms / {report.octave_shift_semitones:+d} 半音</strong></div>
      </div>
      <ul style="margin:14px 0 0 18px;color:#cbd5e1;font-size:13px;line-height:1.7;">
        {advice_html}
      </ul>
    </div>
    <div style="display:flex;align-items:center;justify-content:center;">
      {radar_svg}
    </div>
  </div>

  <div class="card">
    <h2>双轨音高对比曲线</h2>
    <div class="legend">
      <span class="dot-ref">■ 蓝色音高块</span> = 提取的原唱参考音高 &nbsp;&nbsp;
      <span class="dot-usr">━ 粉色曲线</span> = 你的实际演唱音高（已完成延迟与八度对齐）
    </div>
    {curve_svg}
  </div>

  <div class="card">
    <h2>逐句评分与诊断复盘</h2>
    <div style="overflow-x:auto;">
    <table>
      <thead>
        <tr>
          <th>句号</th><th>时间</th><th>歌词 / 乐句</th><th>综合得分</th>
          <th>音准 (偏差)</th><th>节奏 (进唱)</th><th>气息稳音</th><th>诊断建议</th>
        </tr>
      </thead>
      <tbody>
        {"".join(phrase_rows)}
      </tbody>
    </table>
    </div>
  </div>
</div>
</body>
</html>
"""
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(doc, encoding="utf-8")
    return output_path
