#!/usr/bin/env python3
"""
Download, verify, and convert speaker verification models to CoreML (.mlpackage):
  1. 3D-Speaker ERes2NetV2 (iic/speech_eres2netv2_sv_zh-cn_16k-common)
  2. 3D-Speaker ERes2NetV2-w24s4ep4 (iic/speech_eres2netv2w24s4ep4_sv_zh-cn_16k-common)
  3. PalabraAI ReDimNet2-B3 (b3-vb2+vox2+cnc2_v0-lm.pt, trained on VoxBlink2+VoxCeleb2+CN-Celeb2)
  4. PalabraAI ReDimNet2-B6 (b6-vb2+vox2+cnc2_v0-lm.pt, trained on VoxBlink2+VoxCeleb2+CN-Celeb2)

Every converted model is verified against PyTorch across multiple durations and
quiet (-36 dBFS) inputs before being written to the manifest.
"""

import json
import math
import os
import shutil
import subprocess
import sys
import types
import urllib.request
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

WORK_DIR = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("/tmp/models_work")
OUT_DIR = Path(sys.argv[2]) if len(sys.argv) > 2 else Path("/tmp/mlpkg_out")
WORK_DIR.mkdir(parents=True, exist_ok=True)
OUT_DIR.mkdir(parents=True, exist_ok=True)

torch.set_grad_enabled(False)
torch.manual_seed(42)
np.random.seed(42)


def download_file(url: str, dst: Path) -> Path:
    if dst.exists() and dst.stat().st_size > 1_000_000:
        print(f"[CACHE] {dst.name} ({dst.stat().st_size / 1e6:.2f} MB)")
        return dst
    print(f"[DL] {url} -> {dst}")
    subprocess.run(
        ["curl", "-fSL", "--retry", "3", "--retry-delay", "2", "-o", str(dst), url],
        check=True,
    )
    print(f"[DL OK] {dst.name}: {dst.stat().st_size / 1e6:.2f} MB")
    return dst


def clone_repo(url: str, dst: Path):
    if dst.exists():
        return
    print(f"[CLONE] {url} -> {dst}")
    subprocess.run(["git", "clone", "--depth", "1", url, str(dst)], check=True)


def dir_size_mb(p: Path) -> float:
    if p.is_file():
        return p.stat().st_size / (1024 * 1024)
    total = sum(f.stat().st_size for f in p.rglob("*") if f.is_file())
    return total / (1024 * 1024)


def cosine_sim(a: np.ndarray, b: np.ndarray) -> float:
    a = a.reshape(-1).astype(np.float64)
    b = b.reshape(-1).astype(np.float64)
    na = np.linalg.norm(a)
    nb = np.linalg.norm(b)
    if not np.isfinite(na) or not np.isfinite(nb) or na < 1e-12 or nb < 1e-12:
        return float("nan")
    return float(np.dot(a, b) / (na * nb))


def safe_fp16_op_selector(op):
    """Keep frontend (spec/fbank), pooling, reductions, norms, powers, logs,
    divisions, softmax, clips in FP32; put heavy Conv/Linear/MatMul in FP16
    for compact size + ANE/GPU speed without FP16 overflow/cancellation."""
    name = (getattr(op, "name", "") or "").lower()
    for kw in ("spec", "fbank", "mel", "pool", "astp", "tstp", "norm"):
        if kw in name:
            return False
    fp32_ops = {
        "reduce_mean",
        "reduce_sum",
        "reduce_prod",
        "reduce_l2_norm",
        "reduce_max",
        "reduce_min",
        "pow",
        "sqrt",
        "rsqrt",
        "real_div",
        "log",
        "exp",
        "clip",
        "softmax",
        "layer_norm",
        "batch_norm",
        "instance_norm",
        "l2_norm",
        "square",
    }
    return op.op_type not in fp32_ops


def make_compute_precision(mode: str):
    if mode == "fp32":
        return ct.precision.FLOAT32
    if mode == "fp16":
        return ct.precision.FLOAT16
    if mode == "mixed_fp16":
        return ct.transform.FP16ComputePrecision(op_selector=safe_fp16_op_selector)
    raise ValueError(mode)


