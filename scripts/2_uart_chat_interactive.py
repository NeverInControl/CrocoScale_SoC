#!/usr/bin/env python3
"""
CrocoScale SoC — Live Interactive & Single-Shot 15.7M LLM Chatbot Client (2_uart_chat_interactive.py)

Communicates with Zephyr RTOS + Transformer eFPGA + Hardened 8x8 NPU over UART:
  1. Tokenizes any user message using the zero-dependency ChatML BPE-8192 tokenizer
     (Veyra2-Mango-15M-Instruct).
  2. Uploads the compact < 800 B prompt/session mailbox to GPT_IO_MAILBOX_BASE (0x0175_1000)
     in < 10 ms at 921600 baud.
  3. Sends 'g' (safe 9.21875 MHz) or 'G' + MMCM divider D0 (Scoped Turbo per Token,
     e.g. --infer-mhz 40.0 -> 40.08 MHz) to Zephyr main.c.
  4. Streams each hardware-generated token word-by-word to the terminal as [GPT_TOK]
     packets arrive, maintaining stateful multi-turn KV-cache context across turns!

Usage:
  # Interactive multi-turn terminal chat (recommended!)
  python3 scripts/2_uart_chat_interactive.py --port COM4 --infer-mhz 40.0

  # Single-shot prompt + optional PNG transcript dashboard
  python3 scripts/2_uart_chat_interactive.py --port COM4 --prompt "Hello! Who are you?" --out chat_card.png
"""

from __future__ import annotations
import argparse
import os
import re
import struct
import sys
import time
from importlib.machinery import SourceFileLoader

try:
    import serial
except ImportError:
    serial = None

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GPT_DIR   = os.path.join(REPO_ROOT, "TEST", "GoldenReference", "gpt_chat")

prep_mod = SourceFileLoader("prep_mod", os.path.join(GPT_DIR, "1_prepare_prompt.py")).load_module()

NEORV32_SYS_CLK_HZ  = 9_218_750
CONSOLE_BAUD        = 19200
GPT_IO_MAILBOX_BASE = 0x01751000
GPT_MAILBOX_MAGIC   = 0x47505431  # "GPT1"
GPT_MB_FLAG_PMP_EN  = 1 << 0
GPT_MAX_SEQ         = 192
MMCM_VCO_HZ         = 921_875_000.0


def mhz_to_clk_div(target_mhz: float) -> tuple[int, float]:
    div = int(round((MMCM_VCO_HZ / 1e6) / max(1.0, target_mhz)))
    div = max(10, min(100, div))
    return div, (MMCM_VCO_HZ / div) / 1e6


def build_mailbox_bytes(
    start_pos: int,
    prompt_tokens: list[int],
    max_new_tokens: int,
    gen_history: list[int],
    enable_pmp: bool = False,
) -> bytes:
    if len(prompt_tokens) == 0 or (start_pos + len(prompt_tokens)) > GPT_MAX_SEQ:
        raise ValueError(f"Prompt tokens ({len(prompt_tokens)}) at start_pos={start_pos} exceed MAX_SEQ={GPT_MAX_SEQ}")

    p_arr = list(prompt_tokens[:GPT_MAX_SEQ]) + [0] * (GPT_MAX_SEQ - len(prompt_tokens))
    h_slice = gen_history[:GPT_MAX_SEQ]
    h_arr = list(h_slice) + [0] * (GPT_MAX_SEQ - len(h_slice))

    flags = GPT_MB_FLAG_PMP_EN if enable_pmp else 0
    hdr = struct.pack(
        "<IHHHHHH",
        GPT_MAILBOX_MAGIC,
        start_pos & 0xFFFF,
        len(prompt_tokens) & 0xFFFF,
        max_new_tokens & 0xFFFF,
        len(h_slice) & 0xFFFF,
        64,
        flags & 0xFFFF,
    )
    body = struct.pack(f"<{GPT_MAX_SEQ}H{GPT_MAX_SEQ}H", *p_arr, *h_arr)
    return hdr + body


