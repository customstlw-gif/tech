#!/usr/bin/env bash
# =============================================================================
#  Tool_DB_getconfig_run_all.sh  構成情報の一括取得（Tool_DB_getconfig_*.sh を順に実行）
# -----------------------------------------------------------------------------
#  使い方 : ./Tool_DB_getconfig_run_all.sh                … すべて実行
#           ./Tool_DB_getconfig_run_all.sh table priv     … 指定したものだけ実行
#
#    引数        実行するスクリプト                      取得内容
#    aws         Tool_DB_getconfig_aws.sh              2-1〜2-3, 2-6 AWS 側の設定・パラメータグループ
#    ddl         Tool_DB_getconfig_ddl_roles.sh        2-3 DDL・ロール定義
#    table       Tool_DB_getconfig_table_def.sh        2-4 テーブル・カラム定義書
#    priv        Tool_DB_getconfig_privileges.sh       2-5 権限構成
#    settings    Tool_DB_getconfig_settings.sh         2-6 DB 内の設定値・バージョン
#    （ddl_roles / table_def / privileges のようにファイル名の末尾でも指定可）
#    実行順は引数の順番によらず上の表の順。
#
#  ここで定義した設定は環境変数として各スクリプトに引き継がれる
#  （個々のスクリプトの設定欄より優先される）
#  終了コード: 0 = 全件成功 / 1 = 一部失敗 / 2 = 設定・接続・引数エラー
# =============================================================================
set -u
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# -----------------------------------------------------------------------------
# 設定（同名の環境変数が設定されていればそちらを優先）
# -----------------------------------------------------------------------------
# AWS（aws）
export AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-ap-northeast-1}}"
export AWS_PROFILE="${AWS_PROFILE:-}"
export CLUSTER_ID="${CLUSTER_ID:-}"                    # 例: sample-aurora-cluster

# DB 接続先（ddl, table, priv, settings）… libpq 環境変数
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
export DB_HOSTS="${DB_HOSTS:-${PGHOST}}"               # settings: 設定値を取得するインスタンスのエンドポイント
# -----------------------------------------------------------------------------

# 引数名|別名|スクリプト|取得内容
STEPS=(
  "aws|aws|Tool_DB_getconfig_aws.sh|2-1〜2-3, 2-6 AWS 側の設定・パラメータグループ"
  "ddl|ddl_roles|Tool_DB_getconfig_ddl_roles.sh|2-3 DDL・ロール定義"
  "table|table_def|Tool_DB_getconfig_table_def.sh|2-4 テーブル・カラム定義書"
  "priv|privileges|Tool_DB_getconfig_privileges.sh|2-5 権限構成"
  "settings|settings|Tool_DB_getconfig_settings.sh|2-6 DB 内の設定値・バージョン"
)

usage() {
  echo "使い方: $(basename "$0") [aws] [ddl] [table] [priv] [settings]   （省略時はすべて）" >&2
}

# 引数の検証（不明な引数があれば何も実行せずに終了）
declare -A want=()
for arg in "$@"; do
  case "$arg" in -h|--help) usage; exit 0 ;; esac
  found=0
  for st in "${STEPS[@]}"; do
    IFS='|' read -r key alias _ _ <<<"$st"
    if [[ "$arg" == "$key" || "$arg" == "$alias" ]]; then want[$key]=1; found=1; fi
  done
  if (( ! found )); then
    echo "不明な引数です: ${arg}" >&2
    usage
    exit 2
  fi
done

rc_all=0
summary=()
n=0
for st in "${STEPS[@]}"; do
  IFS='|' read -r key _ script label <<<"$st"
  if (( $# > 0 )) && [[ -z "${want[$key]:-}" ]]; then continue; fi
  n=$((n + 1))
  echo
  echo "################ [${key}] ${label}  (${script})"
  bash "${BASE_DIR}/${script}"
  rc=$?
  case $rc in
    0) result="OK" ;;
    1) result="一部失敗" ;;
    *) result="エラー(rc=${rc})" ;;
  esac
  summary+=("$(printf '%-9s %-34s %-44s %s' "$key" "$script" "$label" "$result")")
  (( rc > rc_all )) && rc_all=$rc
done

echo
case "$OUTPUT_DIR" in /*) out_root="$OUTPUT_DIR" ;; *) out_root="${BASE_DIR}/${OUTPUT_DIR}" ;; esac
echo "================ 実行結果  出力先: ${out_root}/${RUN_DATE}"
printf '%s\n' "${summary[@]}"
exit "$rc_all"