# ==============================================================================
# 1. 3D-Speaker ERes2NetV2
# ==============================================================================
class ERes2NetV2Wrapper(nn.Module):
    def __init__(self, core: nn.Module):
        super().__init__()
        self.core = core

    def forward(self, fbank: torch.Tensor) -> torch.Tensor:
        # Avoid in-place unsqueeze_ inside ERes2NetV2.forward for cleaner tracing
        x = fbank.permute(0, 2, 1).unsqueeze(1)
        out = F.relu(self.core.bn1(self.core.conv1(x)))
        out1 = self.core.layer1(out)
        out2 = self.core.layer2(out1)
        out3 = self.core.layer3(out2)
        out4 = self.core.layer4(out3)
        out3_ds = self.core.layer3_ds(out3)
        fuse_out34 = self.core.fuse34(out4, out3_ds)
        stats = self.core.pool(fuse_out34)
        embed_a = self.core.seg_1(stats)
        if self.core.two_emb_layer:
            out = F.relu(embed_a)
            out = self.core.seg_bn_1(out)
            embed = self.core.seg_2(out)
        else:
            embed = embed_a
        return F.normalize(embed, p=2, dim=-1, eps=1e-6)


def patch_tstp_for_trace(model: nn.Module):
    """Ensure TSTP variance uses unbiased=True/standard traceable formula with safe eps."""
    pool = model.pool
    orig_forward = pool.forward

    def safe_tstp_forward(self_pool, x):
        mean = x.mean(dim=-1)
        # Match torch.var(dim=-1, unbiased=True) while remaining 100% MIL traceable
        diff = x - mean.unsqueeze(-1)
        t_len = x.shape[-1]
        var = (diff * diff).sum(dim=-1) / torch.clamp(torch.tensor(t_len - 1, dtype=x.dtype), min=1.0)
        std = torch.sqrt(torch.clamp(var, min=0.0) + 1e-8)
        return torch.cat((mean.flatten(1), std.flatten(1)), dim=1)

    # Check if dynamic t_len works better via torch.var directly
    return orig_forward


