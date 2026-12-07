#!/usr/bin/env python3
"""
CrocoScale SoC — Live Image UART Streamer & Tiny-YOLOv2 Bounding-Box Renderer (2_uart_run_yolo_image.py)

End-to-end live hardware object detection runner:
  1. Loads any input image (.png, .jpg, .bmp, .rgb), resizes it to 416x416x3 RGB,
     quantizes it to INT8, and packs it into the hardware [3][104][512] strip format
     (159,744 words = 638,976 B).
  2. Streams the 638,976 B input tensor over fast UART to SOC_ACT_BUF_A_BASE (0x0008_0000).
  3. Sends 'y' to Zephyr main.c, which dispatches flex_yolo_packet to the accelerator
     daemon, loads the Flex bitstream (or hits the slot UUID cache), and executes all
     9 Tiny-YOLOv2 layers on the eFPGA + NPU complex.
  4. Downloads the 32,768 B (8,192 words) Layer 9 hardware output tensor from
     SOC_ACT_BUF_B_BASE (0x0018_0000), verifies its FNV-1a checksum, decodes the
     13x13x125 Pascal VOC detection grid, and renders the bounding-box dashboard PNG.

Usage:
  python3 scripts/2_uart_run_yolo_image.py --port COM4 --input TEST/GoldenReference/yolo_tiny/input_image.png
  python3 scripts/2_uart_run_yolo_image.py --port COM4 --input my_photo.png --out my_detections.png
"""

import argparse
import os
import re
import struct
import sys
import time
import numpy as np

try:
    import serial
except ImportError:
    print("ERROR: pyserial is required. Install with: pip install pyserial", file=sys.stderr)
    sys.exit(1)

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
YOLO_DIR  = os.path.join(REPO_ROOT, "TEST", "GoldenReference", "yolo_tiny")
sys.path.insert(0, REPO_ROOT)
sys.path.insert(0, os.path.join(REPO_ROOT, "scripts"))
sys.path.insert(0, YOLO_DIR)

from importlib.machinery import SourceFileLoader

prep_mod   = SourceFileLoader("prep_mod",   os.path.join(YOLO_DIR, "1_prepare_image.py")).load_module()
gen_mod    = SourceFileLoader("gen_mod",    os.path.join(YOLO_DIR, "2_generate_yolo_mem.py")).load_module()
render_mod = SourceFileLoader("render_mod", os.path.join(YOLO_DIR, "3_render_detections.py")).load_module()
prov_mod   = SourceFileLoader("prov_mod",   os.path.join(REPO_ROOT, "scripts", "1_uart_provision_soc.py")).load_module()

SOC_ACT_BUF_A_BASE = 0x00080000
YOLO_L9_OUT_BYTES  = 8192 * 4  # 32,768 B
MMCM_VCO_HZ        = 921_875_000.0  # 125 MHz * 59 / 8 = 921.875 MHz


def mhz_to_clk_div(target_mhz: float) -> tuple[int, float]:
    div = int(round((MMCM_VCO_HZ / 1e6) / max(1.0, target_mhz)))
    div = max(10, min(100, div))
    return div, (MMCM_VCO_HZ / div) / 1e6


def prepare_and_pack_image(img_path: str, letterbox: bool = False) -> tuple[np.ndarray, bytes]:
    """
    Loads an image file, resizes to 416x416x3 uint8 RGB, quantizes to INT8,
    and packs into 159,744 little-endian 32-bit AXI strip words (638,976 bytes).
    """
    img_raw = prep_mod.load_image_rgb(img_path)
    img_416 = prep_mod.resize_bilinear_rgb(img_raw, 416, 416, letterbox=letterbox)
    x_fp = img_416.transpose(2, 0, 1).astype(np.float32) / 255.0
    curr_q = np.clip(np.round(x_fp * 127.0), -128, 127).astype(np.int8)
    l1_words = gen_mod.pack_act_strips_axi(curr_q).astype("<u4")
    return img_416, l1_words.tobytes()


