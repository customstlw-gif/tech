#!/usr/bin/env bash
# =============================================================================
#  Tool_DB_getconfig_table_definitions.sh
#  運用コマンド リファレンス 2-4: テーブル・カラム定義書の作成
# -----------------------------------------------------------------------------
#  出力先 : <スクリプト格納先>/<OUTPUT_DIR>/<yyyymmdd>/table_definitions/
#             databases.csv                  … DB 一覧（文字コード・照合順序・所有者・サイズ）
#             <DB名>/01_tables.csv 〜 12_views.csv … 定義情報（CSV）
#             <DB名>/table_definitions.md     … テーブルごとの定義書（Markdown）
#  使い方 : ./Tool_DB_getconfig_table_definitions.sh
#           設定は下の「設定」欄を編集するか、同名の環境変数で上書きする
#  備考   : カタログ（pg_catalog）から取得するため、参照権限のないテーブルも
#           定義・コメントは出力される（information_schema は権限のある列のみ）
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
TABLE_DOC_MD="${TABLE_DOC_MD:-yes}"         # yes: Markdown の定義書も作成
# -----------------------------------------------------------------------------

# shellcheck source=lib/common.sh
. "${BASE_DIR}/lib/common.sh"

init_output "table_definitions"
pg_setup
pg_check_connection
resolve_target_dbs

# Markdown の表セル用エスケープ（| と改行）を行う SQL 式を返す
md() {
  local q="'" bs='\'
  printf '%s' "replace(replace(replace(coalesce(($1)::text, ${q}${q}), ${q}|${q}, ${q}${bs}|${q}), E${q}${bs}r${q}, ${q}${q}), E${q}${bs}n${q}, ${q}<br>${q})"
}

# ---- DB 一覧（クラスター共通） --------------------------------------------------
save_csv "${OUT_DIR}/databases.csv" "
SELECT d.datname AS database_name,
       pg_get_userbyid(d.datdba) AS owner,
       pg_encoding_to_char(d.encoding) AS encoding,
       d.datcollate AS collate, d.datctype AS ctype,
       d.datconnlimit AS conn_limit, d.datallowconn AS allow_conn,
       CASE WHEN has_database_privilege(d.datname, 'CONNECT') THEN pg_database_size(d.datname) END AS size_bytes,
       CASE WHEN has_database_privilege(d.datname, 'CONNECT') THEN pg_size_pretty(pg_database_size(d.datname)) END AS size,
       shobj_description(d.oid, 'pg_database') AS comment
FROM pg_database d
WHERE NOT d.datistemplate
ORDER BY d.datname"

for db in "${TARGET_DB_LIST[@]}"; do
  d_db="${OUT_DIR}/$(safe_name "$db")"
  F="$(schema_filter n.nspname)"
  log_info "-- DB: ${db}"

  # 01 テーブル一覧（行数・サイズ・コメント）
  save_csv "${d_db}/01_tables.csv" "
SELECT n.nspname AS schema_name, c.relname AS table_name,
       CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned table'
                      WHEN 'f' THEN 'foreign table' WHEN 'm' THEN 'materialized view' END AS kind,
       c.relispartition AS is_partition,
       CASE c.relpersistence WHEN 'p' THEN 'permanent' WHEN 'u' THEN 'unlogged' WHEN 't' THEN 'temporary' END AS persistence,
       pg_get_userbyid(c.relowner) AS owner,
       (SELECT count(*) FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped) AS column_count,
       EXISTS (SELECT 1 FROM pg_constraint p WHERE p.conrelid = c.oid AND p.contype = 'p') AS has_primary_key,
       c.relrowsecurity AS rls_enabled,
       c.reltuples::bigint AS est_rows,
       pg_total_relation_size(c.oid) AS total_bytes,
       pg_size_pretty(pg_total_relation_size(c.oid)) AS total_size,
       pg_relation_size(c.oid) AS table_bytes,
       pg_indexes_size(c.oid) AS index_bytes,
       obj_description(c.oid, 'pg_class') AS comment
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p', 'f', 'm') AND ${F}
ORDER BY 1, 2" "$db"

  # 02 カラム定義（型・NULL 可否・デフォルト・PK・コメント）
  #    ※ 列番号は削除済み列を除いた連番（attnum は欠番が生じるため使わない）
  save_csv "${d_db}/02_columns.csv" "