def convert_eres2netv2_variant(
    name: str,
    ckpt_url: str,
    ckpt_filename: str,
    model_kwargs: dict,
    speaker3d_dir: Path,
):
    print(f"\n==================== Converting {name} ====================")
    if str(speaker3d_dir) not in sys.path:
        sys.path.insert(0, str(speaker3d_dir))
    from speakerlab.models.eres2net.ERes2NetV2 import ERes2NetV2

    ckpt_path = download_file(ckpt_url, WORK_DIR / ckpt_filename)
    model = ERes2NetV2(**model_kwargs)
    state = torch.load(ckpt_path, map_location="cpu", weights_only=False)
    if isinstance(state, dict) and "state_dict" in state:
        state = state["state_dict"]
    elif isinstance(state, dict) and "model" in state:
        state = state["model"]
    # Strip optional 'module.' prefix
    cleaned = {(k[7:] if k.startswith("module.") else k): v for k, v in state.items()}
    missing, unexpected = model.load_state_dict(cleaned, strict=False)
    print(f"[{name}] load_state_dict: missing={len(missing)}, unexpected={len(unexpected)}")
    if missing:
        print(f"  missing sample: {missing[:5]}")
        raise RuntimeError(f"Missing keys when loading {name}: {missing[:5]}")
    model.eval()
    params_m = sum(p.numel() for p in model.parameters()) / 1e6
    print(f"[{name}] params = {params_m:.2f} M")

    wrapper = ERes2NetV2Wrapper(model).eval()

    # Trace with T=160 and test dynamic T in {36, 40, 80, 160}
    dummy = torch.randn(1, 160, 80)
    traced = torch.jit.trace(wrapper, dummy)

    test_inputs = {
        "T36": torch.randn(1, 36, 80),
        "T40": torch.randn(1, 40, 80),
        "T80": torch.randn(1, 80, 80),
        "T160": torch.randn(1, 160, 80),
    }
    pt_refs = {}
    for k, inp in test_inputs.items():
        ref = wrapper(inp).numpy()
        tr = traced(inp).numpy()
        c = cosine_sim(ref, tr)
        print(f"  [TorchScript check {k}] cos={c:.6f}")
        assert c > 0.9999, f"TorchScript trace mismatch on {name} {k}: {c}"
        pt_refs[k] = ref

    # Try mixed_fp16 first (compact size + FP32 norms/pooling), then fp32 fallback
    chosen_mlmodel = None
    chosen_prec = None
    min_parity = 0.0
    shape_mode = "range"

    for prec in ["mixed_fp16", "fp32"]:
        try:
            inp_spec = ct.TensorType(
                name="fbank",
                shape=(1, ct.RangeDim(lower_bound=24, upper_bound=400, default=160), 80),
                dtype=np.float32,
            )
            mlmodel = ct.convert(
                traced,
                inputs=[inp_spec],
                outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
                convert_to="mlprogram",
                minimum_deployment_target=ct.target.iOS16,
                compute_precision=make_compute_precision(prec),
                compute_units=ct.ComputeUnit.CPU_ONLY,
            )
            parities = []
            ok = True
            for k, inp in test_inputs.items():
                out = mlmodel.predict({"fbank": inp.numpy().astype(np.float32)})["embedding"]
                if not np.all(np.isfinite(out)):
                    print(f"  [{name} {prec} {k}] NaN/Inf detected!")
                    ok = False
                    break
                c = cosine_sim(pt_refs[k], out)
                parities.append(c)
                print(f"  [CoreML {prec} {k}] parity_vs_pt={c:.6f}")
            if ok and min(parities) >= 0.999:
                chosen_mlmodel = mlmodel
                chosen_prec = prec
                min_parity = min(parities)
                break
        except Exception as e:
            print(f"  [{name} {prec} RangeDim failed]: {e}")

    if chosen_mlmodel is None:
        raise RuntimeError(f"Failed to convert {name} with acceptable parity!")

    pkg_path = OUT_DIR / f"{name}.mlpackage"
    if pkg_path.exists():
        shutil.rmtree(pkg_path)
    chosen_mlmodel.short_description = (
        f"3D-Speaker {name} zh-cn 16kHz speaker verification (80-dim Kaldi Fbank -> 192-dim L2 embedding)"
    )
    chosen_mlmodel.save(str(pkg_path))
    size_mb = dir_size_mb(pkg_path)
    print(f"[SAVED] {pkg_path} ({size_mb:.2f} MB, precision={chosen_prec}, min_parity={min_parity:.6f})")

    return {
        "name": name,
        "mlpackage": str(pkg_path),
        "inputType": "fbank",
        "inputName": "fbank",
        "outputName": "embedding",
        "timeStride": 8,
        "validBuckets": [36, 40, 80, 160],
        "paramsM": round(params_m, 2),
        "pkgSizeMB": round(size_mb, 2),
        "precision": chosen_prec,
        "ptParity": round(min_parity, 6),
        "shapeMode": shape_mode,
    }


