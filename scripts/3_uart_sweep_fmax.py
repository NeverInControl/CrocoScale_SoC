#!/usr/bin/env python3
"""
CrocoScale SoC — Bitstream-Agnostic Runtime Fmax Sweeper & Shmoo Characterizer (3_uart_sweep_fmax.py)

Dynamically characterizes the maximum bit-exact operating frequency (Fmax) of the CrocoScale SoC
and any loaded FABulous eFPGA bitstream on VCU118 over UART without rebuilding Vivado bitstreams
and without risking the host UART link:

  - All UART command/result packets execute strictly at the 9.218750 MHz base clock (19200 baud).
  - Each frequency test runs inside a silent Scoped Turbo Window driven by MMCME4_ADV CLKOUT0
    DRP scaling (f_sys = 921.875 MHz / D0, integer D0 in [10..100] -> 9.22 MHz .. 92.19 MHz).
  - Supports both Flex Vision (--workload yolo) and Transformer 15.7M LLM (--workload gpt)
    as well as standalone DMA test bitstreams (--workload dma_a / dma_b), running standalone
    against an already-provisioned board with only pyserial required.
  - Verifies bit-exact output FNV-1a checksums against the 9.218750 MHz golden baseline, checks
    hardened efpga_connector watchdog/PMP fault latches, pinpoints Fmax via binary search to
    1-step D0 resolution, and runs a multi-iteration burn-in stability gate at peak Fmax.
  - Cooperates with the 125 MHz two-stage hardware failsafe in crocoscale_soc_vcu118.sv so even
    an extreme frequency that stalls the CPU automatically recovers to 9.218750 MHz without
    losing model weights or bitstreams stored in System UltraRAM.

Usage:
  python scripts/3_uart_sweep_fmax.py --port COM4 --workload gpt
  python scripts/3_uart_sweep_fmax.py --port COM4 --workload gpt --bitstream SOFT_LOGIC/build/transformer/transformer.hex
  python scripts/3_uart_sweep_fmax.py --port COM4 --workload yolo --bitstream path/to/flex.hex
"""

from __future__ import annotations

import argparse
import json
import os
import re
import struct
import sys
import time
from dataclasses import dataclass, asdict
from importlib.machinery import SourceFileLoader

try:
    import serial
except ImportError:
    print("ERROR: pyserial is required. Install with: pip install pyserial", file=sys.stderr)
    sys.exit(1)

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT  = os.path.dirname(SCRIPT_DIR)
YOLO_DIR   = os.path.join(REPO_ROOT, "TEST", "GoldenReference", "yolo_tiny")

SOC_FLEX_BITSTREAM_BASE = 0x00020000
SOC_XFMR_BITSTREAM_BASE = 0x00030000
SOC_ACT_BUF_A_BASE      = 0x00080000
GPT_IO_MAILBOX_BASE     = 0x01751000
GPT_MAILBOX_MAGIC       = 0x47505431  # "GPT1"
GPT_MB_FLAG_PMP_EN      = 1 << 0
GPT_MAX_SEQ             = 192

UART_UPLOAD_MAGIC       = 0x43524F43  # "CROC"
UART_DRIVER_BUF_BYTES   = 65536
UART_FAST_WRITE_SLICE   = 32768
UART_SLOW_WRITE_SLICE   = 4096
NEORV32_SYS_CLK_HZ      = 9_218_750
CONSOLE_BAUD            = 19200
NEORV32_BOOT_SIG        = 0x214F454E  # "!NEO"

MMCM_VCO_HZ             = 921_875_000.0
TINY_YOLOV2_GMACS       = 3.485   # ~6.97 GOPS (2 * GMACs) across 416x416 9-layer Pascal VOC Tiny-YOLOv2
TINY_YOLOV2_GOPS        = 6.970
GPT_M1_STEP_GOPS        = 0.03146 # 2 * 15.73 MMACs across 8 Llama layers + 8,192-vocab LM-head (M=1)

# Must exceed crocoscale_soc_vcu118.sv Stage-B hardware failsafe threshold (17.0s on initial image, 32.0s max)
HW_FAILSAFE_SETTLE_S    = 18.5

FMAX_CMD_MAGIC          = 0x46    # 'F'
FMAX_FLAG_SAVE_INPUT    = 1 << 0
FMAX_FLAG_RESTORE_IN    = 1 << 1
FMAX_FLAG_FORCE_LOAD    = 1 << 2
FMAX_FLAG_ENABLE_PMP    = 1 << 3

FMAX_RESULT_RE = re.compile(
    r"\[FMAX_RESULT\]\s+div=(\d+)\s+status=(-?\d+)\s+failed_layer=(-?\d+)\s+"
    r"cycles_hi=0x([0-9a-fA-F]+)\s+cycles_lo=0x([0-9a-fA-F]+)\s+"
    r"csum=0x([0-9a-fA-F]+)\s+fault_mask=0x([0-9a-fA-F]+)"
)

WORKLOAD_MAP = {
    "yolo":        0,
    "dma_a":       1,
    "dma_b":       2,
    "gpt":         3,
    "transformer": 3,
}

FAULT_BITS = [
    (1 << 0, "PMP_RD"),
    (1 << 1, "PMP_WR"),
    (1 << 2, "WDOG_DM_PR"),
    (1 << 3, "WDOG_DM_TO"),
    (1 << 4, "WDOG_CS_PR"),
    (1 << 5, "WDOG_CS_TO"),
    (1 << 6, "WDOG_SOC"),
    (1 << 7, "FAULT_IRQ"),
    (1 << 8, "DMA_BUSY"),
    (1 << 9, "HOST_BUSY"),
]


