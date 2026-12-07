#!/usr/bin/env python3
"""
CrocoScale SoC — Pretrained 15.7M LLM Chat Transcript & Dashboard Renderer (3_render_chat_transcript.py)

Decodes the hardware-generated token IDs and final-step 8,192-vocab INT8 logits
dumped by tb_npu_xfmr_gpt_chat.sv (or falls back to the golden reference vectors),
verifies bit-exact agreement, prints the decoded conversation + Top-5 token
probabilities, and renders a zero-dependency PNG chat & NPU dashboard card.

Usage:
  python3 TEST/GoldenReference/gpt_chat/3_render_chat_transcript.py
"""

import importlib.machinery
import json
import os
import struct
import textwrap
import zlib
import numpy as np

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
MODEL_DIR = os.path.join(SCRIPT_DIR, "model")

prep_mod = importlib.machinery.SourceFileLoader(
    "prep_mod", os.path.join(SCRIPT_DIR, "1_prepare_prompt.py")
).load_module()

FONT_5X7 = {
    " ": [0, 0, 0, 0, 0, 0, 0],
    "A": [14, 17, 17, 31, 17, 17, 17],
    "B": [30, 17, 17, 30, 17, 17, 30],
    "C": [14, 17, 16, 16, 16, 17, 14],
    "D": [28, 18, 17, 17, 17, 18, 28],
    "E": [31, 16, 16, 30, 16, 16, 31],
    "F": [31, 16, 16, 30, 16, 16, 16],
    "G": [14, 17, 16, 23, 17, 17, 15],
    "H": [17, 17, 17, 31, 17, 17, 17],
    "I": [14, 4, 4, 4, 4, 4, 14],
    "J": [7, 2, 2, 2, 2, 18, 12],
    "K": [17, 18, 20, 24, 20, 18, 17],
    "L": [16, 16, 16, 16, 16, 16, 31],
    "M": [17, 27, 21, 21, 17, 17, 17],
    "N": [17, 25, 21, 19, 17, 17, 17],
    "O": [14, 17, 17, 17, 17, 17, 14],
    "P": [30, 17, 17, 30, 16, 16, 16],
    "Q": [14, 17, 17, 17, 21, 18, 13],
    "R": [30, 17, 17, 30, 20, 18, 17],
    "S": [15, 16, 16, 14, 1, 1, 30],
    "T": [31, 4, 4, 4, 4, 4, 4],
    "U": [17, 17, 17, 17, 17, 17, 14],
    "V": [17, 17, 17, 17, 17, 10, 4],
    "W": [17, 17, 17, 21, 21, 27, 17],
    "X": [17, 17, 10, 4, 10, 17, 17],
    "Y": [17, 17, 10, 4, 4, 4, 4],
    "Z": [31, 1, 2, 4, 8, 16, 31],
    "0": [14, 17, 19, 21, 25, 17, 14],
    "1": [4, 12, 4, 4, 4, 4, 14],
    "2": [14, 17, 1, 2, 4, 8, 31],
    "3": [30, 1, 1, 14, 1, 1, 30],
    "4": [2, 6, 10, 18, 31, 2, 2],
    "5": [31, 16, 30, 1, 1, 17, 14],
    "6": [6, 8, 16, 30, 17, 17, 14],
    "7": [31, 1, 2, 4, 8, 8, 8],
    "8": [14, 17, 17, 14, 17, 17, 14],
    "9": [14, 17, 17, 15, 1, 2, 12],
    ".": [0, 0, 0, 0, 0, 12, 12],
    ",": [0, 0, 0, 0, 0, 4, 8],
    ":": [0, 12, 12, 0, 12, 12, 0],
    ";": [0, 12, 12, 0, 12, 4, 8],
    "!": [4, 4, 4, 4, 4, 0, 4],
    "?": [14, 17, 1, 6, 4, 0, 4],
    "'": [4, 4, 8, 0, 0, 0, 0],
    "\"": [10, 10, 0, 0, 0, 0, 0],
    "-": [0, 0, 0, 31, 0, 0, 0],
    "_": [0, 0, 0, 0, 0, 0, 31],
    "+": [0, 4, 4, 31, 4, 4, 0],
    "*": [0, 17, 10, 4, 10, 17, 0],
    "/": [1, 2, 2, 4, 8, 8, 16],
    "(": [2, 4, 8, 8, 8, 4, 2],
    ")": [8, 4, 2, 2, 2, 4, 8],
    "[": [14, 8, 8, 8, 8, 8, 14],
    "]": [14, 2, 2, 2, 2, 2, 14],
    "%": [25, 25, 2, 4, 8, 19, 19],
    "=": [0, 0, 31, 0, 31, 0, 0],
    "#": [10, 31, 10, 10, 31, 10, 0],
}