SELECT n.nspname AS schema_name, c.relname AS table_name,
       CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned table' WHEN 'f' THEN 'foreign table'
                      WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized view' END AS kind,
       row_number() OVER (PARTITION BY c.oid ORDER BY a.attnum) AS ordinal_position,
       a.attname AS column_name,
       format_type(a.atttypid, a.atttypmod) AS data_type,
       a.attnotnull AS not_null,
       CASE WHEN a.attgenerated = '' THEN pg_get_expr(ad.adbin, ad.adrelid) END AS column_default,
       CASE a.attidentity WHEN 'a' THEN 'ALWAYS' WHEN 'd' THEN 'BY DEFAULT' END AS identity,
       CASE WHEN a.attgenerated = 's' THEN pg_get_expr(ad.adbin, ad.adrelid) END AS generated_stored,
       CASE WHEN a.attcollation <> 0 AND a.attcollation <> t.typcollation THEN co.collname END AS collation,
       pk.ord AS pk_position,
       col_description(c.oid, a.attnum) AS comment
FROM pg_attribute a
JOIN pg_class c ON c.oid = a.attrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_type t ON t.oid = a.atttypid
LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
LEFT JOIN pg_collation co ON co.oid = a.attcollation
LEFT JOIN LATERAL (
  SELECT k.ord FROM pg_constraint pc CROSS JOIN LATERAL unnest(pc.conkey) WITH ORDINALITY AS k(attnum, ord)
  WHERE pc.conrelid = c.oid AND pc.contype = 'p' AND k.attnum = a.attnum
) pk ON true
WHERE a.attnum > 0 AND NOT a.attisdropped
  AND c.relkind IN ('r', 'p', 'f', 'v', 'm') AND ${F}
ORDER BY 1, 2, 4" "$db"

  # 03 制約（主キー・外部キー・一意・CHECK・排他）
  save_csv "${d_db}/03_constraints.csv" "
SELECT n.nspname AS schema_name, c.relname AS table_name, con.conname AS constraint_name,
       CASE con.contype WHEN 'p' THEN 'PRIMARY KEY' WHEN 'f' THEN 'FOREIGN KEY' WHEN 'u' THEN 'UNIQUE'
                        WHEN 'c' THEN 'CHECK' WHEN 'x' THEN 'EXCLUDE' WHEN 't' THEN 'TRIGGER'
                        WHEN 'n' THEN 'NOT NULL' ELSE con.contype::text END AS constraint_type,
       pg_get_constraintdef(con.oid) AS definition,
       CASE WHEN con.contype = 'f' THEN con.confrelid::regclass::text END AS referenced_table,
       con.condeferrable AS deferrable, con.condeferred AS initially_deferred,
       con.convalidated AS validated,
       con.conparentid <> 0 AS inherited_from_parent,
       obj_description(con.oid, 'pg_constraint') AS comment
FROM pg_constraint con
JOIN pg_class c ON c.oid = con.conrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE ${F}
ORDER BY 1, 2, CASE con.contype WHEN 'p' THEN 1 WHEN 'u' THEN 2 WHEN 'f' THEN 3 ELSE 4 END, 3" "$db"

  # 04 インデックス
  save_csv "${d_db}/04_indexes.csv" "
SELECT n.nspname AS schema_name, t.relname AS table_name, i.relname AS index_name,
       am.amname AS method, x.indisprimary AS is_primary, x.indisunique AS is_unique,
       x.indisvalid AS is_valid,
       pg_relation_size(i.oid) AS size_bytes, pg_size_pretty(pg_relation_size(i.oid)) AS size,
       pg_get_indexdef(i.oid) AS definition,
       obj_description(i.oid, 'pg_class') AS comment
FROM pg_index x
JOIN pg_class i ON i.oid = x.indexrelid
JOIN pg_class t ON t.oid = x.indrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
JOIN pg_am am ON am.oid = i.relam
WHERE ${F}
ORDER BY 1, 2, 3" "$db"

  # 05 パーティション構成
  save_csv "${d_db}/05_partitions.csv" "
SELECT n.nspname AS parent_schema, parent.relname AS parent_table,
       pg_get_partkeydef(parent.oid) AS partition_key,
       cn.nspname AS partition_schema, child.relname AS partition_name,
       pg_get_expr(child.relpartbound, child.oid) AS bound,
       child.relkind = 'p' AS is_sub_partitioned,
       pg_total_relation_size(child.oid) AS total_bytes
FROM pg_inherits i
JOIN pg_class parent ON parent.oid = i.inhparent
JOIN pg_namespace n ON n.oid = parent.relnamespace
JOIN pg_class child ON child.oid = i.inhrelid
JOIN pg_namespace cn ON cn.oid = child.relnamespace
WHERE parent.relkind = 'p' AND ${F}
ORDER BY 1, 2, 5" "$db"

  # 06 主キーのないテーブル（論理レプリケーション / DMS の移行前チェック）
  save_csv "${d_db}/06_no_primary_key_tables.csv" "
