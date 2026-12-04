#!/usr/bin/env python3
"""Unit tests for scripts/check_file_sizes.py."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest


def _load_module():
    script_path = Path(__file__).resolve().parent / "check_file_sizes.py"
    spec = importlib.util.spec_from_file_location("check_file_sizes", script_path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


MOD = _load_module()


class CheckFileSizesTest(unittest.TestCase):
    def test_passes_when_all_files_within_ceiling_and_baseline(self) -> None:
        counts = {
            "flutter_app/lib/a.dart": 400,
            "flutter_app/lib/legacy.dart": 1200,
        }
        baseline = {"flutter_app/lib/legacy.dart": 1200}
        self.assertEqual(MOD.check_files(counts, baseline, max_lines=850), [])

    def test_rejects_new_file_exceeding_ceiling(self) -> None:
        counts = {"flutter_app/lib/huge.dart": 900}
        violations = MOD.check_files(counts, {}, max_lines=850)
        self.assertEqual(len(violations), 1)
        self.assertIn("CEILING EXCEEDED", violations[0])

    def test_rejects_grandfathered_file_that_grows(self) -> None:
        counts = {"flutter_app/lib/legacy.dart": 1201}
        baseline = {"flutter_app/lib/legacy.dart": 1200}
        violations = MOD.check_files(counts, baseline, max_lines=850)
        self.assertEqual(len(violations), 1)
        self.assertIn("RATCHET EXCEEDED", violations[0])

    def test_rejects_stale_baseline_for_missing_or_shrunk_files(self) -> None:
        counts = {"flutter_app/lib/now_small.dart": 600}
        baseline = {
            "flutter_app/lib/now_small.dart": 1000,
            "flutter_app/lib/deleted.dart": 1100,
        }
        violations = MOD.check_files(counts, baseline, max_lines=850)
        self.assertEqual(len(violations), 2)
        self.assertTrue(all("STALE BASELINE" in v for v in violations))

    def test_tightened_baseline_shrinks_and_never_expands(self) -> None:
        counts = {
            "flutter_app/lib/shrunk.dart": 900,
            "flutter_app/lib/grew.dart": 1500,
            "flutter_app/lib/below.dart": 500,
            "flutter_app/lib/new_big.dart": 950,
        }
        existing = {
            "flutter_app/lib/shrunk.dart": 1000,
            "flutter_app/lib/grew.dart": 1400,
            "flutter_app/lib/below.dart": 900,
        }
        updated = MOD.compute_tightened_baseline(
            counts, existing, max_lines=850, allow_new=False
        )
        self.assertEqual(
            updated,
            {
                "flutter_app/lib/shrunk.dart": 900,
                "flutter_app/lib/grew.dart": 1400,
            },
        )

    def test_end_to_end_cli_on_temp_repo(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dart_dir = root / "flutter_app" / "lib"
            dart_dir.mkdir(parents=True)
            (dart_dir / "small.dart").write_text("void main() {}\n" * 10, encoding="utf-8")
            (dart_dir / "big.dart").write_text("void f() {}\n" * 900, encoding="utf-8")
            baseline = root / "scripts" / "file_size_baseline.json"
            baseline.parent.mkdir(parents=True)

            # Without baseline, fails on big.dart
            self.assertEqual(
                MOD.main(["--repo-root", str(root), "--baseline", str(baseline)]),
                1,
            )
            # Init baseline -> passes
            self.assertEqual(
                MOD.main(
                    ["--repo-root", str(root), "--baseline", str(baseline), "--init-baseline"]
                ),
                0,
            )
            self.assertEqual(
                MOD.main(["--repo-root", str(root), "--baseline", str(baseline)]),
                0,
            )


if __name__ == "__main__":
    unittest.main()
