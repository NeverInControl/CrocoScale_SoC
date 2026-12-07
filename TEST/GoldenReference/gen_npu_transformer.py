#!/usr/bin/env python3
"""
CrocoScale SoC — Transformer & Sub-Paged GEMM Golden Reference Generator

Generates bit-exact reference datasets for the PSUM-subpaged (32x64)
Transformer & GEMM soft-logic controller:
- 256-entry GELU and Softmax integer exp(x) lookup tables.
- Suite 1: Multi-tile GEMM + GELU (M=64, K=128, N=128) with per-channel scales.
- Suite 2: Multi-K-chunk accumulation (M=32, K=200, N=64; 128 + 72 odd passes).
- Suite 3: End-to-end 5-stage autoregressive Transformer block (T=32, d=64,
  d_ffn=128): Q projection -> Causal-Masked Softmax exp(QK^T) -> PV context ->
  GELU FFN1 expand -> FFN2 project.
"""

import os
import numpy as np
import torch
import torch.nn.functional as F

target_dir = os.path.dirname(os.path.abspath(__file__))
torch.manual_seed(123)
np.random.seed(123)


def pack_quant_cfg(m0_list, shift_list, zp_list):
    words = []
    for m0, sh, zp in zip(m0_list, shift_list, zp_list):
        w = (int(m0) & 0xFFFF) | ((int(sh) & 0x3F) << 16) | ((int(zp) & 0xFF) << 22)
        words.append(w)
    return torch.tensor(words, dtype=torch.int64)


def hw_requantize_per_channel(psum_2d, m0_vec, shift_vec, zp_vec):
    """Exact bit-accurate model of npu_requantizer_lane.sv across [M, N]."""
    m_dim, n_dim = psum_2d.shape
    out = torch.zeros((m_dim, n_dim), dtype=torch.int8)
    psum_i64 = psum_2d.to(torch.int64)
    for c in range(n_dim):
        m0 = int(m0_vec[c])
        sh = int(shift_vec[c])
        zp = int(zp_vec[c])
        prod = psum_i64[:, c] * m0
        if sh > 0:
            half = 1 << (sh - 1)
            is_neg = (prod < 0).to(torch.int64)
            round_offset = half - is_neg
            shifted = (prod + round_offset) >> sh
        else:
            shifted = prod
        clamped = torch.clamp(shifted + zp, -128, 127).to(torch.int8)
        out[:, c] = clamped
    return out


def apply_lut(quant_2d, lut_table):
    arr = quant_2d.cpu().numpy()
    idx = arr.astype(np.uint8)
    mapped = lut_table[idx]
    return torch.from_numpy(mapped.astype(np.int8))


def apply_causal_mask(mat_2d, fill_val):
    m_dim, n_dim = mat_2d.shape
    out = mat_2d.clone()
    for r in range(m_dim):
        for c in range(n_dim):
            if c > r:
                out[r, c] = fill_val
    return out


def export_flat_mem(filename, tensor, hex_digits):
    filepath = os.path.join(target_dir, filename)
    flat_data = tensor.cpu().numpy().flatten()
    mask = (1 << (hex_digits * 4)) - 1
    with open(filepath, "w") as f:
        for val in flat_data:
            f.write(f"{(int(val) & mask):0{hex_digits}X}\n")
    print(f"  [EXPORT] {filename:<28} | Shape: {str(list(tensor.shape)):<14} | Elements: {len(flat_data):>6}")


print("=======================================================================")
print(" >>> CrocoScale SoC: Transformer & Sub-Paged GEMM Dataset Generator <<<")
print("=======================================================================")

# -----------------------------------------------------------------------------
# Lookup Tables: GELU and Integer Softmax exp(x)
# -----------------------------------------------------------------------------
print("\n--- Generating GELU & Softmax Exp Look-Up Tables ---")
lut_gelu = np.zeros(256, dtype=np.int8)
for addr in range(256):
    signed_val = addr if addr < 128 else (addr - 256)
    x_f = torch.tensor(signed_val * 0.05, dtype=torch.float32)
    y_f = F.gelu(x_f)
    lut_gelu[addr] = int(torch.clamp(torch.round(y_f / 0.05), -128, 127).item())

lut_exp = np.zeros(256, dtype=np.int8)
for addr in range(256):
    signed_val = addr if addr < 128 else (addr - 256)
    # Monotonic non-negative exponential weight in [0, 127] for integer attention
    e_val = round(127.0 * float(np.exp(min((signed_val - 48) * 0.05, 0.0))))
    lut_exp[addr] = max(0, min(127, e_val))

export_flat_mem("xfmr_lut_gelu.mem", torch.from_numpy(lut_gelu), 2)
export_flat_mem("xfmr_lut_exp.mem",  torch.from_numpy(lut_exp),  2)

