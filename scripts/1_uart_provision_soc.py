#!/usr/bin/env python3
"""
CrocoScale SoC — One-Time UART Provisioning Script (1_uart_provision_soc.py)

Automates the entire board bring-up over UART without needing Tera Term:
  1. Connects to the NeoRV32 hardware bootloader at 19200 baud, wraps zephyr.bin
     with the 16-byte '!NEO' executable header (if not already wrapped), uploads
     it via 'u', and boots Zephyr via 'e' (can be skipped with --skip-zephyr).
  2. Streams the stripped Flex eFPGA bitstream (39,292 B) to SOC_BITSTREAM_BASE (0x0002_0000).
  3. Streams the Tiny-YOLOv2 LeakyReLU LUT (256 B), Biases (12.4 KB), Quantizers (12.4 KB),
     and INT8 Weights (15.12 MB) into the 24 MB System UltraRAM using continuous unflushed
     high-speed UART streaming, single end-of-payload hardware ACK, and 32-bit FNV-1a
     checksum verification.

Usage:
  python3 scripts/1_uart_provision_soc.py --port COM4 --zephyr build/zephyr/zephyr.bin
  python3 scripts/1_uart_provision_soc.py --port /dev/ttyUSB0 --skip-zephyr --fast-baud 460800
"""

import argparse
import os
import struct
import sys
import time
import numpy as np

try:
    import serial
except ImportError:
    print("ERROR: pyserial is required. Install with: pip install pyserial", file=sys.stderr)
    sys.exit(1)

SOC_BITSTREAM_BASE = 0x00020000
SOC_BIAS_BASE      = 0x00280000
SOC_QUANT_BASE     = 0x00288000
SOC_LUT_BASE       = 0x00290000
SOC_WEIGHT_BASE    = 0x00300000

UART_UPLOAD_MAGIC     = 0x43524F43  # "CROC"
UART_DRIVER_BUF_BYTES = 65536
UART_FAST_WRITE_SLICE = 32768
UART_SLOW_WRITE_SLICE = 4096
NEORV32_SYS_CLK_HZ    = 9_218_750   # 125 MHz * 7.375 / 100.0 = 9.218750 MHz (+0.03% UART crystal match)
CONSOLE_BAUD          = 19200
NEORV32_BOOT_SIG      = 0x214F454E  # "!NEO"


def configure_serial_buffers(ser: serial.Serial, buf_bytes: int = UART_DRIVER_BUF_BYTES):
    """
    Requests modest 64 KB RX/TX OS driver ring buffers on platforms that expose
    SetupComm (Windows) so continuous writes keep the USB-UART bridge saturated
    without multi-megabyte RAM buffering.
    """
    if hasattr(ser, "set_buffer_size"):
        try:
            ser.set_buffer_size(rx_size=buf_bytes, tx_size=buf_bytes)
        except Exception:
            pass


def fnv1a_32(data: bytes) -> int:
    h = 2166136261
    for b in data:
        h = ((h ^ b) * 16777619) & 0xFFFFFFFF
    return h


def compute_fast_baud_div(target_baud: int, sys_clk_hz: int = NEORV32_SYS_CLK_HZ) -> tuple[int, int]:
    """
    Computes NeoRV32 UART0 ctrl.baud divisor for prsc=0 (uart_clk = clk_i / 2).
    Returns (baud_div, actual_neorv32_baud). If target_baud <= 19200, returns (0, 19200).
    """
    if target_baud <= CONSOLE_BAUD:
        return 0, CONSOLE_BAUD
    uart_clk = sys_clk_hz / 2.0
    div = max(1, int(round(uart_clk / float(target_baud))) - 1)
    actual_baud = int(round(uart_clk / float(div + 1)))
    return div, actual_baud


def load_mem_as_le_bytes(mem_path: str) -> bytes:
    """
    Loads a 32-bit hex .mem file (one 8-char hex word per line) into little-endian bytes.
    """
    with open(mem_path, "r") as f:
        lines = [ln.strip() for ln in f if ln.strip() and not ln.strip().startswith("//")]
    words = np.array([int(x, 16) for x in lines], dtype="<u4")
    return words.tobytes()


