#!/usr/bin/env bash
# =============================================================================
#  Tool_DB_getconfig_privileges.sh
#  運用コマンド リファレンス 2-5: 権限構成の取得
# -----------------------------------------------------------------------------
#  出力先 : <スクリプト格納先>/<OUTPUT_DIR>/<yyyymmdd>/privileges/
#             roles.csv / role_memberships.csv / database_privileges.csv … クラスター共通
#             <DB名>/*.csv                                              … DB ごと
#  使い方 : ./Tool_DB_getconfig_privileges.sh
#           設定は下の「設定」欄を編集するか、同名の環境変数で上書きする
#  備考   : 権限はカタログの ACL（aclexplode）から取得する。
#           information_schema.role_table_grants は「実行ユーザーが付与者/被付与者の
#           権限」しか見えないため使わない。ACL が未設定（NULL）のオブジェクトは
#           既定の権限（acldefault）を出力し、is_default_acl = true とする。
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
CSV_BOM="${CSV_BOM:-no}"                    # yes: Excel で開く用に UTF-8 BOM を付与

# 取得対象
TARGET_DBS="${TARGET_DBS:-${PGDATABASE}}"   # カンマ/空白区切り。ALL = 接続可能な全 DB
TARGET_SCHEMAS="${TARGET_SCHEMAS:-}"        # 空 = システムスキーマ以外すべて
EXCLUDE_SCHEMAS="${EXCLUDE_SCHEMAS:-}"
INCLUDE_EXTENSION_OBJECTS="${INCLUDE_EXTENSION_OBJECTS:-no}"  # yes: 拡張機能が作成した関数の権限も出力
# -----------------------------------------------------------------------------

# shellcheck source=lib/Tool_DB_common.sh
. "${BASE_DIR}/lib/Tool_DB_common.sh"

init_output "privileges"
pg_setup
pg_check_connection
resolve_target_dbs

GRANTEE="CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END"
GRANTOR="pg_get_userbyid(a.grantor)"
PRIVS="string_agg(a.privilege_type, ',' ORDER BY a.privilege_type)"

# ---- クラスター共通 ------------------------------------------------------------
# ロール一覧と属性（pg_ で始まる定義済みロールは除外。メンバーシップ先としては表示）
save_csv "${OUT_DIR}/roles.csv" "
SELECT r.rolname AS role_name, r.rolcanlogin AS can_login, r.rolsuper AS superuser,
       r.rolinherit AS inherit, r.rolcreaterole AS create_role, r.rolcreatedb AS create_db,
       r.rolreplication AS replication, r.rolbypassrls AS bypass_rls,
       r.rolconnlimit AS conn_limit, r.rolvaliduntil AS valid_until,
       array_to_string(ARRAY(SELECT b.rolname FROM pg_auth_members m JOIN pg_roles b ON b.oid = m.roleid
                             WHERE m.member = r.oid ORDER BY 1), ',') AS member_of,
       array_to_string(r.rolconfig, ',') AS role_config,
       shobj_description(r.oid, 'pg_authid') AS comment
FROM pg_roles r
WHERE r.rolname !~ '^pg_'
ORDER BY 1"

# ロールのメンバーシップ（PostgreSQL 16 以降は INHERIT / SET オプションも出力）
SV="$(pg_val "SELECT current_setting('server_version_num')::int")" || die "サーバーバージョンを取得できません"
MEMBER_OPTS=""
(( SV >= 160000 )) && MEMBER_OPTS=", am.inherit_option, am.set_option"
save_csv "${OUT_DIR}/role_memberships.csv" "
SELECT r.rolname AS role_name, m.rolname AS member, pg_get_userbyid(am.grantor) AS grantor,
       am.admin_option${MEMBER_OPTS}
FROM pg_auth_members am
JOIN pg_roles r ON r.oid = am.roleid
JOIN pg_roles m ON m.oid = am.member
ORDER BY 1, 2"

# データベース権限（CONNECT / CREATE / TEMPORARY）
save_csv "${OUT_DIR}/database_privileges.csv" "
SELECT d.datname AS database_name, pg_get_userbyid(d.datdba) AS owner,
       ${GRANTEE} AS grantee, ${GRANTOR} AS grantor, ${PRIVS} AS privileges,
       a.is_grantable, d.datacl IS NULL AS is_default_acl
FROM pg_database d
CROSS JOIN LATERAL aclexplode(coalesce(d.datacl, acldefault('d', d.datdba))) a
WHERE NOT d.datistemplate
GROUP BY d.datname, d.datdba, a.grantee, a.grantor, a.is_grantable, d.datacl IS NULL
ORDER BY 1, 3"

# ---- DB ごと --------------------------------------------------------------------
for db in "${TARGET_DB_LIST[@]}"; do
  d_db="${OUT_DIR}/$(safe_name "$db")"
  F="$(schema_filter n.nspname)"
  EXT_FILTER=""
  if [[ "$INCLUDE_EXTENSION_OBJECTS" != "yes" ]]; then
    EXT_FILTER="AND NOT EXISTS (SELECT 1 FROM pg_depend dep WHERE dep.classid = 'pg_proc'::regclass
                                AND dep.objid = p.oid AND dep.deptype = 'e')"
  fi
  log_info "-- DB: ${db}"

  # スキーマ権限（USAGE / CREATE）
  save_csv "${d_db}/schema_privileges.csv" "
SELECT n.nspname AS schema_name, pg_get_userbyid(n.nspowner) AS owner,
       ${GRANTEE} AS grantee, ${GRANTOR} AS grantor, ${PRIVS} AS privileges,
       a.is_grantable, n.nspacl IS NULL AS is_default_acl
