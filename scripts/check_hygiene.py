#!/usr/bin/env python3
"""Repository hygiene & doc-link gate for CoreKernel-O2 (adapted from simple_serdes_fork1)."""
from __future__ import annotations

import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

FORBIDDEN_PATH_RE = re.compile(r"/home/[A-Za-z0-9_.-]+/")
BAD_TRACKED_EXTS = {".gds", ".def", ".spef", ".ext", ".fsdb", ".vpd", ".vcd", ".elf", ".dtb", ".so", ".o"}
MD_LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")


def tracked_files() -> list[Path]:
    out = subprocess.check_output(["git", "ls-files"], cwd=ROOT, text=True)
    return [ROOT / line for line in out.splitlines() if line.strip()]


def main() -> int:
    errors: list[str] = []
    files = tracked_files()

    for p in files:
        if not p.exists():
            continue
        rel = p.relative_to(ROOT).as_posix()
        if p.suffix.lower() in BAD_TRACKED_EXTS:
            errors.append(f"[binary-in-git] {rel}")
            continue
        if rel.startswith("scripts/check_hygiene.py"):
            continue
        try:
            text = p.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue

        # 1. No hardcoded workstation home paths
        for idx, line in enumerate(text.splitlines(), 1):
            if FORBIDDEN_PATH_RE.search(line):
                errors.append(f"[hardcoded-path] {rel}:{idx}: {line.strip()[:100]}")

        # 2. Markdown relative link integrity
        if p.suffix.lower() == ".md":
            for m in MD_LINK_RE.finditer(text):
                target = m.group(1).strip()
                if target.startswith(("http://", "https://", "mailto:", "#", "file://")):
                    continue
                target_no_anchor = target.split("#", 1)[0]
                if not target_no_anchor:
                    continue
                resolved = (p.parent / target_no_anchor).resolve()
                if not resolved.exists():
                    errors.append(f"[broken-link] {rel} -> {target}")

    if errors:
        print(f"HYGIENE FAIL ({len(errors)} issue(s)):")
        for e in errors[:50]:
            print("  " + e)
        return 1
    print(f"HYGIENE PASS ({len(files)} tracked files checked: 0 hardcoded paths, 0 bad binaries, 0 broken links)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