def trigger_yolo_and_download_l9(
    ser: serial.Serial,
    fast_baud: int,
    sys_clk_hz: int = prov_mod.NEORV32_SYS_CLK_HZ,
    infer_div: int = 100,
) -> np.ndarray:
    baud_div, actual_fast_baud = prov_mod.compute_fast_baud_div(fast_baud, sys_clk_hz=sys_clk_hz)
    infer_mhz = (MMCM_VCO_HZ / infer_div) / 1e6

    print("-" * 78)
    if ser.baudrate != prov_mod.CONSOLE_BAUD:
        ser.baudrate = prov_mod.CONSOLE_BAUD
        time.sleep(0.02)
    ser.reset_input_buffer()

    if infer_div == 100:
        print(f"[INFERENCE] Triggering 9-Layer Tiny-YOLOv2 at base clock ({infer_mhz:.4f} MHz, D0=100, 'y')...")
        ser.write(b"y")
    else:
        print(f"[INFERENCE] Triggering 9-Layer Tiny-YOLOv2 in Scoped Turbo Window ({infer_mhz:.3f} MHz, D0={infer_div}, 'Y')...")
        ser.write(struct.pack("<cB", b"Y", infer_div & 0xFF))
    ser.flush()

    t_infer0 = time.time()
    deadline = t_infer0 + 180.0
    out_log = ""
    while time.time() < deadline:
        chunk = ser.read(ser.in_waiting or 1)
        if chunk:
            txt = chunk.decode("latin-1", errors="replace")
            sys.stdout.write(txt)
            sys.stdout.flush()
            out_log += txt
            if "[YOLO_RUN] FAILED" in out_log and "\n" in out_log[out_log.find("[YOLO_RUN] FAILED"):]:
                raise RuntimeError(f"Hardware inference failed at {infer_mhz:.3f} MHz (D0={infer_div}): {out_log.strip().splitlines()[-1]}")
            if "[YOLO_RUN] LAYERS_DONE" in out_log and "\n" in out_log[out_log.find("[YOLO_RUN] LAYERS_DONE"):]:
                break
    else:
        raise TimeoutError(f"Timed out waiting for Tiny-YOLOv2 completion at {infer_mhz:.3f} MHz (D0={infer_div})")

    wall_infer_s = time.time() - t_infer0
    m_cyc = re.search(r"cycles_hi=0x([0-9a-fA-F]+)\s+cycles_lo=0x([0-9a-fA-F]+)", out_log)
    if m_cyc:
        cycles = (int(m_cyc.group(1), 16) << 32) | int(m_cyc.group(2), 16)
        hw_ms = (cycles / (MMCM_VCO_HZ / infer_div)) * 1000.0
        fps = 1000.0 / max(0.001, hw_ms)
        print(f"  -> Exact Hardware Timing: {cycles:,} cycles @ {infer_mhz:.3f} MHz = {hw_ms:.2f} ms ({fps:.2f} FPS, wall={wall_infer_s*1000.0:.1f} ms)")

    # Request binary download of L9 output ('D' + 16-bit LE baud_div)
    time.sleep(0.01)
    cmd_pkt = struct.pack("<cH", b"D", baud_div & 0xFFFF)
    ser.write(cmd_pkt)
    ser.flush()

    hdr_line = prov_mod.read_until_token(ser, "[YOLO_RUN] DUMP_START", timeout_s=5.0, echo=False, wait_eol=True)
    print(f"  -> {hdr_line.strip()}")

    m_csum = re.search(r"csum=0x([0-9a-fA-F]+)", hdr_line)
    exp_csum = int(m_csum.group(1), 16) if m_csum else None

    if baud_div > 0:
        time.sleep(0.02)
        ser.baudrate = fast_baud
        time.sleep(0.01)
        ser.reset_input_buffer()

    time.sleep(0.01)
    ser.write(b"S")
    ser.flush()

    sync_ack = ser.read(1)
    if sync_ack != b"R":
        ser.baudrate = prov_mod.CONSOLE_BAUD
        raise RuntimeError(f"Failed fast-UART download sync handshake (got {sync_ack!r})")

    t0 = time.time()
    buf = bytearray()
    while len(buf) < YOLO_L9_OUT_BYTES:
        chunk = ser.read(YOLO_L9_OUT_BYTES - len(buf))
        if not chunk:
            ser.baudrate = prov_mod.CONSOLE_BAUD
            raise TimeoutError(f"Timed out receiving L9 output tensor ({len(buf)}/{YOLO_L9_OUT_BYTES} B)")
        buf.extend(chunk)

    if baud_div > 0:
        time.sleep(0.02)
        ser.baudrate = prov_mod.CONSOLE_BAUD

    time.sleep(0.01)
    ser.write(b"E")
    ser.flush()

    prov_mod.read_until_token(ser, "[YOLO_RUN] DUMP_COMPLETE", timeout_s=5.0, echo=False, wait_eol=True)
    dt = time.time() - t0
    got_csum = prov_mod.fnv1a_32(bytes(buf))
    kbps = (len(buf) / 1024.0) / max(0.001, dt)
    print(f"  -> Downloaded {len(buf):,} B L9 output tensor in {dt:.2f}s ({kbps:.1f} KB/s, csum=0x{got_csum:08X})")
    if exp_csum is not None and got_csum != exp_csum:
        raise RuntimeError(f"L9 output checksum mismatch! Expected 0x{exp_csum:08X}, got 0x{got_csum:08X}")

    return np.frombuffer(bytes(buf), dtype="<u4").copy()