def load_flex_bitstream_payload(hex_or_bin_path: str) -> bytes:
    """
    Loads SOFT_LOGIC/build/flex/flex.hex (or .bin) and strips the 20-byte FABulous
    header and 4-byte footer so Zephyr's accel_manager can wrap it with header_bin/footer_bin.
    """
    ext = os.path.splitext(hex_or_bin_path)[1].lower()
    if ext == ".hex":
        with open(hex_or_bin_path, "r") as f:
            raw_bytes = bytes(int(ln.strip(), 16) for ln in f if ln.strip() and not ln.strip().startswith("//"))
    else:
        with open(hex_or_bin_path, "rb") as f:
            raw_bytes = f.read()

    if len(raw_bytes) >= 24 and raw_bytes[:4] == b"\x00\xaa\xff\x01" and raw_bytes[-4:] == b"\x00\x10\x00\x00":
        return raw_bytes[20:-4]
    return raw_bytes


def build_neorv32_exe(bin_path: str) -> bytes:
    """
    Reads a raw zephyr.bin (or pre-packaged neorv32_exe.bin) and ensures it has
    the 16-byte NeoRV32 v1.10+ bootloader header:
      [0] 0x214F454E ('!NEO')
      [1] 0x00000000 (base load/entry address)
      [2] size_bytes
      [3] (~sum(payload_words)) & 0xFFFFFFFF
    """
    with open(bin_path, "rb") as f:
        raw = f.read()

    if len(raw) >= 16:
        sig = struct.unpack("<I", raw[:4])[0]
        if sig == NEORV32_BOOT_SIG:
            return raw

    if len(raw) % 4 != 0:
        raw += b"\x00" * (4 - (len(raw) % 4))

    words = np.frombuffer(raw, dtype="<u4")
    word_sum = int(np.sum(words, dtype=np.uint64)) & 0xFFFFFFFF
    checksum = (~word_sum) & 0xFFFFFFFF
    hdr = struct.pack("<IIII", NEORV32_BOOT_SIG, 0x00000000, len(raw), checksum)
    return hdr + raw


def read_until_token(ser: serial.Serial, token: str, timeout_s: float = 15.0, echo: bool = True, wait_eol: bool = False) -> str:
    deadline = time.time() + timeout_s
    buf = ""
    while time.time() < deadline:
        chunk = ser.read(ser.in_waiting or 1)
        if chunk:
            txt = chunk.decode("latin-1", errors="replace")
            if echo:
                sys.stdout.write(txt)
                sys.stdout.flush()
            buf += txt
            idx = buf.find(token)
            if idx != -1:
                if not wait_eol or ("\n" in buf[idx + len(token):]):
                    return buf
    tail = buf[-300:] if len(buf) > 300 else buf
    raise TimeoutError(f"Timed out waiting for {token!r} from SoC UART. Last received ({len(buf)} B): {tail!r}")


