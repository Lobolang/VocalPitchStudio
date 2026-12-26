"""
核心数据模型（与 iOS Swift 工程 Sources/Models/*.swift 保持 1:1 字段与语义对齐）。
"""

from __future__ import annotations

from dataclasses import asdict, dataclass, field
from typing import Any, Dict, List, Optional


@dataclass
class PitchFrame:
    """单帧音高与能量数据（默认步长约 10ms）。"""

    time: float            # 秒
    frequency: float       # Hz（0 表示静音/清音）
    midi: float            # 连续半音值（0 表示无音高）
    confidence: float      # 周期性置信度 [0, 1]
    rms_db: float          # 短时响度 dBFS
    is_voiced: bool        # 是否通过 VAD 与置信度门限


@dataclass
class NoteBlock:
    """KTV 滚动音高卷帘中的量化音符条块。"""

    start_time: float
    end_time: float
    midi_pitch: float      # 目标中心 MIDI 半音值（如 60.0 = C4）
    confidence: float = 1.0


@dataclass
class VocalPhrase:
    """自动切分或与 LRC 对齐的乐句区间。"""

    index: int
    start_time: float
    end_time: float
    lyric: str = ""
    notes: List[NoteBlock] = field(default_factory=list)


@dataclass
class ReferenceAnalysis:
    """单首导入歌曲离线去伴奏与音高分析后的缓存产物（对应 reference_analysis.json）。"""

    song_id: str
    title: str
    duration: float
    sample_rate: int
    hop_seconds: float
    estimated_bpm: float
    estimated_key: str
    separation_mode: str   # "demucs" | "mdx_net" | "dsp_fallback"
    frames: List[PitchFrame]
    phrases: List[VocalPhrase]

    def to_dict(self) -> Dict[str, Any]:
        return asdict(self)


@dataclass
class TechniqueEvent:
    """声乐技巧检出事件（颤音、滑音、高音突破等）。"""

    kind: str              # "vibrato" | "glissando" | "high_note"
    start_time: float
    end_time: float
    detail: str
    value: float           # 如颤音频率 Hz、滑音跨度半音数、最高音 MIDI


@dataclass
class PhraseEvaluation:
    """单句评分与诊断明细（支持逐句复盘与问题定位）。"""

    phrase_index: int
    start_time: float
    end_time: float
    lyric: str
    score: float           # 0 - 100
    rating: str            # "Perfect" | "Great" | "Good" | "Miss"
    pitch_score: float
    rhythm_score: float
    stability_score: float
    mean_cent_error: float
    signed_cent_bias: float    # >0 偏高，<0 偏低
    onset_offset_ms: float     # >0 拖拍，<0 抢拍
    coverage: float
    feedback: str


@dataclass
class DimensionScores:
    """魅KTV式 6 维唱功雷达图得分（每项 0 - 100）。"""

    pitch: float           # 音准 (35%)
    rhythm: float          # 节奏 (20%)
    breath_stability: float  # 气息与稳音 (15%)
    expression: float      # 表现力与情感 (10%)
    techniques: float      # 声乐技巧 (10%)
    completeness: float    # 完整度 (10%)


@dataclass
class VocalReport:
    """全曲终局多维唱功诊断报告。"""

    song_id: str
    title: str
    total_score: float
    grade: str             # SSS / SS / S / A / B / C
    dimensions: DimensionScores
    estimated_latency_ms: float
    octave_shift_semitones: int   # 0, +12, -12
    lowest_note: Optional[str]
    highest_note: Optional[str]
    vibrato_count: int
    glissando_count: int
    persona_tags: List[str]
    summary_advice: List[str]
    techniques: List[TechniqueEvent]
    phrases: List[PhraseEvaluation]
    highlights: List[PhraseEvaluation]
    weak_spots: List[PhraseEvaluation]

    def to_dict(self) -> Dict[str, Any]:
        return asdict(self)
