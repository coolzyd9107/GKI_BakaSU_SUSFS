"""Checks for resolving a kernel version to a GKI data file."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))

import select_target  # noqa: E402


def write_data(root: Path, android: str, kernel: str,
               entries: list[tuple[str, str]], lts: str | None = None) -> Path:
    path = root / android / f"{kernel}.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    data = {
        "android_version": android,
        "kernel_version": kernel,
        "entries": [{"date": date, "kernel": version} for date, version in entries],
    }
    if lts is not None:
        data["lts"] = lts
    path.write_text(json.dumps(data), encoding="utf-8")
    return path


class SelectTargetTests(unittest.TestCase):
    def setUp(self) -> None:
        self._temp = tempfile.TemporaryDirectory()
        self.root = Path(self._temp.name)
        write_data(self.root, "android12", "5.10",
                   [("2026-10", "5.10.269")], lts="5.10.275")
        write_data(self.root, "android13", "5.10",
                   [("2026-10", "5.10.269")], lts="5.10.274")
        write_data(self.root, "android13", "5.15",
                   [("2026-09", "5.15.223")], lts="5.15.227")
        write_data(self.root, "android14", "5.15",
                   [("2026-10", "5.15.216")], lts="5.15.226")
        write_data(self.root, "android15", "6.6",
                   [("2026-11", "6.6.160")], lts="6.6.163")
        write_data(self.root, "android17", "6.18",
                   [("2026-12", "6.18.39")], lts="6.18.66")

    def tearDown(self) -> None:
        self._temp.cleanup()

    def test_single_kmi_series_maps_automatically(self) -> None:
        selection = select_target.resolve("6.18.66", "auto", self.root)
        self.assertEqual(selection["data_file"], str(self.root / "android17" / "6.18.json"))
        self.assertEqual(selection["deduplicate_sublevels"], "true")

    def test_6x_ignores_stale_kmi_choice(self) -> None:
        selection = select_target.resolve("6.6.163", "android13", self.root)
        self.assertEqual(selection["data_file"], str(self.root / "android15" / "6.6.json"))

    def test_auto_picks_the_only_kmi_with_the_version(self) -> None:
        selection = select_target.resolve("5.15.226", "auto", self.root)
        self.assertEqual(selection["data_file"], str(self.root / "android14" / "5.15.json"))

    def test_explicit_wrong_kmi_reports_the_owner(self) -> None:
        with self.assertRaises(select_target.SelectionError) as raised:
            select_target.resolve("5.15.226", "android13", self.root)
        message = str(raised.exception)
        self.assertIn("不在 android13", message)
        self.assertIn("它属于 android14", message)
        self.assertIn("5.15.227", message)

    def test_auto_rejects_version_present_in_both_kmi(self) -> None:
        write_data(self.root, "android14", "5.15",
                   [("2026-10", "5.15.223")], lts="5.15.226")
        with self.assertRaises(select_target.SelectionError) as raised:
            select_target.resolve("5.15.223", "auto", self.root)
        self.assertIn("同时存在", str(raised.exception))

    def test_auto_wildcard_needs_explicit_kmi(self) -> None:
        with self.assertRaises(select_target.SelectionError) as raised:
            select_target.resolve("5.15.X", "auto", self.root)
        self.assertIn("请明确选择 KMI", str(raised.exception))

    def test_explicit_kmi_accepts_wildcard(self) -> None:
        selection = select_target.resolve("5.15.X", "android13", self.root)
        self.assertEqual(selection["data_file"], str(self.root / "android13" / "5.15.json"))

    def test_missing_version_lists_available_versions(self) -> None:
        with self.assertRaises(select_target.SelectionError) as raised:
            select_target.resolve("5.15.999", "android13", self.root)
        message = str(raised.exception)
        self.assertIn("5.15.999", message)
        self.assertIn("5.15.227", message)

    def test_510_keeps_monthly_targets(self) -> None:
        selection = select_target.resolve("5.10.275", "auto", self.root)
        self.assertEqual(selection["data_file"], str(self.root / "android12" / "5.10.json"))
        self.assertEqual(selection["deduplicate_sublevels"], "false")

    def test_invalid_format_is_rejected(self) -> None:
        with self.assertRaises(select_target.SelectionError) as raised:
            select_target.resolve("5.15", "auto", self.root)
        self.assertIn("6.6.66 或 6.6.X", str(raised.exception))

    def test_unsupported_series_is_rejected(self) -> None:
        with self.assertRaises(select_target.SelectionError) as raised:
            select_target.resolve("7.0.1", "auto", self.root)
        self.assertIn("不支持的内核系列", str(raised.exception))


if __name__ == "__main__":
    unittest.main()