def upload_zephyr_via_bootloader(ser: serial.Serial, zephyr_path: str):
    exe_bytes = build_neorv32_exe(zephyr_path)
    print("=" * 78)
    print(f"[BOOTLOADER] Uploading '{zephyr_path}' ({len(exe_bytes):,} bytes) at {CONSOLE_BAUD} baud")
    print("=" * 78)

    if ser.baudrate != CONSOLE_BAUD:
        ser.baudrate = CONSOLE_BAUD
        time.sleep(0.02)

    ser.reset_input_buffer()
    # Probe with SPACE: aborts bootloader countdown (-> CMD:>) or redraws Zephyr dashboard
    ser.write(b" ")
    ser.flush()

    probe = ""
    t_probe = time.time() + 1.2
    while time.time() < t_probe:
        if ser.in_waiting:
            txt = ser.read(ser.in_waiting).decode("latin-1", errors="replace")
            probe += txt
            if "CMD:>" in probe:
                break
            if "[BOOT_READY]" in probe and "\n" in probe[probe.find("[BOOT_READY]"):]:
                break
        time.sleep(0.05)

    if "CMD:>" not in probe and ("CROCOSCALE SOC INTERACTIVE DEMO" in probe or "[BOOT_READY]" in probe):
        # Drain remainder of dashboard if still streaming
        if "[BOOT_READY]" not in probe:
            try:
                read_until_token(ser, "[BOOT_READY]", timeout_s=2.5, echo=False, wait_eol=True)
            except TimeoutError:
                pass
        ser.reset_input_buffer()
        # Try software jump-to-bootloader ('B') first
        ser.write(b"B")
        ser.flush()
        b_resp = ""
        t_b = time.time() + 1.5
        while time.time() < t_b:
            if ser.in_waiting:
                b_resp += ser.read(ser.in_waiting).decode("latin-1", errors="replace")
                if "NEORV32" in b_resp or "Auto-boot" in b_resp or "[BOOTLOADER_JUMP]" in b_resp:
                    break
            time.sleep(0.05)

        if "NEORV32" in b_resp or "Auto-boot" in b_resp or "[BOOTLOADER_JUMP]" in b_resp:
            time.sleep(0.25)
            ser.write(b" ")
            ser.flush()
            read_until_token(ser, "CMD:>", timeout_s=4.0, echo=False)
        else:
            print("[BOOTLOADER] Zephyr OS is running -> please tap SW5 (CPU_RESET) on the board now")
            print("             (Waiting up to 45s; System UltraRAM weights & bitstream stay intact!)")
            ser.reset_input_buffer()
            t_rst = time.time() + 45.0
            rst_buf = ""
            got_bl = False
            while time.time() < t_rst:
                if ser.in_waiting:
                    rst_buf += ser.read(ser.in_waiting).decode("latin-1", errors="replace")
                    if "NEORV32" in rst_buf or "Auto-boot" in rst_buf or "CMD:>" in rst_buf:
                        ser.write(b" ")
                        ser.flush()
                        time.sleep(0.2)
                        while ser.in_waiting:
                            ser.read(ser.in_waiting)
                        got_bl = True
                        break
                time.sleep(0.05)
            if not got_bl:
                raise TimeoutError("Timed out waiting for SW5 (CPU_RESET) bootloader prompt.")

    print("[BOOTLOADER] Sending 'u' (upload executable)...")
    ser.reset_input_buffer()
    ser.write(b"u")
    ser.flush()
    read_until_token(ser, "Awaiting neorv32_exe.bin", timeout_s=5.0)

    t0 = time.time()
    mv = memoryview(exe_bytes)
    total_exe = len(exe_bytes)
    sent_exe = 0
    while sent_exe < total_exe:
        view = mv[sent_exe:min(sent_exe + UART_SLOW_WRITE_SLICE, total_exe)]
        n_written = ser.write(view)
        sent_exe += len(view) if n_written is None else n_written
        pct = sent_exe * 100.0 / total_exe
        sys.stdout.write(f"\r  -> Streaming Zephyr executable: {pct:5.1f}% ({sent_exe:,}/{total_exe:,} B)")
        sys.stdout.flush()
    print()

    ok_timeout_s = max(30.0, (total_exe * 12.0) / CONSOLE_BAUD + 15.0)
    read_until_token(ser, "OK", timeout_s=ok_timeout_s)
    dt = time.time() - t0
    print(f"[BOOTLOADER] Upload verified OK in {dt:.1f}s! Sending 'e' to boot Zephyr...")
    ser.write(b"e")
    ser.flush()

    read_until_token(ser, "[BOOT_READY]", timeout_s=15.0, wait_eol=True)
    time.sleep(0.05)
    print("\n[BOOTLOADER] Zephyr RTOS booted and ready!")