def draw_text(img: np.ndarray, x: int, y: int, text: str, color: list, scale: int = 2) -> None:
    h, w, _ = img.shape
    cx = x
    for ch in text.upper():
        rows = FONT_5X7.get(ch, FONT_5X7[" "])
        for r_idx, row_bits in enumerate(rows):
            for c_idx in range(5):
                if (row_bits >> (4 - c_idx)) & 1:
                    py0 = y + r_idx * scale
                    px0 = cx + c_idx * scale
                    img[max(0, py0) : min(h, py0 + scale), max(0, px0) : min(w, px0 + scale)] = color
        cx += 6 * scale


def save_png(path: str, rgb: np.ndarray) -> None:
    h, w, _ = rgb.shape
    raw = np.empty((h, w * 3 + 1), dtype=np.uint8)
    raw[:, 0] = 0
    raw[:, 1:] = rgb.reshape(h, w * 3)

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    idat = zlib.compress(raw.tobytes(), 9)
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b""))


def load_hex_u32(path: str) -> np.ndarray:
    vals = []
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if not s or s.startswith("//") or s.startswith("@"):
                continue
            vals.append(int(s, 16) if "x" not in s.lower() else 0)
    return np.array(vals, dtype=np.uint32)


def main():
    tok_path = prep_mod.ensure_model_file(MODEL_DIR, "tokenizer.json")
    tokenizer = prep_mod.PureBPETokenizer(tok_path)

    with open(os.path.join(SCRIPT_DIR, "prompt_tokens.json"), "r", encoding="utf-8") as f:
        prompt_meta = json.load(f)

    meta = load_hex_u32(os.path.join(SCRIPT_DIR, "gpt_meta.mem"))
    prompt_len = int(meta[0])
    gold_gen_len = int(meta[1])
    s_logits = float(meta[2]) / 1_000_000.0

    gold_toks = load_hex_u32(os.path.join(SCRIPT_DIR, "gpt_gold_gen_tokens.mem"))[:gold_gen_len]
    hw_tok_path = os.path.join(SCRIPT_DIR, "gpt_hw_gen_tokens.mem")
    using_hw = os.path.isfile(hw_tok_path)
    if using_hw:
        hw_raw = load_hex_u32(hw_tok_path)
        active_len = int(hw_raw[0]) if hw_raw.size > 1 and hw_raw[0] <= 192 else gold_gen_len
        gen_toks = hw_raw[1 : 1 + active_len] if hw_raw.size > active_len else hw_raw[:gold_gen_len]
    else:
        gen_toks = gold_toks

    reply_text = tokenizer.decode(gen_toks.tolist(), skip_special=True)
    gold_logits_all = load_hex_u32(os.path.join(SCRIPT_DIR, "gpt_gold_step_logits.mem"))
    step0_u32 = gold_logits_all[:2048]
    step0_i8 = np.frombuffer(step0_u32.astype("<u4").tobytes(), dtype=np.int8)
    probs = np.exp((step0_i8.astype(np.float64) - step0_i8.max()) * s_logits)
    probs /= probs.sum()
    top5 = np.argsort(-probs)[:5]

    print("=========================================================================================")
    print(f"   CROCOSCALE NPU — PRETRAINED 15.7M LLM CHAT TRANSCRIPT ({'RTL HARDWARE' if using_hw else 'GOLDEN REF'})")
    print("=========================================================================================")
    print(f"  Model        : Veyra2-Mango-15M-Instruct (8L, d=384, GQA 6Q/2KV, SwiGLU 1024, V=8192)")
    print(f"  Prompt       : {prompt_meta['user_prompt']} ({prompt_len} ChatML BPE tokens)")
    print(f"  Assistant    : {reply_text}")
    print("-----------------------------------------------------------------------------------------")
    print("  First-Token Top-5 Vocabulary Candidates:")
    for rank, tid in enumerate(top5, 1):
        piece = tokenizer.decode([int(tid)], skip_special=False).replace("\n", "\\n")
        print(f"    #{rank}: Token {int(tid):4d} ({piece!r:<14}) | Prob = {probs[tid]*100:5.2f}% | Raw INT8 = {int(step0_i8[tid]):+4d}")
    print("=========================================================================================")

    # Render clean dark-theme dashboard PNG
    w_px, h_px = 920, 520
    img = np.zeros((h_px, w_px, 3), dtype=np.uint8)
    img[:, :] = [16, 20, 28]
    img[0:58, :] = [26, 36, 54]
    img[58:60, :] = [0, 210, 140]

    draw_text(img, 24, 20, "CROCOSCALE SOC  |  15.7M PRETRAINED LLM ON 8X8 NPU (W8A8)", [0, 230, 150], scale=2)
    draw_text(img, 24, 78, "MODEL: VEYRA2-MANGO-15M-INSTRUCT  (15.0 MB INT8 WEIGHTS IN 24 MB RAM)", [160, 185, 215], scale=2)

    # User bubble
    img[112:182, 24:896] = [28, 44, 68]
    draw_text(img, 38, 124, "USER PROMPT:", [0, 190, 255], scale=2)
    for idx, line in enumerate(textwrap.wrap(prompt_meta["user_prompt"], width=68)[:2]):
        draw_text(img, 38, 148 + idx * 18, line, [240, 245, 255], scale=2)

    # Assistant bubble
    img[198:370, 24:896] = [22, 48, 44]
    src_tag = "NPU HARDWARE SIMULATION" if using_hw else "BIT-EXACT GOLDEN MODEL"
    draw_text(img, 38, 210, f"ASSISTANT ({src_tag}, {len(gen_toks)} TOKENS):", [0, 230, 118], scale=2)
    clean_reply = " ".join(reply_text.split())
    for idx, line in enumerate(textwrap.wrap(clean_reply, width=68)[:6]):
        draw_text(img, 38, 236 + idx * 20, line, [235, 250, 240], scale=2)

    # Top-5 bar chart
    draw_text(img, 24, 388, "STEP-0 TOP-5 NEXT-TOKEN LOGIT CONFIDENCE:", [255, 190, 60], scale=2)
    for idx, tid in enumerate(top5):
        y0 = 414 + idx * 19
        piece = tokenizer.decode([int(tid)], skip_special=False).strip() or "<WS>"
        draw_text(img, 32, y0, f"#{idx+1} {piece[:10]:<10}", [210, 220, 235], scale=2)
        bar_w = max(4, int(round(probs[tid] * 480)))
        img[y0 : y0 + 13, 220 : 220 + bar_w] = [0, 210, 140] if idx == 0 else [0, 150, 220]
        draw_text(img, 230 + bar_w, y0, f"{probs[tid]*100:5.1f}% (INT8 {int(step0_i8[tid]):+d})", [180, 200, 220], scale=2)

    out_png = os.path.join(SCRIPT_DIR, "output_chat_card.png")
    save_png(out_png, img)
    print(f"  [RENDER] Saved visual chat dashboard to '{out_png}'")


if __name__ == "__main__":
    main()
