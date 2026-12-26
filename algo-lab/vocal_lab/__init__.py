"""VocalPitchStudio Python 算法沙盒与 CoreML 模型导出工具链。"""

from .lrc import LRCLine, LRCLyrics, parse_lrc
from .models import (
    DimensionScores,
    NoteBlock,
    PhraseEvaluation,
    PitchFrame,
    ReferenceAnalysis,
    TechniqueEvent,
    VocalPhrase,
    VocalReport,
)
from .pitch import (
    build_reference_analysis,
    extract_pitch_track,
    freq_to_midi,
    midi_to_freq,
    midi_to_note_name,
)
from .scoring import ScoringConfig, evaluate_performance

__all__ = [
    "LRCLine",
    "LRCLyrics",
    "parse_lrc",
    "DimensionScores",
    "NoteBlock",
    "PhraseEvaluation",
    "PitchFrame",
    "ReferenceAnalysis",
    "TechniqueEvent",
    "VocalPhrase",
    "VocalReport",
    "build_reference_analysis",
    "extract_pitch_track",
    "freq_to_midi",
    "midi_to_freq",
    "midi_to_note_name",
    "ScoringConfig",
    "evaluate_performance",
]