def run_chat_turn_on_soc(
    ser: serial.Serial,
    prov_mod,
    tokenizer,
    start_pos: int,
    prompt_tokens: list[int],
    max_new_tokens: int,
    gen_history: list[int],
    fast_baud: int,
    sys_clk_hz: int,
    infer_div: int,
    enable_pmp: bool,
) -> tuple[list[int], int, dict]:
    """Uploads mailbox, triggers 'g'/'G', streams live tokens, and returns (gen_toks, new_cur_len, stats)."""
    mb_bytes = build_mailbox_bytes(
        start_pos=start_pos,
        prompt_tokens=prompt_tokens,
        max_new_tokens=max_new_tokens,
        gen_history=gen_history,
        enable_pmp=enable_pmp,
    )

    # Quietly stream the 784-byte mailbox into GPT_IO_MAILBOX_BASE
    baud_div, actual_fast_baud = prov_mod.compute_fast_baud_div(fast_baud, sys_clk_hz=sys_clk_hz)
    if ser.baudrate != prov_mod.CONSOLE_BAUD:
        ser.baudrate = prov_mod.CONSOLE_BAUD
        time.sleep(0.02)
    ser.reset_input_buffer()
    ser.write(b"u")
    ser.flush()
    prov_mod.read_until_token(ser, "[UART_LOADER] READY_HDR", timeout_s=3.0, echo=False, wait_eol=True)
    hdr = struct.pack("<IIII", prov_mod.UART_UPLOAD_MAGIC, GPT_IO_MAILBOX_BASE, len(mb_bytes), baud_div)
    ser.write(hdr)
    ser.flush()
    prov_mod.read_until_token(ser, "[UART_LOADER] ACK_HDR", timeout_s=3.0, echo=False, wait_eol=True)

    if baud_div > 0:
        time.sleep(0.015)
        ser.baudrate = fast_baud
        time.sleep(0.01)
        ser.reset_input_buffer()

    ser.write(b"S")
    ser.flush()
    if ser.read(1) != b"R":
        ser.baudrate = prov_mod.CONSOLE_BAUD
        raise RuntimeError("Fast-UART sync failed while uploading prompt mailbox")

    ser.write(mb_bytes)
    ser.flush()
    k_ack = ser.read(1)

    if baud_div > 0:
        time.sleep(0.015)
        ser.baudrate = prov_mod.CONSOLE_BAUD
        time.sleep(0.01)
    ser.write(b"E")
    ser.flush()
    done_line = prov_mod.read_until_token(ser, "[UART_LOADER] UPLOAD_DONE", timeout_s=3.0, echo=False, wait_eol=True)
    exp_csum = prov_mod.fnv1a_32(mb_bytes)
    if k_ack != b"K" or f"csum=0x{exp_csum:08X}" not in done_line:
        raise RuntimeError(f"Mailbox upload failed: {done_line.strip()}")

    # Trigger Chatbot Execution ('g' = safe 9.22 MHz, 'G' + D0 = Scoped Turbo per Token)
    ser.reset_input_buffer()
    if infer_div == 100:
        ser.write(b"g")
    else:
        ser.write(struct.pack("<cB", b"G", infer_div & 0xFF))
    ser.flush()

    infer_hz = MMCM_VCO_HZ / float(infer_div)
    sys.stdout.write("\n  CrocoBot > ")
    sys.stdout.flush()

    turn_tokens: list[int] = []
    line_buf = ""
    t_turn0 = time.time()
    deadline = t_turn0 + 600.0
    abort_sent = False
    last_abort_tx = 0.0
    stats = {
        "prefill_cycles": 0,
        "decode_cycles": 0,
        "prefill_npu_cycles": 0,
        "decode_npu_cycles": 0,
        "aborted": False,
        "cur_len": start_pos + len(prompt_tokens),
        "infer_mhz": infer_hz / 1e6,
    }

    tok_re  = re.compile(r"\[GPT_TOK\]\s+step=(\d+)\s+tok=(\d+)\s+cyc_hi=0x([0-9a-fA-F]+)\s+cyc_lo=0x([0-9a-fA-F]+)")
    done_re = re.compile(
        r"\[GPT_DONE\]\s+gen_tokens=(\d+)\s+cur_len=(\d+)\s+"
        r"prefill_hi=0x([0-9a-fA-F]+)\s+prefill_lo=0x([0-9a-fA-F]+)\s+"
        r"decode_hi=0x([0-9a-fA-F]+)\s+decode_lo=0x([0-9a-fA-F]+)"
        r"(?:\s+div=\d+\s+pref_npu_hi=0x([0-9a-fA-F]+)\s+pref_npu_lo=0x([0-9a-fA-F]+)\s+"
        r"dec_npu_hi=0x([0-9a-fA-F]+)\s+dec_npu_lo=0x([0-9a-fA-F]+)\s+aborted=(\d+))?"
    )

    while time.time() < deadline:
        try:
            if abort_sent and (time.time() - last_abort_tx) >= 0.12:
                ser.write(b"\x03")
                ser.flush()
                last_abort_tx = time.time()

            chunk = ser.read(ser.in_waiting or 1)
            if not chunk:
                continue
            line_buf += chunk.decode("latin-1", errors="replace")
            while "\n" in line_buf:
                ln, line_buf = line_buf.split("\n", 1)
                ln_s = ln.strip()
                if "[GPT_RUN] FAILED" in ln_s:
                    print(f"\n[ERROR] {ln_s}")
                    raise RuntimeError(ln_s)

                m_tok = tok_re.search(ln_s)
                if m_tok:
                    tid = int(m_tok.group(2))
                    turn_tokens.append(tid)
                    if tid not in (0, 2) and not abort_sent:
                        piece = tokenizer.decode([tid])
                        sys.stdout.write(piece)
                        sys.stdout.flush()
                    continue

                m_done = done_re.search(ln_s)
                if m_done:
                    stats["cur_len"] = int(m_done.group(2))
                    stats["prefill_cycles"] = (int(m_done.group(3), 16) << 32) | int(m_done.group(4), 16)
                    stats["decode_cycles"]  = (int(m_done.group(5), 16) << 32) | int(m_done.group(6), 16)
                    if m_done.group(7) is not None:
                        stats["prefill_npu_cycles"] = (int(m_done.group(7), 16) << 32) | int(m_done.group(8), 16)
                        stats["decode_npu_cycles"]  = (int(m_done.group(9), 16) << 32) | int(m_done.group(10), 16)
                        stats["aborted"]            = int(m_done.group(11)) != 0
                    stats["wall_s"] = time.time() - t_turn0
                    if abort_sent or stats["aborted"]:
                        sys.stdout.write(" [ABORTED]")
                    print()
                    return turn_tokens, stats["cur_len"], stats
        except KeyboardInterrupt:
            if not abort_sent:
                abort_sent = True
                last_abort_tx = time.time()
                ser.write(b"\x03")
                ser.flush()
                sys.stdout.write(" [stopping...]")
                sys.stdout.flush()
            else:
                print("\n[WARN] Force-exiting wait loop (SoC may finish 1 remaining step).")
                raise

    raise TimeoutError("Timed out waiting for [GPT_DONE] from CrocoScale SoC")


