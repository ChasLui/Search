#!/usr/bin/env python3
"""Preserve SwiftPM incremental build validity across CI cache restores.

GitHub Actions checkout gives every file the current timestamp, which causes
SwiftPM/llbuild to recompile unchanged files even when `.build` is restored
from cache. This script records `(sha256, mtime_ns)` for tracked Swift/C/resource
inputs after a build (`save`) and restores the cached mtime ONLY for files whose
content SHA-256 matches identically (`restore`). Changed or new files keep their
fresh checkout mtime so SwiftPM always recompiles them and their dependents.
"""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = ROOT / ".build" / ".ci-mtimes.json"
INPUT_ROOTS = (
    "Package.swift",
    "Sources/CSRP",
    "Sources/SearchPluginAPI",
    "Sources/Search",
    "Tests/NoWindows",
    "Tests/SearchTests",
)


def iter_input_files() -> list[Path]:
    files: list[Path] = []
    for rel in INPUT_ROOTS:
        p = ROOT / rel
        if p.is_file():
            files.append(p)
        elif p.is_dir():
            for child in sorted(p.rglob("*")):
                if child.is_file():
                    files.append(child)
    return files


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(1 << 16):
            h.update(chunk)
    return h.hexdigest()


def swift_version() -> str:
    return subprocess.check_output(
        ["swift", "--version"], stderr=subprocess.DEVNULL, text=True
    ).strip()


def save() -> int:
    MANIFEST.parent.mkdir(parents=True, exist_ok=True)
    entries = {}
    for p in iter_input_files():
        rel = p.relative_to(ROOT).as_posix()
        st = p.stat()
        entries[rel] = {
            "sha256": sha256_file(p),
            "mtime_ns": st.st_mtime_ns,
        }
    data = {
        "cwd": str(ROOT),
        "swift_version": swift_version(),
        "files": entries,
    }
    MANIFEST.write_text(json.dumps(data, separators=(",", ":")))
    print(f"Saved mtimes for {len(entries)} input files to {MANIFEST.relative_to(ROOT)}", flush=True)
    return 0


def restore() -> int:
    if not MANIFEST.is_file():
        print("No cached mtime manifest; full build expected.", flush=True)
        return 0
    try:
        data = json.loads(MANIFEST.read_text())
    except Exception as exc:
        print(f"Ignoring unreadable mtime manifest: {exc}", flush=True)
        return 0
    if data.get("cwd") != str(ROOT) or data.get("swift_version") != swift_version():
        print("Cached build environment changed; skipping mtime restore.", flush=True)
        return 0
    cached = data.get("files", {})
    restored = 0
    changed = 0
    for p in iter_input_files():
        rel = p.relative_to(ROOT).as_posix()
        entry = cached.get(rel)
        if entry and entry.get("sha256") == sha256_file(p):
            mtime_ns = int(entry["mtime_ns"])
            os.utime(p, ns=(mtime_ns, mtime_ns))
            restored += 1
        else:
            changed += 1
    print(f"Restored mtimes for {restored} unchanged files ({changed} changed/new).", flush=True)
    return 0


def main() -> int:
    if len(sys.argv) != 2 or sys.argv[1] not in ("save", "restore"):
        print(f"Usage: {sys.argv[0]} save|restore", file=sys.stderr)
        return 2
    return save() if sys.argv[1] == "save" else restore()


if __name__ == "__main__":
    sys.exit(main())