SELECT n.nspname AS schema_name, c.relname AS table_name,
       CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned table' END AS kind,
       CASE c.relreplident WHEN 'd' THEN 'default' WHEN 'n' THEN 'nothing' WHEN 'f' THEN 'full' WHEN 'i' THEN 'index' END AS replica_identity,
       c.reltuples::bigint AS est_rows
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND ${F}
  AND NOT EXISTS (SELECT 1 FROM pg_constraint p WHERE p.conrelid = c.oid AND p.contype = 'p')
ORDER BY 1, 2" "$db"

  # 07 オブジェクト棚卸し（スキーマ別・種類別の件数。移行前後の突合せ用）
  save_csv "${d_db}/07_object_counts.csv" "
SELECT schema_name, object_type, count(*) AS object_count FROM (
  SELECT n.nspname AS schema_name,
         CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned table' WHEN 'i' THEN 'index'
                        WHEN 'I' THEN 'partitioned index' WHEN 'S' THEN 'sequence' WHEN 'v' THEN 'view'
                        WHEN 'm' THEN 'materialized view' WHEN 'f' THEN 'foreign table'
                        WHEN 'c' THEN 'composite type' ELSE c.relkind::text END AS object_type
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE ${F}
  UNION ALL
  SELECT n.nspname,
         CASE p.prokind WHEN 'f' THEN 'function' WHEN 'p' THEN 'procedure'
                        WHEN 'a' THEN 'aggregate' WHEN 'w' THEN 'window function' END
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE ${F}
  UNION ALL
  SELECT n.nspname, 'trigger'
  FROM pg_trigger tg JOIN pg_class c ON c.oid = tg.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE NOT tg.tgisinternal AND ${F}
  UNION ALL
  SELECT n.nspname,
         CASE t.typtype WHEN 'e' THEN 'enum type' WHEN 'd' THEN 'domain' WHEN 'r' THEN 'range type' END
  FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
  WHERE t.typtype IN ('e', 'd', 'r') AND ${F}
) o
GROUP BY 1, 2 ORDER BY 1, 2" "$db"

  # 08 関数・プロシージャ
  save_csv "${d_db}/08_routines.csv" "
SELECT n.nspname AS schema_name, p.proname AS routine_name,
       CASE p.prokind WHEN 'f' THEN 'function' WHEN 'p' THEN 'procedure'
                      WHEN 'a' THEN 'aggregate' WHEN 'w' THEN 'window function' END AS kind,
       pg_get_function_identity_arguments(p.oid) AS arguments,
       pg_get_function_result(p.oid) AS returns,
       l.lanname AS language,
       CASE p.provolatile WHEN 'i' THEN 'IMMUTABLE' WHEN 's' THEN 'STABLE' WHEN 'v' THEN 'VOLATILE' END AS volatility,
       p.prosecdef AS security_definer,
       pg_get_userbyid(p.proowner) AS owner,
       e.extname AS extension,
       obj_description(p.oid, 'pg_proc') AS comment
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
JOIN pg_language l ON l.oid = p.prolang
LEFT JOIN pg_depend d ON d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e'
LEFT JOIN pg_extension e ON e.oid = d.refobjid
WHERE ${F}
ORDER BY 1, 2, 4" "$db"

  # 09 トリガー
  save_csv "${d_db}/09_triggers.csv" "
SELECT n.nspname AS schema_name, c.relname AS table_name, tg.tgname AS trigger_name,
       CASE tg.tgenabled WHEN 'O' THEN 'enabled' WHEN 'D' THEN 'disabled'
                         WHEN 'R' THEN 'replica' WHEN 'A' THEN 'always' END AS status,
       tg.tgfoid::regprocedure::text AS function,
       pg_get_triggerdef(tg.oid) AS definition
FROM pg_trigger tg
JOIN pg_class c ON c.oid = tg.tgrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE NOT tg.tgisinternal AND ${F}
ORDER BY 1, 2, 3" "$db"

  # 10 シーケンス（使用率。参照権限のないシーケンスは last_value が空）
  save_csv "${d_db}/10_sequences.csv" "
SELECT s.schemaname AS schema_name, s.sequencename AS sequence_name, s.sequenceowner AS owner,
       s.data_type, s.start_value, s.min_value, s.max_value, s.increment_by, s.cycle, s.cache_size,
       s.last_value,
       round(100.0 * (s.last_value - s.min_value) / nullif(s.max_value - s.min_value, 0), 2) AS used_pct,
       (SELECT d.refobjid::regclass::text || '.' || quote_ident(a.attname)
          FROM pg_depend d JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
         WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass
           AND d.objid = c.oid AND d.deptype IN ('a', 'i') LIMIT 1) AS owned_by
