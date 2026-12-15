#!/usr/bin/env python3
"""
scripts/filelist_utils.py

Shared HDL filelist (.f / .flist) parsing and writing helpers used across
build, simulation, export, and backend scripts.
"""

import os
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
            clean_line = line.strip().rstrip("\r\n")
            if not clean_line or clean_line.startswith("#") or clean_line.startswith("//"):
                continue

            parts = clean_line.split()
            if parts[0] in ("-f", "-c"):
                if len(parts) < 2:
                    continue
                sub_name = parts[1]

                # Resolve include relative to current flist dir, FILE_LISTS, FILE_LISTS/internal, then repo root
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
                file_rel = clean_line.replace("\\", "/")
                full_test = repo_root / file_rel
                if full_test.exists():
                    entry = file_rel
                else:
                    from_flist = flist_path.parent / file_rel
                    if from_flist.exists():
                        entry = os.path.relpath(from_flist, repo_root).replace("\\", "/")
                    else:
                        entry = file_rel

                if entry not in files:
                    files.append(entry)

    return files


def write_flist(output_flist: Path, files: list[str], header: str = None) -> None:
    """Writes a deduplicated filelist with Unix LF endings."""
    output_flist.parent.mkdir(parents=True, exist_ok=True)
    with open(output_flist, "w", encoding="utf-8", newline="\n") as f:
        if header:
            f.write(header.rstrip("\n") + "\n\n")
        for file_path in files:
            f.write(f"{file_path}\n")