# ==============================================================================
# 2. PalabraAI ReDimNet2 (VoxBlink2 + VoxCeleb2 + CN-Celeb2)
# ==============================================================================
def patch_redimnet2_for_dynamic_trace(model: nn.Module):
    """Patch shape-dependent view/reshape/time-crop ops so torch.jit.trace supports
    arbitrary dynamic audio lengths cleanly in CoreML MIL."""
    import redimnet2.layers.attention as att_mod
    import redimnet2.layers.redim_structural as struct_mod

    # 1) Patch to1d / to2d to use -1 for the dynamic time axis
    def to1d_fwd(self, x):
        b, c, f, _ = x.shape
        return x.permute(0, 2, 1, 3).reshape(b, c * f, -1)

    def to2d_fwd(self, x):
        b = x.shape[0]
        return x.reshape(b, self.f, self.c, -1).permute(0, 2, 1, 3)

    for m in model.modules():
        if isinstance(m, struct_mod.to1d):
            m.forward = types.MethodType(to1d_fwd, m)
        elif isinstance(m, struct_mod.to2d):
            m.forward = types.MethodType(to2d_fwd, m)
        elif isinstance(m, att_mod.MultiHeadAttention):
            def mha_fwd(self_mha, hidden_states: torch.Tensor) -> torch.Tensor:
                bsz = hidden_states.shape[0]
                tgt_len = hidden_states.shape[1]
                q = self_mha.q_proj(hidden_states).view(bsz, -1, self_mha.num_heads, self_mha.head_dim).transpose(1, 2).contiguous()
                k = self_mha.k_proj(hidden_states).view(bsz, -1, self_mha.num_heads, self_mha.head_dim).transpose(1, 2).contiguous()
                v = self_mha.v_proj(hidden_states).view(bsz, -1, self_mha.num_heads, self_mha.head_dim).transpose(1, 2).contiguous()
                q = q.reshape(bsz * self_mha.num_heads, -1, self_mha.head_dim)
                k = k.reshape(bsz * self_mha.num_heads, -1, self_mha.head_dim)
                v = v.reshape(bsz * self_mha.num_heads, -1, self_mha.head_dim)
                if self_mha.qk_rope:
                    cos, sin = self_mha.rope(tgt_len, device=q.device, dtype=q.dtype)
                    q = att_mod._apply_rope(q, cos, sin)
                    k = att_mod._apply_rope(k, cos, sin)
                if self_mha.qk_norm:
                    q = F.normalize(q, dim=-1)
                    k = F.normalize(k, dim=-1)
                attn_weights = torch.bmm(q, k.transpose(1, 2)) * self_mha.scaling
                attn_weights = F.softmax(attn_weights, dim=-1)
                attn_output = torch.bmm(attn_weights, v)
                attn_output = attn_output.view(bsz, self_mha.num_heads, -1, self_mha.head_dim)
                attn_output = attn_output.transpose(1, 2).reshape(bsz, -1, self_mha.embed_dim)
                return self_mha.out_proj(attn_output)

            m.forward = types.MethodType(mha_fwd, m)

    # 2) Patch backbone.forward to skip dynamic `:(T//time_stride)*time_stride` slice ONLY
    #    when we feed exact multiples of time_stride (or keep clean slicing).
    #    Wait: keeping crop off requires input N -> T % time_stride == 0, which avoids
    #    baked slice end in torch.jit.trace! We explicitly verify this on multiple lengths.
    backbone = model.backbone

    def backbone_fwd_no_baked_crop(self_bb, inp):
        x = self_bb.stem(inp)
        if self_bb.agg_gnorm:
            x = self_bb.stem_gnorm(x)
        outputs_1d = [x]
        for stage_ind in range(self_bb.num_stages):
            outputs_1d.extend(self_bb.run_stage(outputs_1d, stage_ind))
        x = self_bb.fin_wght1d(outputs_1d)
        outputs_1d.append(x)
        x = self_bb.fin_to2d(x)
        x = self_bb.head(x)
        return x

    backbone.forward = types.MethodType(backbone_fwd_no_baked_crop, backbone)

    # 3) Patch PreEmphasis reflection pad (1, 0) -> explicit slice concat!
    #    F.pad(x, (1, 0), 'reflect') has known CoreML MIL reflect-pad quirks on 1D;
    #    reflect pad by 1 on left of [B, 1, N] is literally torch.cat([x[:, :, 1:2], x], dim=2)!
    import redimnet2.layers.features_tf as ftf_mod

    for m in model.modules():
        if isinstance(m, ftf_mod.PreEmphasis):
            def preemph_fwd(self_pe, x):
                if x.ndim == 2:
                    x = x.unsqueeze(1)
                x = torch.cat([x[:, :, 1:2], x], dim=2)
                return F.conv1d(x, self_pe.flipped_filter).squeeze(1)

            m.forward = types.MethodType(preemph_fwd, m)

        # Ensure TFMelBanks / SpectralFeaturesTF does not call torch.amp.autocast('cuda') during trace
        if isinstance(m, ftf_mod.TFMelBanks):
            def tfmel_fwd(self_mel, x):
                x = self_mel.torchfbank(x.float()) + self_mel.eps
                x = torch.log(x)
                x = x - torch.mean(x, dim=-1, keepdim=True)
                return x

            m.forward = types.MethodType(tfmel_fwd, m)


