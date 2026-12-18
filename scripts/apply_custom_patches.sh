#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "::error::用法: apply_custom_patches.sh <patch-directory> [kernel-Makefile]" >&2
  exit 2
fi

PATCH_DIR="$1"
KERNEL_MAKEFILE="${2:-Makefile}"
[[ -d "$PATCH_DIR" ]] || { echo "::error::自定义补丁目录不存在: $PATCH_DIR" >&2; exit 1; }
[[ -f "$KERNEL_MAKEFILE" ]] || { echo "::error::内核 Makefile 不存在: $KERNEL_MAKEFILE" >&2; exit 1; }

if [[ -z "${SKIP_FAILED_CUSTOM_PATCHES:-}" && -n "${GITHUB_EVENT_PATH:-}" && -f "$GITHUB_EVENT_PATH" ]]; then
  SKIP_FAILED_CUSTOM_PATCHES="$(jq -r '.inputs.skip_failed_custom_patches // false' "$GITHUB_EVENT_PATH")"
fi
SKIP_FAILED_CUSTOM_PATCHES="${SKIP_FAILED_CUSTOM_PATCHES:-false}"

if [[ -z "${CUSTOM_PATCH_SELECTION:-}" && -n "${GITHUB_EVENT_PATH:-}" && -f "$GITHUB_EVENT_PATH" ]]; then
  CUSTOM_PATCH_SELECTION="$(jq -r '.inputs.custom_patch_selection // "all"' "$GITHUB_EVENT_PATH")"
fi
CUSTOM_PATCH_SELECTION="${CUSTOM_PATCH_SELECTION:-all}"

if [[ -z "${APPLY_SELECTED_PATCHES:-}" && -n "${GITHUB_EVENT_PATH:-}" && -f "$GITHUB_EVENT_PATH" ]]; then
  APPLY_SELECTED_PATCHES="$(jq -r '(.inputs.apply_selected_patches // true) | tostring' "$GITHUB_EVENT_PATH")"
fi
APPLY_SELECTED_PATCHES="${APPLY_SELECTED_PATCHES:-true}"