@dataclass
class SweepPointResult:
    div_d0: int
    target_mhz: float
    period_ns: float
    measured_mhz: float
    cycles: int
    hw_ms: float
    wall_ms: float
    fps: float
    gops: float
    status: int
    failed_layer: int
    csum: int
    fault_mask: int
    fault_str: str
    passed: bool
    verdict: str


def configure_serial_buffers(ser: serial.Serial, buf_bytes: int = UART_DRIVER_BUF_BYTES) -> None:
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
    if target_baud <= CONSOLE_BAUD:
        return 0, CONSOLE_BAUD
    uart_clk = sys_clk_hz / 2.0
    div = max(1, int(round(uart_clk / float(target_baud))) - 1)
    actual_baud = int(round(uart_clk / float(div + 1)))
    return div, actual_baud


def load_bitstream_payload(hex_or_bin_path: str) -> bytes:
    """Loads a FABulous .hex or .bin bitstream and strips the 20B header and 4B footer if present."""
    ext = os.path.splitext(hex_or_bin_path)[1].lower()
    if ext == ".hex":
        with open(hex_or_bin_path, "r", encoding="ascii") as f:
            raw_bytes = bytes(
                int(ln.strip(), 16)
                for ln in f
                if ln.strip() and not ln.strip().startswith("//")
            )
    else:
        with open(hex_or_bin_path, "rb") as f:
            raw_bytes = f.read()

    if len(raw_bytes) >= 24 and raw_bytes[:4] == b"\x00\xaa\xff\x01" and raw_bytes[-4:] == b"\x00\x10\x00\x00":
        return raw_bytes[20:-4]
    return raw_bytes


def build_neorv32_exe(bin_path: str) -> bytes:
    with open(bin_path, "rb") as f:
        raw = f.read()
    if len(raw) >= 16 and struct.unpack("<I", raw[:4])[0] == NEORV32_BOOT_SIG:
        return raw
    if len(raw) % 4 != 0:
        raw += b"\x00" * (4 - (len(raw) % 4))
    word_sum = 0
    for (w,) in struct.iter_unpack("<I", raw):
        word_sum = (word_sum + w) & 0xFFFFFFFF
    checksum = (~word_sum) & 0xFFFFFFFF
    hdr = struct.pack("<IIII", NEORV32_BOOT_SIG, 0x00000000, len(raw), checksum)
    return hdr + raw


def read_until_token(
    ser: serial.Serial,
    token: str,
    timeout_s: float = 15.0,
    echo: bool = True,
    wait_eol: bool = False,
) -> str:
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


def upload_zephyr_via_bootloader(ser: serial.Serial, zephyr_path: str) -> None:
    exe_bytes = build_neorv32_exe(zephyr_path)
    print("=" * 78)
    print(f"[BOOTLOADER] Uploading '{zephyr_path}' ({len(exe_bytes):,} bytes) at {CONSOLE_BAUD} baud")
    print("=" * 78)

    if ser.baudrate != CONSOLE_BAUD:
        ser.baudrate = CONSOLE_BAUD
        time.sleep(0.02)

    ser.reset_input_buffer()
    ser.write(b" ")
    ser.flush()

    probe = ""
    t_probe = time.time() + 1.2
    while time.time() < t_probe:
        if ser.in_waiting:
            probe += ser.read(ser.in_waiting).decode("latin-1", errors="replace")
            if "CMD:>" in probe:
                break
            if "[BOOT_READY]" in probe and "\n" in probe[probe.find("[BOOT_READY]"):]:
                break
        time.sleep(0.05)

    if "CMD:>" not in probe and ("CROCOSCALE SOC INTERACTIVE DEMO" in probe or "[BOOT_READY]" in probe):
        if "[BOOT_READY]" not in probe:
            try:
                read_until_token(ser, "[BOOT_READY]", timeout_s=2.5, echo=False, wait_eol=True)
            except TimeoutError:
                pass
        ser.reset_input_buffer()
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
) -> None:
    baud_div, actual_fast_baud = compute_fast_baud_div(fast_baud, sys_clk_hz=sys_clk_hz)
    exp_csum = fnv1a_32(payload)

    print("-" * 78)
    print(
        f"[UPLOAD] {name}: {len(payload):,} bytes -> 0x{dst_addr:08X} "
        f"(baud={actual_fast_baud if baud_div > 0 else CONSOLE_BAUD}, div={baud_div}, exp_csum=0x{exp_csum:08X})"
    )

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

    read_until_token(ser, "[UART_LOADER] ACK_HDR", timeout_s=5.0, echo=False, wait_eol=True)

    if baud_div > 0:
        time.sleep(0.02)
        ser.baudrate = fast_baud
        time.sleep(0.01)
        ser.reset_input_buffer()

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


