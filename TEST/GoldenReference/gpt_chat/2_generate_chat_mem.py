#!/usr/bin/env python3
"""
CrocoScale SoC — Pretrained 15.7M LLM Golden Reference & AXI4 .mem Generator (2_generate_chat_mem.py)

Loads pretrained Veyra2-Mango-15M-Instruct (Apache-2.0, 8 Llama Decoder Layers,
d_model=384, GQA 6Q/2KV, head_dim=64, SwiGLU d_ffn=1024, vocab=8192), applies
offline SmoothQuant W8A8 channel balancing, executes the bit-exact zero-float
integer Prefill + KV-Cached Autoregressive Decode loop, and writes pre-packed
32-bit AXI4 .mem vectors (< 24 MB total footprint) for tb_npu_xfmr_gpt_chat.sv.

Usage:
  python3 TEST/GoldenReference/gpt_chat/2_generate_chat_mem.py
"""

import importlib.machinery
import json
import os
import struct
import numpy as np
import torch
import torch.nn.functional as F

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
MODEL_DIR = os.path.join(SCRIPT_DIR, "model")

prep_mod = importlib.machinery.SourceFileLoader(
    "prep_mod", os.path.join(SCRIPT_DIR, "1_prepare_prompt.py")
).load_module()

NUM_LAYERS = 8
D_MODEL = 384
N_HEADS = 6
N_KV = 2
HEAD_DIM = 64
D_QKV = 640
D_FFN = 1024
VOCAB_SIZE = 8192
MAX_SEQ = 192


def fast_savetxt_hex32(path: str, arr_u32: np.ndarray) -> None:
    """Fast vectorized writer for 32-bit hex .mem files (%08x with Unix LF)."""
    u32 = np.asarray(arr_u32, dtype=np.uint32).reshape(-1)
    hex_bytes = np.frombuffer(
        u32.astype(">u4").tobytes().hex().encode("ascii"), dtype=np.uint8
    ).reshape(-1, 8)
    out = np.empty((hex_bytes.shape[0], 9), dtype=np.uint8)
    out[:, :8] = hex_bytes
    out[:, 8] = ord("\n")
    out.tofile(path)
    print(f"  [EXPORT] {os.path.basename(path):<32} | Words: {u32.size:>9,d} ({u32.size * 4 / 1024.0:>9.1f} KB)")


def load_safetensors(path: str) -> dict:
    with open(path, "rb") as f:
        header_len = struct.unpack("<Q", f.read(8))[0]
        header = json.loads(f.read(header_len).decode("utf-8"))
        raw = f.read()
    tensors = {}
    for key, info in header.items():
        if key == "__metadata__":
            continue
        dtype = info["dtype"]
        shape = info["shape"]
        start, end = info["data_offsets"]
        buf = raw[start:end]
        if dtype == "F32":
            arr = np.frombuffer(buf, dtype=np.float32).reshape(shape).copy()
        elif dtype == "F16":
            arr = np.frombuffer(buf, dtype=np.float16).astype(np.float32).reshape(shape).copy()
        elif dtype == "BF16":
            u16 = np.frombuffer(buf, dtype=np.uint16).astype(np.uint32) << 16
            arr = u16.view(np.float32).reshape(shape).copy()
        else:
            continue
        tensors[key] = torch.from_numpy(arr)
    return tensors


