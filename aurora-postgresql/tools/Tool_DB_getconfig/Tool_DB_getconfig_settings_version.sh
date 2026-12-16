#!/usr/bin/env bash
# =============================================================================
#  Tool_DB_getconfig_settings_version.sh
#  運用コマンド リファレンス 2-6: DB 内で有効な設定値 / 接続中のインスタンス・バージョン
# -----------------------------------------------------------------------------
#  出力先 : <スクリプト格納先>/<OUTPUT_DIR>/<yyyymmdd>/parameters/db/<インスタンス名>/
#             version.csv              … version() / aurora_version() / 接続中のインスタンス
#             settings_changed.csv     … 既定値から変更されている設定
#             settings_all.csv         … 全設定（pg_settings）
#             pending_restart.csv      … 再起動待ちの設定
#             db_role_settings.csv     … ALTER DATABASE / ALTER ROLE ... SET による上書き
#             extensions_<DB名>.csv    … インストール済み拡張機能とバージョン
#  使い方 : ./Tool_DB_getconfig_settings_version.sh
#           設定は下の「設定」欄を編集するか、同名の環境変数で上書きする
#  備考   : 設定値はインスタンスごとに異なり得るため、DB_HOSTS にインスタンス
#           エンドポイントを並べると全インスタンス分を取得できる
# =============================================================================
set -u
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# -----------------------------------------------------------------------------
# 設定（同名の環境変数が設定されていればそちらを優先）
# -----------------------------------------------------------------------------
# 接続先（libpq 環境変数）
export PGHOST="${PGHOST:-}"                 # 例: sample.cluster-xxxx.ap-northeast-1.rds.amazonaws.com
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
CSV_BOM="${CSV_BOM:-no}"                    # yes: Excel で開く用に UTF-8 BOM を付与

# 取得対象
DB_HOSTS="${DB_HOSTS:-${PGHOST}}"           # 空白/カンマ区切り。各インスタンスのエンドポイントを指定可
TARGET_DBS="${TARGET_DBS:-${PGDATABASE}}"   # 拡張機能の一覧を取得する DB。ALL = 接続可能な全 DB
# -----------------------------------------------------------------------------

# shellcheck source=lib/common.sh
. "${BASE_DIR}/lib/common.sh"

init_output "parameters/db"
pg_setup

read -r -a HOST_LIST <<<"${DB_HOSTS//,/ }"
(( ${#HOST_LIST[@]} > 0 )) || die "接続先がありません（DB_HOSTS / PGHOST）"

for host in "${HOST_LIST[@]}"; do
  export PGHOST="$host"
  log_info "-- 接続先: ${host}"
  pg_check_connection

  # Aurora 固有関数の有無（Aurora 以外の PostgreSQL でも動くようにする）
  has_aurora="$(pg_val "SELECT count(*) = 2 FROM pg_proc
                        WHERE proname IN ('aurora_version', 'aurora_db_instance_identifier')
                          AND pronamespace = 'pg_catalog'::regnamespace")"
  if [[ "$has_aurora" == "t" ]]; then
    AURORA_COLS="aurora_version() AS aurora_version, aurora_db_instance_identifier() AS instance_identifier"
    inst="$(pg_val "SELECT aurora_db_instance_identifier()")"
  else
    log_warn "aurora_version() が無いため Aurora 固有の項目は空で出力します"
    AURORA_COLS="NULL::text AS aurora_version, NULL::text AS instance_identifier"
    inst="$host"
  fi
  d="${OUT_DIR}/$(safe_name "${inst:-$host}")"

  # 接続中のインスタンス・バージョン
  save_csv "${d}/version.csv" "
SELECT version() AS version,
       current_setting('server_version') AS server_version,
       current_setting('server_version_num') AS server_version_num,
       ${AURORA_COLS},
       pg_is_in_recovery() AS is_reader,
       current_user AS connected_user, current_database() AS connected_database,
       host(inet_server_addr()) AS server_addr, inet_server_port() AS server_port,
       pg_postmaster_start_time() AS started_at, now() AS collected_at,
       $(sql_lit "$host") AS endpoint"

  # 既定値から変更されている設定
  save_csv "${d}/settings_changed.csv" "
SELECT name, setting, unit, source, context, vartype, boot_val, reset_val, pending_restart, short_desc
FROM pg_settings
WHERE source NOT IN ('default', 'override')
ORDER BY name"

  # 全設定
  save_csv "${d}/settings_all.csv" "
SELECT name, setting, unit, category, context, vartype, source,
       min_val, max_val, array_to_string(enumvals, ',') AS enumvals,
       boot_val, reset_val, pending_restart, short_desc
FROM pg_settings
ORDER BY name"

  # 再起動待ちの設定
  save_csv "${d}/pending_restart.csv" "
SELECT name, setting, unit, source, context
FROM pg_settings
WHERE pending_restart
ORDER BY name"

  # DB／ロール単位で上書きされた設定
  save_csv "${d}/db_role_settings.csv" "
SELECT coalesce(db.datname, '(全DB)') AS database_name,
       coalesce(r.rolname, '(全ロール)') AS role_name,
       split_part(cfg, '=', 1) AS name,
       substr(cfg, strpos(cfg, '=') + 1) AS value
FROM pg_db_role_setting s
LEFT JOIN pg_database db ON db.oid = s.setdatabase
LEFT JOIN pg_roles r ON r.oid = s.setrole
CROSS JOIN LATERAL unnest(s.setconfig) AS cfg
ORDER BY 1, 2, 3"

  # 拡張機能（DB ごと）
  resolve_target_dbs
  for db in "${TARGET_DB_LIST[@]}"; do
    save_csv "${d}/extensions_$(safe_name "$db").csv" "
SELECT e.extname AS extension, e.extversion AS installed_version,
       av.default_version, e.extversion IS DISTINCT FROM av.default_version AS update_available,
       n.nspname AS schema_name, pg_get_userbyid(e.extowner) AS owner
FROM pg_extension e
JOIN pg_namespace n ON n.oid = e.extnamespace
LEFT JOIN pg_available_extensions av ON av.name = e.extname
ORDER BY 1" "$db"
  done
done

finish
