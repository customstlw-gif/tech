#!/usr/bin/env bash
# Snowflake 構造チェック：2つのスナップショットを比較（sf_struct_check.py compare のラッパー）
#   例) ./Tool_SF_struct_compare.sh snap/before snap/after -o snap/compare_report.txt
#   終了コード 0=差分なし 1=差分あり 2=エラー
set -euo pipefail
cd "$(dirname "$0")"
exec python3 sf_struct_check.py compare "$@"
