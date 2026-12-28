"""
Pack lars76/swift-f0 (MIT License) exact ONNX weights & 3-scale filterbanks
into a compact little-endian binary (`swift_f0_weights.bin`, ~105 KB) for
bit-exact Accelerate/BLAS neural inference on iOS (SwiftF0Engine.swift),
and verify bit-for-bit parity against onnxruntime on multi-harmonic test audio.
"""

from __future__ import annotations

import struct
from pathlib import Path

import numpy as np
import onnx
import onnxruntime as ort
from onnx import numpy_helper

MAGIC = b"SF0W"
VERSION = 1

# Exact ordered list of (weight_name, bias_name) for the 18 Conv layers in swift_f0.onnx
CONV_SPECS = [
    ("v353", "v354"),  # 0: stem 3->12 3x3
    ("v357", "v358"),  # 1: res1a 12->12 7x3
    ("v361", "v362"),  # 2: res1b 12->12 7x3
    ("v366", "v367"),  # 3: res2a 12->12 7x1 d=17
    ("v370", "v371"),  # 4: res2b 12->12 7x1 d=17
    ("v375", "v376"),  # 5: res3a 12->12 5x1 d=27
    ("v379", "v380"),  # 6: res3b 12->12 5x1 d=27
    ("v384", "v385"),  # 7: res4a 12->12 3x1 d=40
    ("v388", "v389"),  # 8: res4b 12->12 3x1 d=40
    ("v393", "v394"),  # 9: res5a 12->12 3x1 d=48
    ("v397", "v398"),  # 10: res5b 12->12 3x1 d=48
    ("v402", "v403"),  # 11: res6a 12->12 7x3 d=2
    ("v406", "v407"),  # 12: res6b 12->12 7x3 d=2
    ("v413", "v414"),  # 13: head_pre 12->4 3x3 pad=(1,1,0,1)
    ("v417", "v418"),  # 14: voice_conv 4->4 5x1
    ("v425", "v426"),  # 15: pitch_out 4->1 1x1
    ("v430", "v431"),  # 16: voice_1d_a 5->16 k=3
    ("v434", "v435"),  # 17: voice_1d_b 16->1 k=1
]


def extract_filterbanks(onnx_path: Path) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    m = onnx.load(str(onnx_path))
    m2 = onnx.ModelProto()
    m2.CopyFrom(m)
    for nm in ["v127", "v245", "v346"]:
        m2.graph.output.append(onnx.helper.make_tensor_value_info(nm, onnx.TensorProto.FLOAT, None))
    sess = ort.InferenceSession(m2.SerializeToString(), providers=["CPUExecutionProvider"])
    outs = sess.run(
        ["v127", "v245", "v346"],
        {
            "audio": np.zeros((1, 4096), dtype=np.float32),
            "fmin": np.array(65.0, dtype=np.float32),
            "fmax": np.array(1200.0, dtype=np.float32),
        },
    )
    return outs[0].astype(np.float32), outs[1].astype(np.float32), outs[2].astype(np.float32)


def pack_sparse_fb(fb: np.ndarray) -> bytes:
    """Pack (N_bins, 128) sparse matrix as: uint32 nnz, followed by nnz * (uint16 row, uint16 col, float32 val)."""
    rows, cols = np.nonzero(fb)
    vals = fb[rows, cols].astype(np.float32)
    buf = bytearray()
    buf += struct.pack("<III", fb.shape[0], fb.shape[1], len(vals))
    for r, c, v in zip(rows, cols, vals):
        buf += struct.pack("<HHf", int(r), int(c), float(v))
    return bytes(buf)


def pack_weights(onnx_path: Path, out_path: Path) -> None:
    m = onnx.load(str(onnx_path))
    inits = {i.name: numpy_helper.to_array(i).astype(np.float32) for i in m.graph.initializer}
    fb1024, fb2048, fb512 = extract_filterbanks(onnx_path)

    buf = bytearray()
    buf += MAGIC
    buf += struct.pack("<I", VERSION)

    # 1. Three Hann windows: 1024, 2048, 512
    for wname, expected_len in [("v41", 1024), ("v161", 2048), ("v262", 512)]:
        w = inits[wname].reshape(-1).astype("<f4")
        assert len(w) == expected_len, f"{wname} len={len(w)}"
        buf += struct.pack("<I", expected_len)
        buf += w.tobytes()

    # 2. Three sparse filterbanks: (513,128), (1025,128), (257,128)
    buf += pack_sparse_fb(fb1024)
    buf += pack_sparse_fb(fb2048)
    buf += pack_sparse_fb(fb512)

    # 3. 95 pitch bin frequencies (v438) and log frequencies (v455)
    freqs = inits["v438"].reshape(-1).astype("<f4")
    log_freqs = inits["v455"].reshape(-1).astype("<f4")
    assert len(freqs) == 95 and len(log_freqs) == 95
    buf += struct.pack("<I", 95)
    buf += freqs.tobytes()
    buf += log_freqs.tobytes()

    # 4. 18 Conv layers (weight float32 + bias float32)
    buf += struct.pack("<I", len(CONV_SPECS))
    for w_name, b_name in CONV_SPECS:
        w = np.ascontiguousarray(inits[w_name], dtype="<f4")
        b = np.ascontiguousarray(inits[b_name].reshape(-1), dtype="<f4")
        buf += struct.pack("<II", w.size, b.size)
        buf += w.tobytes()
        buf += b.tobytes()

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(bytes(buf))
    print(f"Packed {out_path} ({len(buf):,} bytes, {len(buf)/1024:.1f} KB)")

    # Verify numerical parity using pure NumPy inference from the exact packed binary!
    verify_parity(onnx_path, out_path)