def main():
    parser = argparse.ArgumentParser(description="Live Image UART Streamer & Tiny-YOLOv2 Bounding-Box Renderer")
    parser.add_argument("--port", required=True, help="Serial port (e.g. COM4 or /dev/ttyUSB0)")
    parser.add_argument("--input", "--image", dest="input", default=None,
                        help="Input image (.png, .jpg, .bmp, .rgb). Defaults to input_image.* in yolo_tiny/")
    parser.add_argument("--out", default=os.path.join(YOLO_DIR, "output_detections.png"), help="Output annotated PNG path")
    parser.add_argument("--fast-baud", type=int, default=921600,
                        help="Standard high-speed baud rate for image upload & L9 download (default: 921600; use 19200 for fixed baud)")
    parser.add_argument("--sys-clk-hz", type=int, default=prov_mod.NEORV32_SYS_CLK_HZ,
                        help=f"SoC base clock frequency in Hz for UART divisor calculation (default: {prov_mod.NEORV32_SYS_CLK_HZ})")
    parser.add_argument("--infer-mhz", type=float, default=9.21875,
                        help="Runtime MMCM clock frequency in MHz during the 9-layer inference window (default: 9.21875; e.g. 50.0 -> 51.22 MHz)")
    parser.add_argument("--infer-div", type=int, default=None,
                        help="Explicit MMCM CLKOUT0 integer divider D0 in [10..100] (overrides --infer-mhz)")
    parser.add_argument("--letterbox", action="store_true", help="Preserve aspect ratio with gray letterbox padding")
    parser.add_argument("--conf-thresh", type=float, default=0.10, help="Confidence threshold (default: 0.10)")
    parser.add_argument("--nms-iou", type=float, default=0.35, help="NMS IoU threshold (default: 0.35)")
    parser.add_argument("--max-boxes", type=int, default=5, help="Max bounding boxes to draw (default: 5)")
    args = parser.parse_args()

    if args.input and not os.path.exists(args.input):
        alt_default = prep_mod.find_default_input(YOLO_DIR)
        if os.path.basename(args.input) == "test_image.png" and os.path.exists(alt_default):
            print(f"[INFO] '{args.input}' not found; using default '{alt_default}'")
            in_path = alt_default
        else:
            in_path = args.input
    else:
        in_path = args.input if args.input else prep_mod.find_default_input(YOLO_DIR)
    img_416, l1_in_bytes = prepare_and_pack_image(in_path, letterbox=args.letterbox)

    if args.infer_div is not None:
        infer_div = max(10, min(100, int(args.infer_div)))
        infer_mhz = (MMCM_VCO_HZ / infer_div) / 1e6
    else:
        infer_div, infer_mhz = mhz_to_clk_div(args.infer_mhz)

    print("=" * 84)
    print("  CROCSCALE SOC — LIVE HARDWARE TINY-YOLOv2 (416x416) OBJECT DETECTION RUNNER")
    print("=" * 84)
    print(f"  Input Image : {in_path} -> 416x416x3 ({len(l1_in_bytes):,} B packed AXI strips)")
    print(f"  Serial Port : {args.port} (Console: {prov_mod.CONSOLE_BAUD} baud, Transfer: {args.fast_baud} baud)")
    print(f"  Infer Clock : {infer_mhz:.4f} MHz (MMCM D0={infer_div}, period={1000.0/infer_mhz:.2f} ns)")

    with serial.Serial(args.port, prov_mod.CONSOLE_BAUD, timeout=5.0) as ser:
        prov_mod.configure_serial_buffers(ser)
        prov_mod.stream_region_to_soc(
            ser, "L1 Input Image (416x416x3)", SOC_ACT_BUF_A_BASE, l1_in_bytes,
            args.fast_baud, sys_clk_hz=args.sys_clk_hz
        )
        l9_words = trigger_yolo_and_download_l9(
            ser, args.fast_baud, sys_clk_hz=args.sys_clk_hz, infer_div=infer_div
        )

    hw_mem_path = os.path.join(YOLO_DIR, "yolo_l9_hw_out_axi.mem")
    gen_mod.fast_savetxt_hex32(hw_mem_path, l9_words)

    meta_path = os.path.join(YOLO_DIR, "yolo_meta.mem")
    s_out = render_mod.load_scale_from_meta(meta_path)
    l9_int8 = render_mod.unpack_l9_axi_mem(hw_mem_path)

    kept, total_cands, cls_max_global = render_mod.decode_and_filter_boxes(
        l9_int8,
        s_out=s_out,
        img_size=416,
        conf_thresh=args.conf_thresh,
        nms_iou=args.nms_iou,
        max_boxes=args.max_boxes,
    )

    print("=" * 84)
    print(f"  DETECTION RESULTS ({len(kept)} boxes kept from {total_cands} candidates >= {args.conf_thresh*100:.1f}%)")
    print("-" * 84)
    for idx, b in enumerate(kept, 1):
        print(f"  Box #{idx}: {b['cls_name'].upper():11s} ({b['conf']*100:5.1f}%) | "
              f"cell=({b['gy']:2d},{b['gx']:2d},A{b['anchor']}) | "
              f"bbox=[{int(b['x0']):3d}, {int(b['y0']):3d}, {int(b['x1']):3d}, {int(b['y1']):3d}]")
    print("=" * 84)

    canvas = render_mod.render_dashboard(
        img_416, kept, total_cands, cls_max_global,
        args.conf_thresh, args.nms_iou, args.max_boxes, show_grid=True
    )
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    render_mod.save_png(args.out, canvas)
    print(f"[OK] Saved annotated detection image to: {args.out}")


if __name__ == "__main__":
    main()

