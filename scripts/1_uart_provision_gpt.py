#!/usr/bin/env python3
"""
CrocoScale SoC — One-Time UART Provisioning Script for 15.7M LLM Chatbot (1_uart_provision_gpt.py)

Automates full LLM board bring-up over UART (modeled on 1_uart_provision_soc.py):
  1. Optionally uploads zephyr.bin via the NeoRV32 hardware bootloader at 19200 baud
     and boots Zephyr RTOS (skip with --skip-zephyr if Zephyr is already running).
  2. Streams the stripped Transformer eFPGA bitstream (39,292 B) to SOC_XFMR_BITSTREAM_BASE
     (0x0003_0000), leaving SOC_BITSTREAM_BASE (0x0002_0000, Flex) untouched so both
     Vision and LLM bitstreams can coexist in UltraRAM (skip with --skip-bitstream).
  3. Streams the Veyra2-Mango-15M-Instruct W8A8 parameters into the 24 MB UltraRAM map:
       - Per-layer SiLU LUTs   (  2.0 KB) -> 0x001B_0000
       - Per-channel QuantCfg  (192.0 KB) -> 0x001B_1000
       - CPU Norm/RoPE/Exp     (153.5 KB) -> 0x016E_1000
       - INT8 Weight Tiles     ( 15.0 MB) -> 0x001E_1000
       - Q14 Token Embeddings  (  6.0 MB) -> 0x010E_1000
     Each transfer uses high-speed UART streaming (default 921600 baud) with hardware
     32-bit FNV-1a checksum verification.

Usage:
  python3 scripts/1_uart_provision_gpt.py --port COM4 --zephyr gemini_workspace/zephyr_exe.bin
  python3 scripts/1_uart_provision_gpt.py --port /dev/ttyUSB0 --skip-zephyr --fast-baud 921600
"""

import argparse
import os
import sys
import time
from importlib.machinery import SourceFileLoader
import numpy as np

try:
    import serial
except ImportError:
    serial = None

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GPT_DIR   = os.path.join(REPO_ROOT, "TEST", "GoldenReference", "gpt_chat")
NEORV32_SYS_CLK_HZ = 9_218_750

# Unified 24 MB UltraRAM Addresses (matching include/soc_mem_map.h)
SOC_FLEX_BITSTREAM_BASE = 0x00020000
SOC_XFMR_BITSTREAM_BASE = 0x00030000
GPT_LUT_BASE            = 0x001B0000
GPT_QUANT_BASE          = 0x001B1000
GPT_WEIGHT_BASE         = 0x001E1000
GPT_EMBED_BASE          = 0x010E1000
GPT_CPU_PARAM_BASE      = 0x016E1000


def fast_load_mem_le_bytes(mem_path: str) -> bytes:
    """Fast vectorized loader for 32-bit hex .mem files into little-endian bytes."""
    with open(mem_path, "r", encoding="ascii") as f:
        raw_txt = f.read()
    if "//" in raw_txt:
        raw_txt = "\n".join(ln.split("//", 1)[0] for ln in raw_txt.splitlines())
    be_bytes = bytes.fromhex(raw_txt)
    u32_be = np.frombuffer(be_bytes, dtype=">u4")
    return u32_be.astype("<u4").tobytes()