def build_gpt_sweep_mailbox(token_id: int = 1, enable_pmp: bool = True) -> bytes:
    """Builds a deterministic 784-byte gpt_mailbox_t payload for GPT_IO_MAILBOX_BASE."""
    tok = max(0, min(8191, int(token_id)))
    p_arr = [tok] + [0] * (GPT_MAX_SEQ - 1)
    h_arr = [0] * GPT_MAX_SEQ
    flags = GPT_MB_FLAG_PMP_EN if enable_pmp else 0
    hdr = struct.pack(
        "<IHHHHHH",
        GPT_MAILBOX_MAGIC,
        0,
        1,
        1,
        0,
        64,
        flags & 0xFFFF,
    )
    body = struct.pack(f"<{GPT_MAX_SEQ}H{GPT_MAX_SEQ}H", *p_arr, *h_arr)
    return hdr + body


def decode_fault_mask(mask: int) -> str:
    if mask == 0:
        return "NONE"
    names = [label for bit, label in FAULT_BITS if (mask & bit) != 0]
    return "|".join(names) if names else f"0x{mask:04X}"


def div_to_mhz(div_d0: int) -> float:
    return (MMCM_VCO_HZ / float(div_d0)) / 1e6


def bitstream_base_for_workload(workload_id: int) -> int:
    return SOC_XFMR_BITSTREAM_BASE if workload_id == 3 else SOC_FLEX_BITSTREAM_BASE


def read_token_precise(
    ser: serial.Serial,
    token: str,
    timeout_s: float,
    wait_eol: bool = True,
) -> str:
    """
    Polls UART with a 50 ms read quantum so silent Scoped Turbo Windows never
    overshoot timeout_s in multi-second blocking chunks.
    """
    orig_timeout = ser.timeout
    ser.timeout = 0.05
    try:
        deadline = time.perf_counter() + timeout_s
        buf = ""
        while time.perf_counter() < deadline:
            n_wait = ser.in_waiting
            chunk = ser.read(n_wait if n_wait > 0 else 1)
            if chunk:
                buf += chunk.decode("latin-1", errors="replace")
                idx = buf.find(token)
                if idx != -1:
                    if not wait_eol or ("\n" in buf[idx + len(token):]):
                        return buf
        tail = buf[-300:] if len(buf) > 300 else buf
        raise TimeoutError(
            f"Timed out after {timeout_s:.1f}s waiting for {token!r}. Last ({len(buf)} B): {tail!r}"
        )
    finally:
        ser.timeout = orig_timeout


def compute_adaptive_step_timeout(
    div_d0: int,
    max_div: int,
    baseline_wall_s: float | None,
    min_step_timeout_s: float,
) -> float:
    """
    Scales the host UART wait window from the measured baseline wall-clock runtime
    so slower dividers (where Zephyr wfi pauses mcycle while NPU runs) never trigger
    premature host timeouts.
    """
    if baseline_wall_s is None or baseline_wall_s <= 0.0:
        return max(25.0, min_step_timeout_s)
    scaled_wall_s = baseline_wall_s * (float(div_d0) / float(max(1, max_div)))
    return max(min_step_timeout_s, HW_FAILSAFE_SETTLE_S + 2.0, scaled_wall_s * 1.40 + 6.0)


def recover_from_cpu_hang(
    ser: serial.Serial,
    elapsed_since_ack_s: float,
    zephyr_path: str,
    bitstream_bytes: bytes | None,
    bitstream_base_addr: int,
    fast_baud: int,
    sys_clk_hz: int,
) -> tuple[str | None, bool]:
    """
    Handles host timeout recovery:
      - If Zephyr actually completed late and emitted [FMAX_RESULT] before any reset,
        returns (late_result_text, False) so the caller can score the run normally.
      - Otherwise waits past the hardware Stage-B failsafe window, probes the UART console
        at 19200 baud, drains the Zephyr dashboard if alive, or re-uploads Zephyr + bitstream
        via the NeoRV32 bootloader while keeping UltraRAM weights intact.
    """
    if ser.baudrate != CONSOLE_BAUD:
        ser.baudrate = CONSOLE_BAUD

    late_buf = ""
    t_grace = time.perf_counter() + 1.5
    while time.perf_counter() < t_grace:
        if ser.in_waiting:
            late_buf += ser.read(ser.in_waiting).decode("latin-1", errors="replace")
            if FMAX_RESULT_RE.search(late_buf) and "\n" in late_buf[late_buf.find("[FMAX_RESULT]"):]:
                return late_buf, False
        time.sleep(0.05)

    print("  [RECOVERY] Waiting for 125 MHz hardware failsafe to restore 9.218750 MHz UART...")
    remaining_failsafe_s = max(1.0, HW_FAILSAFE_SETTLE_S - (elapsed_since_ack_s + 1.5))
    t_wait = time.perf_counter() + remaining_failsafe_s
    while time.perf_counter() < t_wait:
        if ser.in_waiting:
            late_buf += ser.read(ser.in_waiting).decode("latin-1", errors="replace")
            if FMAX_RESULT_RE.search(late_buf) and "\n" in late_buf[late_buf.find("[FMAX_RESULT]"):]:
                return late_buf, False
        time.sleep(0.1)

    ser.reset_input_buffer()
    ser.write(b" ")
    ser.flush()

    probe = late_buf
    t_probe = time.perf_counter() + 3.0
    while time.perf_counter() < t_probe:
        if ser.in_waiting:
            probe += ser.read(ser.in_waiting).decode("latin-1", errors="replace")
            if "[BOOT_READY]" in probe and "\n" in probe[probe.find("[BOOT_READY]"):]:
                break
            if "CMD:>" in probe:
                break
        time.sleep(0.05)

    if "[BOOT_READY]" in probe or "CROCOSCALE SOC INTERACTIVE DEMO" in probe:
        if "[BOOT_READY]" not in probe:
            try:
                read_token_precise(ser, "[BOOT_READY]", timeout_s=3.0, wait_eol=True)
            except TimeoutError:
                pass
        ser.reset_input_buffer()
        print("  [RECOVERY] Stage-A failsafe reverted clock; Zephyr OS is alive at 19200 baud!")
        return None, False

    if not zephyr_path or not os.path.exists(zephyr_path):
        raise RuntimeError(
            "Stage-B hardware failsafe reset CPU to bootloader, and --zephyr binary was not found "
            f"at '{zephyr_path}'. Re-boot Zephyr or pass --zephyr <path>."
        )
    print("  [RECOVERY] Stage-B failsafe reset CPU to bootloader; re-uploading Zephyr (UltraRAM weights intact)...")
    upload_zephyr_via_bootloader(ser, zephyr_path)
    if bitstream_bytes is not None:
        stream_region_to_soc(
            ser, "eFPGA Bitstream (Recovery)", bitstream_base_addr,
            bitstream_bytes, fast_baud, sys_clk_hz=sys_clk_hz
        )
    return None, True