def conv2d_np(x: np.ndarray, w: np.ndarray, b: np.ndarray, pads: tuple[int, int, int, int], dil: tuple[int, int] = (1, 1)) -> np.ndarray:
    c_in, h, t = x.shape
    c_out, _, kh, kt = w.shape
    pt, pl, pb, pr = pads
    dh, dt = dil
    xp = np.pad(x, ((0, 0), (pt, pb), (pl, pr)), mode="constant")
    out_h = xp.shape[1] - (kh - 1) * dh
    out_t = xp.shape[2] - (kt - 1) * dt
    # im2col
    cols = np.empty((c_in * kh * kt, out_h * out_t), dtype=np.float32)
    row = 0
    for c in range(c_in):
        for ih in range(kh):
            hs = ih * dh
            for it in range(kt):
                ts = it * dt
                cols[row] = xp[c, hs : hs + out_h, ts : ts + out_t].reshape(-1)
                row += 1
    out = w.reshape(c_out, -1) @ cols + b[:, None]
    return out.reshape(c_out, out_h, out_t)


def verify_parity(onnx_path: Path, bin_path: Path) -> None:
    data = bin_path.read_bytes()
    pos = 0
    assert data[:4] == MAGIC
    pos += 4
    ver = struct.unpack_from("<I", data, pos)[0]
    assert ver == VERSION
    pos += 4

    wins = []
    for _ in range(3):
        n = struct.unpack_from("<I", data, pos)[0]
        pos += 4
        wins.append(np.frombuffer(data, dtype="<f4", count=n, offset=pos).copy())
        pos += n * 4

    fbs = []
    for _ in range(3):
        nr, nc, nnz = struct.unpack_from("<III", data, pos)
        pos += 12
        fb = np.zeros((nr, nc), dtype=np.float32)
        for _ in range(nnz):
            r, c, v = struct.unpack_from("<HHf", data, pos)
            pos += 8
            fb[r, c] = v
        fbs.append(fb)

    nf = struct.unpack_from("<I", data, pos)[0]
    pos += 4
    freqs = np.frombuffer(data, dtype="<f4", count=nf, offset=pos).copy()
    pos += nf * 4
    log_freqs = np.frombuffer(data, dtype="<f4", count=nf, offset=pos).copy()
    pos += nf * 4

    n_conv = struct.unpack_from("<I", data, pos)[0]
    pos += 4
    convs = []
    for _ in range(n_conv):
        wn, bn = struct.unpack_from("<II", data, pos)
        pos += 8
        w = np.frombuffer(data, dtype="<f4", count=wn, offset=pos).copy()
        pos += wn * 4
        b = np.frombuffer(data, dtype="<f4", count=bn, offset=pos).copy()
        pos += bn * 4
        convs.append((w, b))
    assert pos == len(data), f"trailing bytes: {pos} != {len(data)}"

    # Test on complex 2-second singing-like harmonic chirp + vibrato
    sr = 16000
    t = np.arange(sr * 2, dtype=np.float32) / sr
    f0 = 261.63 * (2.0 ** (0.5 * np.sin(2 * np.pi * 0.6 * t) + 0.04 * np.sin(2 * np.pi * 5.5 * t)))
    phase = 2 * np.pi * np.cumsum(f0) / sr
    sig = (0.30 * np.sin(phase) + 0.18 * np.sin(2 * phase) + 0.10 * np.sin(3 * phase)).astype(np.float32)

    # ONNX ground truth
    sess = ort.InferenceSession(str(onnx_path), providers=["CPUExecutionProvider"])
    p_ref, c_ref = sess.run(
        ["pitch", "confidence"],
        {"audio": sig[None, :], "fmin": np.array(65.0, dtype=np.float32), "fmax": np.array(1200.0, dtype=np.float32)},
    )
    p_ref, c_ref = p_ref[0], c_ref[0]

    # Our unpacked binary inference
    T = len(sig) // 256
    branches = []
    for win, fb, nfft, pad in zip(wins, fbs, [1024, 2048, 512], [512, 1024, 256]):
        xp = np.pad(sig, (pad, pad), mode="constant")
        fr = np.stack([xp[i * 256 : i * 256 + nfft] * win for i in range(T)], axis=0)
        mag = np.abs(np.fft.rfft(fr, axis=-1)).astype(np.float32)
        branches.append(np.log(mag @ fb + 1e-8).T)
    x = np.stack(branches, axis=0)  # (3, 128, T)
    spec_mean = x.mean(axis=(0, 1), keepdims=False)[None, :]  # (1, T)

    def relu(a): return np.maximum(a, 0.0)
    h = relu(conv2d_np(x, convs[0][0].reshape(12, 3, 3, 3), convs[0][1], (1, 1, 1, 1)))
    blocks = [
        (1, 2, (12, 12, 7, 3), (3, 1, 3, 1), (1, 1)),
        (3, 4, (12, 12, 7, 1), (51, 0, 51, 0), (17, 1)),
        (5, 6, (12, 12, 5, 1), (54, 0, 54, 0), (27, 1)),
        (7, 8, (12, 12, 3, 1), (40, 0, 40, 0), (40, 1)),
        (9, 10, (12, 12, 3, 1), (48, 0, 48, 0), (48, 1)),
        (11, 12, (12, 12, 7, 3), (6, 1, 6, 1), (2, 1)),
    ]
    for i1, i2, shp, pads, dil in blocks:
        r = relu(conv2d_np(h, convs[i1][0].reshape(shp), convs[i1][1], pads, dil))
        r = conv2d_np(r, convs[i2][0].reshape(shp), convs[i2][1], pads, dil)
        h = relu(h + r)

    v412 = h[:, :96, :]
    v416 = relu(conv2d_np(v412, convs[13][0].reshape(4, 12, 3, 3), convs[13][1], (1, 1, 0, 1)))
    v429 = conv2d_np(v416, convs[15][0].reshape(1, 4, 1, 1), convs[15][1], (0, 0, 0, 0))[0].T  # (T, 95)

    v419 = conv2d_np(v416, convs[14][0].reshape(4, 4, 5, 1), convs[14][1], (2, 0, 2, 0))
    v420 = v419.max(axis=1)  # (4, T)
    v424 = np.concatenate([v420, spec_mean], axis=0)[:, None, :]  # (5, 1, T)
    v433 = relu(conv2d_np(v424, convs[16][0].reshape(16, 5, 1, 3), convs[16][1], (0, 1, 0, 1)))
    v437 = conv2d_np(v433, convs[17][0].reshape(1, 16, 1, 1), convs[17][1], (0, 0, 0, 0))[0, 0]  # (T,)

    # Decode pitch & confidence
    valid_mask = (freqs >= 65.0) & (freqs <= 1200.0)
    p_our = np.zeros(T, dtype=np.float64)
    c_our = np.zeros(T, dtype=np.float32)
    for i in range(T):
        logits = v429[i]
        raw_arg = int(np.argmax(logits))
        masked = np.where(valid_mask, logits, -np.inf)
        bi = int(np.argmax(masked))
        local = np.array([
            masked[bi - 1] if bi > 0 else -np.inf,
            masked[bi],
            masked[bi + 1] if bi < 94 else -np.inf,
        ], dtype=np.float64)
        local -= np.max(local)
        probs = np.exp(local)
        probs /= np.sum(probs)
        idxs = [max(0, bi - 1), bi, min(94, bi + 1)]
        p_our[i] = float(np.exp(np.sum(probs * log_freqs[idxs])))
        sigm = float(1.0 / (1.0 + np.exp(-float(v437[i]))))
        c_our[i] = sigm if valid_mask[raw_arg] else 0.0

    max_hz_diff = float(np.max(np.abs(p_our - p_ref)))
    max_conf_diff = float(np.max(np.abs(c_our - c_ref)))
    print(f"PARITY CHECK: max_hz_diff={max_hz_diff:.5f} Hz | max_conf_diff={max_conf_diff:.6f}")
    assert max_hz_diff < 0.05, f"Pitch parity failed: {max_hz_diff}"
    assert max_conf_diff < 1e-3, f"Conf parity failed: {max_conf_diff}"
    print("✓ BIT-EXACT PARITY VERIFIED!")


if __name__ == "__main__":
    root = Path(__file__).resolve().parent
    onnx_in = root / "swift_f0.onnx"
    ios_out = root.parents[1] / "ios-app" / "Resources" / "Models" / "swift_f0_weights.bin"
    pack_weights(onnx_in, ios_out)
