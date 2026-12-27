"""
VocalPitchStudio 免费开源 Seed-VC 本地歌声转换服务（适配 Windows + NVIDIA RTX 4070 8GB）
接口：
  GET  /health  -> 服务状态与 GPU 信息
  POST /convert -> multipart/form-data:
      - ref_audio:    用户的 10-30s 干声（音色参考）
      - source_audio: 原唱的 AI 分离干声（保留原唱 100% 音准/节奏/气息/咬字/假声/颤音）
      - f0_condition: "true"（唱歌模式必开）
      - diffusion_steps: 25
    返回：audio/wav（用你的音色唱出的原唱满分干声，手机 App 自动与原曲 BGM 混音回放）
"""
import os
import socket
import subprocess
import sys
import tempfile
from pathlib import Path

import uvicorn
from fastapi import FastAPI, File, Form, HTTPException, UploadFile
from fastapi.responses import FileResponse

app = FastAPI(title="VocalPitchStudio Seed-VC Local Bridge")
SEED_VC_DIR = Path(__file__).resolve().parent / "seed-vc-repo"


def get_lan_ip() -> str:
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except Exception:
        return "127.0.0.1"


@app.get("/health")
def health():
    import torch
    return {
        "status": "ok",
        "cuda": torch.cuda.is_available(),
        "gpu": torch.cuda.get_device_name(0) if torch.cuda.is_available() else "CPU",
        "seed_vc_ready": (SEED_VC_DIR / "inference.py").exists(),
    }


def ensure_wav(src_path: Path, dst_wav: Path) -> Path:
    """将 iPhone 上传的 .m4a / .aac / 任意音频转为标准 44.1kHz 16-bit PCM WAV，避免 Windows 缺少 ffmpeg 报错。"""
    if src_path.suffix.lower() == ".wav":
        return src_path
    try:
        import av
        import numpy as np
        import soundfile as sf

        container = av.open(str(src_path))
        stream = next(s for s in container.streams if s.type == "audio")
        resampler = av.AudioResampler(format="flt", layout="mono", rate=44100)
        chunks = []
        for frame in container.decode(stream):
            for rf in resampler.resample(frame):
                arr = rf.to_ndarray()
                chunks.append(arr.reshape(-1))
        container.close()
        if chunks:
            audio = np.concatenate(chunks)
            sf.write(str(dst_wav), audio, 44100, subtype="PCM_16")
            return dst_wav
    except Exception:
        pass
    return src_path


@app.post("/convert")
async def convert_voice(
    ref_audio: UploadFile = File(...),
    source_audio: UploadFile = File(...),
    f0_condition: str = Form("true"),
    auto_f0_adjust: str = Form("false"),
    diffusion_steps: int = Form(25),
):
    inference_py = SEED_VC_DIR / "inference.py"
    if not inference_py.exists():
        raise HTTPException(
            status_code=503,
            detail="未检测到 seed-vc-repo/inference.py，请先运行 start_seedvc_windows.bat 完成初始化。",
        )

    with tempfile.TemporaryDirectory(prefix="vps_svc_") as tmp:
        tmp_dir = Path(tmp)
        ref_raw = tmp_dir / f"ref_{ref_audio.filename or 'ref.wav'}"
        src_raw = tmp_dir / f"src_{source_audio.filename or 'src.wav'}"
        out_dir = tmp_dir / "out"
        out_dir.mkdir(exist_ok=True)

        ref_raw.write_bytes(await ref_audio.read())
        src_raw.write_bytes(await source_audio.read())

        ref_path = ensure_wav(ref_raw, tmp_dir / "ref_pcm.wav")
        src_path = ensure_wav(src_raw, tmp_dir / "src_pcm.wav")

        cmd = [
            sys.executable,
            str(inference_py),
            "--source", str(src_path),
            "--target", str(ref_path),
            "--output", str(out_dir),
            "--diffusion-steps", str(max(10, min(50, diffusion_steps))),
            "--f0-condition", "True" if f0_condition.lower() == "true" else "False",
            "--auto-f0-adjust", "True" if auto_f0_adjust.lower() == "true" else "False",
            "--fp16", "True",
        ]
        proc = subprocess.run(cmd, cwd=str(SEED_VC_DIR), capture_output=True, text=True)
        if proc.returncode != 0:
            raise HTTPException(status_code=500, detail=(proc.stderr or proc.stdout)[-400:])

        wavs = sorted(out_dir.glob("*.wav"), key=lambda p: p.stat().st_mtime, reverse=True)
        if not wavs:
            raise HTTPException(status_code=500, detail="Seed-VC 未生成输出 WAV 文件")

        final_bytes = wavs[0].read_bytes()
        persist_out = Path(tempfile.gettempdir()) / f"vps_svc_result_{os.getpid()}.wav"
        persist_out.write_bytes(final_bytes)
        return FileResponse(str(persist_out), media_type="audio/wav", filename="converted.wav")


if __name__ == "__main__":
    lan_ip = get_lan_ip()
    print("=" * 60)
    print(f"  VocalPitchStudio Seed-VC 本地歌声转换服务已启动")
    print(f"  手机 App 实验室里填入地址：http://{lan_ip}:7865")
    print("=" * 60)
    uvicorn.run(app, host="0.0.0.0", port=7865)
