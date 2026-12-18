#!/usr/bin/env bash
# Snowflake 構造チェック：スナップショット取得（sf_struct_check.py snapshot のラッパー）
#   例) ./Tool_SF_struct_snapshot.sh -c prd -d SAMPLE_DB -r -p -o snap/before
set -euo pipefail
cd "$(dirname "$0")"
exec python3 sf_struct_check.py snapshot "$@"