FROM pg_namespace n
CROSS JOIN LATERAL aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) a
WHERE ${F}
GROUP BY n.nspname, n.nspowner, a.grantee, a.grantor, a.is_grantable, n.nspacl IS NULL
ORDER BY 1, 3" "$db"

  # テーブル・ビュー・マテリアライズドビュー・外部テーブルの権限
  save_csv "${d_db}/table_privileges.csv" "
SELECT n.nspname AS schema_name, c.relname AS object_name,
       CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned table' WHEN 'v' THEN 'view'
                      WHEN 'm' THEN 'materialized view' WHEN 'f' THEN 'foreign table' END AS kind,
       pg_get_userbyid(c.relowner) AS owner,
       ${GRANTEE} AS grantee, ${GRANTOR} AS grantor, ${PRIVS} AS privileges,
       a.is_grantable, c.relacl IS NULL AS is_default_acl
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
CROSS JOIN LATERAL aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND ${F}
GROUP BY n.nspname, c.relname, c.relkind, c.relowner, a.grantee, a.grantor, a.is_grantable, c.relacl IS NULL
ORDER BY 1, 2, 5" "$db"

  # 列単位の権限（GRANT SELECT (col) ... のように付与されたもの）
  save_csv "${d_db}/column_privileges.csv" "
SELECT n.nspname AS schema_name, c.relname AS object_name, att.attname AS column_name,
       ${GRANTEE} AS grantee, ${GRANTOR} AS grantor, ${PRIVS} AS privileges, a.is_grantable
FROM pg_attribute att
JOIN pg_class c ON c.oid = att.attrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
CROSS JOIN LATERAL aclexplode(att.attacl) a
WHERE att.attacl IS NOT NULL AND att.attnum > 0 AND NOT att.attisdropped AND ${F}
GROUP BY n.nspname, c.relname, att.attname, att.attnum, a.grantee, a.grantor, a.is_grantable
ORDER BY 1, 2, att.attnum, 4" "$db"

  # シーケンス権限
  save_csv "${d_db}/sequence_privileges.csv" "
SELECT n.nspname AS schema_name, c.relname AS sequence_name, pg_get_userbyid(c.relowner) AS owner,
       ${GRANTEE} AS grantee, ${GRANTOR} AS grantor, ${PRIVS} AS privileges,
       a.is_grantable, c.relacl IS NULL AS is_default_acl
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
CROSS JOIN LATERAL aclexplode(coalesce(c.relacl, acldefault('s', c.relowner))) a
WHERE c.relkind = 'S' AND ${F}
GROUP BY n.nspname, c.relname, c.relowner, a.grantee, a.grantor, a.is_grantable, c.relacl IS NULL
ORDER BY 1, 2, 4" "$db"

  # 関数・プロシージャの権限（EXECUTE）
  save_csv "${d_db}/routine_privileges.csv" "
SELECT n.nspname AS schema_name, p.proname AS routine_name,
       pg_get_function_identity_arguments(p.oid) AS arguments,
       CASE p.prokind WHEN 'f' THEN 'function' WHEN 'p' THEN 'procedure'
                      WHEN 'a' THEN 'aggregate' WHEN 'w' THEN 'window function' END AS kind,
       pg_get_userbyid(p.proowner) AS owner, p.prosecdef AS security_definer,
       ${GRANTEE} AS grantee, ${GRANTOR} AS grantor, ${PRIVS} AS privileges,
       a.is_grantable, p.proacl IS NULL AS is_default_acl
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
WHERE ${F} ${EXT_FILTER}
GROUP BY n.nspname, p.oid, p.proname, p.prokind, p.proowner, p.prosecdef,
         a.grantee, a.grantor, a.is_grantable, p.proacl IS NULL
ORDER BY 1, 2, 3, 7" "$db"

  # 既定権限（ALTER DEFAULT PRIVILEGES）
  save_csv "${d_db}/default_privileges.csv" "
SELECT pg_get_userbyid(d.defaclrole) AS for_role,
       CASE WHEN d.defaclnamespace = 0 THEN '(全スキーマ)' ELSE d.defaclnamespace::regnamespace::text END AS schema_name,
       CASE d.defaclobjtype WHEN 'r' THEN 'tables' WHEN 'S' THEN 'sequences' WHEN 'f' THEN 'functions'
                            WHEN 'T' THEN 'types' WHEN 'n' THEN 'schemas' END AS object_type,
       ${GRANTEE} AS grantee, ${GRANTOR} AS grantor, ${PRIVS} AS privileges, a.is_grantable
FROM pg_default_acl d
CROSS JOIN LATERAL aclexplode(d.defaclacl) a
GROUP BY d.defaclrole, d.defaclnamespace, d.defaclobjtype, a.grantee, a.grantor, a.is_grantable
ORDER BY 1, 2, 3, 4" "$db"

  # 行レベルセキュリティ（RLS）の有効化状況とポリシー
  save_csv "${d_db}/rls_tables.csv" "
SELECT n.nspname AS schema_name, c.relname AS table_name,
       c.relrowsecurity AS rls_enabled, c.relforcerowsecurity AS rls_forced,
       (SELECT count(*) FROM pg_policy pol WHERE pol.polrelid = c.oid) AS policy_count
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND (c.relrowsecurity OR c.relforcerowsecurity) AND ${F}
ORDER BY 1, 2" "$db"

  save_csv "${d_db}/rls_policies.csv" "
SELECT pol.schemaname AS schema_name, pol.tablename AS table_name, pol.policyname AS policy_name,
       pol.permissive, array_to_string(pol.roles, ',') AS roles, pol.cmd,
       pol.qual AS using_expr, pol.with_check AS with_check_expr
FROM pg_policies pol
JOIN pg_namespace n ON n.nspname = pol.schemaname
WHERE ${F}
ORDER BY 1, 2, 3" "$db"
done

finish
