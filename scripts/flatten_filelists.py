#!/usr/bin/env python3
"""
scripts/flatten_filelists.py

Resolves recursive file lists (-f / -c directives) into flat, unified
file lists suitable for toolchains that do not support nested includes.
"""

import os
import sys
import argparse
from pathlib import Path


def parse_flist(flist_path: Path, repo_root: Path, visited: set = None) -> list[str]:
    """Recursively parses a filelist and returns an ordered list of unique files."""
    if visited is None:
        visited = set()

    real_path = flist_path.resolve()
    if real_path in visited:
        return []
    visited.add(real_path)

    if not flist_path.exists():
        raise FileNotFoundError(f"File list not found: {flist_path}")

    files = []
    with open(flist_path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            # Strip whitespace and Windows CRLF
            clean_line = line.strip().rstrip("\r\n")

            # Skip comments and empty lines
            if not clean_line or clean_line.startswith("#") or clean_line.startswith("//"):
                continue

            # Check for recursive include (-f or -c)
            parts = clean_line.split()
            if parts[0] in ("-f", "-c"):
                if len(parts) < 2:
                    continue
                sub_name = parts[1]

                # Resolve include path relative to current flist dir, then FILE_LISTS, then FILE_LISTS/internal, then repo root
                sub_path = flist_path.parent / sub_name
                if not sub_path.exists():
                    sub_path = repo_root / "FILE_LISTS" / sub_name
                if not sub_path.exists():
                    sub_path = repo_root / "FILE_LISTS" / "internal" / Path(sub_name).name
                if not sub_path.exists():
                    sub_path = repo_root / sub_name

                sub_files = parse_flist(sub_path, repo_root, visited)
                for sf in sub_files:
                    if sf not in files:
                        files.append(sf)
            else:
                # Regular file entry
                file_rel = clean_line.replace("\\", "/")
                # Normalize relative to repo root if path exists
                full_test = repo_root / file_rel
                if full_test.exists():
                    entry = file_rel
                else:
                    # Check relative to flist location
                    from_flist = flist_path.parent / file_rel
                    if from_flist.exists():
                        entry = os.path.relpath(from_flist, repo_root).replace("\\", "/")
                    else:
                        entry = file_rel

                if entry not in files:
                    files.append(entry)

    return files


def generate_flat_filelist(
    input_flist: Path, output_flist: Path, repo_root: Path, no_header: bool = False
):
    """Parses input_flist and writes the flattened list to output_flist."""
    files = parse_flist(input_flist, repo_root)

    output_flist.parent.mkdir(parents=True, exist_ok=True)
    with open(output_flist, "w", encoding="utf-8", newline="\n") as f:
        if not no_header and input_flist.resolve() != output_flist.resolve():
            f.write(
                f"# Flattened from: {os.path.relpath(input_flist, repo_root).replace(chr(92), '/')}\n\n"
            )
        for file_path in files:
            f.write(f"{file_path}\n")

    print(f"Generated flat file list: {output_flist} ({len(files)} files)")


def main():
    epilog_text = """
Examples:
  # Flatten default filelist (FILE_LISTS/efpga_subsystem.f -> FILE_LISTS/efpga_subsystem_global.f):
  python3 scripts/flatten_filelists.py

  # Flatten a specific filelist using -f or positional argument:
  python3 scripts/flatten_filelists.py -f FILE_LISTS/soc.f -o gemini_workspace/soc_flat.f
  python3 scripts/flatten_filelists.py FILE_LISTS/asic/efpga_subsystem_asic.f -o gemini_workspace/asic_flat.f
"""
    parser = argparse.ArgumentParser(
        prog="python3 scripts/flatten_filelists.py",
        description="CrocoScale SoC — Recursive Filelist Flattener.\n"
                    "Resolves nested -f / -c includes into a single deduplicated flat filelist.",
        epilog=epilog_text,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "input_pos",
        nargs="?",
        default=None,
        metavar="FILELIST",
        help="Input .f filelist path (default: FILE_LISTS/efpga_subsystem.f).",
    )
    parser.add_argument(
        "-f",
        "--filelist",
        dest="input_flag",
        default=None,
        metavar="FILELIST",
        help="Input .f filelist path (alternative flag syntax).",
    )
    parser.add_argument(
        "-o",
        "--output",
        default=None,
        metavar="OUT_FILE",
        help="Output flat filelist path (default: FILE_LISTS/<input_stem>_global.f).",
    )
    parser.add_argument(
        "--repo-root",
        default=None,
        metavar="DIR",
        help="Repository root directory used to resolve relative paths.",
    )
    parser.add_argument(
        "--no-header",
        action="store_true",
        help="Omit the '# Flattened from:' header comment (for clean static flat lists).",
    )
    args = parser.parse_args()

    script_dir = Path(__file__).resolve().parent
    repo_root = Path(args.repo_root).resolve() if args.repo_root else script_dir.parent

    raw_input = args.input_flag or args.input_pos or "FILE_LISTS/efpga_subsystem.f"
    input_path = Path(raw_input)
    if not input_path.is_absolute():
        input_path = repo_root / input_path

    if args.output:
        output_path = Path(args.output)
        if not output_path.is_absolute():
            output_path = repo_root / output_path
    else:
        out_name = f"{input_path.stem}_global.f"
        output_path = repo_root / "FILE_LISTS" / out_name

    generate_flat_filelist(input_path, output_path, repo_root, no_header=args.no_header)


if __name__ == "__main__":
    main()