def isqrt64(n: int) -> int:
    if n <= 0:
        return 0
    x = 1 << ((n.bit_length() + 1) >> 1)
    while True:
        y = (x + n // x) >> 1
        if y >= x:
            return x
        x = y


def hw_requantize_per_channel(psum_2d: np.ndarray, m0_np: np.ndarray, shift_np: np.ndarray, zp_np: np.ndarray) -> np.ndarray:
    """Bit-accurate model of npu_requantizer_lane.sv across [M, N]."""
    psum_i64 = psum_2d.astype(np.int64)
    prod = psum_i64 * m0_np.astype(np.int64)[None, :]
    sh = shift_np.astype(np.int64)[None, :]
    zp = zp_np.astype(np.int64)[None, :]
    half = np.where(sh > 0, np.int64(1) << np.maximum(sh - 1, 0), 0)
    is_neg = (prod < 0).astype(np.int64)
    shifted = np.where(sh > 0, (prod + half - is_neg) >> sh, prod)
    return np.clip(shifted + zp, -128, 127).astype(np.int8)


def calc_m0_shift(eff_scale_vec) -> tuple:
    m0_list, sh_list = [], []
    for s in eff_scale_vec:
        s = float(s)
        if s <= 0.0:
            m0_list.append(0)
            sh_list.append(0)
            continue
        best_sh = 0
        for sh in range(31, -1, -1):
            if round(s * (1 << sh)) <= 32767:
                best_sh = sh
                break
        m0 = max(1, min(32767, round(s * (1 << best_sh))))
        m0_list.append(int(m0))
        sh_list.append(int(best_sh))
    return np.array(m0_list, dtype=np.int32), np.array(sh_list, dtype=np.int32)


def build_silu_lut(s_in: float, s_out: float) -> np.ndarray:
    lut = np.zeros(256, dtype=np.int8)
    for addr in range(256):
        q = addr if addr < 128 else (addr - 256)
        x = q * s_in
        y = x / (1.0 + np.exp(-np.clip(x, -40.0, 40.0)))
        lut[addr] = int(np.clip(np.round(y / s_out), -128, 127))
    return lut


def rms_norm_int_row(x_q16_row: np.ndarray, norm_w_q14: np.ndarray, eps_q32: int = 4295) -> np.ndarray:
    x_s = x_q16_row.astype(np.int64)
    sum_sq = int(np.sum(x_s * x_s))
    mean_sq = (sum_sq // D_MODEL) + eps_q32
    rms = max(1, isqrt64(mean_sq))
    denom = np.int64(rms) << 14
    half = denom >> 1
    num = x_s * norm_w_q14.astype(np.int64)
    q = np.where(num >= 0, (num + half) // denom, -((-num + half) // denom))
    return np.clip(q, -128, 127).astype(np.int8)


def apply_rope_int_row(vec_i8: np.ndarray, cos_q15: np.ndarray, sin_q15: np.ndarray) -> np.ndarray:
    x1 = vec_i8[:, :32].astype(np.int32)
    x2 = vec_i8[:, 32:].astype(np.int32)
    c = cos_q15[None, :].astype(np.int32)
    s = sin_q15[None, :].astype(np.int32)
    r1 = (x1 * c - x2 * s + 16384) >> 15
    r2 = (x2 * c + x1 * s + 16384) >> 15
    return np.concatenate([np.clip(r1, -128, 127), np.clip(r2, -128, 127)], axis=-1).astype(np.int8)


def pack_mat_strips_axi(mat_i8: np.ndarray) -> np.ndarray:
    """Packs [M, Cols] INT8 matrix into [ceil(Cols/4) * M_stride] 32-bit AXI words."""
    m_dim, cols = mat_i8.shape
    m_stride = ((m_dim + 31) // 32) * 32
    num_strips = (cols + 3) // 4
    padded = np.zeros((m_stride, num_strips * 4), dtype=np.uint8)
    padded[:m_dim, :cols] = mat_i8.view(np.uint8)
    strips = padded.reshape(m_stride, num_strips, 4).transpose(1, 0, 2).astype(np.uint32)
    words = (
        strips[:, :, 0]
        | (strips[:, :, 1] << 8)
        | (strips[:, :, 2] << 16)
        | (strips[:, :, 3] << 24)
    )
    return words.reshape(-1).astype(np.uint32)


def pack_qcfg_axi(m0_np: np.ndarray, sh_np: np.ndarray, zp_np: np.ndarray = None) -> np.ndarray:
    """Packs per-channel quantizer config in reversed 8-lane shift-chain order, padded to 64-word N-tiles."""
    n_dim = m0_np.size
    n_pad = ((n_dim + 63) // 64) * 64
    raw = np.zeros(n_pad, dtype=np.uint32)
    zp_arr = np.zeros(n_dim, dtype=np.int32) if zp_np is None else zp_np
    for c in range(n_dim):
        raw[c] = (
            (int(m0_np[c]) & 0xFFFF)
            | ((int(sh_np[c]) & 0x3F) << 16)
            | ((int(zp_arr[c]) & 0xFF) << 22)
        )
    # Reverse within each 8-column sub-block so lane 7 shifts in first
    return raw.reshape(-1, 8)[:, ::-1].reshape(-1).astype(np.uint32)


def pack_weight_matrix_axi(w_kn_i8: np.ndarray) -> np.ndarray:
    """
    Packs static weight matrix W[K, N] (where K is a multiple of 128 and N is a multiple of 64)
    ordered by (tile_n = 0..N/64-1, k_chunk = 0..K/128-1, pass = 0..15, n_blk = 0..7)
    into 16-word (64 B) burst blocks for npu_xfmr_sequencer.
    """
    k_dim, n_dim = w_kn_i8.shape
    assert k_dim % 128 == 0 and n_dim % 64 == 0
    num_kc = k_dim // 128
    num_tn = n_dim // 64
    u8 = w_kn_i8.view(np.uint8)
    # Reshape to [num_kc, 16_passes, 8_rows, num_tn, 8_blks, 8_cols]
    blocks = u8.reshape(num_kc, 16, 8, num_tn, 8, 8)
    # Reorder to [num_tn, num_kc, 16_passes, 8_blks, 8_cols_rev, 8_rows]
    reord = blocks.transpose(3, 0, 1, 4, 5, 2)[:, :, :, :, ::-1, :].astype(np.uint32)
    w_lo = (
        reord[..., 0]
        | (reord[..., 1] << 8)
        | (reord[..., 2] << 16)
        | (reord[..., 3] << 24)
    )
    w_hi = (
        reord[..., 4]
        | (reord[..., 5] << 8)
        | (reord[..., 6] << 16)
        | (reord[..., 7] << 24)
    )
    # Each (pass, blk) has 8 beats of w_lo (rows 0..3) followed by 8 beats of w_hi (rows 4..7)
    packed = np.concatenate([w_lo, w_hi], axis=-1)
    return packed.reshape(-1).astype(np.uint32)


def calibrate_and_quantize_model(cfg: dict, sd: dict, tokenizer) -> dict:
    eps = cfg["rms_norm_eps"]
    theta = cfg["rope_parameters"]["rope_theta"]
    w_emb = sd["model.embed_tokens.weight"]
    norm_f = sd["model.norm.weight"].clone()

    def rms_norm_t(x, w):
        return x * torch.rsqrt(x.pow(2).mean(-1, keepdim=True) + eps) * w

    def apply_rope_t(x, pos_ids):
        inv_freq = 1.0 / (theta ** (torch.arange(0, 32, dtype=torch.float32) / 32.0))
        freqs = torch.outer(pos_ids.float(), inv_freq)
        cos = freqs.cos().unsqueeze(1)
        sin = freqs.sin().unsqueeze(1)
        return torch.cat([x[..., :32] * cos - x[..., 32:] * sin, x[..., 32:] * cos + x[..., :32] * sin], dim=-1)

    calib_dialogues = [
        (
            "Hello! Who are you and how can you help me?",
            "I'm an AI assistant made by Veyra AI, here to help answer questions, explain concepts, and assist with tasks.",
        ),
        (
            "Give me 3 short tips for learning programming.",
            "Start with basic concepts, write small programs daily, and debug your code step by step.",
        ),
        (
            "How can I stay healthy and productive every day?",
            "Prioritize sleep, eat balanced meals, take short breaks, and exercise regularly.",
        ),
        (
            "What is photosynthesis in one short paragraph?",
            "Photosynthesis is the process plants use to convert sunlight, water, and carbon dioxide into energy and oxygen.",
        ),
    ]
    calib_texts = [prep_mod.format_chatml(q) + a for q, a in calib_dialogues]

    ch_in = {
        l: {
            "xn1": torch.zeros(D_MODEL),
            "ctx": torch.zeros(D_MODEL),
            "xn2": torch.zeros(D_MODEL),
            "gu": torch.zeros(D_FFN),
        }
        for l in range(NUM_LAYERS)
    }
    ch_in["xf"] = torch.zeros(D_MODEL)

    for txt in calib_texts:
        ids = tokenizer.encode(txt)
        t_len = len(ids)
        pos = torch.arange(t_len)
        x = w_emb[torch.tensor(ids, dtype=torch.long)]
        mask = torch.triu(torch.full((t_len, t_len), float("-inf")), diagonal=1)
        for l in range(NUM_LAYERS):
            pfx = f"model.layers.{l}"
            xn1 = rms_norm_t(x, sd[f"{pfx}.input_layernorm.weight"])
            ch_in[l]["xn1"] = torch.maximum(ch_in[l]["xn1"], xn1.abs().amax(dim=0))
            q = apply_rope_t((xn1 @ sd[f"{pfx}.self_attn.q_proj.weight"].T).view(t_len, N_HEADS, HEAD_DIM), pos)
            k = apply_rope_t((xn1 @ sd[f"{pfx}.self_attn.k_proj.weight"].T).view(t_len, N_KV, HEAD_DIM), pos)
            v = (xn1 @ sd[f"{pfx}.self_attn.v_proj.weight"].T).view(t_len, N_KV, HEAD_DIM)
            pr = F.softmax(torch.einsum("thd,shd->hts", q, k.repeat_interleave(3, dim=1)) / 8.0 + mask.unsqueeze(0), dim=-1)
            ctx = torch.einsum("hts,shd->thd", pr, v.repeat_interleave(3, dim=1)).reshape(t_len, D_MODEL)
            ch_in[l]["ctx"] = torch.maximum(ch_in[l]["ctx"], ctx.abs().amax(dim=0))
            x = x + ctx @ sd[f"{pfx}.self_attn.o_proj.weight"].T
            xn2 = rms_norm_t(x, sd[f"{pfx}.post_attention_layernorm.weight"])
            ch_in[l]["xn2"] = torch.maximum(ch_in[l]["xn2"], xn2.abs().amax(dim=0))
            gu = F.silu(xn2 @ sd[f"{pfx}.mlp.gate_proj.weight"].T) * (xn2 @ sd[f"{pfx}.mlp.up_proj.weight"].T)
            ch_in[l]["gu"] = torch.maximum(ch_in[l]["gu"], gu.abs().amax(dim=0))
            x = x + gu @ sd[f"{pfx}.mlp.down_proj.weight"].T
        ch_in["xf"] = torch.maximum(ch_in["xf"], rms_norm_t(x, norm_f).abs().amax(dim=0))

    sd_sq = {k: v.clone() for k, v in sd.items()}
    ctx_mig = {}
    for l in range(NUM_LAYERS):
        pfx = f"model.layers.{l}"
        w_qkv_max = torch.cat(
            [
                sd_sq[f"{pfx}.self_attn.q_proj.weight"],
                sd_sq[f"{pfx}.self_attn.k_proj.weight"],
                sd_sq[f"{pfx}.self_attn.v_proj.weight"],
            ],
            dim=0,
        ).abs().amax(dim=0).clamp(min=1e-4)
        s1 = (ch_in[l]["xn1"].clamp(min=1e-4).pow(0.55) / w_qkv_max.pow(0.45)).clamp(min=0.1, max=12.0)
        sd_sq[f"{pfx}.input_layernorm.weight"] /= s1
        sd_sq[f"{pfx}.self_attn.q_proj.weight"] *= s1.unsqueeze(0)
        sd_sq[f"{pfx}.self_attn.k_proj.weight"] *= s1.unsqueeze(0)
        sd_sq[f"{pfx}.self_attn.v_proj.weight"] *= s1.unsqueeze(0)

        w_o_max = sd_sq[f"{pfx}.self_attn.o_proj.weight"].abs().amax(dim=0).clamp(min=1e-4)
        sc_ctx = (ch_in[l]["ctx"].clamp(min=1e-4).pow(0.50) / w_o_max.pow(0.50)).clamp(min=0.1, max=10.0)
        ctx_mig[l] = sc_ctx
        sd_sq[f"{pfx}.self_attn.o_proj.weight"] *= sc_ctx.unsqueeze(0)

        w_gu_max = torch.cat(
            [sd_sq[f"{pfx}.mlp.gate_proj.weight"], sd_sq[f"{pfx}.mlp.up_proj.weight"]], dim=0
        ).abs().amax(dim=0).clamp(min=1e-4)
        s2 = (ch_in[l]["xn2"].clamp(min=1e-4).pow(0.55) / w_gu_max.pow(0.45)).clamp(min=0.1, max=12.0)
        sd_sq[f"{pfx}.post_attention_layernorm.weight"] /= s2
        sd_sq[f"{pfx}.mlp.gate_proj.weight"] *= s2.unsqueeze(0)
        sd_sq[f"{pfx}.mlp.up_proj.weight"] *= s2.unsqueeze(0)

        w_dn_max = sd_sq[f"{pfx}.mlp.down_proj.weight"].abs().amax(dim=0).clamp(min=1e-4)
        s3 = (ch_in[l]["gu"].clamp(min=1e-4).pow(0.55) / w_dn_max.pow(0.45)).clamp(min=0.1, max=15.0)
        sd_sq[f"{pfx}.mlp.up_proj.weight"] /= s3.unsqueeze(1)
        sd_sq[f"{pfx}.mlp.down_proj.weight"] *= s3.unsqueeze(0)

    w_lm_max = w_emb.abs().amax(dim=0).clamp(min=1e-4)
    sf = (ch_in["xf"].clamp(min=1e-4).pow(0.55) / w_lm_max.pow(0.45)).clamp(min=0.1, max=12.0)
    norm_f_sq = norm_f / sf
    w_lm_sq = w_emb.clone() * sf.unsqueeze(0)

    st = {
        l: {
            "xn1": 0.0,
            "q_h": torch.zeros(N_HEADS),
            "k_kv": torch.zeros(N_KV),
            "v_kv": torch.zeros(N_KV),
            "sc_h": torch.zeros(N_HEADS),
            "ctx_h": torch.zeros(N_HEADS),
            "o_ch": torch.zeros(D_MODEL),
            "xn2": 0.0,
            "gin": 0.0,
            "gout": 0.0,
            "up_ch": torch.zeros(D_FFN),
            "gu": 0.0,
            "dn_ch": torch.zeros(D_MODEL),
        }
        for l in range(NUM_LAYERS)
    }
    st["xf"] = 0.0
    st["logits"] = 0.0

    for txt in calib_texts:
        ids = tokenizer.encode(txt)
        t_len = len(ids)
        pos = torch.arange(t_len)
        x = w_emb[torch.tensor(ids, dtype=torch.long)]
        mask = torch.triu(torch.full((t_len, t_len), float("-inf")), diagonal=1)
        for l in range(NUM_LAYERS):
            pfx = f"model.layers.{l}"
            xn1 = rms_norm_t(x, sd_sq[f"{pfx}.input_layernorm.weight"])
            st[l]["xn1"] = max(st[l]["xn1"], float(xn1.abs().amax()))
            q_pre = (xn1 @ sd_sq[f"{pfx}.self_attn.q_proj.weight"].T).view(t_len, N_HEADS, HEAD_DIM)
            k_pre = (xn1 @ sd_sq[f"{pfx}.self_attn.k_proj.weight"].T).view(t_len, N_KV, HEAD_DIM)
            q = apply_rope_t(q_pre, pos)
            k = apply_rope_t(k_pre, pos)
            v = (xn1 @ sd_sq[f"{pfx}.self_attn.v_proj.weight"].T).view(t_len, N_KV, HEAD_DIM)
            st[l]["q_h"] = torch.maximum(st[l]["q_h"], torch.maximum(q_pre.abs().amax(dim=(0, 2)), q.abs().amax(dim=(0, 2))))
            st[l]["k_kv"] = torch.maximum(st[l]["k_kv"], torch.maximum(k_pre.abs().amax(dim=(0, 2)), k.abs().amax(dim=(0, 2))))
            st[l]["v_kv"] = torch.maximum(st[l]["v_kv"], v.abs().amax(dim=(0, 2)))
            sc = torch.einsum("thd,shd->hts", q, k.repeat_interleave(3, dim=1)) / 8.0
            st[l]["sc_h"] = torch.maximum(st[l]["sc_h"], sc.abs().amax(dim=(1, 2)))
            pr = F.softmax(sc + mask.unsqueeze(0), dim=-1)
            ctx = (torch.einsum("hts,shd->thd", pr, v.repeat_interleave(3, dim=1)).reshape(t_len, D_MODEL)) / ctx_mig[l].unsqueeze(0)
            for h in range(N_HEADS):
                st[l]["ctx_h"][h] = max(float(st[l]["ctx_h"][h]), float(ctx[:, h * 64 : (h + 1) * 64].abs().amax()))
            o = ctx @ sd_sq[f"{pfx}.self_attn.o_proj.weight"].T
            st[l]["o_ch"] = torch.maximum(st[l]["o_ch"], o.abs().amax(dim=0))
            x = x + o

            xn2 = rms_norm_t(x, sd_sq[f"{pfx}.post_attention_layernorm.weight"])
            st[l]["xn2"] = max(st[l]["xn2"], float(xn2.abs().amax()))
            gp = xn2 @ sd_sq[f"{pfx}.mlp.gate_proj.weight"].T
            gs = F.silu(gp)
            up = xn2 @ sd_sq[f"{pfx}.mlp.up_proj.weight"].T
            gu = gs * up
            dn = gu @ sd_sq[f"{pfx}.mlp.down_proj.weight"].T
            st[l]["gin"] = max(st[l]["gin"], float(gp.abs().quantile(0.999)))
            st[l]["gout"] = max(st[l]["gout"], float(gs.abs().quantile(0.999)))
            st[l]["up_ch"] = torch.maximum(st[l]["up_ch"], up.abs().amax(dim=0))
            st[l]["gu"] = max(st[l]["gu"], float(gu.abs().amax()))
            st[l]["dn_ch"] = torch.maximum(st[l]["dn_ch"], dn.abs().amax(dim=0))
            x = x + dn
        xf_ns = rms_norm_t(x[1:], norm_f_sq)
        st["xf"] = max(st["xf"], float(xf_ns.abs().amax()))
        st["logits"] = max(st["logits"], float((xf_ns @ w_lm_sq.T).abs().amax()))

    def quant_weight_per_out(w_out_in):
        max_abs = w_out_in.abs().amax(dim=1).clamp(min=1e-6)
        w_scale = max_abs / 127.0
        w_q = torch.clamp(torch.round(w_out_in / w_scale.unsqueeze(1)), -127, 127).to(torch.int8)
        return w_q.T.contiguous().numpy(), w_scale

    inv_freq = 1.0 / (theta ** (np.arange(0, 32, dtype=np.float64) / 32.0))
    freqs = np.outer(np.arange(MAX_SEQ, dtype=np.float64), inv_freq)
    rope_cos_q15 = np.clip(np.round(np.cos(freqs) * 32768.0), -32767, 32767).astype(np.int16)
    rope_sin_q15 = np.clip(np.round(np.sin(freqs) * 32768.0), -32767, 32767).astype(np.int16)
    emb_q14 = np.clip(np.round(w_emb.numpy() * 4096.0), -32768, 32767).astype(np.int16)

    q_layers = []
    for l in range(NUM_LAYERS):
        pfx = f"model.layers.{l}"
        margin = 1.15
        s_xn1 = (st[l]["xn1"] * margin) / 127.0
        s_qh = (st[l]["q_h"].clamp(min=1e-4) * margin) / 127.0
        s_kkv = (st[l]["k_kv"].clamp(min=1e-4) * margin) / 127.0
        s_vkv = (st[l]["v_kv"].clamp(min=1e-4) * margin) / 127.0
        s_sch = (st[l]["sc_h"].clamp(min=1e-4) * margin) / 126.0
        s_ctxh = (st[l]["ctx_h"].clamp(min=1e-4) * margin) / 127.0
        s_o_ch = (st[l]["o_ch"].clamp(min=1e-4) * margin) / 127.0
        s_xn2 = (st[l]["xn2"] * margin) / 127.0
        s_gin = (st[l]["gin"] * 1.05) / 127.0
        s_gout = (st[l]["gout"] * 1.05) / 127.0
        s_up_ch = (st[l]["up_ch"].clamp(min=1e-4) * margin) / 127.0
        s_gu = (st[l]["gu"] * margin) / 127.0
        s_dn_ch = (st[l]["dn_ch"].clamp(min=1e-4) * margin) / 127.0

        ln1_w_q14 = np.round((sd_sq[f"{pfx}.input_layernorm.weight"].numpy() / s_xn1) * 16384.0).astype(np.int32)
        ln2_w_q14 = np.round((sd_sq[f"{pfx}.post_attention_layernorm.weight"].numpy() / s_xn2) * 16384.0).astype(np.int32)

        wq_i8, sq = quant_weight_per_out(sd_sq[f"{pfx}.self_attn.q_proj.weight"])
        wk_i8, sk = quant_weight_per_out(sd_sq[f"{pfx}.self_attn.k_proj.weight"])
        wv_i8, sv = quant_weight_per_out(sd_sq[f"{pfx}.self_attn.v_proj.weight"])
        wqkv_i8 = np.concatenate([wq_i8, wk_i8, wv_i8], axis=1)
        m0_qkv, sh_qkv = calc_m0_shift(
            torch.cat(
                [
                    (s_xn1 * sq) / s_qh.repeat_interleave(64),
                    (s_xn1 * sk) / s_kkv.repeat_interleave(64),
                    (s_xn1 * sv) / s_vkv.repeat_interleave(64),
                ]
            )
        )

        s_ctx_vec = s_ctxh.repeat_interleave(64)
        wo_i8, so = quant_weight_per_out(sd_sq[f"{pfx}.self_attn.o_proj.weight"] * s_ctx_vec.unsqueeze(0))
        m0_o, sh_o = calc_m0_shift(so / s_o_ch)
        o_scale_q16 = np.round(s_o_ch.numpy() * 65536.0).astype(np.int32)

        wg_i8, sg = quant_weight_per_out(sd_sq[f"{pfx}.mlp.gate_proj.weight"])
        m0_g, sh_g = calc_m0_shift((s_xn2 * sg) / s_gin)
        silu_lut_l = build_silu_lut(s_gin, s_gout)

        wu_i8, su = quant_weight_per_out(sd_sq[f"{pfx}.mlp.up_proj.weight"])
        m0_u, sh_u = calc_m0_shift((s_xn2 * su) / s_up_ch)

        wd_i8, sd_w = quant_weight_per_out(sd_sq[f"{pfx}.mlp.down_proj.weight"])
        m0_d, sh_d = calc_m0_shift((s_gu * sd_w) / s_dn_ch)
        dn_scale_q16 = np.round(s_dn_ch.numpy() * 65536.0).astype(np.int32)

        m0_sc_h, sh_sc_h, exp_tbl_h, m0_pv_h, sh_pv_h = [], [], [], [], []
        for h in range(N_HEADS):
            kv_h = h // 3
            m_sc, s_sc_b = calc_m0_shift([float(s_qh[h] * s_kkv[kv_h] / 8.0) / float(s_sch[h])] * MAX_SEQ)
            m0_sc_h.append(m_sc)
            sh_sc_h.append(s_sc_b)
            exp_tbl_h.append(
                np.array([int(round(65535.0 * np.exp(-k * float(s_sch[h])))) for k in range(256)], dtype=np.uint32)
            )
            eff_pv_vec = (float(s_vkv[kv_h]) / 127.0) / (float(s_ctxh[h]) * ctx_mig[l][h * 64 : (h + 1) * 64])
            m_pv, s_pv_b = calc_m0_shift(eff_pv_vec)
            m0_pv_h.append(m_pv)
            sh_pv_h.append(s_pv_b)

        m0_gu_ch, sh_gu_ch = calc_m0_shift((s_gout * s_up_ch) / s_gu)

        q_layers.append(
            {
                "ln1_w_q14": ln1_w_q14,
                "ln2_w_q14": ln2_w_q14,
                "wqkv": wqkv_i8,
                "m0_qkv": m0_qkv,
                "sh_qkv": sh_qkv,
                "wo": wo_i8,
                "m0_o": m0_o,
                "sh_o": sh_o,
                "o_scale_q16": o_scale_q16,
                "wg": wg_i8,
                "m0_g": m0_g,
                "sh_g": sh_g,
                "silu_lut": silu_lut_l,
                "wu": wu_i8,
                "m0_u": m0_u,
                "sh_u": sh_u,
                "wd": wd_i8,
                "m0_d": m0_d,
                "sh_d": sh_d,
                "dn_scale_q16": dn_scale_q16,
                "m0_sc_h": m0_sc_h,
                "sh_sc_h": sh_sc_h,
                "exp_tbl_h": exp_tbl_h,
                "m0_pv_h": m0_pv_h,
                "sh_pv_h": sh_pv_h,
                "m0_gu_ch": m0_gu_ch,
                "sh_gu_ch": sh_gu_ch,
            }
        )

    s_xf = (st["xf"] * 1.15) / 127.0
    s_logits = (st["logits"] * 1.10) / 127.0
    ln_f_w_q14 = np.round((norm_f_sq.numpy() / s_xf) * 16384.0).astype(np.int32)
    wlm_i8, slm = quant_weight_per_out(w_lm_sq)
    m0_lm, sh_lm = calc_m0_shift((s_xf * slm) / s_logits)

    return {
        "emb_q14": emb_q14,
        "rope_cos_q15": rope_cos_q15,
        "rope_sin_q15": rope_sin_q15,
        "layers": q_layers,
        "ln_f_w_q14": ln_f_w_q14,
        "wlm": wlm_i8,
        "m0_lm": m0_lm,
        "sh_lm": sh_lm,
        "s_logits": float(s_logits),
    }


def run_bit_exact_chatbot(qm: dict, prompt_ids: list, max_new_tokens: int) -> dict:
    """
    Executes the exact two-phase (Batched Causal Prefill + M=1 KV-Cached Decode)
    integer inference loop matching tb_npu_xfmr_gpt_chat.sv bit-for-bit.
    """
    k_cache = [np.zeros((N_KV, MAX_SEQ, HEAD_DIM), dtype=np.int8) for _ in range(NUM_LAYERS)]
    v_cache = [np.zeros((N_KV, MAX_SEQ, HEAD_DIM), dtype=np.int8) for _ in range(NUM_LAYERS)]

    z640 = np.zeros(D_QKV, dtype=np.int32)
    z384 = np.zeros(D_MODEL, dtype=np.int32)
    z1024 = np.zeros(D_FFN, dtype=np.int32)
    z64 = np.zeros(HEAD_DIM, dtype=np.int32)
    z8192 = np.zeros(VOCAB_SIZE, dtype=np.int32)

    generated = []
    step_logits_axi = []
    prefill_l0_qkv_axi = None
    prefill_l0_down_axi = None
    prefill_l7_down_axi = None
    cur_len = 0

    for step in range(max_new_tokens):
        tok_batch = list(prompt_ids) if step == 0 else [generated[-1]]
        m_cur = len(tok_batch)
        x_q16 = np.stack([qm["emb_q14"][tid].astype(np.int32) << 4 for tid in tok_batch], axis=0)

        for l in range(NUM_LAYERS):
            ql = qm["layers"][l]
            xn1_q = np.stack([rms_norm_int_row(x_q16[r], ql["ln1_w_q14"]) for r in range(m_cur)], axis=0)
            qkv_q = hw_requantize_per_channel(
                xn1_q.astype(np.int32) @ ql["wqkv"].astype(np.int32), ql["m0_qkv"], ql["sh_qkv"], z640
            )
            if step == 0 and l == 0:
                prefill_l0_qkv_axi = pack_mat_strips_axi(qkv_q)

            q_raw = qkv_q[:, :384].reshape(m_cur, N_HEADS, 64)
            k_raw = qkv_q[:, 384:512].reshape(m_cur, N_KV, 64)
            v_raw = qkv_q[:, 512:640].reshape(m_cur, N_KV, 64)

            q_rope = np.zeros_like(q_raw)
            for r in range(m_cur):
                p_idx = cur_len + r
                q_rope[r] = apply_rope_int_row(q_raw[r], qm["rope_cos_q15"][p_idx], qm["rope_sin_q15"][p_idx])
                k_cache[l][:, p_idx, :] = apply_rope_int_row(k_raw[r], qm["rope_cos_q15"][p_idx], qm["rope_sin_q15"][p_idx])
                v_cache[l][:, p_idx, :] = v_raw[r]

            t_tot = cur_len + m_cur
            z_t = np.zeros(t_tot, dtype=np.int32)
            ctx_heads = []

            for h in range(N_HEADS):
                kv_h = h // 3
                sc_q = hw_requantize_per_channel(
                    q_rope[:, h, :].astype(np.int32) @ k_cache[l][kv_h, :t_tot, :].T.astype(np.int32),
                    ql["m0_sc_h"][h][:t_tot],
                    ql["sh_sc_h"][h][:t_tot],
                    z_t,
                )
                p_norm = np.zeros((m_cur, t_tot), dtype=np.int8)
                for r in range(m_cur):
                    max_col = r if step == 0 else (t_tot - 1)
                    valid_sc = sc_q[r, : max_col + 1].astype(np.int32)
                    rmax = int(valid_sc.max())
                    exps = ql["exp_tbl_h"][h][np.clip(rmax - valid_sc, 0, 255)].astype(np.int64)
                    esum = max(1, int(exps.sum()))
                    p_norm[r, : max_col + 1] = np.clip((exps * 127 + (esum >> 1)) // esum, 0, 127).astype(np.int8)

                ctx_h = hw_requantize_per_channel(
                    p_norm.astype(np.int32) @ v_cache[l][kv_h, :t_tot, :].astype(np.int32),
                    ql["m0_pv_h"][h],
                    ql["sh_pv_h"][h],
                    z64,
                )
                ctx_heads.append(ctx_h)

            ctx_q = np.concatenate(ctx_heads, axis=-1)
            o_q = hw_requantize_per_channel(
                ctx_q.astype(np.int32) @ ql["wo"].astype(np.int32), ql["m0_o"], ql["sh_o"], z384
            )
            x_q16 = x_q16 + o_q.astype(np.int32) * ql["o_scale_q16"][None, :]

            xn2_q = np.stack([rms_norm_int_row(x_q16[r], ql["ln2_w_q14"]) for r in range(m_cur)], axis=0)
            g_pre_q = hw_requantize_per_channel(
                xn2_q.astype(np.int32) @ ql["wg"].astype(np.int32), ql["m0_g"], ql["sh_g"], z1024
            )
            g_silu_q = ql["silu_lut"][g_pre_q.view(np.uint8)]
            u_q = hw_requantize_per_channel(
                xn2_q.astype(np.int32) @ ql["wu"].astype(np.int32), ql["m0_u"], ql["sh_u"], z1024
            )
            gu_q = hw_requantize_per_channel(
                g_silu_q.astype(np.int32) * u_q.astype(np.int32), ql["m0_gu_ch"], ql["sh_gu_ch"], z1024
            )
            d_q = hw_requantize_per_channel(
                gu_q.astype(np.int32) @ ql["wd"].astype(np.int32), ql["m0_d"], ql["sh_d"], z384
            )
            if step == 0 and l == 0:
                prefill_l0_down_axi = pack_mat_strips_axi(d_q)
            if step == 0 and l == NUM_LAYERS - 1:
                prefill_l7_down_axi = pack_mat_strips_axi(d_q)
            x_q16 = x_q16 + d_q.astype(np.int32) * ql["dn_scale_q16"][None, :]

        cur_len += m_cur
        xf_last = rms_norm_int_row(x_q16[-1], qm["ln_f_w_q14"])[None, :]
        logits_row = hw_requantize_per_channel(
            xf_last.astype(np.int32) @ qm["wlm"].astype(np.int32), qm["m0_lm"], qm["sh_lm"], z8192
        )
        # Pack [1, 8192] as M_stride=32 strip words (row 0 of each 32-word strip holds the valid 4-logit word;
        # extract the 2,048 valid row-0 words so comparison is compact and exact!)
        logits_row0_words = logits_row[0].view(np.uint8).reshape(2048, 4).astype(np.uint32)
        logits_u32 = (
            logits_row0_words[:, 0]
            | (logits_row0_words[:, 1] << 8)
            | (logits_row0_words[:, 2] << 16)
            | (logits_row0_words[:, 3] << 24)
        )
        step_logits_axi.append(logits_u32)

        # Deterministic integer repetition penalty (9/8 == 1.125):
        # Unseen tokens multiplied by 9*8=72; seen positive multiplied by 64, seen negative multiplied by 81.
        l_i32 = logits_row[0].astype(np.int32)
        scores_adj = l_i32 * 72
        for gid in set(generated):
            scores_adj[gid] = int(l_i32[gid]) * 64 if l_i32[gid] > 0 else int(l_i32[gid]) * 81

        next_tid = int(np.argmax(scores_adj))
        generated.append(next_tid)
        if next_tid in (0, 2):
            break

    return {
        "generated_ids": generated,
        "step_logits_axi": np.concatenate(step_logits_axi, axis=0).astype(np.uint32),
        "prefill_l0_qkv_axi": prefill_l0_qkv_axi,
        "prefill_l0_down_axi": prefill_l0_down_axi,
        "prefill_l7_down_axi": prefill_l7_down_axi,
    }


def main():
    print("=======================================================================")
    print(" >>> CrocoScale SoC: 15.7M LLM AXI4 .mem Generator (2_generate_chat_mem.py) <<<")
    print("=======================================================================")

    cfg_path = prep_mod.ensure_model_file(MODEL_DIR, "config.json")
    tok_path = prep_mod.ensure_model_file(MODEL_DIR, "tokenizer.json")
    st_path = prep_mod.ensure_model_file(MODEL_DIR, "model.safetensors")

    prompt_json = os.path.join(SCRIPT_DIR, "prompt_tokens.json")
    if not os.path.isfile(prompt_json):
        prep_mod.main()
    with open(prompt_json, "r", encoding="utf-8") as f:
        prompt_meta = json.load(f)

    cfg = json.load(open(cfg_path, "r", encoding="utf-8"))
    tokenizer = prep_mod.PureBPETokenizer(tok_path)
    sd = load_safetensors(st_path)

    print("\n--- Calibrating SmoothQuant W8A8 & Per-Channel Requantizers ---")
    qm = calibrate_and_quantize_model(cfg, sd, tokenizer)

    prompt_ids = prompt_meta["prompt_ids"]
    max_new = int(prompt_meta["max_new_tokens"])
    print(f"\n--- Running Bit-Exact Zero-Float Integer Reference ({len(prompt_ids)} prompt toks, max {max_new} new) ---")
    sim_res = run_bit_exact_chatbot(qm, prompt_ids, max_new)
    gen_ids = sim_res["generated_ids"]
    reply_text = tokenizer.decode(gen_ids, skip_special=True)

    print(f"  [USER PROMPT ] : {prompt_meta['user_prompt']}")
    print(f"  [NPU INT8 BOT] ({len(gen_ids)} toks): {reply_text}")

    print("\n--- Packing All Model Weights, Embeddings, LUTs, Quant & CPU Tables (< 24 MB) ---")
    # Pack weights: 8 layers * 393,216 words + LM_Head 786,432 words = 3,932,160 words (15.00 MB)
    weight_chunks = []
    for l in range(NUM_LAYERS):
        ql = qm["layers"][l]
        weight_chunks.append(pack_weight_matrix_axi(ql["wqkv"]))
        weight_chunks.append(pack_weight_matrix_axi(ql["wo"]))
        weight_chunks.append(pack_weight_matrix_axi(ql["wg"]))
        weight_chunks.append(pack_weight_matrix_axi(ql["wu"]))
        weight_chunks.append(pack_weight_matrix_axi(ql["wd"]))
    weight_chunks.append(pack_weight_matrix_axi(qm["wlm"]))
    all_weights_u32 = np.concatenate(weight_chunks, axis=0)
    assert all_weights_u32.size == 3932160

    # Zero biases: 8,192 words (32 KB)
    all_bias_u32 = np.zeros(VOCAB_SIZE, dtype=np.uint32)

    # Per-layer 256B SiLU LUTs: 8 * 64 = 512 words (2 KB)
    lut_words = []
    for l in range(NUM_LAYERS):
        u8 = qm["layers"][l]["silu_lut"].view(np.uint8).reshape(64, 4).astype(np.uint32)
        lut_words.append(u8[:, 0] | (u8[:, 1] << 8) | (u8[:, 2] << 16) | (u8[:, 3] << 24))
    all_lut_u32 = np.concatenate(lut_words, axis=0).astype(np.uint32)
    assert all_lut_u32.size == 512

    # Per-layer Quant Configs (padded to 5,120 words = 0x5000 B per layer) + LM_Head (8,192 words) = 49,152 words
    quant_chunks = []
    for l in range(NUM_LAYERS):
        ql = qm["layers"][l]
        layer_q = [pack_qcfg_axi(ql["m0_qkv"], ql["sh_qkv"])]  # 640w
        for h in range(N_HEADS):
            layer_q.append(pack_qcfg_axi(ql["m0_sc_h"][h], ql["sh_sc_h"][h]))  # 192w * 6 = 1152w
        for h in range(N_HEADS):
            layer_q.append(pack_qcfg_axi(ql["m0_pv_h"][h], ql["sh_pv_h"][h]))  # 64w * 6 = 384w
        layer_q.append(pack_qcfg_axi(ql["m0_o"], ql["sh_o"]))      # 384w
        layer_q.append(pack_qcfg_axi(ql["m0_g"], ql["sh_g"]))      # 1024w
        layer_q.append(pack_qcfg_axi(ql["m0_u"], ql["sh_u"]))      # 1024w
        layer_q.append(pack_qcfg_axi(ql["m0_d"], ql["sh_d"]))      # 384w
        cat_q = np.concatenate(layer_q, axis=0)
        assert cat_q.size == 4992
        pad_q = np.zeros(5120, dtype=np.uint32)
        pad_q[:4992] = cat_q
        quant_chunks.append(pad_q)
    quant_chunks.append(pack_qcfg_axi(qm["m0_lm"], qm["sh_lm"]))  # 8192w
    all_quant_u32 = np.concatenate(quant_chunks, axis=0).astype(np.uint32)
    assert all_quant_u32.size == 49152

    # Token Embedding Table emb_q14 [8192, 384] packed 2x INT16 per 32b word = 1,572,864 words (6.00 MB)
    emb_u16 = qm["emb_q14"].view(np.uint16).reshape(VOCAB_SIZE, 192, 2).astype(np.uint32)
    all_embed_u32 = (emb_u16[:, :, 0] | (emb_u16[:, :, 1] << 16)).reshape(-1).astype(np.uint32)
    assert all_embed_u32.size == 1572864

    # CPU Integer Tables in System AXI4 RAM: 8 * 2560 + 384 + 6144 + 12288 = 39,296 words
    cpu_chunks = []
    for l in range(NUM_LAYERS):
        ql = qm["layers"][l]
        gu_cfg = (ql["m0_gu_ch"].astype(np.uint32) & 0xFFFF) | ((ql["sh_gu_ch"].astype(np.uint32) & 0x3F) << 16)
        layer_cpu = np.concatenate(
            [
                ql["ln1_w_q14"].view(np.uint32),
                ql["ln2_w_q14"].view(np.uint32),
                ql["o_scale_q16"].view(np.uint32),
                ql["dn_scale_q16"].view(np.uint32),
                gu_cfg.astype(np.uint32),
            ]
        )
        assert layer_cpu.size == 2560
        cpu_chunks.append(layer_cpu)

    cpu_chunks.append(qm["ln_f_w_q14"].view(np.uint32))  # 384w
    rope_u32 = (
        qm["rope_cos_q15"].view(np.uint16).astype(np.uint32)
        | (qm["rope_sin_q15"].view(np.uint16).astype(np.uint32) << 16)
    ).reshape(-1)
    assert rope_u32.size == 6144
    cpu_chunks.append(rope_u32)

    for l in range(NUM_LAYERS):
        for h in range(N_HEADS):
            cpu_chunks.append(qm["layers"][l]["exp_tbl_h"][h].astype(np.uint32))  # 256w
    all_cpu_u32 = np.concatenate(cpu_chunks, axis=0).astype(np.uint32)
    assert all_cpu_u32.size == 39296

    # Prompt token IDs (padded to 192 words) & Metadata (8 words)
    prompt_u32 = np.zeros(MAX_SEQ, dtype=np.uint32)
    prompt_u32[: len(prompt_ids)] = np.array(prompt_ids, dtype=np.uint32)

    gen_pad_u32 = np.zeros(MAX_SEQ, dtype=np.uint32)
    gen_pad_u32[: len(gen_ids)] = np.array(gen_ids, dtype=np.uint32)

    meta_u32 = np.array(
        [
            len(prompt_ids),
            len(gen_ids),
            int(round(qm["s_logits"] * 1_000_000.0)),
            sim_res["prefill_l0_qkv_axi"].size,
            sim_res["prefill_l0_down_axi"].size,
            sim_res["prefill_l7_down_axi"].size,
            0,
            2,
        ],
        dtype=np.uint32,
    )

    # Vocabulary printable ASCII table: 8192 tokens * 8 words (32 bytes/token) = 65,536 words
    vocab_words = []
    for tid in range(VOCAB_SIZE):
        b32 = np.frombuffer(tokenizer.token_ascii_piece(tid, 32), dtype=np.uint8).reshape(8, 4).astype(np.uint32)
        vocab_words.append(b32[:, 0] | (b32[:, 1] << 8) | (b32[:, 2] << 16) | (b32[:, 3] << 24))
    vocab_u32 = np.concatenate(vocab_words, axis=0).astype(np.uint32)

    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_weights_axi.mem"), all_weights_u32)
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_bias_axi.mem"), all_bias_u32)
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_lut_axi.mem"), all_lut_u32)
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_quant_axi.mem"), all_quant_u32)
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_embed_axi.mem"), all_embed_u32)
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_cpu_params_axi.mem"), all_cpu_u32)
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_prompt_axi.mem"), prompt_u32)
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_meta.mem"), meta_u32)
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_vocab_ascii.mem"), vocab_u32)

    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_gold_prefill_l0_qkv.mem"), sim_res["prefill_l0_qkv_axi"])
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_gold_prefill_l0_down.mem"), sim_res["prefill_l0_down_axi"])
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_gold_prefill_l7_down.mem"), sim_res["prefill_l7_down_axi"])
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_gold_step_logits.mem"), sim_res["step_logits_axi"])
    fast_savetxt_hex32(os.path.join(SCRIPT_DIR, "gpt_gold_gen_tokens.mem"), gen_pad_u32)

    print("\n>>> Pretrained 15.7M LLM AXI4 Vectors Generated Successfully! <<<")


if __name__ == "__main__":
    main()
