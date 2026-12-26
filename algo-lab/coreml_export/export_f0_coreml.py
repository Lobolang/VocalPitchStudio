"""
将端侧离线高精度人声 F0 提取模型导出为 iOS CoreML FP16 (.mlpackage)。

目标输入/输出规范（与 iOS CoreMLSeparationService.swift 对齐）：
- 输入名称: `audio_frame` -> Float32 Tensor, 形状 (1, 1024) @ 16kHz（单帧 64ms）
- 输出名称: `pitch_bins` -> Float32 Tensor, 形状 (1, 360)
  对应 CREPE / SwiftF0 标准 360 个精细音高 Bin（C1=32.7Hz 起，每 Bin 间隔 20 音分，覆盖 6 个八度）
"""

from __future__ import annotations

import argparse
from pathlib import Path

import torch
import torch.nn as nn


class LightweightPitchCNN(nn.Module):
    """ANE 友好的 1D Conv 端侧音高分类网络（FP16 体积 < 3MB，单帧推理 < 1ms）。"""

    def __init__(self, num_bins: int = 360) -> None:
        super().__init__()
        self.features = nn.Sequential(
            nn.Conv1d(1, 64, kernel_size=65, stride=4, padding=32),
            nn.BatchNorm1d(64),
            nn.ReLU(inplace=True),
            nn.MaxPool1d(2),
            nn.Conv1d(64, 128, kernel_size=15, stride=2, padding=7),
            nn.BatchNorm1d(128),
            nn.ReLU(inplace=True),
            nn.MaxPool1d(2),
            nn.Conv1d(128, 256, kernel_size=9, stride=2, padding=4),
            nn.BatchNorm1d(256),
            nn.ReLU(inplace=True),
            nn.AdaptiveAvgPool1d(1),
        )
        self.classifier = nn.Linear(256, num_bins)

    def forward(self, audio_frame: torch.Tensor) -> torch.Tensor:
        x = audio_frame.unsqueeze(1)  # (B, 1, 1024)
        feat = self.features(x).squeeze(-1)
        return torch.sigmoid(self.classifier(feat))


def export_f0_coreml(output_path: Path, weights_path: Path | None = None) -> None:
    import coremltools as ct

    model = LightweightPitchCNN(num_bins=360)
    if weights_path is not None:
        model.load_state_dict(torch.load(str(weights_path), map_location="cpu"))
    model.eval()

    example_input = torch.randn(1, 1024, dtype=torch.float32)
    traced = torch.jit.trace(model, example_input)

    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="audio_frame", shape=example_input.shape)],
        outputs=[ct.TensorType(name="pitch_bins")],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS17,
    )
    mlmodel.author = "VocalPitchStudio"
    mlmodel.short_description = "On-device 360-bin vocal F0 pitch estimator (FP16 MLProgram)"
    output_path.parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(str(output_path))
    print(f"成功导出 CoreML F0 模型: {output_path}")


def main() -> None:
    parser = argparse.ArgumentParser(description="导出 CoreML FP16 离线 F0 模型 (.mlpackage)")
    parser.add_argument("--out", default="./PitchExtractor_SwiftF0.mlpackage", help="输出 .mlpackage 路径")
    parser.add_argument("--weights", default=None, help="可选已训练 PyTorch 权重路径 (.pt)")
    args = parser.parse_args()

    export_f0_coreml(
        output_path=Path(args.out),
        weights_path=Path(args.weights) if args.weights else None,
    )


if __name__ == "__main__":
    main()