def print_turn_telemetry(prompt_len: int, gen_toks: list[int], stats: dict):
    infer_hz   = stats["infer_mhz"] * 1e6
    pref_s     = stats["prefill_cycles"] / infer_hz
    dec_steps  = max(0, len(gen_toks) - 1)
    dec_s      = stats["decode_cycles"] / infer_hz
    tok_per_s  = (dec_steps / dec_s) if dec_s > 0.0 else 0.0

    pref_split = ""
    if stats.get("prefill_cycles", 0) > 0 and stats.get("prefill_npu_cycles", 0) > 0:
        p_npu_pct = 100.0 * stats["prefill_npu_cycles"] / stats["prefill_cycles"]
        pref_split = f", NPU {p_npu_pct:.0f}%/CPU {100.0 - p_npu_pct:.0f}%"

    dec_split = ""
    if stats.get("decode_cycles", 0) > 0 and stats.get("decode_npu_cycles", 0) > 0:
        d_npu_pct = 100.0 * stats["decode_npu_cycles"] / stats["decode_cycles"]
        dec_split = f", NPU {d_npu_pct:.0f}%/CPU {100.0 - d_npu_pct:.0f}%"

    print(
        f"             [Prefill: {prompt_len} tok in {pref_s:.2f}s ({stats['prefill_cycles']:,} cyc{pref_split}) | "
        f"Decode: {dec_steps} tok @ {tok_per_s:.2f} tok/s ({stats['infer_mhz']:.2f} MHz{dec_split}) | "
        f"KV-Cache: {stats['cur_len']}/{GPT_MAX_SEQ}]"
    )


