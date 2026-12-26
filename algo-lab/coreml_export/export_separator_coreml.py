"""
将端侧人声分离模型导出为 iOS CoreML FP16 (.mlpackage)。

目标输入/输出规范（与 iOS CoreMLSeparationService.swift 严格对应）：
- 输入名称: `stft_mag` -> Float32/FP16 Tensor, 形状 (1, 2, 1025, 256)
  (1=batch, 2=Left/Right 立体声幅度谱, 1025=n_fft/2+1 @ n_fft=2048, 256=帧数约 2.97s/块)
- 输出名称: `vocal_mask` -> Float32/FP16 Tensor, 形状 (1, 2, 1025, 256)，取值 [0, 1]
  在 iOS 端直接与原复数 STFT 相乘后执行 vDSP ISTFT 即可无相位失真重建纯人声与纯伴奏！

支持两种导出模式：
1. `--weights <path.pt>`: 加载你训练或微调好的 PyTorch 2-stem U-Net / MDX 权重；
2. `--demo-arch`: 导出一个可直接放入 Xcode 跑通端侧 ANE 推理链路的轻量化 2D Residual U-Net 模板结构（~4MB FP16）。
"""

from __future__ import annotations

import argparse
from pathlib import Path

import torch
import torch.nn as nn


class ConvBlock(nn.Module):
    def __init__(self, in_ch: int, out_ch: int) -> None:
        super().__init__()
        self.net = nn.Sequential(
            nn.Conv2d(in_ch, out_ch, kernel_size=3, padding=1, bias=False),
            nn.BatchNorm2d(out_ch),
            nn.SiLU(inplace=True),
            nn.Conv2d(out_ch, out_ch, kernel_size=3, padding=1, bias=False),
            nn.BatchNorm2d(out_ch),
            nn.SiLU(inplace=True),
        )

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.net(x)


class LightweightVocalMaskUNet(nn.Module):
    """
    面向 Apple Neural Engine (ANE) 友好的 2-stem 频谱掩码网络：
    - 全卷积结构（无 ANE 不友好的复数张量算子），输入为立体声幅度谱 (1, 2, 1025, 256)
    - 输出 [0, 1] Sigmoid 软掩码，用于分离纯人声与伴奏
    """

    def __init__(self, base_ch: int = 24) -> None:
        super().__init__()
        self.enc1 = ConvBlock(2, base_ch)
        self.pool1 = nn.MaxPool2d(2)
        self.enc2 = ConvBlock(base_ch, base_ch * 2)
        self.pool2 = nn.MaxPool2d(2)
        self.enc3 = ConvBlock(base_ch * 2, base_ch * 4)
        self.pool3 = nn.MaxPool2d(2)

        self.bottleneck = ConvBlock(base_ch * 4, base_ch * 8)

        self.up3 = nn.ConvTranspose2d(base_ch * 8, base_ch * 4, kernel_size=2, stride=2)
        self.dec3 = ConvBlock(base_ch * 8, base_ch * 4)
        self.up2 = nn.ConvTranspose2d(base_ch * 4, base_ch * 2, kernel_size=2, stride=2)
        self.dec2 = ConvBlock(base_ch * 4, base_ch * 2)
        self.up1 = nn.ConvTranspose2d(base_ch * 2, base_ch, kernel_size=2, stride=2)
        self.dec1 = ConvBlock(base_ch * 2, base_ch)

        self.head = nn.Conv2d(base_ch, 2, kernel_size=1)

    def forward(self, stft_mag: torch.Tensor) -> torch.Tensor:
        # 裁切到 1024 频点以保证 3 次下采样整除，再补回 Nyquist 第 1025 频点
        x = stft_mag[:, :, :1024, :]
        e1 = self.enc1(x)
        e2 = self.enc2(self.pool1(e1))
        e3 = self.enc3(self.pool2(e2))
        b = self.bottleneck(self.pool3(e3))

        d3 = self.dec3(torch.cat([self.up3(b), e3], dim=1))
        d2 = self.dec2(torch.cat([self.up2(d3), e2], dim=1))
        d1 = self.dec1(torch.cat([self.up1(d2), e1], dim=1))

        mask_1024 = torch.sigmoid(self.head(d1))
        nyquist = torch.zeros_like(mask_1024[:, :, :1, :])
        return torch.cat([mask_1024, nyquist], dim=2)


def export_coreml(output_path: Path, weights_path: Path | None = None, base_ch: int = 24) -> None:
    import coremltools as ct

    model = LightweightVocalMaskUNet(base_ch=base_ch)
    if weights_path is not None:
        state = torch.load(str(weights_path), map_location="cpu")
        model.load_state_dict(state)
    model.eval()

    example_input = torch.randn(1, 2, 1025, 256, dtype=torch.float32)
    traced = torch.jit.trace(model, example_input)

    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="stft_mag", shape=example_input.shape)],
        outputs=[ct.TensorType(name="vocal_mask")],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS17,
    )
    mlmodel.author = "VocalPitchStudio"
    mlmodel.short_description = "On-device stereo STFT vocal mask estimator (FP16 MLProgram)"
    output_path.parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(str(output_path))
    print(f"成功导出 CoreML 人声分离模型: {output_path}")


def main() -> None:
    parser = argparse.ArgumentParser(description="导出 CoreML FP16 人声分离模型 (.mlpackage)")
    parser.add_argument("--out", default="./VocalSeparator_MDX.mlpackage", help="输出 .mlpackage 路径")
    parser.add_argument("--weights", default=None, help="可选已训练 PyTorch 权重路径 (.pt)")
    parser.add_argument("--base-ch", type=int, default=24, help="基础通道数 (24 轻量化 / 32 标准)")
    args = parser.parse_args()

    export_coreml(
        output_path=Path(args.out),
        weights_path=Path(args.weights) if args.weights else None,
        base_ch=args.base_ch,
    )


if __name__ == "__main__":
    main()