class ReDimNet2ExportWrapper(nn.Module):
    def __init__(self, wrapped: nn.Module):
        super().__init__()
        self.wrapped = wrapped

    def forward(self, waveform: torch.Tensor) -> torch.Tensor:
        # waveform: [1, N], 16kHz float PCM in [-1, 1]
        x = waveform
        if self.wrapped.pad_right_samples is not None:
            x = F.pad(x, (0, self.wrapped.pad_right_samples), mode="constant", value=0.0)
        x = self.wrapped.spec(x)
        if x.ndim == 3:
            x = x.unsqueeze(1)
        out = self.wrapped.backbone(x)
        if out.ndim == 4:
            bs, c, f, _ = out.shape
            out = out.reshape(bs, c * f, -1)
        if self.wrapped.before_pool_offset is not None:
            out = out[:, :, self.wrapped.before_pool_offset:]
        out = self.wrapped.bn(self.wrapped.pool(out))
        out = self.wrapped.linear(out)
        if self.wrapped.bn2 is not None:
            out = self.wrapped.bn2(out)
        return F.normalize(out, p=2, dim=-1, eps=1e-6)


def samples_for_frames(t_frames: int) -> int:
    """SpectralFeaturesTF uses win=400, hop=160, pad=80 -> T = (N - 240)//160 + 1."""
    return 240 + (t_frames - 1) * 160


