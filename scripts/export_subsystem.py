#!/usr/bin/env python3
"""
scripts/export_subsystem.py
CrocoScale SoC — Standalone Subsystem & Modular IP Packaging Exporter

Exports standalone subsystems (e.g. eFPGA Subsystem, NPU Complex, Soft-Logic
Sequencers, or any custom .f filelist) into isolated, self-contained packages.

Defaults:
  --target     : efpga_subsystem
  --format     : v (IEEE 1364-2001 pure Verilog from VERILOG_MIRROR_GENERATED)
  --include-tb : False (Tests excluded by default; use --include-tb to include)
  --include-hal: False (HAL excluded by default; use --include-hal to include)
  --output-dir : exports/<target>/

Features:
  - Dynamic discovery: resolves filelists, testbenches, and HAL drivers automatically.
  - Dual format: resolves RTL from VERILOG_MIRROR_GENERATED (v) or RTL/ (sv) or both.
  - Submodule remapping: configurable YAML rules map external IP into target trees.
  - Clean global filelist: writes standalone filelist with zero library dependencies.
  - Packaging manifest: generates EXPORT_MANIFEST.md with simulation quickstart.
"""

import os
import re
import sys
import shutil
import argparse
import subprocess
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
sys.path.insert(0, str(SCRIPT_DIR))

try:
    from flatten_filelists import parse_flist