def stream_region_to_soc(
    ser: serial.Serial,
    name: str,
    dst_addr: int,
    payload: bytes,
    fast_baud: int,
    sys_clk_hz: int = NEORV32_SYS_CLK_HZ,
):
    baud_div, actual_fast_baud = compute_fast_baud_div(fast_baud, sys_clk_hz=sys_clk_hz)
    exp_csum = fnv1a_32(payload)

    print("-" * 78)
    print(f"[UPLOAD] {name}: {len(payload):,} bytes -> 0x{dst_addr:08X} "
          f"(baud={actual_fast_baud if baud_div > 0 else CONSOLE_BAUD}, div={baud_div}, exp_csum=0x{exp_csum:08X})")

    if ser.baudrate != CONSOLE_BAUD:
        ser.baudrate = CONSOLE_BAUD
        time.sleep(0.02)
    ser.reset_input_buffer()
    ser.write(b"u")
    ser.flush()

    try:
        read_until_token(ser, "[UART_LOADER] READY_HDR", timeout_s=3.0, echo=False, wait_eol=True)
    except TimeoutError:
        ser.write(b"u")
        ser.flush()
        read_until_token(ser, "[UART_LOADER] READY_HDR", timeout_s=4.0, echo=False, wait_eol=True)

    time.sleep(0.01)
    hdr = struct.pack("<IIII", UART_UPLOAD_MAGIC, dst_addr, len(payload), baud_div)
    ser.write(hdr)
    ser.flush()

    ack_line = read_until_token(ser, "[UART_LOADER] ACK_HDR", timeout_s=5.0, echo=False, wait_eol=True)

    if baud_div > 0:
        time.sleep(0.02)
        ser.baudrate = fast_baud
        time.sleep(0.01)
        ser.reset_input_buffer()

    # Handshake sync byte 'S' -> 'R'
    time.sleep(0.01)
    ser.write(b"S")
    ser.flush()
    ack = ser.read(1)
    if ack != b"R":
        if ser.baudrate != CONSOLE_BAUD:
            ser.baudrate = CONSOLE_BAUD
        raise RuntimeError(f"Failed fast-UART sync handshake for {name} (got {ack!r})")

    t0 = time.time()
    total = len(payload)
    mv = memoryview(payload)
    effective_baud = actual_fast_baud if baud_div > 0 else CONSOLE_BAUD
    write_slice = UART_FAST_WRITE_SLICE if effective_baud >= 115200 else UART_SLOW_WRITE_SLICE

    sent = 0
    while sent < total:
        view = mv[sent:min(sent + write_slice, total)]
        n_written = ser.write(view)
        sent += len(view) if n_written is None else n_written
        elapsed = max(0.001, time.time() - t0)
        kbps = (sent / 1024.0) / elapsed
        pct = sent * 100.0 / total
        sys.stdout.write(f"\r  -> {pct:5.1f}% ({sent:,}/{total:,} B | {kbps:5.1f} KB/s | {elapsed:5.1f}s)  ")
        sys.stdout.flush()

    drain_timeout_s = (min(max(total, 1), UART_DRIVER_BUF_BYTES) * 12.0) / max(CONSOLE_BAUD, effective_baud) + 15.0
    ack_deadline = time.time() + drain_timeout_s
    k_ack = b""
    while time.time() < ack_deadline:
        b_in = ser.read(1)
        if b_in:
            k_ack = b_in
            break

    elapsed = max(0.001, time.time() - t0)
    if k_ack == b"K" and total > 0:
        kbps = (total / 1024.0) / elapsed
        sys.stdout.write(f"\r  -> 100.0% ({total:,}/{total:,} B | {kbps:5.1f} KB/s | {elapsed:5.1f}s)  \n")
        sys.stdout.flush()
    else:
        print()

    if baud_div > 0:
        time.sleep(0.02)
        ser.baudrate = CONSOLE_BAUD
        time.sleep(0.01)

    time.sleep(0.01)
    ser.write(b"E")
    ser.flush()

    if k_ack == b"T":
        raise RuntimeError(f"SoC reported UART RX timeout during {name}")
    if k_ack != b"K":
        raise RuntimeError(f"Transfer completion ACK error for {name} (got {k_ack!r})")

    done_line = read_until_token(ser, "[UART_LOADER] UPLOAD_DONE", timeout_s=5.0, echo=False, wait_eol=True)

    print(f"  -> SoC Response: {done_line.strip()}")
    if f"csum=0x{exp_csum:08X}" not in done_line and f"csum=0x{exp_csum:08x}" not in done_line.lower():
        raise RuntimeError(f"Checksum mismatch for {name}! Expected 0x{exp_csum:08X}, got: {done_line.strip()}")