def parse_fmax_result(
    res_buf: str,
    div_d0: int,
    workload_id: int,
    wall_s: float,
    golden_csum: int | None,
) -> SweepPointResult:
    target_mhz = div_to_mhz(div_d0)
    period_ns = 1000.0 / target_mhz

    m = FMAX_RESULT_RE.search(res_buf)
    if not m:
        raise RuntimeError(f"Malformed [FMAX_RESULT] line from SoC: {res_buf!r}")

    status       = int(m.group(2))
    failed_layer = int(m.group(3))
    cycles       = (int(m.group(4), 16) << 32) | int(m.group(5), 16)
    csum         = int(m.group(6), 16)
    fault_mask   = int(m.group(7), 16)
    fault_str    = decode_fault_mask(fault_mask)

    hw_s = cycles / (MMCM_VCO_HZ / float(div_d0)) if cycles > 0 else 0.0
    hw_ms = hw_s * 1000.0
    eff_s = hw_s if (hw_s >= 0.75 * wall_s and hw_s > 0.0) else max(hw_s, wall_s)
    measured_mhz = (cycles / max(1e-6, wall_s - 0.14)) / 1e6 if wall_s > 0.20 else ((cycles / wall_s) / 1e6 if wall_s > 0.0 else 0.0)
    fps = (1.0 / eff_s) if (status == 0 and eff_s > 0.0) else 0.0
    if workload_id == 0 and status == 0 and eff_s > 0.0:
        gops = TINY_YOLOV2_GOPS / eff_s
    elif workload_id == 3 and status == 0 and eff_s > 0.0:
        gops = GPT_M1_STEP_GOPS / eff_s
    else:
        gops = 0.0

    csum_ok = True if golden_csum is None else (csum == golden_csum)
    passed = (status == 0) and (fault_mask == 0) and csum_ok

    if passed:
        verdict = "PASS (BIT-EXACT)"
    elif status == -116:
        lyr = f"L{failed_layer + 1}" if failed_layer >= 0 else "SLOT"
        verdict = f"FAIL (TIMEOUT @{lyr})"
    elif status == -5 and cycles < 250_000 and fault_mask != 0:
        verdict = f"FAIL (SLOT_WEDGED: {fault_str})"
    elif fault_mask != 0 or status == -14:
        lyr = f"L{failed_layer + 1}" if failed_layer >= 0 else "SLOT"
        verdict = f"FAIL (HW_FAULT @{lyr}: {fault_str})"
    elif status != 0:
        verdict = f"FAIL (ERR={status})"
    else:
        verdict = "FAIL (CSUM_MISMATCH)"

    return SweepPointResult(
        div_d0=div_d0,
        target_mhz=target_mhz,
        period_ns=period_ns,
        measured_mhz=measured_mhz,
        cycles=cycles,
        hw_ms=hw_ms,
        wall_ms=wall_s * 1000.0,
        fps=fps,
        gops=gops,
        status=status,
        failed_layer=failed_layer,
        csum=csum,
        fault_mask=fault_mask,
        fault_str=fault_str,
        passed=passed,
        verdict=verdict,
    )


