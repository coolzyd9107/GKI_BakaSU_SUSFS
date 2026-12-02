"""把内核版本筛选解析成对应的 GKI 数据文件与矩阵选项。

5.10 / 5.15 各有两套 KMI，同一个内核版本可能只存在于其中一个。
这里负责在 auto 模式下挑选唯一匹配的 KMI，并在版本不存在时给出
可操作的提示，避免错误拖到 prepare-matrix 才以 "not found" 收场。
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

from prepare_matrix import DataError, validate_data

PROJECT_ROOT = Path(__file__).resolve().parents[1]
DATA_DIR = PROJECT_ROOT / "data"

# 单一 KMI 的内核系列
SERIES_ANDROID = {
    "6.1": "android14",
    "6.6": "android15",
    "6.12": "android16",
    "6.18": "android17",
}

# 同时有多个 KMI 的内核系列
DUAL_KMI = {
    "5.10": ("android12", "android13"),
    "5.15": ("android13", "android14"),
}

FILTER_RE = re.compile(r"^(\d+\.\d+)\.(\d+|[xX])$")


class SelectionError(RuntimeError):
    """Raised when the requested kernel version cannot be resolved."""


def _validated(data_file: Path) -> dict:
    if not data_file.is_file():
        raise SelectionError(f"缺少数据文件: {data_file}")
    try:
        data = json.loads(data_file.read_text(encoding="utf-8"))
    except OSError as error:
        raise SelectionError(f"无法读取 {data_file}: {error}") from error
    except json.JSONDecodeError as error:
        raise SelectionError(f"数据文件不是合法 JSON: {data_file}: {error}") from error
    try:
        return validate_data(data, str(data_file))
    except DataError as error:
        raise SelectionError(f"{data_file}: {error}") from error


def _versions(validated: dict) -> list[str]:
    versions = [entry["kernel"] for entry in validated["entries"]]
    if validated["lts"]:
        versions.append(validated["lts"])
    return versions


def has_version(data_file: Path, sublevel: str) -> bool:
    """数据文件不存在或没有该子版本时返回 False。"""
    if not data_file.is_file():
        return False
    return any(
        version.rsplit(".", 1)[1] == sublevel
        for version in _versions(_validated(data_file))
    )


def describe(data_file: Path) -> str:
    """列出最近一个月度目标和 LTS，用于报错提示。"""
    validated = _validated(data_file)
    monthly = [entry for entry in validated["entries"] if entry["date"] != "lts"]
    picks: list[str] = []
    if monthly:
        picks.append(f"{monthly[-1]['kernel']}（{monthly[-1]['date']}）")
    lts = validated["lts"]
    if lts is None:
        legacy = next(
            (entry for entry in validated["entries"] if entry["date"] == "lts"), None
        )
        lts = legacy["kernel"] if legacy else None
    if lts:
        picks.append(f"{lts}（lts）")
    return "、".join(picks) or "无可用版本"


def _dual_kmi_hint(series: str, choices: tuple[str, str]) -> str:
    labels = [choice.replace("android", "Android ") for choice in choices]
    return (
        f"{series} 有 {labels[0]} 和 {labels[1]} 两个 KMI，"
        f"请明确选择 {choices[0]} 或 {choices[1]}"
    )


def resolve(
    kernel_filter: str,
    android_choice: str = "auto",
    data_dir: Path = DATA_DIR,
) -> dict[str, str]:
    """返回 {"data_file": ..., "deduplicate_sublevels": "true"/"false"}。"""
    text = kernel_filter.strip()
    match = FILTER_RE.fullmatch(text)
    if not match:
        raise SelectionError("内核版本格式应为 6.6.66 或 6.6.X")
    series, sublevel = match.group(1), match.group(2)
    wildcard = sublevel.lower() == "x"
    deduplicate = series != "5.10"

    if series in DUAL_KMI:
        choices = DUAL_KMI[series]
        if android_choice != "auto" and android_choice not in choices:
            raise SelectionError(_dual_kmi_hint(series, choices))

        candidates = {
            choice: data_dir / choice / f"{series}.json" for choice in choices
        }
        if android_choice == "auto":
            hits = [
                choice
                for choice, data_file in candidates.items()
                if wildcard or has_version(data_file, sublevel)
            ]
            if len(hits) == 1:
                android_choice = hits[0]
                print(
                    f"::notice::按内核版本自动选择 KMI: {android_choice}",
                    file=sys.stderr,
                )
            elif not hits:
                details = "；".join(
                    f"{choice} 可用 {describe(data_file)}"
                    for choice, data_file in candidates.items()
                )
                raise SelectionError(
                    f"{text} 不在 {series} 的任何 KMI 数据中：{details}"
                )
            else:
                raise SelectionError(
                    f"{text} 同时存在于 {' 和 '.join(hits)}，请明确选择 KMI"
                )

        data_file = candidates[android_choice]
        if not wildcard and not has_version(data_file, sublevel):
            owners = [
                choice
                for choice, path in candidates.items()
                if choice != android_choice and has_version(path, sublevel)
            ]
            hint = (
                f"；它属于 {owners[0]}，请把 KMI 改为 {owners[0]}（或设为 auto）"
                if owners
                else ""
            )
            raise SelectionError(
                f"{text} 不在 {android_choice} 的数据中{hint}。"
                f"{android_choice} 可用：{describe(data_file)}"
            )
    else:
        android_version = SERIES_ANDROID.get(series)
        if android_version is None:
            raise SelectionError(f"不支持的内核系列: {series}")
        if android_choice not in ("auto", android_version):
            print(
                f"::notice::{series} 固定使用 {android_version}，"
                f"已忽略 KMI 选择 {android_choice}",
                file=sys.stderr,
            )
        data_file = data_dir / android_version / f"{series}.json"
        if not wildcard and not has_version(data_file, sublevel):
            raise SelectionError(
                f"{text} 不在 {android_version} 的数据中。"
                f"可用：{describe(data_file)}"
            )

    _validated(data_file)
    try:
        relative = data_file.resolve().relative_to(PROJECT_ROOT)
    except ValueError:
        relative = data_file
    return {
        "data_file": str(relative),
        "deduplicate_sublevels": "true" if deduplicate else "false",
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel_filter", help="如 6.6.66 或 6.6.X")
    parser.add_argument("android_choice", nargs="?", default="auto")
    parser.add_argument("--data-dir", type=Path, default=DATA_DIR)
    args = parser.parse_args()

    try:
        selection = resolve(args.kernel_filter, args.android_choice, args.data_dir)
    except SelectionError as error:
        print(f"::error::{error}")
        return 1

    for key, value in selection.items():
        print(f"{key}={value}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
