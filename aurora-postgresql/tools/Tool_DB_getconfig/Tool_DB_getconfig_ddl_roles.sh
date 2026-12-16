#!/usr/bin/env bash
# =============================================================================
#  Tool_DB_getconfig_ddl_roles.sh
#  運用コマンド リファレンス 2-3: DDL（スキーマ定義）とロール定義の出力
# -----------------------------------------------------------------------------
#  出力先 : <スクリプト格納先>/<OUTPUT_DIR>/<yyyymmdd>/ddl/
#  使い方 : ./Tool_DB_getconfig_ddl_roles.sh
#           設定は下の「設定」欄を編集するか、同名の環境変数で上書きする
#  前提   : pg_dump / pg_dumpall のメジャー版 >= Aurora のメジャー版
#           データは出力しない（--schema-only）。ロールのパスワードは出力しない
# =============================================================================
set -u
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# -----------------------------------------------------------------------------
# 設定（同名の環境変数が設定されていればそちらを優先）
# -----------------------------------------------------------------------------
# 接続先（libpq 環境変数）
export PGHOST="${PGHOST:-}"                 # 例: sample.cluster-ro-xxxx.ap-northeast-1.rds.amazonaws.com
export PGPORT="${PGPORT:-5432}"
export PGDATABASE="${PGDATABASE:-}"         # 例: sample_db
export PGUSER="${PGUSER:-}"                 # 例: postgres
export PGSSLMODE="${PGSSLMODE:-verify-full}"
export PGSSLROOTCERT="${PGSSLROOTCERT:-${BASE_DIR}/certs/global-bundle.pem}"
# 認証（パスワードはここに書かない）
#   既定: ~/.pgpass / PG_IAM_AUTH=yes: IAM 認証 / PG_SECRET_ID: Secrets Manager
PG_IAM_AUTH="${PG_IAM_AUTH:-no}"
PG_SECRET_ID="${PG_SECRET_ID:-}"
AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-ap-northeast-1}}"
AWS_PROFILE="${AWS_PROFILE:-}"

OUTPUT_DIR="${OUTPUT_DIR:-output}"          # 相対パスはスクリプト格納先から

# 取得対象
TARGET_DBS="${TARGET_DBS:-${PGDATABASE}}"   # カンマ/空白区切り。ALL = 接続可能な全 DB
TARGET_SCHEMAS="${TARGET_SCHEMAS:-}"        # 空 = システムスキーマ以外すべて
EXCLUDE_SCHEMAS="${EXCLUDE_SCHEMAS:-}"
SPLIT_BY_SCHEMA="${SPLIT_BY_SCHEMA:-yes}"   # yes: スキーマ単位の DDL も出力
DDL_TABLES="${DDL_TABLES:-}"                # テーブル単位の DDL（例: "app.orders app.customers"）
EXPORT_ROLES="${EXPORT_ROLES:-yes}"         # yes: ロール定義（pg_dumpall --roles-only）
LOCK_WAIT_TIMEOUT="${LOCK_WAIT_TIMEOUT:-30s}"  # DDL 実行中のテーブルでは待たずに失敗させる
# -----------------------------------------------------------------------------

# shellcheck source=lib/Tool_DB_common.sh
. "${BASE_DIR}/lib/Tool_DB_common.sh"

init_output "ddl"
require_cmd pg_dump
pg_setup
pg_check_connection
check_client_version pg_dump
resolve_target_dbs

# pg_dump 実行:  run_dump <出力ファイル> <DB> [pg_dump オプション...]
run_dump() {
  local dest="$1" db="$2"; shift 2
  local tmp="${dest}.partial" err
  mkdir -p "$(dirname "$dest")"
  pg_auth_refresh
  if err="$(pg_dump -w -d "$db" --schema-only --lock-wait-timeout="$LOCK_WAIT_TIMEOUT" "$@" -f "$tmp" 2>&1)"; then
    _commit "$tmp" "$dest"
    [[ -n "$err" ]] && log_warn "pg_dump: ${err//$'\n'/ }"
  else
    _fail "$tmp" "$dest" "$err"
  fi
}

for db in "${TARGET_DB_LIST[@]}"; do
  d_db="${OUT_DIR}/$(safe_name "$db")"
  log_info "-- DB: ${db}"

  # スキーマの絞り込み（TARGET_SCHEMAS / EXCLUDE_SCHEMAS）を pg_dump の -n / -N に変換
  opts=()
  # （名前をダブルクォートで囲み、大文字小文字を区別した完全一致にする）
  for s in ${TARGET_SCHEMAS//,/ }; do opts+=(-n "\"${s//\"/\"\"}\""); done
  for s in ${EXCLUDE_SCHEMAS//,/ }; do opts+=(-N "\"${s//\"/\"\"}\""); done

  # DB 全体（または対象スキーマ）の DDL
  if [[ -n "$TARGET_SCHEMAS" ]] && \
     [[ "$(pg_val "SELECT count(*) FROM pg_namespace n WHERE $(schema_filter n.nspname)" "$db" 2>>"$LOG_FILE")" == "0" ]]; then
    SKIP_COUNT=$((SKIP_COUNT + 1))
    log_warn "スキップ: DB ${db} に TARGET_SCHEMAS（${TARGET_SCHEMAS}）のスキーマがありません"
    continue
  fi
  run_dump "${d_db}/$(safe_name "$db")_schema.sql" "$db" "${opts[@]}"

  # スキーマ単位
  if [[ "$SPLIT_BY_SCHEMA" == "yes" ]]; then
    mapfile -t schemas < <(pg_val "SELECT n.nspname FROM pg_namespace n
        WHERE $(schema_filter n.nspname)
          AND NOT EXISTS (SELECT 1 FROM pg_depend d
                          WHERE d.classid = 'pg_namespace'::regclass AND d.objid = n.oid AND d.deptype = 'e')
        ORDER BY 1" "$db" 2>>"$LOG_FILE")
    for s in "${schemas[@]}"; do
      # -n はパターン扱いのため、名前をダブルクォートで囲んで完全一致させる
      run_dump "${d_db}/schemas/$(safe_name "$s").sql" "$db" -n "\"${s//\"/\"\"}\""
    done
  fi

  # テーブル単位（DDL_TABLES に指定したもの。対象 DB に存在しないものはスキップ）
  for t in $DDL_TABLES; do
    if [[ "$(pg_val "SELECT to_regclass($(sql_lit "$t")) IS NOT NULL" "$db" 2>/dev/null)" == "t" ]]; then
      run_dump "${d_db}/tables/$(safe_name "$t").sql" "$db" -t "$t"
    else
      SKIP_COUNT=$((SKIP_COUNT + 1))
      log_warn "スキップ: テーブル ${t} は DB ${db} に存在しません"
    fi
  done
done

# ロール定義（クラスター共通）。--no-role-passwords でパスワードは出力しない
if [[ "$EXPORT_ROLES" == "yes" ]]; then
  require_cmd pg_dumpall
  check_client_version pg_dumpall
  dest="${OUT_DIR}/roles.sql"
  tmp="${dest}.partial"
  pg_auth_refresh
  if err="$(pg_dumpall -w -l "$PGDATABASE" --roles-only --no-role-passwords -f "$tmp" 2>&1)"; then
    _commit "$tmp" "$dest"
    [[ -n "$err" ]] && log_warn "pg_dumpall: ${err//$'\n'/ }"
  else
    _fail "$tmp" "$dest" "$err"
  fi
fi

finish
