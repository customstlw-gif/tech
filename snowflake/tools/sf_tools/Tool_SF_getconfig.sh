#!/usr/bin/env bash
# Snowflake 構成情報 一括取得（sf_getconfig.py のラッパー）
#   例) ./Tool_SF_getconfig.sh -c prd                 # 全カテゴリ
#       ./Tool_SF_getconfig.sh -c prd table priv      # 定義書と権限だけ
#   出力: ./output/yyyymmdd/{objects,ddl,table_definitions,privileges,settings,logs}
set -euo pipefail
cd "$(dirname "$0")"
exec python3 sf_getconfig.py "$@"
