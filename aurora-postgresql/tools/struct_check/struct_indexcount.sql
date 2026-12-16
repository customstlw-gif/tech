-- =====================================================================
-- struct_indexcount.sql : インデックス単位の件数（持つべきエントリ数）と有効性
--   対象 : PostgreSQL 12 以降 / Aurora PostgreSQL（psql 必須）
--   権限 : 対象テーブルの SELECT 権限が必要（count(*) を実行するため）
--
-- 実行例
--   スキーマ単位 : psql -X -At -F'|' -v schema_re='^sample_schema$' -f struct_indexcount.sql
--   DB 単位      : psql -X -At -F'|' -f struct_indexcount.sql
--   比較用       : -v est=off を付けると推定値（est_entries）を出力しない
--
-- 列
--   expected_entries : 通常のインデックスはテーブルの件数、部分インデックスは WHERE 条件に合う件数
--                      （GIN 等は内部キー数ではなく対象行数）。パーティション親は実体がないため空欄
--   valid / ready    : どちらも t であること（f は作成失敗。プランナに使われない）
-- =====================================================================
\set ON_ERROR_STOP on
\if :{?schema_re} \else \set schema_re '.*' \endif
\if :{?est}       \else \set est on         \endif
\set QUIET on
SET search_path = pg_catalog;
\set QUIET off
SELECT n.nspname  AS schema_name,
       t.relname  AS table_name,
       ic.relname AS index_name,
       am.amname  AS method,
       pg_get_expr(x.indpred, x.indrelid) AS partial_where,
       CASE WHEN t.relkind = 'p' THEN NULL     -- パーティション親のインデックスは実体なし
            ELSE (xpath('/row/c/text()',
                    query_to_xml(format('SELECT count(*) AS c FROM ONLY %I.%I%s', n.nspname, t.relname,
                                        coalesce(' WHERE ' || pg_get_expr(x.indpred, x.indrelid), '')),
                                 false, true, '')))[1]::text::bigint END AS expected_entries,
       CASE WHEN :'est' = 'on' THEN ic.reltuples::bigint END AS est_entries,  -- ANALYZE / VACUUM 時点の推定
       x.indisvalid AS valid, x.indisready AS ready
  FROM pg_index x
  JOIN pg_class ic ON ic.oid = x.indexrelid
  JOIN pg_class t  ON t.oid  = x.indrelid
  JOIN pg_namespace n ON n.oid = t.relnamespace
  JOIN pg_am am ON am.oid = ic.relam
 WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
   AND n.nspname ~ :'schema_re'
 ORDER BY n.nspname COLLATE "C", t.relname COLLATE "C", ic.relname COLLATE "C";
