#!/usr/bin/env python3
"""
CrocoScale SoC — Golden Reference .mem Vector Generator (scripts/generate_golden_mem.py)

Runs the deterministic Python reference pipelines under TEST/GoldenReference/ to
regenerate all simulation and hardware testbench .mem datasets on demand so large
generated memory files do not need to be stored in Git.

Suites:
  general_math   PyTorch     gen_npu_general_math.py           (14 .mem files)
  maxpool        PyTorch     gen_npu_maxpool.py                ( 4 .mem files)
  functional     PyTorch     gen_npu_functional.py             (19 .mem files)
  stress         PyTorch     gen_npu_stress.py                 (22 .mem files)
  transformer    PyTorch     gen_npu_transformer.py            (36 .mem files)
  im2col         TensorFlow  gen_npu_im2col.py                 ( 5 .mem files)
  benchmark      TensorFlow  gen_npu_benchmark.py              ( 6 .mem files)
  whole_net      TensorFlow  gen_npu_whole_net.py              (22 .mem files)
  yolo_tiny      NumPy       yolo_tiny/{1,2}_*.py              (15 .mem files)
  gpt_chat       PyTorch     gpt_chat/{1,2}_*.py               (14 .mem files; auto-fetches HF model)

Group aliases for --suite:
  all     All suites above (default)
  core    Synthetic NPU/SoftLogic suites (excludes yolo_tiny and gpt_chat)
  torch   PyTorch-backed suites (general_math, maxpool, functional, stress, transformer, gpt_chat)
  tf      TensorFlow-backed suites (im2col, benchmark, whole_net)

Usage:
  python3 scripts/generate_golden_mem.py --list
  python3 scripts/generate_golden_mem.py --suite core
  python3 scripts/generate_golden_mem.py --skip gpt_chat
  python3 scripts/generate_golden_mem.py
"""

from __future__ import annotations

import argparse
import dataclasses
import subprocess
import sys
import time
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent
GOLDEN_DIR = REPO_ROOT / "TEST" / "GoldenReference"


@dataclasses.dataclass(frozen=True)
class GeneratorSuite:
    name: str
    backend: str
    required_modules: tuple[str, ...]
    scripts: tuple[str, ...]
    mem_count: int
    description: str


SUITES: tuple[GeneratorSuite, ...] = (
    GeneratorSuite(
        name="general_math",
        backend="PyTorch",
        required_modules=("numpy", "torch"),
        scripts=("gen_npu_general_math.py",),
        mem_count=14,
        description="GEMM, 1x1/3x3 conv, halo, and SiLU LUT reference vectors",
    ),
    GeneratorSuite(
        name="maxpool",
        backend="PyTorch",
        required_modules=("numpy", "torch"),
        scripts=("gen_npu_maxpool.py",),
        mem_count=4,
        description="Linear and SiLU 2x2 MaxPool reference vectors",
    ),
    GeneratorSuite(
        name="functional",
        backend="PyTorch",
        required_modules=("numpy", "torch"),
        scripts=("gen_npu_functional.py",),
        mem_count=19,
        description="Flex/Minimal 1x1 and 3x3 functional + Mish LUT vectors",
    ),
    GeneratorSuite(
        name="stress",
        backend="PyTorch",
        required_modules=("numpy", "torch"),
        scripts=("gen_npu_stress.py",),
        mem_count=22,
        description="5-layer Flex crossbar stress network vectors",
    ),
    GeneratorSuite(
        name="transformer",
        backend="PyTorch",
        required_modules=("numpy", "torch"),
        scripts=("gen_npu_transformer.py",),
        mem_count=36,
        description="Sub-paged Transformer GEMM/Attention/FFN + GELU/exp LUT vectors",
    ),
    GeneratorSuite(
        name="im2col",
        backend="TensorFlow",
        required_modules=("numpy", "tensorflow"),
        scripts=("gen_npu_im2col.py",),
        mem_count=5,
        description="TFLite INT8 3x3 im2col single-layer reference vectors",
    ),
    GeneratorSuite(
        name="benchmark",
        backend="TensorFlow",
        required_modules=("numpy", "tensorflow"),
        scripts=("gen_npu_benchmark.py",),
        mem_count=6,
        description="48x48x128->32 Conv2D + MaxPool benchmark vectors (superset of im2col benchmark)",
    ),
    GeneratorSuite(
        name="whole_net",
        backend="TensorFlow",
        required_modules=("numpy", "tensorflow"),
        scripts=("gen_npu_whole_net.py",),
        mem_count=22,
        description="5-layer TFLite INT8 whole-network reference vectors",
    ),
    GeneratorSuite(
        name="yolo_tiny",
        backend="NumPy",
        required_modules=("numpy",),
        scripts=("yolo_tiny/1_prepare_image.py", "yolo_tiny/2_generate_yolo_mem.py"),
        mem_count=15,
        description="Tiny-YOLOv2 416x416 image prep and 9-layer AXI4 vectors (auto-downloads ONNX weights)",
    ),
    GeneratorSuite(
        name="gpt_chat",
        backend="PyTorch",
        required_modules=("numpy", "torch"),
        scripts=("gpt_chat/1_prepare_prompt.py", "gpt_chat/2_generate_chat_mem.py"),
        mem_count=14,
        description="Veyra2-Mango-15M SmoothQuant W8A8 AXI4 vectors (auto-downloads HF weights)",
    ),
)