def main():
    default_xfmr   = os.path.join(REPO_ROOT, "SOFT_LOGIC", "build", "transformer", "transformer.hex")
    default_flex   = os.path.join(REPO_ROOT, "SOFT_LOGIC", "build", "flex", "flex.hex")
    default_zephyr = os.environ.get("ZEPHYR_EXE_BIN", os.path.join(REPO_ROOT, "gemini_workspace", "zephyr_exe.bin"))

    parser = argparse.ArgumentParser(
        description="One-time CrocoScale SoC UART provisioner for Pretrained 15.7M LLM Chatbot"
    )
    parser.add_argument("--port", required=True, help="Serial port (e.g. COM4 on Windows or /dev/ttyUSB0 on Linux)")
    parser.add_argument("--zephyr", default=default_zephyr, help="Path to zephyr.bin / zephyr_exe.bin")
    parser.add_argument("--skip-zephyr", action="store_true", help="Skip NeoRV32 bootloader upload if Zephyr is already booted")
    parser.add_argument("--skip-bitstream", action="store_true", help="Skip Transformer bitstream upload")
    parser.add_argument("--also-upload-flex", action="store_true", help="Also upload Flex bitstream to 0x0002_0000 for hot-swapping")
    parser.add_argument("--skip-weights", action="store_true", help="Skip 15 MB weights + 6 MB embeddings if already in UltraRAM")
    parser.add_argument("--fast-baud", type=int, default=921600,
                        help="High-speed UART baud rate (default: 921600; supports 460800, 230400, 115200, 19200)")
    parser.add_argument("--sys-clk-hz", type=int, default=NEORV32_SYS_CLK_HZ,
                        help=f"SoC base clock frequency in Hz (default: {NEORV32_SYS_CLK_HZ})")
    parser.add_argument("--xfmr-bitstream", default=default_xfmr, help="Path to transformer.hex or transformer.bin")
    parser.add_argument("--flex-bitstream", default=default_flex, help="Path to flex.hex or flex.bin (used with --also-upload-flex)")
    parser.add_argument("--gpt-dir", default=GPT_DIR, help="Directory containing gpt_*_axi.mem files")
    args = parser.parse_args()

    if serial is None:
        print("ERROR: pyserial is required. Install with: pip install pyserial", file=sys.stderr)
        sys.exit(1)
    prov_mod = SourceFileLoader("prov_mod", os.path.join(REPO_ROOT, "scripts", "1_uart_provision_soc.py")).load_module()

    xfmr_payload = None
    if not args.skip_bitstream:
        if os.path.exists(args.xfmr_bitstream):
            xfmr_payload = prov_mod.load_flex_bitstream_payload(args.xfmr_bitstream)
        else:
            print(f"[WARN] Transformer bitstream '{args.xfmr_bitstream}' not built yet; skipping bitstream upload.")
            print("       (Once FAB-mapper finishes, build it via: python3 scripts/generate_bitstream.py --design transformer)")

    flex_payload = None
    if args.also_upload_flex and os.path.exists(args.flex_bitstream):
        flex_payload = prov_mod.load_flex_bitstream_payload(args.flex_bitstream)

    print("[LOAD] Reading pre-packed Veyra2-Mango-15M W8A8 vectors from disk...")
    lut_bytes   = fast_load_mem_le_bytes(os.path.join(args.gpt_dir, "gpt_lut_axi.mem"))
    quant_bytes = fast_load_mem_le_bytes(os.path.join(args.gpt_dir, "gpt_quant_axi.mem"))
    cpu_bytes   = fast_load_mem_le_bytes(os.path.join(args.gpt_dir, "gpt_cpu_params_axi.mem"))
    weight_bytes = b"" if args.skip_weights else fast_load_mem_le_bytes(os.path.join(args.gpt_dir, "gpt_weights_axi.mem"))
    embed_bytes  = b"" if args.skip_weights else fast_load_mem_le_bytes(os.path.join(args.gpt_dir, "gpt_embed_axi.mem"))

    with serial.Serial(args.port, prov_mod.CONSOLE_BAUD, timeout=5.0) as ser:
        prov_mod.configure_serial_buffers(ser)
        if not args.skip_zephyr:
            if not args.zephyr or not os.path.exists(args.zephyr):
                raise FileNotFoundError(f"Zephyr binary not found at '{args.zephyr}'. Pass --zephyr <path> or --skip-zephyr.")
            prov_mod.upload_zephyr_via_bootloader(ser, args.zephyr)

        t_all = time.time()
        if flex_payload is not None:
            prov_mod.stream_region_to_soc(
                ser, "Flex eFPGA Bitstream (0x0002_0000)", SOC_FLEX_BITSTREAM_BASE,
                flex_payload, args.fast_baud, sys_clk_hz=args.sys_clk_hz
            )
        if xfmr_payload is not None:
            prov_mod.stream_region_to_soc(
                ser, "Transformer eFPGA Bitstream (0x0003_0000)", SOC_XFMR_BITSTREAM_BASE,
                xfmr_payload, args.fast_baud, sys_clk_hz=args.sys_clk_hz
            )

        prov_mod.stream_region_to_soc(
            ser, "Llama-15M Per-Layer SiLU LUTs", GPT_LUT_BASE,
            lut_bytes, args.fast_baud, sys_clk_hz=args.sys_clk_hz
        )
        prov_mod.stream_region_to_soc(
            ser, "Llama-15M Requantizer Tables", GPT_QUANT_BASE,
            quant_bytes, args.fast_baud, sys_clk_hz=args.sys_clk_hz
        )
        prov_mod.stream_region_to_soc(
            ser, "Llama-15M CPU RMSNorm/RoPE/Exp Tables", GPT_CPU_PARAM_BASE,
            cpu_bytes, args.fast_baud, sys_clk_hz=args.sys_clk_hz
        )

        if not args.skip_weights:
            prov_mod.stream_region_to_soc(
                ser, "Llama-15M INT8 Weights (15.00 MB)", GPT_WEIGHT_BASE,
                weight_bytes, args.fast_baud, sys_clk_hz=args.sys_clk_hz
            )
            prov_mod.stream_region_to_soc(
                ser, "Llama-15M Token Embeddings (6.00 MB)", GPT_EMBED_BASE,
                embed_bytes, args.fast_baud, sys_clk_hz=args.sys_clk_hz
            )
        else:
            print("-" * 78)
            print("[UPLOAD] Skipping 21.00 MB Weights & Embeddings (--skip-weights; preserved in UltraRAM).")

        print("=" * 78)
        print(f"[SUCCESS] Pretrained 15.7M LLM provisioned to SoC UltraRAM in {time.time() - t_all:.1f}s!")
        print("          Start chatting live with: python3 scripts/2_uart_chat_interactive.py --port " + args.port)
        print("=" * 78)


if __name__ == "__main__":
    main()