# -----------------------------------------------------------------------------
# Suite 1: Multi-Tile GEMM + Per-Channel Requant + GELU (M=64, K=128, N=128)
# -----------------------------------------------------------------------------
print("\n--- Generating Suite 1: Multi-Tile GEMM (64x128x128) ---")
S1_M, S1_K, S1_N = 64, 128, 128
s1_a    = torch.randint(-12, 13, (S1_M, S1_K), dtype=torch.int8)
s1_b    = torch.randint(-12, 13, (S1_K, S1_N), dtype=torch.int8)
s1_bias = torch.randint(-200, 201, (S1_N,), dtype=torch.int32)
s1_m0   = [12000 + (c % 17) * 450 for c in range(S1_N)]
s1_sh   = [15 + (c % 3) for c in range(S1_N)]
s1_zp   = [(c % 7) - 3 for c in range(S1_N)]

s1_psum = torch.matmul(s1_a.to(torch.int32), s1_b.to(torch.int32)) + s1_bias
s1_lin  = hw_requantize_per_channel(s1_psum, s1_m0, s1_sh, s1_zp)
s1_gelu = apply_lut(s1_lin, lut_gelu)

export_flat_mem("xfmr_s1_a.mem",        s1_a,    2)
export_flat_mem("xfmr_s1_b.mem",        s1_b,    2)
export_flat_mem("xfmr_s1_bias.mem",     s1_bias, 8)
export_flat_mem("xfmr_s1_qcfg.mem",     pack_quant_cfg(s1_m0, s1_sh, s1_zp), 8)
export_flat_mem("xfmr_s1_psum.mem",     s1_psum, 8)
export_flat_mem("xfmr_s1_out_lin.mem",  s1_lin,  2)
export_flat_mem("xfmr_s1_out_gelu.mem", s1_gelu, 2)

# -----------------------------------------------------------------------------
# Suite 2: Multi-K-Chunk Accumulation (M=32, K=200, N=64; 128 + 72 odd passes)
# -----------------------------------------------------------------------------
print("\n--- Generating Suite 2: Multi-K-Chunk GEMM (32x200x64) ---")
S2_M, S2_K, S2_N = 32, 200, 64
s2_a    = torch.randint(-10, 11, (S2_M, S2_K), dtype=torch.int8)
s2_b    = torch.randint(-10, 11, (S2_K, S2_N), dtype=torch.int8)
s2_bias = torch.randint(-150, 151, (S2_N,), dtype=torch.int32)
s2_m0   = [14000 + (c % 11) * 300 for c in range(S2_N)]
s2_sh   = [16 for _ in range(S2_N)]
s2_zp   = [0 for _ in range(S2_N)]

s2_psum = torch.matmul(s2_a.to(torch.int32), s2_b.to(torch.int32)) + s2_bias
s2_gelu = apply_lut(hw_requantize_per_channel(s2_psum, s2_m0, s2_sh, s2_zp), lut_gelu)

export_flat_mem("xfmr_s2_a.mem",        s2_a,    2)
export_flat_mem("xfmr_s2_b.mem",        s2_b,    2)
export_flat_mem("xfmr_s2_bias.mem",     s2_bias, 8)
export_flat_mem("xfmr_s2_qcfg.mem",     pack_quant_cfg(s2_m0, s2_sh, s2_zp), 8)
export_flat_mem("xfmr_s2_psum.mem",     s2_psum, 8)
export_flat_mem("xfmr_s2_out_gelu.mem", s2_gelu, 2)

# -----------------------------------------------------------------------------
# Suite 3: 5-Stage Chained Autoregressive Transformer Block (T=32, d=64, ffn=128)
# -----------------------------------------------------------------------------
print("\n--- Generating Suite 3: 5-Stage Chained Transformer Block ---")
T_SEQ, D_MOD, D_FFN = 32, 64, 128

x_in = torch.randint(-12, 13, (T_SEQ, D_MOD), dtype=torch.int8)

# Stage A: Q = Requant(X @ W_q + b_q)  [32x64] @ [64x64] -> [32x64]
w_q    = torch.randint(-10, 11, (D_MOD, D_MOD), dtype=torch.int8)
b_q    = torch.randint(-64, 65, (D_MOD,), dtype=torch.int32)
q_m0   = [16384] * D_MOD
q_sh   = [16] * D_MOD
q_zp   = [0] * D_MOD
q_psum = torch.matmul(x_in.to(torch.int32), w_q.to(torch.int32)) + b_q
q_out  = hw_requantize_per_channel(q_psum, q_m0, q_sh, q_zp)