def execute_sweep_step(
    ser: serial.Serial,
    div_d0: int,
    workload_id: int,
    flags: int,
    tile_timeout_ms: int,
    golden_csum: int | None,
    step_timeout_s: float,
    zephyr_path: str,
    bitstream_bytes: bytes | None,
    bitstream_base_addr: int,
    fast_baud: int,
    sys_clk_hz: int,
) -> tuple[SweepPointResult, bool]:
    """
    Executes a single frequency step at integer MMCM divider div_d0.
    Returns (SweepPointResult, cpu_reset_occurred).
    """
    target_mhz = div_to_mhz(div_d0)
    period_ns = 1000.0 / target_mhz

    if ser.baudrate != CONSOLE_BAUD:
        ser.baudrate = CONSOLE_BAUD
        time.sleep(0.02)
    ser.reset_input_buffer()

    ser.write(b"f")
    ser.flush()
    try:
        read_token_precise(ser, "[FMAX_STEP] READY_CMD", timeout_s=4.0, wait_eol=True)
    except TimeoutError:
        ser.reset_input_buffer()
        ser.write(b"f")
        ser.flush()
        read_token_precise(ser, "[FMAX_STEP] READY_CMD", timeout_s=5.0, wait_eol=True)

    pkt = struct.pack(
        "<BBBBHH",
        FMAX_CMD_MAGIC,
        div_d0 & 0xFF,
        flags & 0xFF,
        workload_id & 0xFF,
        tile_timeout_ms & 0xFFFF,
        0,
    )
    ser.write(pkt)
    ser.flush()

    read_token_precise(ser, "[FMAX_STEP] ACK", timeout_s=10.0, wait_eol=True)

    t_wall0 = time.perf_counter()
    try:
        res_buf = read_token_precise(
            ser, "[FMAX_RESULT]", timeout_s=step_timeout_s, wait_eol=True
        )
        wall_s = max(1e-6, time.perf_counter() - t_wall0)
    except TimeoutError:
        elapsed_s = time.perf_counter() - t_wall0
        late_buf, did_reset = recover_from_cpu_hang(
            ser, elapsed_s, zephyr_path, bitstream_bytes, bitstream_base_addr, fast_baud, sys_clk_hz
        )
        wall_s = max(1e-6, time.perf_counter() - t_wall0)
        if late_buf is not None:
            return parse_fmax_result(late_buf, div_d0, workload_id, wall_s, golden_csum), False
        return (
            SweepPointResult(
                div_d0=div_d0,
                target_mhz=target_mhz,
                period_ns=period_ns,
                measured_mhz=0.0,
                cycles=0,
                hw_ms=0.0,
                wall_ms=wall_s * 1000.0,
                fps=0.0,
                gops=0.0,
                status=-999,
                failed_layer=-1,
                csum=0,
                fault_mask=0xFFFF,
                fault_str="CPU_HANG_RECOVERED",
                passed=False,
                verdict="FAIL (CPU_HANG)",
            ),
            did_reset,
        )

    return parse_fmax_result(res_buf, div_d0, workload_id, wall_s, golden_csum), False


def print_step_line(tag: str, r: SweepPointResult, workload_id: int = 0) -> None:
    rate_lbl = "tok/s" if workload_id == 3 else "FPS"
    gops_col = f"{r.gops:6.2f} GOPS |" if r.gops > 0 else "    --      |"
    print(
        f"  [{tag:8s}] D0={r.div_d0:3d} | {r.target_mhz:6.2f} MHz ({r.period_ns:5.2f} ns) | "
        f"hw={r.hw_ms:7.1f} ms (wall={r.wall_ms:7.1f} ms) | {r.fps:5.2f} {rate_lbl} | {gops_col} "
        f"csum=0x{r.csum:08X} | {r.verdict}"
    )


