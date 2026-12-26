"""
标准 .lrc 歌词解析器：
- 支持 [mm:ss.xx] / [mm:ss.xxx] / [mm:ss] 格式
- 支持单行多个时间戳（如副歌复用 [00:45.10][01:52.30]歌词内容）
- 支持 [offset:±ms] 全局时间偏移与 [ti:] [ar:] [al:] 元数据
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Dict, List, Optional

_TIME_TAG_RE = re.compile(r"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]")
_META_TAG_RE = re.compile(r"^\[([a-zA-Z]+):(.*)\]$")


@dataclass
class LRCLine:
    time: float
    text: str
    end_time: Optional[float] = None


@dataclass
class LRCLyrics:
    title: Optional[str] = None
    artist: Optional[str] = None
    album: Optional[str] = None
    offset_ms: int = 0
    lines: List[LRCLine] = field(default_factory=list)

    def line_at(self, time_sec: float) -> Optional[LRCLine]:
        """二分查找当前时间点对应的歌词行。"""
        if not self.lines:
            return None
        lo, hi = 0, len(self.lines) - 1
        idx = -1
        while lo <= hi:
            mid = (lo + hi) // 2
            if self.lines[mid].time <= time_sec:
                idx = mid
                lo = mid + 1
            else:
                hi = mid - 1
        return self.lines[idx] if idx >= 0 else None

    def lyrics_for_span(self, start_time: float, end_time: float) -> str:
        """将落入某乐句时间范围内的歌词拼接为乐句字幕。"""
        matched = [
            ln.text
            for ln in self.lines
            if ln.text and (start_time - 0.35 <= ln.time <= end_time + 0.15)
        ]
        return " / ".join(matched)


def parse_lrc(content: str) -> LRCLyrics:
    """解析 LRC 文本内容并返回按时间排序的 LRCLyrics。"""
    metadata: Dict[str, str] = {}
    raw_entries: List[LRCLine] = []

    for raw_line in content.splitlines():
        line = raw_line.strip()
        if not line:
            continue

        time_matches = list(_TIME_TAG_RE.finditer(line))
        if not time_matches:
            meta_match = _META_TAG_RE.match(line)
            if meta_match:
                key = meta_match.group(1).lower()
                val = meta_match.group(2).strip()
                metadata[key] = val
            continue

        # 去掉所有时间标签后的纯歌词文本
        lyric_text = _TIME_TAG_RE.sub("", line).strip()
        for m in time_matches:
            minutes = int(m.group(1))
            seconds = int(m.group(2))
            frac_str = m.group(3)
            if frac_str is None:
                frac = 0.0
            elif len(frac_str) == 1:
                frac = int(frac_str) / 10.0
            elif len(frac_str) == 2:
                frac = int(frac_str) / 100.0
            else:
                frac = int(frac_str[:3]) / 1000.0

            timestamp = minutes * 60.0 + seconds + frac
            raw_entries.append(LRCLine(time=timestamp, text=lyric_text))

    offset_ms = 0
    if "offset" in metadata:
        try:
            offset_ms = int(float(metadata["offset"]))
        except ValueError:
            offset_ms = 0

    # LRC 规范中正 offset 表示歌词提前，负 offset 表示延后，统一换算为显示时间偏移
    offset_sec = -offset_ms / 1000.0
    adjusted: List[LRCLine] = []
    for entry in raw_entries:
        t = max(0.0, entry.time + offset_sec)
        adjusted.append(LRCLine(time=t, text=entry.text))

    adjusted.sort(key=lambda x: x.time)
    for i in range(len(adjusted) - 1):
        adjusted[i].end_time = adjusted[i + 1].time

    return LRCLyrics(
        title=metadata.get("ti"),
        artist=metadata.get("ar"),
        album=metadata.get("al"),
        offset_ms=offset_ms,
        lines=adjusted,
    )