# Stage B: P = CausalMask(ExpLUT(Requant(Q @ K^T + b_s)))  [32x64] @ [64x32] -> [32x32]
kt_mat = torch.randint(-10, 11, (D_MOD, T_SEQ), dtype=torch.int8)
b_s    = torch.zeros((T_SEQ,), dtype=torch.int32)
s_m0   = [16384] * T_SEQ
s_sh   = [15] * T_SEQ
s_zp   = [0] * T_SEQ
s_psum = torch.matmul(q_out.to(torch.int32), kt_mat.to(torch.int32)) + b_s
s_lin  = hw_requantize_per_channel(s_psum, s_m0, s_sh, s_zp)
p_exp  = apply_lut(s_lin, lut_exp)
p_out  = apply_causal_mask(p_exp, 0)

# Stage C: Attn = Requant(P @ V + b_v)  [32x32] @ [32x64] -> [32x64]
v_mat  = torch.randint(-10, 11, (T_SEQ, D_MOD), dtype=torch.int8)
b_v    = torch.randint(-64, 65, (D_MOD,), dtype=torch.int32)
v_m0   = [12288] * D_MOD
v_sh   = [18] * D_MOD
v_zp   = [0] * D_MOD
a_psum = torch.matmul(p_out.to(torch.int32), v_mat.to(torch.int32)) + b_v
a_out  = hw_requantize_per_channel(a_psum, v_m0, v_sh, v_zp)

# Stage D: FFN1 = GELU_LUT(Requant(Attn @ W_1 + b_1))  [32x64] @ [64x128] -> [32x128]
w_1     = torch.randint(-10, 11, (D_MOD, D_FFN), dtype=torch.int8)
b_1     = torch.randint(-80, 81, (D_FFN,), dtype=torch.int32)
f1_m0   = [16384] * D_FFN
f1_sh   = [16] * D_FFN
f1_zp   = [0] * D_FFN
f1_psum = torch.matmul(a_out.to(torch.int32), w_1.to(torch.int32)) + b_1
f1_out  = apply_lut(hw_requantize_per_channel(f1_psum, f1_m0, f1_sh, f1_zp), lut_gelu)

# Stage E: FFN2 = Requant(FFN1 @ W_2 + b_2)  [32x128] @ [128x64] -> [32x64]
w_2     = torch.randint(-10, 11, (D_FFN, D_MOD), dtype=torch.int8)
b_2     = torch.randint(-80, 81, (D_MOD,), dtype=torch.int32)
f2_m0   = [16384] * D_MOD
f2_sh   = [16] * D_MOD
f2_zp   = [0] * D_MOD
f2_psum = torch.matmul(f1_out.to(torch.int32), w_2.to(torch.int32)) + b_2
f2_out  = hw_requantize_per_channel(f2_psum, f2_m0, f2_sh, f2_zp)

export_flat_mem("xfmr_s3_x.mem",       x_in,   2)
export_flat_mem("xfmr_s3_wq.mem",      w_q,    2)
export_flat_mem("xfmr_s3_bq.mem",      b_q,    8)
export_flat_mem("xfmr_s3_qqcfg.mem",   pack_quant_cfg(q_m0, q_sh, q_zp), 8)
export_flat_mem("xfmr_s3_q_gold.mem",  q_out,  2)

export_flat_mem("xfmr_s3_kt.mem",      kt_mat, 2)
export_flat_mem("xfmr_s3_bs.mem",      b_s,    8)
export_flat_mem("xfmr_s3_sqcfg.mem",   pack_quant_cfg(s_m0, s_sh, s_zp), 8)
export_flat_mem("xfmr_s3_p_gold.mem",  p_out,  2)

export_flat_mem("xfmr_s3_v.mem",       v_mat,  2)
export_flat_mem("xfmr_s3_bv.mem",      b_v,    8)
export_flat_mem("xfmr_s3_vqcfg.mem",   pack_quant_cfg(v_m0, v_sh, v_zp), 8)
export_flat_mem("xfmr_s3_a_gold.mem",  a_out,  2)

export_flat_mem("xfmr_s3_w1.mem",      w_1,    2)
export_flat_mem("xfmr_s3_b1.mem",      b_1,    8)
export_flat_mem("xfmr_s3_f1qcfg.mem",  pack_quant_cfg(f1_m0, f1_sh, f1_zp), 8)
export_flat_mem("xfmr_s3_f1_gold.mem", f1_out, 2)

export_flat_mem("xfmr_s3_w2.mem",      w_2,    2)
export_flat_mem("xfmr_s3_b2.mem",      b_2,    8)
export_flat_mem("xfmr_s3_f2qcfg.mem",  pack_quant_cfg(f2_m0, f2_sh, f2_zp), 8)
export_flat_mem("xfmr_s3_f2_gold.mem", f2_out, 2)

print("\n>>> Transformer & GEMM Golden Datasets Generated Successfully! <<<")