SUITE_MAP: dict[str, GeneratorSuite] = {s.name: s for s in SUITES}

GROUP_ALIASES: dict[str, tuple[str, ...]] = {
    "all": tuple(s.name for s in SUITES),
    "core": (
        "general_math",
        "maxpool",
        "functional",
        "stress",
        "transformer",
        "im2col",
        "benchmark",
        "whole_net",
    ),
    "torch": (
        "general_math",
        "maxpool",
        "functional",
        "stress",
        "transformer",
        "gpt_chat",
    ),
    "tf": ("im2col", "benchmark", "whole_net"),
}


def resolve_suites(requested: list[str], skipped: list[str]) -> list[GeneratorSuite]:
    ordered_names: list[str] = []
    seen: set[str] = set()

    for token in requested:
        targets = GROUP_ALIASES.get(token, (token,))
        for name in targets:
            if name not in SUITE_MAP:
                valid = ", ".join(list(GROUP_ALIASES.keys()) + list(SUITE_MAP.keys()))
                raise SystemExit(f"Unknown suite or group '{name}'. Valid choices: {valid}")
            if name not in seen:
                ordered_names.append(name)
                seen.add(name)

    skip_set: set[str] = set()
    for token in skipped:
        for name in GROUP_ALIASES.get(token, (token,)):
            if name not in SUITE_MAP:
                valid = ", ".join(list(GROUP_ALIASES.keys()) + list(SUITE_MAP.keys()))
                raise SystemExit(f"Unknown suite or group in --skip '{name}'. Valid choices: {valid}")
            skip_set.add(name)

    return [SUITE_MAP[n] for n in ordered_names if n not in skip_set]