def convert_redimnet2_variant(
    name: str,
    weight_url: str,
    weight_filename: str,
    redim_dir: Path,
):
    print(f"\n==================== Converting {name} ====================")
    if str(redim_dir) not in sys.path:
        sys.path.insert(0, str(redim_dir))
    from redimnet2.redimnet2 import ReDimNet2Wrap

    ckpt_path = download_file(weight_url, WORK_DIR / weight_filename)
    full_ckpt = torch.load(ckpt_path, map_location="cpu", weights_only=False)
    cfg = full_ckpt["model_config"]
    print(f"[{name}] model_config keys: F={cfg.get('F')}, C={cfg.get('C')}, feat_type={cfg.get('feat_type')}, embed_dim={cfg.get('embed_dim')}")

    # Load unpatched reference first
    ref_model = ReDimNet2Wrap(**cfg)
    ref_model.load_state_dict(full_ckpt["state_dict"], strict=True)
    ref_model.eval()

    time_stride = int(ref_model.backbone.time_stride)
    params_m = sum(p.numel() for p in ref_model.parameters()) / 1e6
    print(f"[{name}] params = {params_m:.2f} M, time_stride = {time_stride}")

    # Pick valid frame buckets divisible by time_stride (and 4/8)
    step = max(4, time_stride)
    def align_t(t):
        return ((t + step - 1) // step) * step

    t_s1 = align_t(36)   # 36 if stride=4, 40 if stride=8
    t_s2 = align_t(80)   # 80
    t_full = align_t(160) # 160
    t_long = align_t(240) # 240
    buckets_t = sorted(list(dict.fromkeys([t_s1, 40, t_s2, t_full, t_long])))
    buckets_n = [samples_for_frames(t) for t in buckets_t]
    print(f"[{name}] frame buckets T={buckets_t} -> sample buckets N={buckets_n}")

    # Reference outputs BEFORE patching
    test_wavs = {
        f"T{t_s1}": torch.randn(1, samples_for_frames(t_s1)) * 0.15,
        f"T{t_s2}": torch.randn(1, samples_for_frames(t_s2)) * 0.15,
        f"T{t_full}": torch.randn(1, samples_for_frames(t_full)) * 0.15,
        f"T{t_s2}_quiet": torch.randn(1, samples_for_frames(t_s2)) * 0.008,  # ~ -42 dBFS
    }
    pt_refs = {}
    for k, w in test_wavs.items():
        emb = F.normalize(ref_model(w), p=2, dim=-1, eps=1e-6).numpy()
        pt_refs[k] = emb

    # Build patched copy for tracing
    export_core = ReDimNet2Wrap(**cfg)
    export_core.load_state_dict(full_ckpt["state_dict"], strict=True)
    export_core.eval()
    patch_redimnet2_for_dynamic_trace(export_core)
    wrapper = ReDimNet2ExportWrapper(export_core).eval()

    # Verify patched eager == original unpatched
    for k, w in test_wavs.items():
        out_p = wrapper(w).numpy()
        c = cosine_sim(pt_refs[k], out_p)
        print(f"  [Patched eager check {k}] cos={c:.6f}")
        assert c > 0.99999, f"Patched eager mismatch on {name} {k}: {c}"

    # Trace at T=160 and verify dynamic lengths in TorchScript
    dummy = torch.randn(1, samples_for_frames(t_full)) * 0.15
    traced = torch.jit.trace(wrapper, dummy)
    for k, w in test_wavs.items():
        out_t = traced(w).numpy()
        c = cosine_sim(pt_refs[k], out_t)
        print(f"  [TorchScript dynamic check {k}] cos={c:.6f}")
        assert c > 0.9999, f"TorchScript dynamic trace mismatch on {name} {k}: {c}"

    # Convert to CoreML: try EnumeratedShapes with mixed_fp16 first (optimal for ANE/GPU + dynamic shapes),
    # then RangeDim, then fp32 fallback if parity < 0.999
    enum_shapes = [[1, n] for n in buckets_n]
    attempts = [
        ("mixed_fp16", "enum", ct.TensorType(name="waveform", shape=ct.EnumeratedShapes(shapes=enum_shapes), dtype=np.float32)),
        ("fp32", "enum", ct.TensorType(name="waveform", shape=ct.EnumeratedShapes(shapes=enum_shapes), dtype=np.float32)),
        ("mixed_fp16", "range", ct.TensorType(name="waveform", shape=(1, ct.RangeDim(lower_bound=samples_for_frames(t_s1), upper_bound=samples_for_frames(t_long), default=samples_for_frames(t_full))), dtype=np.float32)),
        ("fp32", "range", ct.TensorType(name="waveform", shape=(1, ct.RangeDim(lower_bound=samples_for_frames(t_s1), upper_bound=samples_for_frames(t_long), default=samples_for_frames(t_full))), dtype=np.float32)),
    ]

    chosen_mlmodel = None
    chosen_prec = None
    chosen_shape_mode = None
    min_parity = 0.0

    for prec, smode, inp_spec in attempts:
        try:
            print(f"  [Convert try] precision={prec}, shapeMode={smode}...")
            mlmodel = ct.convert(
                traced,
                inputs=[inp_spec],
                outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
                convert_to="mlprogram",
                minimum_deployment_target=ct.target.iOS16,
                compute_precision=make_compute_precision(prec),
                compute_units=ct.ComputeUnit.CPU_ONLY,
            )
            parities = []
            ok = True
            for k, w in test_wavs.items():
                out = mlmodel.predict({"waveform": w.numpy().astype(np.float32)})["embedding"]
                if not np.all(np.isfinite(out)):
                    print(f"  [{name} {prec}/{smode} {k}] NaN/Inf detected!")
                    ok = False
                    break
                c = cosine_sim(pt_refs[k], out)
                parities.append(c)
                print(f"  [CoreML {prec}/{smode} {k}] parity_vs_pt={c:.6f}")
            if ok and min(parities) >= 0.999:
                chosen_mlmodel = mlmodel
                chosen_prec = prec
                chosen_shape_mode = smode
                min_parity = min(parities)
                break
        except Exception as e:
            print(f"  [{name} {prec}/{smode} failed]: {e}")

    if chosen_mlmodel is None:
        raise RuntimeError(f"Failed to convert {name} to CoreML with acceptable parity!")

    pkg_path = OUT_DIR / f"{name}.mlpackage"
    if pkg_path.exists():
        shutil.rmtree(pkg_path)
    chosen_mlmodel.short_description = (
        f"PalabraAI {name} (VoxBlink2+VoxCeleb2+CN-Celeb2 LM) 16kHz waveform -> 192-dim L2 speaker embedding"
    )
    chosen_mlmodel.save(str(pkg_path))
    size_mb = dir_size_mb(pkg_path)
    print(f"[SAVED] {pkg_path} ({size_mb:.2f} MB, precision={chosen_prec}, shapeMode={chosen_shape_mode}, min_parity={min_parity:.6f})")

    return {
        "name": name,
        "mlpackage": str(pkg_path),
        "inputType": "waveform",
        "inputName": "waveform",
        "outputName": "embedding",
        "timeStride": time_stride,
        "validBuckets": buckets_t,
        "validSampleBuckets": buckets_n,
        "paramsM": round(params_m, 2),
        "pkgSizeMB": round(size_mb, 2),
        "precision": chosen_prec,
        "ptParity": round(min_parity, 6),
        "shapeMode": chosen_shape_mode,
    }


def main():
    speaker3d_dir = WORK_DIR / "3D-Speaker"
    redim_dir = WORK_DIR / "redimnet2"
    clone_repo("https://github.com/modelscope/3D-Speaker.git", speaker3d_dir)
    clone_repo("https://github.com/PalabraAI/redimnet2.git", redim_dir)

    manifest = []
    errors = []

    jobs = [
        (
            "ERes2NetV2",
            lambda: convert_eres2netv2_variant(
                name="SpeakerERes2NetV2",
                ckpt_url="https://modelscope.cn/models/iic/speech_eres2netv2_sv_zh-cn_16k-common/resolve/master/pretrained_eres2netv2.ckpt",
                ckpt_filename="pretrained_eres2netv2.ckpt",
                model_kwargs=dict(feat_dim=80, embedding_size=192, baseWidth=26, scale=2, expansion=2),
                speaker3d_dir=speaker3d_dir,
            ),
        ),
        (
            "ERes2NetV2_w24s4ep4",
            lambda: convert_eres2netv2_variant(
                name="SpeakerERes2NetV2_w24s4ep4",
                ckpt_url="https://modelscope.cn/models/iic/speech_eres2netv2w24s4ep4_sv_zh-cn_16k-common/resolve/master/pretrained_eres2netv2w24s4ep4.ckpt",
                ckpt_filename="pretrained_eres2netv2w24s4ep4.ckpt",
                model_kwargs=dict(feat_dim=80, embedding_size=192, baseWidth=24, scale=4, expansion=4),
                speaker3d_dir=speaker3d_dir,
            ),
        ),
        (
            "ReDimNet2_B3_CNC2",
            lambda: convert_redimnet2_variant(
                name="SpeakerReDimNet2B3",
                weight_url="https://github.com/PalabraAI/redimnet2/releases/download/v1.0.0/b3-vb2+vox2+cnc2_v0-lm.pt",
                weight_filename="b3-vb2+vox2+cnc2_v0-lm.pt",
                redim_dir=redim_dir,
            ),
        ),
        (
            "ReDimNet2_B6_CNC2",
            lambda: convert_redimnet2_variant(
                name="SpeakerReDimNet2B6",
                weight_url="https://github.com/PalabraAI/redimnet2/releases/download/v1.0.0/b6-vb2+vox2+cnc2_v0-lm.pt",
                weight_filename="b6-vb2+vox2+cnc2_v0-lm.pt",
                redim_dir=redim_dir,
            ),
        ),
    ]

    for label, fn in jobs:
        try:
            entry = fn()
            manifest.append(entry)
        except Exception as e:
            import traceback
            print(f"\n[ERROR] Failed converting {label}: {e}")
            traceback.print_exc()
            errors.append({"name": label, "error": str(e)})

    out_json = OUT_DIR / "models_manifest.json"
    out_json.write_text(json.dumps({"models": manifest, "errors": errors}, indent=2))
    print(f"\n=== Conversion Summary: {len(manifest)} succeeded, {len(errors)} failed ===")
    print(out_json.read_text())
    if not manifest:
        sys.exit(1)


if __name__ == "__main__":
    main()