except ImportError:
    def parse_flist(flist_path: Path, repo_root: Path, visited: set = None) -> list:
        if visited is None:
            visited = set()
        real_path = flist_path.resolve()
        if real_path in visited or not flist_path.exists():
            return []
        visited.add(real_path)
        files = []
        with open(flist_path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                clean = line.strip().rstrip("\r\n")
                if not clean or clean.startswith(("#", "//")):
                    continue
                parts = clean.split()
                if parts[0] in ("-f", "-c") and len(parts) >= 2:
                    sub_name = parts[1]
                    sub_path = flist_path.parent / sub_name
                    if not sub_path.exists():
                        sub_path = repo_root / "FILE_LISTS" / sub_name
                    if not sub_path.exists():
                        sub_path = repo_root / sub_name
                    sub_files = parse_flist(sub_path, repo_root, visited)
                    for sf in sub_files:
                        if sf not in files:
                            files.append(sf)
                else:
                    norm = clean.replace("\\", "/")
                    if norm not in files:
                        files.append(norm)
        return files


# -----------------------------------------------------------------------------
# Dynamic Detection Utilities (Zero Hardcoding)
# -----------------------------------------------------------------------------

def resolve_target_filelist(target: str, custom_flist: Path, repo_root: Path, flow: str = "simulation") -> Path:
    """
    Dynamically finds the root filelist for any target across the 4 flow trees:
    - 'simulation': resolves FILE_LISTS/<target>.f
    - 'asic'      : resolves FILE_LISTS/asic/<target>_asic.f (falls back to FILE_LISTS/<target>.f)
    - 'vivado'    : resolves FILE_LISTS/vivado/<target>_vivado.f (falls back to FILE_LISTS/<target>.f)
    - 'unified'   : resolves FILE_LISTS/unified/<target>_unified.f (falls back to FILE_LISTS/<target>.f)
    """
    if custom_flist:
        p = custom_flist if custom_flist.is_absolute() else repo_root / custom_flist
        if p.exists():
            return p
        alt_p = repo_root / "FILE_LISTS" / "internal" / custom_flist.name
        if alt_p.exists():
            return alt_p
        raise FileNotFoundError(f"Custom filelist not found: {p}")

    candidates = []
    if flow == "asic":
        candidates.extend([
            repo_root / "FILE_LISTS" / "asic" / f"{target}_asic.f",
            repo_root / "FILE_LISTS" / "asic" / f"{target}_subsystem_asic.f",
            repo_root / "FILE_LISTS" / "asic" / f"{target}.f",
            repo_root / "FILE_LISTS" / "asic" / "internal" / f"{target}_asic.f",
        ])
    elif flow == "vivado":
        candidates.extend([
            repo_root / "FILE_LISTS" / "vivado" / f"{target}_vivado.f",
            repo_root / "FILE_LISTS" / "vivado" / f"{target}_subsystem_vivado.f",
            repo_root / "FILE_LISTS" / "vivado" / f"{target}.f",
            repo_root / "FILE_LISTS" / "vivado" / "internal" / f"{target}_vivado.f",
        ])
    elif flow == "unified":
        candidates.extend([
            repo_root / "FILE_LISTS" / "unified" / f"{target}_unified.f",
            repo_root / "FILE_LISTS" / "unified" / f"{target}_subsystem_unified.f",
            repo_root / "FILE_LISTS" / "unified" / f"{target}.f",
            repo_root / "FILE_LISTS" / "unified" / "internal" / f"{target}_unified.f",
        ])
    candidates.extend([
        repo_root / "FILE_LISTS" / f"{target}.f",
        repo_root / "FILE_LISTS" / f"{target}_subsystem.f",
        repo_root / "FILE_LISTS" / "internal" / f"{target}.f",
        repo_root / "FILE_LISTS" / target,
    ])
    for c in candidates:
        if c.exists():
            return c
    raise FileNotFoundError(f"No filelist found for target '{target}' (flow='{flow}') in FILE_LISTS/. Tried: {[str(c) for c in candidates]}")


def collect_included_flists(flist_path: Path, repo_root: Path, visited: set = None) -> set:
    """Recursively collects normalized filelist names (e.g. 'npu_asic.f' -> 'npu.f') included by flist_path."""
    if visited is None:
        visited = set()
    real_path = flist_path.resolve()
    if real_path in visited or not flist_path.exists():
        return set()
    visited.add(real_path)

    stem = flist_path.stem
    for sfx in ("_asic", "_vivado", "_unified"):
        if stem.endswith(sfx):
            stem = stem[:-len(sfx)]
    names = {flist_path.name, f"{stem}.f"}

    with open(flist_path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            clean = line.strip().rstrip("\r\n")
            if not clean or clean.startswith(("#", "//")):
                continue
            parts = clean.split()
            if parts[0] in ("-f", "-c") and len(parts) >= 2:
                sub_name = parts[1]
                sub_path = (flist_path.parent / sub_name).resolve()
                if not sub_path.exists():
                    sub_path = (repo_root / "FILE_LISTS" / sub_name).resolve()
                if not sub_path.exists():
                    sub_path = (repo_root / "FILE_LISTS" / "internal" / Path(sub_name).name).resolve()
                if not sub_path.exists():
                    sub_path = (repo_root / sub_name).resolve()
                names |= collect_included_flists(sub_path, repo_root, visited)
    return names


def discover_associated_testbenches(target_name: str, target_flist: Path, repo_root: Path, raw_rtl_files: list) -> list:
    """
    Dynamically discovers testbench filelists in FILE_LISTS/tb/ whose dependencies
    are satisfied by the target filelist tree and its RTL files.
    """
    tb_dir = repo_root / "FILE_LISTS" / "tb"
    if not tb_dir.exists():
        return []

    included_flists = collect_included_flists(target_flist, repo_root)
    rtl_basenames = {Path(f).name for f in raw_rtl_files}
    matched_tb_flists = []

    for tb_flist in sorted(tb_dir.glob("*.f")):
        with open(tb_flist, "r", encoding="utf-8", errors="replace") as f:
            lines = [ln.strip().rstrip("\r\n") for ln in f if ln.strip() and not ln.strip().startswith(("#", "//"))]

        sub_flists = []
        rtl_refs = []
        tb_refs = []
        for ln in lines:
            parts = ln.split()
            if parts[0] in ("-f", "-c") and len(parts) >= 2:
                sub_flists.append(Path(parts[1]).name)
            elif Path(ln).name.startswith("tb_"):
                tb_refs.append(ln)
            else:
                rtl_refs.append(Path(ln).name)

        if not tb_refs:
            continue

        # Check if all -f dependencies and direct RTL references are covered by our target
        flists_covered = all(sf in included_flists for sf in sub_flists)
        rtl_covered = all(rf in rtl_basenames for rf in rtl_refs)
        if flists_covered and rtl_covered and (sub_flists or rtl_refs):
            matched_tb_flists.append(tb_flist)

    return matched_tb_flists


def discover_associated_hal(target_name: str, repo_root: Path, raw_rtl_files: list) -> list:
    """
    Dynamically discovers C HAL header and source files in HAL/ matching the
    target name or any module name contained within the subsystem.
    """
    hal_dir = repo_root / "HAL"
    if not hal_dir.exists():
        return []

    # Clean target tokens (e.g. 'efpga_subsystem' -> {'efpga', 'subsystem'})
    tokens = {t.lower() for t in target_name.replace("-", "_").split("_") if len(t) > 2}
    matched_hal_files = []

    for hal_file in hal_dir.glob("*.[ch]"):
        stem_lower = hal_file.stem.lower()
        # Direct target name match
        if any(tok in stem_lower for tok in tokens):
            matched_hal_files.append(hal_file)
            continue
        # Check against RTL module basenames
        for rf in raw_rtl_files:
            rf_stem = Path(rf).stem.lower()
            if rf_stem in stem_lower and len(rf_stem) > 4:
                matched_hal_files.append(hal_file)
                break

    return sorted(list(set(matched_hal_files)))


def discover_test_directories(target_name: str, repo_root: Path) -> list:
    """Finds associated directories in TEST/ matching target tokens."""
    test_root = repo_root / "TEST"
    if not test_root.exists():
        return []

    matched = []
    tokens = {t.lower() for t in target_name.replace("-", "_").split("_") if len(t) > 2}

    for child in test_root.iterdir():
        if child.is_dir():
            child_lower = child.name.lower()
            if any(tok in child_lower for tok in tokens):
                matched.append(child)

    return matched


def detect_required_axi_lib_files(raw_files: list, repo_root: Path, target: str) -> list:
    """
    Scans the target's RTL dependency list to determine which modules in RTL/AXI_LIB/
    (if any) are actually instantiated, resolving transitive AXI_LIB dependencies.
    """
    axi_lib_src = repo_root / "RTL" / "AXI_LIB"
    if not axi_lib_src.exists():
        return []

    lib_files = sorted(axi_lib_src.glob("*.v"))
    if target == "soc":
        return lib_files

    mod_to_file = {vf.stem: vf for vf in lib_files}
    if not mod_to_file:
        return []

    def strip_comments(text: str) -> str:
        text = re.sub(r"/\*.*?\*/", " ", text, flags=re.DOTALL)
        return re.sub(r"//.*$", " ", text, flags=re.MULTILINE)

    mod_pattern = re.compile(
        r"\b(" + "|".join(re.escape(m) for m in sorted(mod_to_file.keys(), key=len, reverse=True)) + r")\b"
    )

    needed = set()
    queue = []

    for rel_path in raw_files:
        src_p = repo_root / rel_path
        if not src_p.exists():
            continue
        content = strip_comments(src_p.read_text(encoding="utf-8", errors="replace"))
        for match in mod_pattern.finditer(content):
            mname = match.group(1)
            if mname not in needed:
                needed.add(mname)
                queue.append(mname)

    while queue:
        curr = queue.pop(0)
        vf = mod_to_file[curr]
        content = strip_comments(vf.read_text(encoding="utf-8", errors="replace"))
        for match in mod_pattern.finditer(content):
            mname = match.group(1)
            if mname not in needed:
                needed.add(mname)
                queue.append(mname)

    return [mod_to_file[m] for m in sorted(needed)]


def get_git_commit(repo_root: Path) -> str:
    """Safely retrieves current git commit hash if available, without modifying state."""
    try:
        res = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=5,
        )
        if res.returncode == 0:
            return res.stdout.strip()
    except Exception:
        pass
    return "unknown"


def resolve_source_file(rel_path: str, fmt: str, repo_root: Path) -> Path:
    """Resolves source file from VERILOG_MIRROR_GENERATED (for 'v') or repo root (for 'sv')."""
    if fmt == "v":
        mirror_root = repo_root / "VERILOG_MIRROR_GENERATED"
        rel_v = rel_path[:-3] + ".v" if rel_path.endswith(".sv") else rel_path
        cand = mirror_root / rel_v
        try:
            if cand.exists() and cand.stat().st_size > 0:
                return cand
        except OSError:
            pass
        cand_direct = mirror_root / rel_path
        try:
            if cand_direct.exists() and cand_direct.stat().st_size > 0:
                return cand_direct
        except OSError:
            pass
        # Fallback to repo root if mirror file does not exist or is empty
        cand_src = repo_root / rel_v
        try:
            if cand_src.exists() and cand_src.stat().st_size > 0:
                return cand_src
        except OSError:
            pass
        return repo_root / rel_path
    else:
        # SystemVerilog source
        return repo_root / rel_path


# -----------------------------------------------------------------------------
# Configuration & Submodule Path Remapping
# -----------------------------------------------------------------------------

DEFAULT_CONFIG = {
    "path_mappings": [
        {
            "source_prefix": "FABulousProject/CrocoScale_Fabric",
            "export_prefix": "eFPGA_Subsystem/FABulous",
        }
    ],
    "strip_prefixes": ["RTL", "VERILOG_MIRROR_GENERATED"],
}


def load_export_config(config_path: Path = None, repo_root: Path = REPO_ROOT) -> dict:
    """
    Loads exporter configuration from a YAML file.
    Falls back gracefully to built-in path mapping defaults if YAML parser or file is unavailable.
    """
    cfg_file = config_path if config_path else repo_root / "scripts" / "export_config.yaml"
    if not cfg_file.exists():
        return DEFAULT_CONFIG

    try:
        import yaml
        with open(cfg_file, "r", encoding="utf-8") as f:
            data = yaml.safe_load(f)
            if isinstance(data, dict):
                return {
                    "path_mappings": data.get("path_mappings", DEFAULT_CONFIG["path_mappings"]),
                    "strip_prefixes": data.get("strip_prefixes", DEFAULT_CONFIG["strip_prefixes"]),
                }
    except Exception as exc:
        print(f"[WARNING] Could not parse {cfg_file}: {exc}. Using default mappings.")

    return DEFAULT_CONFIG


def remap_export_path(rel_path: str, path_mappings: list, strip_prefixes: list) -> Path:
    """
    Remaps repository-relative file paths into the exported package directory layout.
    Matches external submodule path prefixes before applying standard top-level folder stripping.
    """
    norm = rel_path.replace("\\", "/").strip("/")

    for mapping in path_mappings:
        src_pfx = mapping.get("source_prefix", "").replace("\\", "/").strip("/")
        exp_pfx = mapping.get("export_prefix", "").replace("\\", "/").strip("/")
        if not src_pfx:
            continue
        if norm == src_pfx or norm.startswith(src_pfx + "/"):
            remainder = norm[len(src_pfx):].lstrip("/")
            return Path(exp_pfx) / Path(remainder)

    p = Path(norm)
    if p.parts and p.parts[0] in strip_prefixes:
        return Path(*p.parts[1:])

    return p


# -----------------------------------------------------------------------------
# Main Exporter Routine
# -----------------------------------------------------------------------------

def export_subsystem(
    target: str,
    output_dir: Path,
    custom_flist: Path = None,
    config_path: Path = None,
    flow: str = "simulation",
    fmt: str = "v",
    include_tb: bool = False,
    include_hal: bool = False,
    include_lib: bool = False,
    include_macros: bool = False,
    clean: bool = True,
    repo_root: Path = REPO_ROOT,
):
    print("=" * 80)
    print(f"CrocoScale IP Exporter — Target: '{target}' | Flow: '{flow}' | Format: '{fmt}'")
    print("=" * 80)

    # Resolve target filelist path ('simulation' -> FILE_LISTS/, 'asic' -> FILE_LISTS/asic/, 'vivado' -> FILE_LISTS/vivado/)
    flist_path = resolve_target_filelist(target, custom_flist, repo_root, flow=flow)
    print(f"[INFO] Root filelist: {flist_path}")

    # Parse and flatten RTL dependencies from filelists
    raw_files = parse_flist(flist_path, repo_root)
    print(f"[INFO] Discovered {len(raw_files)} RTL files in dependency tree.")

    # Discover associated testbenches, verification vectors, and HAL drivers
    associated_tb_flists = discover_associated_testbenches(target, flist_path, repo_root, raw_files)
    associated_hal_files = discover_associated_hal(target, repo_root, raw_files)

    print(f"[INFO] Auto-detected {len(associated_tb_flists)} testbench filelists.")
    print(f"[INFO] Auto-detected {len(associated_hal_files)} HAL driver files.")

    # Load path remapping rules and prefix stripping configuration
    config = load_export_config(config_path, repo_root)
    path_mappings = config.get("path_mappings", DEFAULT_CONFIG["path_mappings"])
    strip_prefixes = config.get("strip_prefixes", DEFAULT_CONFIG["strip_prefixes"])

    # Clean up previous export and legacy directories for this module
    if clean:
        if output_dir.exists():
            print(f"[INFO] Removing previous export directory: {output_dir}")
            shutil.rmtree(output_dir)

        for legacy_dir in (
            repo_root / "exports" / target,
            repo_root / "exports" / f"{target}_{fmt}",
        ):
            if legacy_dir.exists() and legacy_dir.resolve() != output_dir.resolve():
                print(f"[INFO] Removing legacy export directory: {legacy_dir}")
                shutil.rmtree(legacy_dir)
    output_dir.mkdir(parents=True, exist_ok=True)

    rtl_out_dir = output_dir / "RTL"
    rtl_out_dir.mkdir(parents=True, exist_ok=True)

    # Detect whether the target actually instantiates any modules from RTL/AXI_LIB
    req_axi_lib_files = detect_required_axi_lib_files(raw_files, repo_root, target)
    needs_external_axi_lib = bool(req_axi_lib_files) and not include_lib

    copied_lib_entries = []
    if include_lib:
        if req_axi_lib_files:
            axi_lib_src = repo_root / "RTL" / "AXI_LIB"
            axi_lib_dst = rtl_out_dir / "AXI_LIB"
            axi_lib_dst.mkdir(parents=True, exist_ok=True)
            if target == "soc":
                files_to_copy = sorted(axi_lib_src.glob("*.v"))
            else:
                files_to_copy = req_axi_lib_files
            for v_file in files_to_copy:
                shutil.copy2(v_file, axi_lib_dst / v_file.name)
            for v_file in req_axi_lib_files:
                copied_lib_entries.append((axi_lib_dst / v_file.name).relative_to(output_dir).as_posix())
            print(f"[INFO] Bundled RTL/AXI_LIB ({len(files_to_copy)} files; {len(copied_lib_entries)} in global filelist).")
        else:
            print(f"[INFO] Target '{target}' has zero RTL/AXI_LIB dependencies (skipped AXI_LIB bundling).")

    # Copy RTL source modules preserving directory hierarchy
    copied_rtl_entries = list(copied_lib_entries)
    formats_to_export = ["sv", "v"] if fmt == "both" else [fmt]

    for f_fmt in formats_to_export:
        curr_rtl_dir = rtl_out_dir if fmt != "both" else rtl_out_dir / f_fmt
        curr_rtl_dir.mkdir(parents=True, exist_ok=True)

        for rel_path in raw_files:
            # In pure Verilog-2001 ('v') mode, sv2v already inlines SystemVerilog packages into the modules
            if f_fmt == "v" and rel_path.endswith("_pkg.sv"):
                continue

            src_file = resolve_source_file(rel_path, f_fmt, repo_root)
            if not src_file.exists():
                print(f"[WARNING] Source file not found: {src_file}")
                continue

            norm_rel = rel_path.replace("\\", "/").strip("/")
            if norm_rel.startswith("MACROS/"):
                curr_macro_dir = output_dir / "MACROS" if fmt != "both" else output_dir / "MACROS" / f_fmt
                rel_macro = Path(*Path(norm_rel).parts[1:])
                dst_file = curr_macro_dir / rel_macro.with_suffix(src_file.suffix)
            elif norm_rel.startswith("VIVADO/"):
                curr_vivado_dir = output_dir / "VIVADO" if fmt != "both" else output_dir / "VIVADO" / f_fmt
                rel_vivado = Path(*Path(norm_rel).parts[1:])
                dst_file = curr_vivado_dir / rel_vivado.with_suffix(src_file.suffix)
            elif norm_rel.startswith(("UNIFIED/", "UNIFIED_GENERATED/")):
                curr_unified_dir = output_dir / "UNIFIED" if fmt != "both" else output_dir / "UNIFIED" / f_fmt
                rel_unified = Path(*Path(norm_rel).parts[1:])
                dst_file = curr_unified_dir / rel_unified.with_suffix(src_file.suffix)
            else:
                rel_target = remap_export_path(rel_path, path_mappings, strip_prefixes)
                dst_file = curr_rtl_dir / rel_target.with_suffix(src_file.suffix)

            dst_file.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src_file, dst_file)

            # In pure Verilog-2001 ('v') unified exports, restore the TARGET_VIVADO compiler directive
            # around the sv2v-inlined target_config_pkg_TARGET_USE_LADDER_CLOCKS localparam
            if flow == "unified" and f_fmt == "v" and dst_file.suffix == ".v":
                try:
                    content = dst_file.read_text(encoding="utf-8")
                    inlined_param = "\tlocalparam signed [31:0] target_config_pkg_TARGET_USE_LADDER_CLOCKS = 1;"
                    if inlined_param in content:
                        ifdef_param = (
                            "`ifdef TARGET_VIVADO\n"
                            "\tlocalparam signed [31:0] target_config_pkg_TARGET_USE_LADDER_CLOCKS = 0;\n"
                            "`else\n"
                            "\tlocalparam signed [31:0] target_config_pkg_TARGET_USE_LADDER_CLOCKS = 1;\n"
                            "`endif"
                        )
                        dst_file.write_text(content.replace(inlined_param, ifdef_param), encoding="utf-8", newline="\n")
                except Exception:
                    pass

            rel_entry = dst_file.relative_to(output_dir).as_posix()
            if rel_entry not in copied_rtl_entries:
                copied_rtl_entries.append(rel_entry)

            # For MACROS/ entries in the ASIC export, also copy any physical collaterals (.gds, .lef, .lib, .def, .spef) in that folder
            if norm_rel.startswith("MACROS/"):
                src_macro_folder = (repo_root / norm_rel).parent
                if src_macro_folder.exists() and src_macro_folder != (repo_root / "MACROS"):
                    for ext in ("*.gds", "*.lef", "*.lib", "*.def", "*.spef"):
                        for phys_f in src_macro_folder.glob(ext):
                            dst_phys = dst_file.parent / phys_f.name
                            if not dst_phys.exists():
                                shutil.copy2(phys_f, dst_phys)

        # Optionally copy the complete MACROS/ directory tree if --include-macros is explicitly passed
        if include_macros:
            macros_src_root = repo_root / "MACROS"
            macros_dst_root = output_dir / "MACROS" if fmt != "both" else output_dir / "MACROS" / f_fmt
            if macros_src_root.exists():
                macro_file_count = 0
                for mf_src in sorted(macros_src_root.rglob("*")):
                    if mf_src.is_file():
                        rel_m = mf_src.relative_to(macros_src_root)
                        if f_fmt == "v" and mf_src.suffix == ".sv":
                            resolved_m = resolve_source_file(f"MACROS/{rel_m.as_posix()}", "v", repo_root)
                            dst_m = macros_dst_root / rel_m.with_suffix(resolved_m.suffix)
                            dst_m.parent.mkdir(parents=True, exist_ok=True)
                            shutil.copy2(resolved_m, dst_m)
                        else:
                            dst_m = macros_dst_root / rel_m
                            dst_m.parent.mkdir(parents=True, exist_ok=True)
                            if not dst_m.exists():
                                shutil.copy2(mf_src, dst_m)
                        macro_file_count += 1
                print(f"[INFO] Bundled complete MACROS/ directory ({macro_file_count} files).")

        # For full SoC SystemVerilog export, copy the NeoRV32 VHDL CPU complex 1-to-1
        copied_vhdl_entries = []
        if target == "soc" and f_fmt == "sv":
            cpu_src_dir = repo_root / "RTL" / "CPU"
            if cpu_src_dir.exists():
                cpu_dst_dir = curr_rtl_dir / "CPU"
                cpu_dst_dir.mkdir(parents=True, exist_ok=True)
                for vhd_file in cpu_src_dir.rglob("*.vhd"):
                    rel_vhd = vhd_file.relative_to(cpu_src_dir)
                    target_vhd = cpu_dst_dir / rel_vhd
                    target_vhd.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(vhd_file, target_vhd)
                    copied_vhdl_entries.append(target_vhd.relative_to(output_dir).as_posix())

            wrapper_src = repo_root / "RTL" / "Integration" / "neorv32_axi_wrapper.vhd"
            if wrapper_src.exists():
                wrapper_dst = curr_rtl_dir / "Integration" / wrapper_src.name
                wrapper_dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(wrapper_src, wrapper_dst)
                copied_vhdl_entries.append(wrapper_dst.relative_to(output_dir).as_posix())

            if copied_vhdl_entries:
                vhdl_flist_path = output_dir / f"{target}_vhdl.f"
                with open(vhdl_flist_path, "w", encoding="utf-8", newline="\n") as vf:
                    vf.write("# =============================================================================\n")
                    vf.write(f"# CrocoScale SoC — VHDL CPU Complex Filelist: {target}\n")
                    vf.write("# Auto-generated for mixed-language tools (Vivado read_vhdl)\n")
                    vf.write("# =============================================================================\n\n")
                    pkg_entry = next((e for e in copied_vhdl_entries if "package" in e.lower()), None)
                    if pkg_entry:
                        vf.write(f"{pkg_entry}\n")
                    for ve in sorted(copied_vhdl_entries):
                        if ve != pkg_entry:
                            vf.write(f"{ve}\n")
                print(f"[INFO] Bundled {len(copied_vhdl_entries)} VHDL CPU files and generated {vhdl_flist_path}")

    print(f"[INFO] Copied {len(raw_files)} RTL files into {rtl_out_dir}")

    # Generate root-level standalone flat filelist
    global_flist_name = f"{target}_global.f"
    global_flist_path = output_dir / global_flist_name
    print(f"[INFO] Writing standalone flat filelist: {global_flist_path}")

    if copied_lib_entries:
        lib_note = "Includes AXI_LIB"
    elif needs_external_axi_lib:
        lib_note = "External AXI_LIB decoupled"
    else:
        lib_note = "Self-contained (no AXI_LIB dependencies)"
    with open(global_flist_path, "w", encoding="utf-8", newline="\n") as gf:
        gf.write("# =============================================================================\n")
        gf.write(f"# CrocoScale SoC — Standalone IP Export: {target}\n")
        gf.write(f"# Auto-generated by scripts/export_subsystem.py\n")
        gf.write(f"# Format: {fmt} | {lib_note}\n")
        gf.write("# =============================================================================\n\n")
        for f in copied_rtl_entries:
            gf.write(f"{f}\n")

    # Bundle testbenches and simulation vectors
    copied_tb_count = 0
    copied_mem_count = 0
    if include_tb:
        test_out_dir = output_dir / "TEST"
        test_out_dir.mkdir(parents=True, exist_ok=True)

        # Copy testbenches referenced by associated_tb_flists and rebase their .f filelists
        needs_golden_mem = False
        copied_tb_names = set()
        tb_fmt = "v" if fmt == "v" else "sv"

        for tb_flist_path in associated_tb_flists:
            dst_tb_flist = test_out_dir / tb_flist_path.name
            with open(tb_flist_path, "r", encoding="utf-8") as sf, open(dst_tb_flist, "w", encoding="utf-8", newline="\n") as df:
                df.write(f"# Standalone Testbench Filelist for {tb_flist_path.stem}\n")
                df.write(f"# Run from package root (e.g. iverilog -g2012 -f TEST/{tb_flist_path.name})\n")
                df.write(f"-f ../{global_flist_name}\n\n")
                for line in sf:
                    clean = line.strip().rstrip("\r\n")
                    if clean.startswith(("-f", "-c", "#")) or not clean:
                        continue
                    norm_line = clean.replace("\\", "/").strip("/")
                    if Path(norm_line).name.startswith("tb_"):
                        if "NPU" in norm_line or "SoftLogic" in norm_line:
                            needs_golden_mem = True
                        src_tb = resolve_source_file(norm_line, tb_fmt, repo_root)
                        if src_tb.exists():
                            dst_tb = test_out_dir / src_tb.name
                            if dst_tb.name not in copied_tb_names:
                                shutil.copy2(src_tb, dst_tb)
                                copied_tb_names.add(dst_tb.name)
                                copied_tb_count += 1
                            df.write(f"TEST/{dst_tb.name}\n")

        # Copy GoldenReference .mem vectors and shared .svh headers if NPU/SoftLogic testbenches are included
        if needs_golden_mem:
            gold_src_dir = repo_root / "TEST" / "GoldenReference"
            gold_out_dir = test_out_dir / "GoldenReference"
            if gold_src_dir.exists():
                gold_out_dir.mkdir(parents=True, exist_ok=True)
                for mem_file in sorted(gold_src_dir.glob("*.mem")):
                    shutil.copy2(mem_file, gold_out_dir / mem_file.name)
                    copied_mem_count += 1
            common_svh_dir = repo_root / "TEST" / "SoftLogic" / "common"
            if common_svh_dir.exists():
                for svh_file in sorted(common_svh_dir.glob("*.svh")):
                    shutil.copy2(svh_file, test_out_dir / svh_file.name)

        print(f"[INFO] Bundled TEST/: {copied_tb_count} testbenches and {copied_mem_count} .mem vectors.")

    # Bundle C hardware abstraction layer drivers
    copied_hal_count = 0
    if include_hal:
        if associated_hal_files:
            hal_out_dir = output_dir / "HAL"
            hal_out_dir.mkdir(parents=True, exist_ok=True)
            for hf in associated_hal_files:
                shutil.copy2(hf, hal_out_dir / hf.name)
                copied_hal_count += 1
            print(f"[INFO] Bundled HAL/: {copied_hal_count} C driver files.")
        else:
            print(f"[INFO] No associated HAL driver files found for '{target}' (skipped).")

    # Generate export manifest with metadata and run instructions
    git_sha = get_git_commit(repo_root)
    manifest_path = output_dir / "EXPORT_MANIFEST.md"
    with open(manifest_path, "w", encoding="utf-8", newline="\n") as mf:
        mf.write(f"# CrocoScale IP Package: `{target}` (`{flow}`)\n\n")
        mf.write(f"* **Source Repository**: [CrocoScale SoC](https://github.com/NeverInControl/CrocoScale_SoC)\n")
        mf.write(f"* **Commit**: `{git_sha}`\n")
        mf.write(f"* **Target Flow**: `{flow}` (`{flist_path.relative_to(repo_root).as_posix()}`)\n")
        mf.write(f"* **Format**: `{fmt}`\n")
        mf.write(f"* **RTL Modules**: {len(copied_rtl_entries)} files in `{global_flist_name}`\n\n")
        mf.write("## Package Layout\n\n")
        mf.write(f"* `{global_flist_name}`: Flat, standalone filelist (all paths relative to package root).\n")
        mf.write(f"* `RTL/`: Synthesizable module sources{' (including `RTL/AXI_LIB/`)' if copied_lib_entries else ''}.\n")
        if include_macros or any(e.startswith("MACROS/") for e in copied_rtl_entries):
            mf.write(f"* `MACROS/`: Foundry hard macro wrappers, blackbox models, and cell collaterals.\n")
        if any(e.startswith("VIVADO/") for e in copied_rtl_entries):
            mf.write(f"* `VIVADO/`: Vivado emulation primitive wrappers.\n")
        if any(e.startswith("UNIFIED/") for e in copied_rtl_entries):
            mf.write(f"* `UNIFIED/`: Compiler-directive switch wrappers dispatching across Simulation, Vivado, and ASIC flows.\n")
        if include_tb:
            mf.write(f"* `TEST/`: Verification testbenches ({copied_tb_count} files) and golden vectors ({copied_mem_count} `.mem` files).\n")
        if include_hal and copied_hal_count > 0:
            mf.write(f"* `HAL/`: C hardware abstraction layer drivers ({copied_hal_count} files).\n")
        mf.write("\n## Simulation / Synthesis Quickstart\n\n")
        if flow == "unified":
            mf.write("This unified package supports all target flows from a single filelist via standard compiler directives:\n\n")
            mf.write("| Target Flow | Compiler Directives | Description |\n")
            mf.write("| :--- | :--- | :--- |\n")
            mf.write("| **Behavioral Simulation** | *(Default — no defines)* | Behavioral `sram_bank` & `cg_cell`, `USE_LADDER_CLOCKS=1`, full FABulous `eFPGA_top` |\n")
            mf.write("| **Vivado Emulation** | `+define+TARGET_VIVADO` | Xilinx `BUFGCE` `cg_cell`, `USE_LADDER_CLOCKS=0`, BRAM-inferred `sram_bank`, full `eFPGA_top` |\n")
            mf.write("| **ASIC (Flat / Tier-1)** | `+define+TARGET_ASIC` | IHP 130nm `sg13cmos5l_lgcp_1` `cg_cell`, `RM_IHPSG13_1P_*` SRAM macros, blackbox `eFPGA_top` |\n")
            mf.write("| **ASIC (Tier-2 Subsystem)** | `+define+TARGET_ASIC +define+TARGET_ASIC_CONTAINERS` | Same as `TARGET_ASIC`, plus hardened Tier-1 blackboxes for `act_bank_container` & `psum_requant_container` |\n\n")
            mf.write("```bash\n")
            lib_flag = "-y <path/to/axi_lib> " if needs_external_axi_lib else ""
            mf.write("# Behavioral Simulation (Default):\n")
            mf.write(f"iverilog -g2012 {lib_flag}-f {global_flist_name} -o sim.vvp\n\n")
            mf.write("# Vivado FPGA Emulation Flow:\n")
            mf.write(f"iverilog -g2012 -DTARGET_VIVADO {lib_flag}-f {global_flist_name} -o sim_vivado.vvp\n\n")
            mf.write("# ASIC Flow (Flat / Tier-1 Container Synthesis):\n")
            mf.write(f"iverilog -g2012 -DTARGET_ASIC {lib_flag}-f {global_flist_name} -o sim_asic_flat.vvp\n\n")
            mf.write("# ASIC Flow (Tier-2 Hierarchical Subsystem Synthesis with Container Blackboxes):\n")
            mf.write(f"iverilog -g2012 -DTARGET_ASIC -DTARGET_ASIC_CONTAINERS {lib_flag}-f {global_flist_name} -o sim_asic_hier.vvp\n")
            mf.write("```\n")
        else:
            mf.write("```bash\n")
            if needs_external_axi_lib:
                mf.write("# Pass external AXI library via -y <path/to/axi_lib>:\n")
                mf.write(f"iverilog -g2012 -y <path/to/axi_lib> -f {global_flist_name} -o sim.vvp\n")
            else:
                mf.write("# Standalone compilation:\n")
                mf.write(f"iverilog -g2012 -f {global_flist_name} -o sim.vvp\n")
            mf.write("```\n")

    print(f"[INFO] Generated manifest: {manifest_path}")
    print("=" * 80)
    print(f"[SUCCESS] Export complete! Package ready at: {output_dir}")
    print("=" * 80)