FROM pg_sequences s
JOIN pg_namespace n ON n.nspname = s.schemaname
JOIN pg_class c ON c.relname = s.sequencename AND c.relnamespace = n.oid
WHERE ${F}
ORDER BY used_pct DESC NULLS LAST, 1, 2" "$db"

  # 11 ユーザー定義型（列挙型・ドメイン・範囲型・複合型）
  save_csv "${d_db}/11_types.csv" "
SELECT n.nspname AS schema_name, t.typname AS type_name,
       CASE t.typtype WHEN 'e' THEN 'enum' WHEN 'd' THEN 'domain' WHEN 'r' THEN 'range' WHEN 'c' THEN 'composite' END AS kind,
       CASE t.typtype
         WHEN 'e' THEN (SELECT string_agg(quote_literal(e.enumlabel), ', ' ORDER BY e.enumsortorder) FROM pg_enum e WHERE e.enumtypid = t.oid)
         WHEN 'd' THEN format_type(t.typbasetype, t.typtypmod)
                       || coalesce(' ' || (SELECT string_agg(pg_get_constraintdef(dc.oid), ' ') FROM pg_constraint dc WHERE dc.contypid = t.oid), '')
         WHEN 'r' THEN (SELECT format_type(r.rngsubtype, NULL) FROM pg_range r WHERE r.rngtypid = t.oid)
         WHEN 'c' THEN (SELECT string_agg(quote_ident(a.attname) || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum)
                          FROM pg_attribute a WHERE a.attrelid = t.typrelid AND a.attnum > 0 AND NOT a.attisdropped)
       END AS definition,
       pg_get_userbyid(t.typowner) AS owner,
       obj_description(t.oid, 'pg_type') AS comment
FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
WHERE ${F}
  AND (t.typtype IN ('e', 'd', 'r')
       OR (t.typtype = 'c' AND EXISTS (SELECT 1 FROM pg_class r WHERE r.oid = t.typrelid AND r.relkind = 'c')))
ORDER BY 1, 2" "$db"

  # 12 ビュー・マテリアライズドビューの定義
  save_csv "${d_db}/12_views.csv" "
SELECT n.nspname AS schema_name, c.relname AS view_name,
       CASE c.relkind WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized view' END AS kind,
       pg_get_userbyid(c.relowner) AS owner,
       pg_get_viewdef(c.oid, true) AS definition,
       obj_description(c.oid, 'pg_class') AS comment
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('v', 'm') AND ${F}
ORDER BY 1, 2" "$db"

  # 定義書（Markdown）: テーブル・ビューごとにカラム・制約・インデックスをまとめる
  #   パーティションの子テーブルは件数のみ親テーブルに記載
  if [[ "$TABLE_DOC_MD" == "yes" ]]; then
    save_text "${d_db}/table_definitions.md" "