def render_live_chat_card(
    render_mod,
    user_prompt: str,
    reply_text: str,
    prompt_len: int,
    gen_len: int,
    stats: dict,
):
    import numpy as np
    import textwrap

    w_px, h_px = 920, 420
    img = np.zeros((h_px, w_px, 3), dtype=np.uint8)
    img[:, :] = [16, 20, 28]
    img[0:58, :] = [26, 36, 54]
    img[58:60, :] = [0, 210, 140]

    render_mod.draw_text(img, 24, 20, "CROCOSCALE SOC  |  LIVE 15.7M LLM ON ZEPHYR + NPU (W8A8)", [0, 230, 150], scale=2)
    render_mod.draw_text(
        img, 24, 78,
        f"MODEL: VEYRA2-MANGO-15M-INSTRUCT  |  CLK: {stats['infer_mhz']:.2f} MHZ  |  KV: {stats['cur_len']}/192",
        [160, 185, 215], scale=2
    )

    img[112:182, 24:896] = [28, 44, 68]
    render_mod.draw_text(img, 38, 124, f"USER PROMPT ({prompt_len} TOKENS):", [0, 190, 255], scale=2)
    for idx, line in enumerate(textwrap.wrap(user_prompt, width=68)[:2]):
        render_mod.draw_text(img, 38, 148 + idx * 18, line, [240, 245, 255], scale=2)

    img[198:388, 24:896] = [22, 48, 44]
    render_mod.draw_text(img, 38, 210, f"CROCOBOT HARDWARE REPLY ({gen_len} TOKENS):", [0, 230, 118], scale=2)
    clean_reply = " ".join(reply_text.split())
    for idx, line in enumerate(textwrap.wrap(clean_reply, width=68)[:7]):
        render_mod.draw_text(img, 38, 236 + idx * 20, line, [235, 250, 240], scale=2)

    return img


