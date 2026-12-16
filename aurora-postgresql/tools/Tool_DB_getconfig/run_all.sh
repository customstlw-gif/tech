#!/usr/bin/env bash
# =============================================================================
#  run_all.sh  構成情報の一括取得（01〜06 を順に実行）
# -----------------------------------------------------------------------------
#  使い方 : ./run_all.sh            … 01〜06 をすべて実行
#           ./run_all.sh 3 4        … 指定した番号のみ実行
#  ここで定義した設定は環境変数として各スクリプトに引き継がれる
#  （個々のスクリプトの設定欄より優先される）
#  終了コード: 0 = 全件成功 / 1 = 一部失敗 / 2 = 設定・接続エラー
# =============================================================================
set -u
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# -----------------------------------------------------------------------------
# 設定（同名の環境変数が設定されていればそちらを優先）
# -----------------------------------------------------------------------------
# AWS（01, 05）
export AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-ap-northeast-1}}"
export AWS_PROFILE="${AWS_PROFILE:-}"
export CLUSTER_ID="${CLUSTER_ID:-}"                    # 例: sample-aurora-cluster

# DB 接続先（02, 03, 04, 06）… libpq 環境変数
export PGHOST="${PGHOST:-}"                            # 例: sample.cluster-ro-xxxx.ap-northeast-1.rds.amazonaws.com
export PGPORT="${PGPORT:-5432}"
export PGDATABASE="${PGDATABASE:-}"                    # 例: sample_db
export PGUSER="${PGUSER:-}"                            # 例: postgres
export PGSSLMODE="${PGSSLMODE:-verify-full}"
export PGSSLROOTCERT="${PGSSLROOTCERT:-${BASE_DIR}/certs/global-bundle.pem}"
# 認証（パスワードはここに書かない）
#   既定: ~/.pgpass / PG_IAM_AUTH=yes: IAM 認証 / PG_SECRET_ID: Secrets Manager
export PG_IAM_AUTH="${PG_IAM_AUTH:-no}"
export PG_SECRET_ID="${PG_SECRET_ID:-}"

# 出力
export OUTPUT_DIR="${OUTPUT_DIR:-output}"              # 相対パスはスクリプト格納先から
export RUN_DATE="${RUN_DATE:-$(date +%Y%m%d)}"         # 日付ディレクトリ（実行中に日付が変わっても揃える）
export CSV_BOM="${CSV_BOM:-no}"

# 取得対象
export TARGET_DBS="${TARGET_DBS:-${PGDATABASE}}"       # ALL = 接続可能な全 DB
export TARGET_SCHEMAS="${TARGET_SCHEMAS:-}"
export EXCLUDE_SCHEMAS="${EXCLUDE_SCHEMAS:-}"
export DB_HOSTS="${DB_HOSTS:-${PGHOST}}"               # 06: 設定値を取得するインスタンスのエンドポイント
# -----------------------------------------------------------------------------

STEPS=(
  "01_aws_config_export.sh|2-1〜2-3 AWS 側の設定（JSON）"
  "02_ddl_roles_export.sh|2-3 DDL・ロール定義"
  "03_table_definitions.sh|2-4 テーブル・カラム定義書"
  "04_privileges.sh|2-5 権限構成"
  "05_aws_parameter_groups.sh|2-6 パラメータグループの設定値"
  "06_db_settings_version.sh|2-6 DB 内の設定値・バージョン"
)

selected=("$@")
rc_all=0
summary=()
for i in "${!STEPS[@]}"; do
  no=$((i + 1))
  if (( ${#selected[@]} > 0 )); then
    hit=0
    for s in "${selected[@]}"; do [[ "$((10#$s))" == "$no" ]] && hit=1; done
    (( hit )) || continue
  fi
  script="${STEPS[$i]%%|*}"
  label="${STEPS[$i]#*|}"
  echo
  echo "################ [${no}/${#STEPS[@]}] ${label}  (${script})"
  bash "${BASE_DIR}/${script}"
  rc=$?
  case $rc in
    0) result="OK" ;;
    1) result="一部失敗" ;;
    *) result="エラー(rc=${rc})" ;;
  esac
  summary+=("$(printf '%-28s %-34s %s' "$script" "$label" "$result")")
  (( rc > rc_all )) && rc_all=$rc
done

echo
case "$OUTPUT_DIR" in /*) out_root="$OUTPUT_DIR" ;; *) out_root="${BASE_DIR}/${OUTPUT_DIR}" ;; esac
echo "================ 実行結果  出力先: ${out_root}/${RUN_DATE}"
printf '%s\n' "${summary[@]}"
exit "$rc_all"