def main():
    default_zephyr = os.environ.get(
        "ZEPHYR_EXE_BIN", os.path.join(REPO_ROOT, "gemini_workspace", "zephyr_exe.bin")
    )
    default_json = os.path.join(REPO_ROOT, "gemini_workspace", "fmax_sweep_report.json")

    parser = argparse.ArgumentParser(
        description="Bitstream-Agnostic Runtime Fmax Sweeper & Shmoo Characterizer for CrocoScale SoC"
    )
    parser.add_argument("--port", required=True, help="Serial port (e.g. COM4 or /dev/ttyUSB0)")
    parser.add_argument("--workload", choices=list(WORKLOAD_MAP.keys()), default="yolo",
                        help="Registered accelerator workload to sweep (yolo, gpt/transformer, dma_a, dma_b)")
    parser.add_argument("--bitstream", default=None,
                        help="Optional bitstream (.hex or .bin) to upload (0x00030000 for gpt, 0x00020000 otherwise)")
    parser.add_argument("--upload-zephyr", action="store_true",
                        help="Upload zephyr_exe.bin via the NeoRV32 bootloader before starting the sweep")
    parser.add_argument("--zephyr", default=default_zephyr,
                        help="Path to zephyr_exe.bin used for --upload-zephyr and Stage-B failsafe recovery")
    parser.add_argument("--input", default=None,
                        help="Input image for yolo workload (defaults to input_image.* in yolo_tiny/)")
    parser.add_argument("--skip-image-upload", action="store_true",
                        help="Do not upload a fresh L1 input image before capturing the yolo baseline")
    parser.add_argument("--gpt-token", type=int, default=1,
                        help="Deterministic BPE token ID seeded into GPT_IO_MAILBOX_BASE for gpt sweeps (default: 1)")
    parser.add_argument("--skip-mailbox-init", action="store_true",
                        help="Keep existing GPT_IO_MAILBOX_BASE contents in UltraRAM instead of seeding --gpt-token")
    parser.add_argument("--min-div", type=int, default=10,
                        help="Minimum MMCM integer divider D0 to test (default: 10 -> 92.19 MHz)")
    parser.add_argument("--max-div", type=int, default=100,
                        help="Baseline safe MMCM integer divider D0 (default: 100 -> 9.22 MHz)")
    parser.add_argument("--burn-in", type=int, default=5,
                        help="Number of consecutive bit-exact verification runs at peak Fmax (default: 5)")
    parser.add_argument("--tile-timeout-ms", type=int, default=500,
                        help="Per-tile IRQ timeout in Zephyr ticks/ms (default: 500)")
    parser.add_argument("--step-timeout", type=float, default=22.0,
                        help="Minimum host UART timeout in seconds per step before failsafe recovery (default: 22.0)")
    parser.add_argument("--no-pmp", action="store_true",
                        help="Disable hardware PMP write-shielding during boosted runs")
    parser.add_argument("--full-shmoo", action="store_true",
                        help="Continue coarse sweep past the first failure down to --min-div")
    parser.add_argument("--fast-baud", type=int, default=921600,
                        help="High-speed UART baud rate for optional bitstream/input upload (default: 921600)")
    parser.add_argument("--sys-clk-hz", type=int, default=NEORV32_SYS_CLK_HZ,
                        help=f"Base clock in Hz for UART transfers (default: {NEORV32_SYS_CLK_HZ})")
    parser.add_argument("--json-out", default=default_json,
                        help="Output JSON report path (default: gemini_workspace/fmax_sweep_report.json)")
    args = parser.parse_args()

    workload_id = WORKLOAD_MAP[args.workload]
    bitstream_base_addr = bitstream_base_for_workload(workload_id)
    min_div = max(10, min(100, args.min_div))
    max_div = max(min_div, min(100, args.max_div))
    pmp_flag = 0 if args.no_pmp else FMAX_FLAG_ENABLE_PMP

    bitstream_bytes: bytes | None = None
    if args.bitstream:
        if not os.path.exists(args.bitstream):
            raise FileNotFoundError(f"Bitstream file not found: {args.bitstream}")
        bitstream_bytes = load_bitstream_payload(args.bitstream)

    print("=" * 114)
    print("  CROCOSCALE SOC — LIVE RUNTIME MMCM DRP FMAX SWEEPER & SHMOO CHARACTERIZER (VCU118)")
    print("=" * 114)
    print(f"  Serial Port    : {args.port} (Control @ {CONSOLE_BAUD} baud / 9.218750 MHz, Zero UART TX while boosted)")
    print(f"  Sweep Range    : D0 = {max_div} ({div_to_mhz(max_div):.2f} MHz) -> D0 = {min_div} ({div_to_mhz(min_div):.2f} MHz)")
    print(f"  Workload       : {args.workload} (id={workload_id}, PMP Write-Shield: {'DISABLED' if args.no_pmp else 'ENABLED'}, Burn-In: {args.burn_in}x)")
    print("=" * 114)

    t_sweep_start = time.time()
    tested: dict[int, SweepPointResult] = {}

    with serial.Serial(args.port, CONSOLE_BAUD, timeout=5.0) as ser:
        configure_serial_buffers(ser)

        if args.upload_zephyr:
            upload_zephyr_via_bootloader(ser, args.zephyr)

        if bitstream_bytes is not None:
            bs_label = "Transformer eFPGA Bitstream" if workload_id == 3 else "User eFPGA Bitstream"
            stream_region_to_soc(
                ser, bs_label, bitstream_base_addr,
                bitstream_bytes, args.fast_baud, sys_clk_hz=args.sys_clk_hz
            )

        if workload_id == 0 and not args.skip_image_upload:
            run_script_path = os.path.join(SCRIPT_DIR, "2_uart_run_yolo_image.py")
            if os.path.exists(run_script_path):
                sys.path.insert(0, REPO_ROOT)
                sys.path.insert(0, SCRIPT_DIR)
                sys.path.insert(0, YOLO_DIR)
                run_mod = SourceFileLoader("run_mod", run_script_path).load_module()
                in_path = args.input if args.input else run_mod.prep_mod.find_default_input(YOLO_DIR)
                _, l1_in_bytes = run_mod.prepare_and_pack_image(in_path, letterbox=False)
                stream_region_to_soc(
                    ser, f"Baseline Input Image ({os.path.basename(in_path)})",
                    SOC_ACT_BUF_A_BASE, l1_in_bytes, args.fast_baud, sys_clk_hz=args.sys_clk_hz
                )
            else:
                print("  [INFO] 2_uart_run_yolo_image.py not present; using input image already in UltraRAM (0x00080000).")

        if workload_id == 3 and not args.skip_mailbox_init:
            mb_payload = build_gpt_sweep_mailbox(token_id=args.gpt_token, enable_pmp=not args.no_pmp)
            stream_region_to_soc(
                ser, f"GPT Sweep Mailbox (tok={args.gpt_token})",
                GPT_IO_MAILBOX_BASE, mb_payload, args.fast_baud, sys_clk_hz=args.sys_clk_hz
            )

        print("-" * 114)
        print("  Phase A: Golden Baseline Capture at Safe UART Clock")
        print("-" * 114)
        base_flags = FMAX_FLAG_SAVE_INPUT | FMAX_FLAG_FORCE_LOAD | pmp_flag
        base_res, _ = execute_sweep_step(
            ser=ser,
            div_d0=max_div,
            workload_id=workload_id,
            flags=base_flags,
            tile_timeout_ms=max(2000, args.tile_timeout_ms),
            golden_csum=None,
            step_timeout_s=max(25.0, args.step_timeout),
            zephyr_path=args.zephyr,
            bitstream_bytes=bitstream_bytes,
            bitstream_base_addr=bitstream_base_addr,
            fast_baud=args.fast_baud,
            sys_clk_hz=args.sys_clk_hz,
        )
        print_step_line("BASELINE", base_res, workload_id)
        if not base_res.passed:
            prov_hint = "1_uart_provision_gpt.py" if workload_id == 3 else "1_uart_provision_soc.py"
            raise RuntimeError(
                f"Baseline run failed at safe divider D0={max_div} ({base_res.target_mhz:.2f} MHz): {base_res.verdict}. "
                f"Ensure model weights & bitstream are provisioned in UltraRAM (e.g. via {prov_hint})."
            )

        golden_csum = base_res.csum
        baseline_wall_s = base_res.wall_ms / 1000.0
        tested[max_div] = base_res
        step_flags = FMAX_FLAG_RESTORE_IN | pmp_flag

        print("-" * 114)
        print(f"  Phase B: Coarse Frequency Ramp (Golden Checksum = 0x{golden_csum:08X})")
        print("-" * 114)
        coarse_candidates = [96, 92, 88, 80, 64, 50, 40, 32, 26, 22, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10]
        coarse_divs = [d for d in coarse_candidates if min_div <= d < max_div]
        if min_div not in coarse_divs and min_div < max_div:
            coarse_divs.append(min_div)

        best_pass_div = max_div
        first_fail_div: int | None = None
        force_next_reload = False
        burn_in_passed = 0

        try:
            for d in coarse_divs:
                step_to = compute_adaptive_step_timeout(d, max_div, baseline_wall_s, args.step_timeout)
                res, cpu_reset = execute_sweep_step(
                    ser=ser,
                    div_d0=d,
                    workload_id=workload_id,
                    flags=step_flags | (FMAX_FLAG_FORCE_LOAD if force_next_reload else 0),
                    tile_timeout_ms=args.tile_timeout_ms,
                    golden_csum=golden_csum,
                    step_timeout_s=step_to,
                    zephyr_path=args.zephyr,
                    bitstream_bytes=bitstream_bytes,
                    bitstream_base_addr=bitstream_base_addr,
                    fast_baud=args.fast_baud,
                    sys_clk_hz=args.sys_clk_hz,
                )
                force_next_reload = cpu_reset or (not res.passed) or (res.fault_mask != 0)
                tested[d] = res
                print_step_line("COARSE", res, workload_id)
                if res.passed:
                    if first_fail_div is None and d < best_pass_div:
                        best_pass_div = d
                else:
                    if first_fail_div is None:
                        first_fail_div = d
                    if not args.full_shmoo:
                        break

            if first_fail_div is not None and (best_pass_div - first_fail_div) > 1:
                print("-" * 114)
                print(f"  Phase C: Exact 1-Step Divider Binary Search in D0 = ({first_fail_div} .. {best_pass_div})")
                print("-" * 114)
                lo_fail = first_fail_div
                hi_pass = best_pass_div
                while (hi_pass - lo_fail) > 1:
                    mid = (hi_pass + lo_fail) // 2
                    if mid in tested:
                        res = tested[mid]
                        cpu_reset = False
                    else:
                        step_to = compute_adaptive_step_timeout(mid, max_div, baseline_wall_s, args.step_timeout)
                        res, cpu_reset = execute_sweep_step(
                            ser=ser,
                            div_d0=mid,
                            workload_id=workload_id,
                            flags=step_flags | (FMAX_FLAG_FORCE_LOAD if force_next_reload else 0),
                            tile_timeout_ms=args.tile_timeout_ms,
                            golden_csum=golden_csum,
                            step_timeout_s=step_to,
                            zephyr_path=args.zephyr,
                            bitstream_bytes=bitstream_bytes,
                            bitstream_base_addr=bitstream_base_addr,
                            fast_baud=args.fast_baud,
                            sys_clk_hz=args.sys_clk_hz,
                        )
                        tested[mid] = res
                        print_step_line("BINSRCH", res, workload_id)
                    force_next_reload = cpu_reset or (not res.passed) or (res.fault_mask != 0)
                    if res.passed:
                        hi_pass = mid
                    else:
                        lo_fail = mid
                best_pass_div = hi_pass
                first_fail_div = lo_fail

            if args.burn_in > 0:
                print("-" * 114)
                print(f"  Phase D: Multi-Iteration Stability Burn-In ({args.burn_in}x Consecutive Runs)")
                print("-" * 114)
                while best_pass_div <= max_div:
                    all_ok = True
                    stop_burn_in = False
                    burn_in_passed = 0
                    step_to = compute_adaptive_step_timeout(best_pass_div, max_div, baseline_wall_s, args.step_timeout)
                    for it in range(1, args.burn_in + 1):
                        res, cpu_reset = execute_sweep_step(
                            ser=ser,
                            div_d0=best_pass_div,
                            workload_id=workload_id,
                            flags=step_flags | (FMAX_FLAG_FORCE_LOAD if force_next_reload else 0),
                            tile_timeout_ms=args.tile_timeout_ms,
                            golden_csum=golden_csum,
                            step_timeout_s=step_to,
                            zephyr_path=args.zephyr,
                            bitstream_bytes=bitstream_bytes,
                            bitstream_base_addr=bitstream_base_addr,
                            fast_baud=args.fast_baud,
                            sys_clk_hz=args.sys_clk_hz,
                        )
                        force_next_reload = cpu_reset or (not res.passed) or (res.fault_mask != 0)
                        print_step_line(f"BURN {it}/{args.burn_in}", res, workload_id)
                        if not res.passed:
                            tested[best_pass_div] = res
                            first_fail_div = best_pass_div
                            all_ok = False
                            if best_pass_div >= max_div:
                                stop_burn_in = True
                                print(
                                    f"  [WARN] Burn-in failed at baseline safe divider D0={max_div} "
                                    f"({div_to_mhz(max_div):.2f} MHz); stopping step-back."
                                )
                            else:
                                best_pass_div += 1
                                print(
                                    f"  -> Instability detected during burn-in; stepping back to "
                                    f"D0={best_pass_div} ({div_to_mhz(best_pass_div):.2f} MHz)..."
                                )
                            break
                        tested[best_pass_div] = res
                        burn_in_passed += 1
                    if all_ok or stop_burn_in:
                        break
        except KeyboardInterrupt:
            print("\n  [INTERRUPTED] Ctrl+C received; summarizing all completed frequency steps...")

    total_sweep_s = time.time() - t_sweep_start
    passing_divs = [d for d, r in tested.items() if r.passed]
    if best_pass_div not in tested or not tested[best_pass_div].passed:
        best_pass_div = min(passing_divs) if passing_divs else max_div
    peak_res = tested.get(best_pass_div, base_res)
    sorted_points = [tested[k] for k in sorted(tested.keys(), reverse=True)]
    guardband_div = min(max_div, max(best_pass_div + 1, int(round(best_pass_div * 1.10))))
    guardband_mhz = div_to_mhz(guardband_div)
    meets_50m_asic_goal = peak_res.target_mhz >= 50.0 and peak_res.passed
    rate_hdr = "Tok/s" if workload_id == 3 else "FPS"

    print("\n" + "=" * 114)
    print("  SHMOO CHARACTERIZATION SUMMARY (SORTED LOW -> HIGH FREQUENCY)")
    print("=" * 114)
    print(
        f"  {'D0':>3s} | {'Target MHz':>10s} | {'Period':>8s} | {'HW Time':>10s} | "
        f"{'Wall Time':>10s} | {rate_hdr:>6s} | {'Throughput':>11s} | {'Verdict'}"
    )
    print("-" * 114)
    for p in sorted_points:
        tp_str = f"{p.gops:6.2f} GOPS" if p.gops > 0 else "     --    "
        print(
            f"  {p.div_d0:3d} | {p.target_mhz:7.3f} MHz | {p.period_ns:5.2f} ns | "
            f"{p.hw_ms:7.1f} ms | {p.wall_ms:7.1f} ms | {p.fps:6.2f} | {tp_str} | {p.verdict}"
        )
    print("=" * 114)
    if peak_res.passed:
        print(
            f"  Peak Bit-Exact Fmax        : {peak_res.target_mhz:.3f} MHz "
            f"(D0 = {peak_res.div_d0}, Period = {peak_res.period_ns:.2f} ns, {burn_in_passed}/{args.burn_in} burn-in)"
        )
    else:
        print(
            f"  Peak Bit-Exact Fmax        : UNSTABLE AT BASELINE D0 = {max_div} ({base_res.target_mhz:.3f} MHz)"
        )
    if first_fail_div is not None and first_fail_div in tested:
        ff = tested[first_fail_div]
        print(f"  First Failing Step         : {ff.target_mhz:.3f} MHz (D0 = {ff.div_d0}, Period = {ff.period_ns:.2f} ns) -> {ff.verdict}")
    else:
        print(f"  First Failing Step         : NONE up to ceiling {div_to_mhz(min_div):.3f} MHz (D0 = {min_div})!")
    if workload_id == 3:
        print(f"  Recommended 10% Guardband  : {guardband_mhz:.3f} MHz (D0 = {guardband_div}) -> --infer-mhz {guardband_mhz:.1f}")
    else:
        print(f"  Recommended 10% Guardband  : {guardband_mhz:.3f} MHz (D0 = {guardband_div}) -> --infer-div {guardband_div}")
    print(f"  50 MHz ASIC Emulation Goal : {'MET (>= 50.0 MHz)' if meets_50m_asic_goal else 'NOT YET MET (< 50.0 MHz)'}")
    print(f"  Total Characterization Time: {total_sweep_s:.1f} s")
    print("=" * 114)

    os.makedirs(os.path.dirname(os.path.abspath(args.json_out)), exist_ok=True)
    report = {
        "workload": args.workload,
        "workload_id": workload_id,
        "bitstream_path": args.bitstream if args.bitstream else f"<ultraram:0x{bitstream_base_addr:08X}>",
        "bitstream_base_addr": f"0x{bitstream_base_addr:08X}",
        "vco_hz": MMCM_VCO_HZ,
        "golden_csum": f"0x{golden_csum:08X}",
        "peak_pass_div": peak_res.div_d0,
        "peak_fmax_mhz": round(peak_res.target_mhz, 4),
        "peak_period_ns": round(peak_res.period_ns, 3),
        "burn_in_passed": burn_in_passed,
        "burn_in_requested": args.burn_in,
        "first_fail_div": first_fail_div,
        "guardband_div_10pct": guardband_div,
        "guardband_mhz_10pct": round(guardband_mhz, 4),
        "meets_50mhz_goal": meets_50m_asic_goal,
        "total_sweep_seconds": round(total_sweep_s, 2),
        "points": [asdict(p) for p in sorted_points],
    }
    with open(args.json_out, "w", encoding="utf-8") as jf:
        json.dump(report, jf, indent=2)
    print(f"[OK] Saved JSON Shmoo report to: {args.json_out}")


if __name__ == "__main__":
    main()