def main():
    parser = argparse.ArgumentParser(description="Live Hardware 15.7M LLM Interactive Chatbot over UART")
    parser.add_argument("--port", required=True, help="Serial port (e.g. COM4 or /dev/ttyUSB0)")
    parser.add_argument("--prompt", default=None, help="Run a single prompt and exit (omit for interactive chat)")
    parser.add_argument("--system", default="", help="Optional extra ChatML system instruction")
    parser.add_argument("--max-new-tokens", type=int, default=48, help="Max assistant tokens per reply (default: 48)")
    parser.add_argument("--infer-mhz", type=float, default=9.21875,
                        help="MMCM clock in MHz during NPU token steps (default: 9.21875; e.g. 40.0 for Scoped Turbo)")
    parser.add_argument("--infer-div", type=int, default=None, help="Explicit MMCM divider D0 in [10..100]")
    parser.add_argument("--fast-baud", type=int, default=921600, help="Fast UART baud for mailbox upload (default: 921600)")
    parser.add_argument("--sys-clk-hz", type=int, default=NEORV32_SYS_CLK_HZ, help="Base clock Hz for UART")
    parser.add_argument("--pmp", action="store_true", help="Enable hardware PMP firewall even at base clock")
    parser.add_argument("--out", default=None, help="Optional PNG path to render chat card (single-shot or last turn)")
    args = parser.parse_args()

    tok_path = prep_mod.ensure_model_file(os.path.join(GPT_DIR, "model"), "tokenizer.json")
    tokenizer = prep_mod.PureBPETokenizer(tok_path)

    if args.infer_div is not None:
        infer_div = max(10, min(100, int(args.infer_div)))
        infer_mhz = (MMCM_VCO_HZ / infer_div) / 1e6
    else:
        infer_div, infer_mhz = mhz_to_clk_div(args.infer_mhz)

    print("=" * 86)
    print("  CROCOSCALE SOC — LIVE 15.7M LLM HARDWARE CHATBOT (VEYRA2-MANGO-15M-INSTRUCT, W8A8)")
    print("=" * 86)
    print(f"  Serial Port : {args.port} (Console: {CONSOLE_BAUD} baud | Mailbox Upload: {args.fast_baud} baud)")
    print(f"  Compute Clk : {infer_mhz:.3f} MHz (MMCM D0={infer_div}) | Max Context: {GPT_MAX_SEQ} tokens")
    if args.prompt is None:
        print("  Commands    : Type to chat | Ctrl+C aborts reply | '/reset' | '/mhz <f>' | '/tokens <n>' | '/quit'")
    print("=" * 86)

    if serial is None:
        print("ERROR: pyserial is required. Install with: pip install pyserial", file=sys.stderr)
        sys.exit(1)
    prov_mod = SourceFileLoader("prov_mod", os.path.join(REPO_ROOT, "scripts", "1_uart_provision_soc.py")).load_module()

    with serial.Serial(args.port, prov_mod.CONSOLE_BAUD, timeout=2.0) as ser:
        prov_mod.configure_serial_buffers(ser)

        if args.prompt is not None:
            chat_str = prep_mod.format_chatml(args.prompt, custom_system=args.system)
            p_toks = tokenizer.encode(chat_str)
            gen_toks, _, stats = run_chat_turn_on_soc(
                ser, prov_mod, tokenizer, 0, p_toks, args.max_new_tokens, [],
                args.fast_baud, args.sys_clk_hz, infer_div, args.pmp
            )
            print_turn_telemetry(len(p_toks), gen_toks, stats)

            if args.out:
                render_mod = SourceFileLoader("render_mod", os.path.join(GPT_DIR, "3_render_chat_transcript.py")).load_module()
                reply_clean = tokenizer.decode([t for t in gen_toks if t not in (0, 2)], skip_special=True).strip()
                card = render_live_chat_card(render_mod, args.prompt, reply_clean, len(p_toks), len(gen_toks), stats)
                os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
                render_mod.save_png(args.out, card)
                print(f"[OK] Saved chat transcript card to: {args.out}")
            return

        # Interactive Stateful Multi-Turn Loop
        cur_len = 0
        max_new_cur = int(args.max_new_tokens)
        gen_history: list[int] = []
        while True:
            try:
                user_msg = input("\n  You      > ").strip()
            except (EOFError, KeyboardInterrupt):
                print("\n[INFO] Exiting chat session.")
                break

            if not user_msg:
                continue
            if user_msg.lower() in ("/quit", "/exit", "exit", "quit"):
                break
            if user_msg.lower() == "/reset":
                cur_len = 0
                gen_history = []
                print("  [RESET] KV cache & repetition history reset to position 0.")
                continue
            if user_msg.lower().startswith("/mhz "):
                try:
                    req_f = float(user_msg.split()[1])
                    infer_div, infer_mhz = mhz_to_clk_div(req_f)
                    print(f"  [CLOCK] Scoped Turbo set to {infer_mhz:.3f} MHz (D0={infer_div}).")
                except Exception:
                    print("  [WARN] Usage: /mhz 15.0")
                continue
            if user_msg.lower().startswith("/tokens "):
                try:
                    max_new_cur = max(1, min(GPT_MAX_SEQ - 8, int(user_msg.split()[1])))
                    print(f"  [TOKENS] Max generated tokens per reply set to {max_new_cur}.")
                except Exception:
                    print("  [WARN] Usage: /tokens 24")
                continue

            if cur_len == 0:
                chat_str = prep_mod.format_chatml(user_msg, custom_system=args.system)
                p_toks = tokenizer.encode(chat_str)
            else:
                suffix = f"<|im_end|>\n<|im_start|>user\n{user_msg}<|im_end|>\n<|im_start|>assistant\n"
                p_toks = tokenizer.encode(suffix)
                if (cur_len + len(p_toks) + 16) > GPT_MAX_SEQ:
                    print("  [AUTO-RESET] Context window full; starting fresh KV-cache turn.")
                    cur_len = 0
                    gen_history = []
                    chat_str = prep_mod.format_chatml(user_msg, custom_system=args.system)
                    p_toks = tokenizer.encode(chat_str)

            gen_toks, cur_len, stats = run_chat_turn_on_soc(
                ser, prov_mod, tokenizer, cur_len, p_toks, max_new_cur, gen_history,
                args.fast_baud, args.sys_clk_hz, infer_div, args.pmp
            )
            if not stats.get("aborted", False):
                gen_history.extend([t for t in gen_toks if t not in (0, 2)])
            else:
                gen_history.extend([t for t in gen_toks if t not in (0, 2)])
            print_turn_telemetry(len(p_toks), gen_toks, stats)


if __name__ == "__main__":
    main()