def main():
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    yolo_dir = os.path.join(repo_root, "TEST", "GoldenReference", "yolo_tiny")
    default_flex = os.path.join(repo_root, "SOFT_LOGIC", "build", "flex", "flex.hex")

    default_zephyr = os.environ.get("ZEPHYR_EXE_BIN", os.path.join(repo_root, "gemini_workspace", "zephyr_exe.bin"))

    parser = argparse.ArgumentParser(description="One-time CrocoScale SoC UART provisioner (Zephyr + Bitstream + Tiny-YOLOv2 Weights)")
    parser.add_argument("--port", required=True, help="Serial port (e.g. COM4 on Windows or /dev/ttyUSB0 on Linux)")
    parser.add_argument("--zephyr", default=default_zephyr, help="Path to zephyr_exe.bin (or zephyr_raw.bin) for bootloader upload")
    parser.add_argument("--skip-zephyr", action="store_true", help="Skip NeoRV32 bootloader upload (assume Zephyr is already running)")
    parser.add_argument("--skip-weights", action="store_true", help="Skip the 15.86 MB weight upload if weights are already in UltraRAM")
    parser.add_argument("--fast-baud", type=int, default=921600,
                        help="Standard high-speed baud rate for bulk data transfers (default: 921600; also supports 460800, 230400, 115200, or 19200)")
    parser.add_argument("--sys-clk-hz", type=int, default=NEORV32_SYS_CLK_HZ,
                        help=f"SoC system clock frequency in Hz for UART divisor calculation (default: {NEORV32_SYS_CLK_HZ})")
    parser.add_argument("--flex-bitstream", default=default_flex, help="Path to flex.hex or flex.bin")
    parser.add_argument("--yolo-dir", default=yolo_dir, help="Directory containing yolo_*_axi.mem files")
    args = parser.parse_args()

    flex_payload = load_flex_bitstream_payload(args.flex_bitstream)
    lut_bytes    = load_mem_as_le_bytes(os.path.join(args.yolo_dir, "yolo_lut_axi.mem"))
    bias_bytes   = load_mem_as_le_bytes(os.path.join(args.yolo_dir, "yolo_bias_axi.mem"))
    quant_bytes  = load_mem_as_le_bytes(os.path.join(args.yolo_dir, "yolo_quant_axi.mem"))
    weight_bytes = b"" if args.skip_weights else load_mem_as_le_bytes(os.path.join(args.yolo_dir, "yolo_weights_axi.mem"))

    with serial.Serial(args.port, CONSOLE_BAUD, timeout=5.0) as ser:
        configure_serial_buffers(ser)
        if not args.skip_zephyr:
            if not args.zephyr:
                raise ValueError("Provide --zephyr <path/to/zephyr.bin> or pass --skip-zephyr if Zephyr is already booted.")
            upload_zephyr_via_bootloader(ser, args.zephyr)

        t_all = time.time()
        stream_region_to_soc(ser, "Flex eFPGA Bitstream", SOC_BITSTREAM_BASE, flex_payload, args.fast_baud, sys_clk_hz=args.sys_clk_hz)
        stream_region_to_soc(ser, "LeakyReLU(0.1) LUT",   SOC_LUT_BASE,       lut_bytes,    args.fast_baud, sys_clk_hz=args.sys_clk_hz)
        stream_region_to_soc(ser, "Tiny-YOLOv2 Biases",   SOC_BIAS_BASE,      bias_bytes,   args.fast_baud, sys_clk_hz=args.sys_clk_hz)
        stream_region_to_soc(ser, "Tiny-YOLOv2 QuantCfg", SOC_QUANT_BASE,     quant_bytes,  args.fast_baud, sys_clk_hz=args.sys_clk_hz)
        if not args.skip_weights:
            stream_region_to_soc(ser, "Tiny-YOLOv2 Weights",  SOC_WEIGHT_BASE,    weight_bytes, args.fast_baud, sys_clk_hz=args.sys_clk_hz)
        else:
            print("-" * 78)
            print("[UPLOAD] Skipping 15.86 MB Tiny-YOLOv2 Weights (--skip-weights; preserved in UltraRAM).")

        print("=" * 78)
        print(f"[SUCCESS] All SoC model weights & bitstream provisioned in {time.time() - t_all:.1f}s!")
        print("          You can now run images anytime with: python3 scripts/2_uart_run_yolo_image.py")
        print("=" * 78)


if __name__ == "__main__":
    main()