WITH t AS (
  SELECT c.oid, n.nspname, c.relname,
         CASE c.relkind WHEN 'r' THEN 'テーブル' WHEN 'p' THEN 'パーティションテーブル' WHEN 'f' THEN '外部テーブル'
                        WHEN 'v' THEN 'ビュー' WHEN 'm' THEN 'マテリアライズドビュー' END AS kind,
         pg_get_userbyid(c.relowner) AS owner, c.reltuples::bigint AS est_rows,
         obj_description(c.oid, 'pg_class') AS cmt
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'p', 'f', 'v', 'm') AND NOT c.relispartition AND ${F}
),
col AS (
  SELECT a.attrelid AS oid, a.attnum,
         row_number() OVER (PARTITION BY a.attrelid ORDER BY a.attnum) AS no,
         a.attname, format_type(a.atttypid, a.atttypmod) AS typ, a.attnotnull AS nn,
         CASE WHEN a.attidentity = 'a' THEN 'GENERATED ALWAYS AS IDENTITY'
              WHEN a.attidentity = 'd' THEN 'GENERATED BY DEFAULT AS IDENTITY'
              WHEN a.attgenerated = 's' THEN 'GENERATED ALWAYS AS (' || pg_get_expr(ad.adbin, ad.adrelid) || ') STORED'
              ELSE pg_get_expr(ad.adbin, ad.adrelid) END AS def,
         (SELECT k.ord FROM pg_constraint pc CROSS JOIN LATERAL unnest(pc.conkey) WITH ORDINALITY AS k(attnum, ord)
           WHERE pc.conrelid = a.attrelid AND pc.contype = 'p' AND k.attnum = a.attnum) AS pk,
         col_description(a.attrelid, a.attnum) AS cmt
  FROM pg_attribute a
  JOIN t ON t.oid = a.attrelid
  LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
  WHERE a.attnum > 0 AND NOT a.attisdropped
),
cols AS (
  SELECT oid, string_agg(format('| %s | %s | %s | %s | %s | %s | %s |',
                no, $(md attname), $(md typ), CASE WHEN nn THEN '○' ELSE '' END,
                $(md def), coalesce(pk::text, ''), $(md cmt)), E'\n' ORDER BY attnum) AS body
  FROM col GROUP BY oid
),
cons AS (
  SELECT con.conrelid AS oid,
         string_agg(format('| %s | %s | %s |', $(md con.conname),
                CASE con.contype WHEN 'p' THEN 'PRIMARY KEY' WHEN 'f' THEN 'FOREIGN KEY' WHEN 'u' THEN 'UNIQUE'
                                 WHEN 'c' THEN 'CHECK' WHEN 'x' THEN 'EXCLUDE' ELSE con.contype::text END,
                $(md 'pg_get_constraintdef(con.oid)')), E'\n'
                ORDER BY CASE con.contype WHEN 'p' THEN 1 WHEN 'u' THEN 2 WHEN 'f' THEN 3 ELSE 4 END, con.conname) AS body
  FROM pg_constraint con JOIN t ON t.oid = con.conrelid
  WHERE con.contype <> 'n'
  GROUP BY con.conrelid
),
idx AS (
  SELECT x.indrelid AS oid,
         string_agg(format('| %s | %s |', $(md i.relname), $(md 'pg_get_indexdef(i.oid)')), E'\n' ORDER BY i.relname) AS body
  FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid JOIN t ON t.oid = x.indrelid
  GROUP BY x.indrelid
),
part AS (
  SELECT i.inhparent AS oid, count(*) AS n FROM pg_inherits i JOIN t ON t.oid = i.inhparent GROUP BY 1
),
s AS (
  SELECT row_number() OVER (ORDER BY t.nspname, t.relname) AS rn, t.nspname, t.relname, t.kind, t.cmt,
         format(E'## %s.%s\n\n| 項目 | 内容 |\n|---|---|\n| 種別 | %s |\n| 所有者 | %s |\n| 推定行数 | %s |\n| コメント | %s |\n',
                $(md t.nspname), $(md t.relname), t.kind, $(md t.owner),
                CASE WHEN t.kind IN ('ビュー') THEN '-' WHEN t.est_rows < 0 THEN '未計測（ANALYZE 未実施）' ELSE t.est_rows::text END,
                $(md t.cmt))
         || CASE WHEN part.n IS NOT NULL THEN format(E'| パーティション数 | %s |\n', part.n) ELSE '' END
         || E'\n### カラム\n\n| No | カラム名 | データ型 | NOT NULL | デフォルト | PK | コメント |\n|---:|---|---|:-:|---|:-:|---|\n'
         || coalesce(cols.body, '') || E'\n'
         || CASE WHEN cons.body IS NOT NULL
                 THEN E'\n### 制約\n\n| 制約名 | 種別 | 定義 |\n|---|---|---|\n' || cons.body || E'\n' ELSE '' END
         || CASE WHEN idx.body IS NOT NULL
                 THEN E'\n### インデックス\n\n| インデックス名 | 定義 |\n|---|---|\n' || idx.body || E'\n' ELSE '' END
         AS section
  FROM t
  LEFT JOIN cols ON cols.oid = t.oid
  LEFT JOIN cons ON cons.oid = t.oid
  LEFT JOIN idx  ON idx.oid  = t.oid
  LEFT JOIN part ON part.oid = t.oid
)
SELECT E'# テーブル・カラム定義書\n\n'
    || '- データベース: ' || $(md 'current_database()') || E'\n'
    || '- 取得日時: ' || to_char(now(), 'YYYY-MM-DD HH24:MI:SS TZ') || E'\n'
    || '- 対象: ' || (SELECT count(*) FROM s) || E' 件（パーティションの子テーブルは親テーブルに件数のみ記載）\n\n'
    || E'## 目次\n\n| No | スキーマ | 名前 | 種別 | コメント |\n|---:|---|---|---|---|\n'
    || coalesce((SELECT string_agg(format('| %s | %s | %s | %s | %s |', rn, $(md nspname), $(md relname), kind, $(md cmt)),
                                   E'\n' ORDER BY rn) FROM s), '')
    || E'\n\n'
    || coalesce((SELECT string_agg(section, E'\n' ORDER BY rn) FROM s), '')" "$db"
  fi
done

finish