def check_dependencies(python_exe: str, suites: list[GeneratorSuite]) -> list[str]:
    needed = sorted({mod for s in suites for mod in s.required_modules})
    if not needed:
        return []

    probe = (
        "import importlib.util, sys; "
        "missing = [m for m in sys.argv[1:] if importlib.util.find_spec(m) is None]; "
        "print('\\n'.join(missing))"
    )
    proc = subprocess.run(
        [python_exe, "-c", probe, *needed],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise SystemExit(
            f"Failed to probe Python interpreter '{python_exe}': {proc.stderr.strip()}"
        )
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def print_suite_table() -> None:
    total_mem = sum(s.mem_count for s in SUITES)
    print(f"{'Suite':<14} {'Backend':<11} {'Files':>5}  {'Scripts'}")
    print("-" * 86)
    for s in SUITES:
        scripts_str = " -> ".join(s.scripts)
        print(f"{s.name:<14} {s.backend:<11} {s.mem_count:>5}  {scripts_str}")
    print("-" * 86)
    print(f"Total reproducible golden .mem files: {total_mem}")
    print("Group aliases: " + ", ".join(f"{k} ({len(v)})" for k, v in GROUP_ALIASES.items()))


def run_suite(
    suite: GeneratorSuite,
    python_exe: str,
    dry_run: bool,
) -> tuple[bool, float]:
    t0 = time.monotonic()
    print(f"\n=== [{suite.name}] {suite.description} ({suite.mem_count} .mem files) ===")

    for rel_script in suite.scripts:
        script_path = GOLDEN_DIR / rel_script
        if not script_path.is_file():
            print(f"[ERROR] Missing generator script: {script_path}", file=sys.stderr)
            return False, time.monotonic() - t0

        cmd = [python_exe, str(script_path)]
        workdir = script_path.parent
        print(f"  -> cwd={workdir.relative_to(REPO_ROOT)} | {' '.join(cmd)}")
        if dry_run:
            continue

        result = subprocess.run(cmd, cwd=str(workdir), check=False)
        if result.returncode != 0:
            print(
                f"[ERROR] Script '{rel_script}' exited with code {result.returncode}",
                file=sys.stderr,
            )
            return False, time.monotonic() - t0

    return True, time.monotonic() - t0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Regenerate deterministic GoldenReference .mem testbench vectors.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "-s",
        "--suite",
        nargs="+",
        default=["all"],
        help="Suites or group aliases to run (default: all). Use --list to inspect options.",
    )
    parser.add_argument(
        "--skip",
        nargs="+",
        default=[],
        help="Suites or group aliases to exclude (e.g. --skip gpt_chat).",
    )
    parser.add_argument(
        "--list",
        action="store_true",
        help="List all available suites, backends, and output counts, then exit.",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate script paths and Python dependencies, then print commands without running.",
    )
    parser.add_argument(
        "--keep-going",
        action="store_true",
        help="Continue executing remaining suites if one suite fails.",
    )
    parser.add_argument(
        "--python",
        default=sys.executable,
        help="Python interpreter used to run child generators (default: current interpreter).",
    )
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()

    if args.list:
        print_suite_table()
        return 0

    suites = resolve_suites(args.suite, args.skip)
    if not suites:
        print("No suites selected after applying --suite and --skip.")
        return 0

    missing_mods = check_dependencies(args.python, suites)
    if missing_mods:
        print(
            "[ERROR] Missing required Python packages for selected suites: "
            + ", ".join(missing_mods),
            file=sys.stderr,
        )
        print(
            "        Activate the golden_reference environment (e.g. `pyenv golden_reference`) "
            "or narrow selection with --suite / --skip.",
            file=sys.stderr,
        )
        return 2

    passed: list[tuple[str, float]] = []
    failed: list[tuple[str, float]] = []
    t_total = time.monotonic()

    for suite in suites:
        ok, elapsed = run_suite(suite, args.python, args.dry_run)
        if ok:
            passed.append((suite.name, elapsed))
        else:
            failed.append((suite.name, elapsed))
            if not args.keep_going:
                break

    total_elapsed = time.monotonic() - t_total
    mode = "DRY-RUN" if args.dry_run else "SUMMARY"
    print(f"\n=== [{mode}] {len(passed)}/{len(suites)} suites succeeded in {total_elapsed:.1f}s ===")
    for name, sec in passed:
        print(f"  [PASS] {name:<14} ({sec:.1f}s)")
    for name, sec in failed:
        print(f"  [FAIL] {name:<14} ({sec:.1f}s)")

    return 0 if not failed else 1


if __name__ == "__main__":
    raise SystemExit(main())
