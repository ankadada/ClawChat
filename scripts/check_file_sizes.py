#!/usr/bin/env python3
"""Enforce single-file line-count ceilings and legacy ratchet baselines.

Every Dart file under `flutter_app/lib/` and Kotlin file under
`flutter_app/android/app/src/main/kotlin/` must stay at or below `--max-lines`
(default: 850). Pre-existing large files recorded in
`scripts/file_size_baseline.json` are grandfathered under a strict ratchet:
they may shrink or remain equal, never grow. Stale baseline entries (deleted
files or files already under the ceiling) fail the check so the baseline stays
tight.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys


DEFAULT_MAX_LINES = 850
SCAN_ROOTS = (
    ("flutter_app/lib", "*.dart"),
    ("flutter_app/android/app/src/main/kotlin", "*.kt"),
)


def count_lines(path: Path) -> int:
    text = path.read_text(encoding="utf-8")
    if not text:
        return 0
    return len(text.splitlines())


def collect_source_files(repo_root: Path) -> dict[str, int]:
    counts: dict[str, int] = {}
    for rel_root, pattern in SCAN_ROOTS:
        root = repo_root / rel_root
        if not root.exists():
            continue
        for file_path in sorted(root.rglob(pattern)):
            if file_path.is_file():
                rel = file_path.relative_to(repo_root).as_posix()
                counts[rel] = count_lines(file_path)
    return counts


def load_baseline(path: Path) -> dict[str, int]:
    if not path.exists():
        return {}
    raw = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise ValueError(f"baseline {path} must be a JSON object")
    out: dict[str, int] = {}
    for k, v in raw.items():
        if not isinstance(k, str) or not isinstance(v, int) or isinstance(v, bool) or v <= 0:
            raise ValueError(f"invalid baseline entry: {k!r}: {v!r}")
        out[k] = v
    return out


def check_files(
    counts: dict[str, int],
    baseline: dict[str, int],
    *,
    max_lines: int = DEFAULT_MAX_LINES,
) -> list[str]:
    violations: list[str] = []

    for rel, limit in sorted(baseline.items()):
        if rel not in counts:
            violations.append(
                f"STALE BASELINE: {rel} no longer exists; remove it from file_size_baseline.json"
            )
        elif counts[rel] <= max_lines:
            violations.append(
                f"STALE BASELINE: {rel} is now {counts[rel]} lines (<= {max_lines}); "
                "remove it from file_size_baseline.json"
            )
        elif counts[rel] > limit:
            violations.append(
                f"RATCHET EXCEEDED: {rel} grew to {counts[rel]} lines "
                f"(baseline cap: {limit}). Split new code into a focused module."
            )

    for rel, actual in sorted(counts.items()):
        if rel in baseline:
            continue
        if actual > max_lines:
            violations.append(
                f"CEILING EXCEEDED: {rel} is {actual} lines (limit: {max_lines}). "
                "Split into smaller cohesive files."
            )

    return violations


def compute_tightened_baseline(
    counts: dict[str, int],
    existing: dict[str, int],
    *,
    max_lines: int = DEFAULT_MAX_LINES,
    allow_new: bool = False,
) -> dict[str, int]:
    updated: dict[str, int] = {}
    for rel, actual in sorted(counts.items()):
        if actual <= max_lines:
            continue
        if rel in existing:
            updated[rel] = min(existing[rel], actual)
        elif allow_new:
            updated[rel] = actual
    return updated


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
    )
    parser.add_argument(
        "--baseline",
        type=Path,
        default=None,
        help="Path to file_size_baseline.json (default: <repo-root>/scripts/file_size_baseline.json)",
    )
    parser.add_argument(
        "--max-lines",
        type=int,
        default=DEFAULT_MAX_LINES,
    )
    parser.add_argument(
        "--update-baseline",
        action="store_true",
        help="Tighten existing baseline entries (shrink-only) and remove resolved entries.",
    )
    parser.add_argument(
        "--init-baseline",
        action="store_true",
        help="Initialize baseline from all current files exceeding --max-lines.",
    )
    args = parser.parse_args(argv)

    repo_root: Path = args.repo_root.resolve()
    baseline_path: Path = (
        args.baseline.resolve()
        if args.baseline is not None
        else repo_root / "scripts" / "file_size_baseline.json"
    )
    counts = collect_source_files(repo_root)
    existing = load_baseline(baseline_path) if baseline_path.exists() else {}

    if args.init_baseline or args.update_baseline:
        updated = compute_tightened_baseline(
            counts,
            existing,
            max_lines=args.max_lines,
            allow_new=args.init_baseline,
        )
        baseline_path.write_text(
            json.dumps(updated, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        print(f"Updated baseline ({len(updated)} grandfathered files): {baseline_path}")
        return 0

    violations = check_files(counts, existing, max_lines=args.max_lines)
    if violations:
        print(f"FAIL: {len(violations)} file-size guardrail violation(s):", file=sys.stderr)
        for v in violations:
            print(f"  - {v}", file=sys.stderr)
        return 1

    print(
        f"PASS: checked {len(counts)} Dart/Kotlin source files "
        f"(ceiling={args.max_lines}, grandfathered={len(existing)})."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
