#!/usr/bin/env python3
"""Validation script: compare Event-Horizon Zig sources against pearl sources.

Builds an inverted index of normalized code lines from pearl, then scores
every Event-Horizon file by how many of its distinctive lines appear in each
pearl file. Reports the best matches so manual review can confirm or rule out
copying.
"""
import os
import re
from collections import defaultdict

EH = "/home/zoey/Projects/pearl/.cache/eh-audit/Event-Horizon"
PEARL = "/home/zoey/Projects/pearl"

SKIP_DIRS = {".git", ".zig-cache", "zig-out", "third_party", "subprojects",
             ".cache", "node_modules", "__pycache__", "artifacts"}


def zig_files(root):
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for f in filenames:
            if f.endswith(".zig"):
                yield os.path.join(dirpath, f)


def norm_lines(path):
    """Distinctive normalized lines: strip comments/whitespace, keep meaty ones."""
    out = []
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError:
        return out
    for raw in text.splitlines():
        line = raw.split("//")[0].strip()
        line = re.sub(r"\s+", " ", line)
        if len(line) < 25:
            continue
        if line.startswith(("//!", "///", "#", "*")):
            continue
        out.append(line)
    return out


def main():
    # Index pearl lines -> set of files. Ignore lines that are ubiquitous
    # boilerplate (appear in > 15 pearl files) so scores reflect distinctive code.
    index = defaultdict(set)
    pearl_lines = {}
    for p in zig_files(PEARL):
        lines = set(norm_lines(p))
        pearl_lines[p] = lines
        for ln in lines:
            index[ln].add(p)
    ubiquitous = {ln for ln, files in index.items() if len(files) > 15}

    results = []
    for e in zig_files(EH):
        lines = set(norm_lines(e))
        if not lines:
            continue
        distinctive = lines - ubiquitous
        if not distinctive:
            continue
        hits = defaultdict(int)
        for ln in distinctive:
            for p in index.get(ln, ()):
                hits[p] += 1
        if not hits:
            continue
        best = max(hits.items(), key=lambda kv: kv[1])
        p, n = best
        # containment: fraction of EH file's distinctive lines found in that pearl file
        score = n / len(distinctive)
        results.append((score, n, len(distinctive), e, p))

    results.sort(reverse=True)
    print(f"{'score':>6} {'hits':>5} {'lines':>6}  event-horizon file -> pearl file")
    for score, n, total, e, p in results[:40]:
        print(f"{score:6.3f} {n:5d} {total:6d}  {os.path.relpath(e, EH)} -> {os.path.relpath(p, PEARL)}")

    # Also: exact whole-file matches after normalization
    print("\nExact normalized-file matches:")
    pearl_sigs = {}
    for p, lines in pearl_lines.items():
        sig = "\n".join(sorted(lines))
        pearl_sigs.setdefault(sig, []).append(p)
    found = 0
    for e in zig_files(EH):
        lines = set(norm_lines(e))
        if not lines:
            continue
        sig = "\n".join(sorted(lines))
        if sig in pearl_sigs:
            found += 1
            print(" ", os.path.relpath(e, EH), "==", pearl_sigs[sig])
    if not found:
        print("  none")


if __name__ == "__main__":
    main()