normalize_seq() {
  local s="$1"
  while [[ ${#s} -gt 1 && "$s" == 0* ]]; do s="${s#0}"; done
  printf '%s' "$s"
}

decimal_le() {
  (( ${#1} < ${#2} )) && return 0
  (( ${#1} > ${#2} )) && return 1
  [[ "$1" == "$2" || "$1" < "$2" ]]
}

version_le() {
  [[ "$(printf '%s\n%s\n' "$1" "$2" | LC_ALL=C sort -V | head -n1)" == "$1" ]]
}

version_lt() {
  ! version_le "$2" "$1"
}

version_ranges_overlap() {
  local min_a="$1" max_a="$2" min_b="$3" max_b="$4"
  if [[ "$max_a" != "all" && "$min_b" != "all" ]] && ! version_lt "$min_b" "$max_a"; then
    return 1
  fi
  if [[ "$max_b" != "all" && "$min_a" != "all" ]] && ! version_lt "$min_a" "$max_b"; then
    return 1
  fi
  return 0
}

declare -a SEL_STARTS=() SEL_ENDS=()
SEL_ALL=false
if [[ "$CUSTOM_PATCH_SELECTION" == "all" ]]; then
  SEL_ALL=true
else
  if [[ -z "$CUSTOM_PATCH_SELECTION" || "$CUSTOM_PATCH_SELECTION" == ,* || "$CUSTOM_PATCH_SELECTION" == *, || "$CUSTOM_PATCH_SELECTION" == *,,* || "$CUSTOM_PATCH_SELECTION" == *[[:space:]]* ]]; then
    echo "::error::补丁序号格式无效: $CUSTOM_PATCH_SELECTION" >&2
    exit 2
  fi
  IFS=',' read -r -a SEL_ITEMS <<< "$CUSTOM_PATCH_SELECTION"
  for item in "${SEL_ITEMS[@]}"; do
    if [[ "$item" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      s="$(normalize_seq "${BASH_REMATCH[1]}")"
      e="$(normalize_seq "${BASH_REMATCH[2]}")"
    elif [[ "$item" =~ ^[0-9]+$ ]]; then
      s="$(normalize_seq "$item")"
      e="$s"
    else
      echo "::error::补丁序号格式无效: $item" >&2
      exit 2
    fi
    if ! decimal_le "$s" "$e"; then
      echo "::error::补丁序号范围起始值不能大于结束值: $item" >&2
      exit 2
    fi
    SEL_STARTS+=("$s")
    SEL_ENDS+=("$e")
  done
fi

sequence_is_selected() {
  [[ "$SEL_ALL" == "true" ]] && return 0
  local key idx
  key="$(normalize_seq "$1")"
  for idx in "${!SEL_STARTS[@]}"; do
    if decimal_le "${SEL_STARTS[$idx]}" "$key" && decimal_le "$key" "${SEL_ENDS[$idx]}"; then
      return 0
    fi
  done
  return 1
}

mapfile -d '' -t PATCH_FILES < <(
  find "$PATCH_DIR" -mindepth 1 -maxdepth 1 -type f -name '*.patch' -print0 | LC_ALL=C sort -zV
)
if [[ ${#PATCH_FILES[@]} -eq 0 ]]; then
  echo "自定义补丁目录中没有 .patch 文件，跳过应用。"
  exit 0
fi

CURRENT_VERSION="$(awk '
  $1 == "VERSION" && $2 == "=" { v = $3 }
  $1 == "PATCHLEVEL" && $2 == "=" { p = $3 }
  $1 == "SUBLEVEL" && $2 == "=" { s = $3 }
  END {
    if (v !~ /^[0-9]+$/ || p !~ /^[0-9]+$/ || s !~ /^[0-9]+$/) exit 1
    printf "%s.%s.%s\n", v, p, s
  }
' "$KERNEL_MAKEFILE")" || { echo "::error::无法从内核 Makefile 读取版本号: $KERNEL_MAKEFILE" >&2; exit 1; }

declare -a PATCH_SEQUENCES=() PATCH_MIN_VERSIONS=() PATCH_MAX_VERSIONS=() PATCH_NAMES=()
for PATCH_FILE in "${PATCH_FILES[@]}"; do
  PATCH_NAME="$(basename -- "$PATCH_FILE")"
  if [[ ! "$PATCH_NAME" =~ ^([0-9]+)-(all|[0-9]+\.[0-9]+\.[0-9]+)-(all|[0-9]+\.[0-9]+\.[0-9]+)-(.+)\.patch$ ]]; then
    echo "::error::补丁文件名格式无效，应为 顺序-最低版本-最高版本-名字.patch: $PATCH_NAME" >&2
    exit 1
  fi
  SEQ="$(normalize_seq "${BASH_REMATCH[1]}")"
  MIN_V="${BASH_REMATCH[2]}"
  MAX_V="${BASH_REMATCH[3]}"

  if [[ "$MIN_V" == "all" || "$MAX_V" == "all" ]]; then
    if [[ "$MIN_V" != "all" || "$MAX_V" != "all" ]]; then
      echo "::error::无版本限制时，最低版本和最高版本必须同时填写 all: $PATCH_NAME" >&2
      exit 1
    fi
  elif ! version_lt "$MIN_V" "$MAX_V"; then
    echo "::error::补丁最低版本必须低于最高版本: $PATCH_NAME" >&2
    exit 1
  fi

  for idx in "${!PATCH_SEQUENCES[@]}"; do
    if [[ "${PATCH_SEQUENCES[$idx]}" == "$SEQ" ]] &&
       version_ranges_overlap "${PATCH_MIN_VERSIONS[$idx]}" "${PATCH_MAX_VERSIONS[$idx]}" "$MIN_V" "$MAX_V"; then
      echo "::error::相同顺序号的补丁版本范围存在重叠: ${PATCH_NAMES[$idx]} 与 $PATCH_NAME" >&2
      exit 1
    fi
  done

  PATCH_SEQUENCES+=("$SEQ")
  PATCH_MIN_VERSIONS+=("$MIN_V")
  PATCH_MAX_VERSIONS+=("$MAX_V")
  PATCH_NAMES+=("$PATCH_NAME")
done

echo "当前内核版本: $CURRENT_VERSION | 序号筛选: $CUSTOM_PATCH_SELECTION (apply_selected=$APPLY_SELECTED_PATCHES) | 跳过失败: $SKIP_FAILED_CUSTOM_PATCHES"
echo "发现 ${#PATCH_FILES[@]} 个自定义补丁，已完成文件名、版本范围和顺序检查。"

APPLIED_COUNT=0
ALREADY_PRESENT_COUNT=0
VERSION_SKIPPED_COUNT=0
SEQUENCE_SKIPPED_COUNT=0
FAILED_COUNT=0

for idx in "${!PATCH_FILES[@]}"; do
  PATCH_FILE="${PATCH_FILES[$idx]}"
  PATCH_NAME="${PATCH_NAMES[$idx]}"
  SEQ="${PATCH_SEQUENCES[$idx]}"
  MIN_V="${PATCH_MIN_VERSIONS[$idx]}"
  MAX_V="${PATCH_MAX_VERSIONS[$idx]}"

  if [[ "$MIN_V" != "all" ]] && { ! version_le "$MIN_V" "$CURRENT_VERSION" || ! version_lt "$CURRENT_VERSION" "$MAX_V"; }; then
    echo "跳过（版本范围 $MIN_V <= currentVer < $MAX_V）: $PATCH_NAME"
    VERSION_SKIPPED_COUNT=$((VERSION_SKIPPED_COUNT + 1))
    continue
  fi

  if sequence_is_selected "$SEQ"; then SEQ_SEL=true; else SEQ_SEL=false; fi
  if [[ "$APPLY_SELECTED_PATCHES" == "true" && "$SEQ_SEL" != "true" ]] ||
     [[ "$APPLY_SELECTED_PATCHES" == "false" && "$SEQ_SEL" == "true" ]]; then
    echo "跳过（序号筛选 #$SEQ）: $PATCH_NAME"
    SEQUENCE_SKIPPED_COUNT=$((SEQUENCE_SKIPPED_COUNT + 1))
    continue
  fi

  if patch --batch --reverse --dry-run -p1 < "$PATCH_FILE" >/dev/null 2>&1; then
    echo "✔ 已存在（跳过重复应用）: $PATCH_NAME"
    ALREADY_PRESENT_COUNT=$((ALREADY_PRESENT_COUNT + 1))
    continue
  fi

  echo "::group::✔ 应用自定义补丁: $PATCH_NAME ($MIN_V <= currentVer < $MAX_V)"
  if git apply --verbose "$PATCH_FILE"; then
    APPLIED_COUNT=$((APPLIED_COUNT + 1))
    echo "::endgroup::"
  else
    FAILED_COUNT=$((FAILED_COUNT + 1))
    echo "::endgroup::"
    echo "::group::补丁应用失败：输出涉及的源码文件"
    PATCH_NUMSTAT="$(git apply --numstat "$PATCH_FILE")"
    while IFS=$'\t' read -r added deleted relative_path; do
      [[ -n "$relative_path" ]] || continue
      echo "===== 源码文件开始：$relative_path ====="
      if [[ -f "$relative_path" ]]; then
        nl -ba -- "$relative_path"
      else
        echo "::warning::源码文件不存在，无法打印：$relative_path"
      fi
      echo "===== 源码文件结束：$relative_path ====="
    done <<< "$PATCH_NUMSTAT"
    echo "::endgroup::"
    if [[ "$SKIP_FAILED_CUSTOM_PATCHES" == "true" ]]; then
      echo "::warning::已跳过失败补丁: $PATCH_NAME"
    else
      echo "::error::自定义补丁应用失败: $PATCH_NAME" >&2
      exit 1
    fi
  fi
done

echo "自定义补丁处理完成 | 成功: $APPLIED_COUNT | 已包含: $ALREADY_PRESENT_COUNT | 版本跳过: $VERSION_SKIPPED_COUNT | 序号跳过: $SEQUENCE_SKIPPED_COUNT | 失败: $FAILED_COUNT"