def main():
    epilog_text = """
Available Targets (--target):
  efpga_subsystem         Standalone eFPGA + NPU Subsystem (default)
  npu                     Standalone NPU Complex
  soc                     Full CrocoScale SoC
  act_bank_container      Tier-1 ASIC Activation SRAM Container Macro
  psum_requant_container  Tier-1 ASIC Partial-Sum & Requantizer Container Macro

Available Flows (--flow):
  simulation (or sim)     Walks FILE_LISTS/<target>.f (behavioral simulation models)
  asic                    Walks FILE_LISTS/asic/<target>_asic.f (IHP 130nm hard macros & blackboxes)
  vivado                  Walks FILE_LISTS/vivado/<target>_vivado.f (Xilinx FPGA primitives)
  unified                 Walks FILE_LISTS/unified/<target>_unified.f (single codebase switched via +define+)
                            - Default (no defines)            : Behavioral Simulation
                            - +define+TARGET_VIVADO           : Xilinx Vivado Emulation
                            - +define+TARGET_ASIC             : IHP 130nm CMOS5L ASIC
                            - +define+TARGET_ASIC_CONTAINERS  : Tier-2 Hierarchical ASIC Containers

Common Export Recipes:
  # Icarus Verilog Simulation Package (pure Verilog-2001 + testbenches + C HAL):
  python3 scripts/export_subsystem.py --target efpga_subsystem --flow simulation --format v --include-tb --include-hal

  # Tier-1 ASIC Container Macros (SystemVerilog for OpenROAD/Yosys macro hardening):
  python3 scripts/export_subsystem.py --target act_bank_container --flow asic --format sv
  python3 scripts/export_subsystem.py --target psum_requant_container --flow asic --format sv

  # Tier-2 ASIC eFPGA Subsystem Package (SystemVerilog + testbenches):
  python3 scripts/export_subsystem.py --target efpga_subsystem --flow asic --format sv --include-tb

  # Unified Multi-Target Package (all flows via +define+, in SystemVerilog or Verilog-2001):
  python3 scripts/export_subsystem.py --target efpga_subsystem --flow unified --format sv --include-tb --include-hal
  python3 scripts/export_subsystem.py --target efpga_subsystem --flow unified --format v  --include-tb --include-hal

  # Export any custom .f filelist to a custom directory:
  python3 scripts/export_subsystem.py --filelist FILE_LISTS/internal/soft_logic_flex.f --format sv --output-dir exports/soft_sequencer
"""
    parser = argparse.ArgumentParser(
        prog="python3 scripts/export_subsystem.py",
        description="CrocoScale SoC — Standalone Subsystem & IP Packaging Tool.\n"
                    "Resolves filelist dependencies, rebases paths, and exports self-contained IP packages into exports/.",
        epilog=epilog_text,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )

    grp_sel = parser.add_argument_group("Target & Flow Selection")
    grp_sel.add_argument(
        "-t",
        "--target",
        type=str,
        default="efpga_subsystem",
        metavar="NAME",
        help="Subsystem target name (default: 'efpga_subsystem'). See Available Targets below.",
    )
    grp_sel.add_argument(
        "--flow",
        "--platform",
        dest="flow",
        type=str,
        choices=["simulation", "sim", "asic", "vivado", "unified"],
        default=None,
        help="Filelist flow tree: 'simulation', 'asic', 'vivado', or 'unified' (default: 'simulation' for -format v, 'asic' for --format sv).",
    )
    grp_sel.add_argument(
        "-f",
        "--filelist",
        type=Path,
        default=None,
        metavar="PATH",
        help="Optional path to a custom .f filelist to export instead of a named --target.",
    )

    grp_out = parser.add_argument_group("Output Format & Destination")
    grp_out.add_argument(
        "--format",
        type=str,
        choices=["v", "sv", "both"],
        default="v",
        help="HDL format: 'v' (pure Verilog-2001 from VERILOG_MIRROR_GENERATED, default), 'sv' (SystemVerilog), or 'both'.",
    )
    grp_out.add_argument(
        "-o",
        "--output-dir",
        type=Path,
        default=None,
        metavar="DIR",
        help="Destination directory (default: exports/<target>_<flow>_<format>/).",
    )
    grp_out.add_argument(
        "--config",
        type=Path,
        default=None,
        metavar="YAML",
        help="Optional YAML config for submodule path rebasing (default: scripts/export_config.yaml).",
    )
    grp_out.add_argument(
        "--no-clean",
        action="store_true",
        help="Keep existing files in the destination directory instead of wiping before export.",
    )

    grp_bundle = parser.add_argument_group("Optional Bundling Flags")
    grp_bundle.add_argument(
        "--include-tb",
        action="store_true",
        default=False,
        help="Bundle matching testbenches, test filelists, and .mem vectors into TEST/.",
    )
    grp_bundle.add_argument(
        "--include-hal",
        action="store_true",
        default=False,
        help="Bundle matching C HAL driver headers/sources into HAL/.",
    )
    grp_bundle.add_argument(
        "--include-lib",
        action="store_true",
        default=False,
        help="Bundle RTL/AXI_LIB into the package for zero-external-dependency synthesis/simulation.",
    )
    grp_bundle.add_argument(
        "--include-macros",
        action="store_true",
        default=False,
        help="Bundle the complete MACROS/ directory (all hard macro blackboxes and models) into the package.",
    )

    args = parser.parse_args()

    # Determine flow ('simulation', 'asic', 'vivado', or 'unified')
    if args.flow:
        flow_name = "simulation" if args.flow == "sim" else args.flow
    elif args.filelist:
        fl_parts = [p.lower() for p in args.filelist.parts]
        if "asic" in fl_parts or args.filelist.stem.endswith("_asic"):
            flow_name = "asic"
        elif "vivado" in fl_parts or args.filelist.stem.endswith("_vivado"):
            flow_name = "vivado"
        elif "unified" in fl_parts or args.filelist.stem.endswith("_unified"):
            flow_name = "unified"
        else:
            flow_name = "simulation"
    else:
        flow_name = "asic" if args.format == "sv" else "simulation"

    # Normalize target name (strip _asic / _vivado / _unified if derived from --filelist)
    if args.filelist:
        target_name = args.filelist.stem
        for sfx in ("_asic", "_vivado", "_unified"):
            if target_name.endswith(sfx):
                target_name = target_name[:-len(sfx)]
    else:
        target_name = args.target

    if args.output_dir:
        out_dir = args.output_dir
    else:
        fmt_sfx = f"_{args.format}" if args.format != "both" else ""
        out_dir = REPO_ROOT / "exports" / f"{target_name}_{flow_name}{fmt_sfx}"

    export_subsystem(
        target=target_name,
        output_dir=out_dir,
        custom_flist=args.filelist,
        config_path=args.config,
        flow=flow_name,
        fmt=args.format,
        include_tb=args.include_tb,
        include_hal=args.include_hal,
        include_lib=args.include_lib,
        include_macros=args.include_macros,
        clean=not args.no_clean,
    )


if __name__ == "__main__":
    main()
