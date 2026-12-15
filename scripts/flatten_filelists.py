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

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from filelist_utils import parse_flist, write_flist


def generate_flat_filelist(
    input_flist: Path, output_flist: Path, repo_root: Path, no_header: bool = False
):
    """Parses input_flist and writes the flattened list to output_flist."""
    files = parse_flist(input_flist, repo_root)

    header = None
    if not no_header and input_flist.resolve() != output_flist.resolve():
        rel_src = os.path.relpath(input_flist, repo_root).replace("\\", "/")
        header = f"# Flattened from: {rel_src}"

    write_flist(output_flist, files, header=header)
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

