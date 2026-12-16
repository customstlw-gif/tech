-- =====================================================================
-- struct_rowcount.sql : テーブル単位の件数（正確な件数 count(*) と統計上の推定件数）
--   対象 : PostgreSQL 12 以降 / Aurora PostgreSQL（psql 必須）
--   権限 : 対象テーブルの SELECT 権限が必要（count(*) を実行するため）
--
-- 実行例
--   スキーマ単位 : psql -X -At -F'|' -v schema_re='^sample_schema$' -f struct_rowcount.sql
--   DB 単位      : psql -X -At -F'|' -f struct_rowcount.sql
--   比較用       : -v est=off を付けると推定値（est_rows / live_tup）を出力しない
--
-- 変数
--   schema_re : 対象スキーマの正規表現（省略時はシステムスキーマ以外の全スキーマ = DB 単位）
--   est       : on（既定）= 推定値も出力 / off = 出力しない（ANALYZE 等で変わるため比較から外す）
--
-- 注意 : パーティション親（kind=partitioned）の件数は配下パーティションの合計。
--        count(*) はテーブル全体を読むため、大きなテーブルでは時間と I/O がかかる。
-- =====================================================================
\set ON_ERROR_STOP on
\if :{?schema_re} \else \set schema_re '.*' \endif
\if :{?est}       \else \set est on         \endif
\set QUIET on
SET search_path = pg_catalog;
\set QUIET off
SELECT n.nspname AS schema_name,
       c.relname AS table_name,
       CASE c.relkind WHEN 'p' THEN 'partitioned' WHEN 'm' THEN 'matview'
                      ELSE CASE WHEN c.relispartition THEN 'partition' ELSE 'table' END END AS kind,
       (xpath('/row/c/text()',
              query_to_xml(format('SELECT count(*) AS c FROM %I.%I', n.nspname, c.relname),
                           false, true, '')))[1]::text::bigint AS exact_rows,
       CASE WHEN :'est' = 'on' THEN c.reltuples::bigint END AS est_rows,   -- ANALYZE 時点の推定（-1 = 未 ANALYZE）
       CASE WHEN :'est' = 'on' THEN s.n_live_tup END        AS live_tup    -- 統計情報上の生存行数（推定）
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid
 WHERE c.relkind IN ('r','p','m')
   AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
   AND n.nspname ~ :'schema_re'
   AND NOT EXISTS (SELECT 1 FROM pg_depend d                       -- 拡張機能のテーブルは除外
                    WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')
 ORDER BY n.nspname COLLATE "C", c.relname COLLATE "C";
