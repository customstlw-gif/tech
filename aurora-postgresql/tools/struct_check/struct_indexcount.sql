-- =====================================================================
-- struct_indexcount.sql : インデックス単位の件数（持つべきエントリ数）と有効性
--   対象 : PostgreSQL 12 以降 / Aurora PostgreSQL（psql 必須）
--   権限 : 対象テーブルの SELECT 権限が必要（count(*) を実行するため）
--
-- 実行例
--   スキーマ単位 : psql -X -A -F'|' -P footer=off -v schema_re='^sample_schema$' -f struct_indexcount.sql
--   DB 単位      : psql -X -A -F'|' -P footer=off -f struct_indexcount.sql
--   ※ 1 行目に列名のヘッダを出力（ヘッダが不要な場合は -t を付けて -At で実行）
--   比較用       : -v est=off を付けると推定値（est_entries）を出力しない
--
-- 変数
--   schema_re / est / lock_timeout : struct_rowcount.sql と同じ
--
-- 列
--   expected_entries : 通常のインデックスはテーブルの件数、部分インデックスは WHERE 条件に合う件数
--                      （GIN 等は内部キー数ではなく対象行数）
--   valid / ready    : どちらも t であること（f は作成失敗。プランナに使われない）
--   status           : OK / SKIP: partitioned parent（実体なし）/ SKIP: not populated（未作成データのマテビュー）/
--                      ERROR: <メッセージ>（そのインデックスのみエラーとし、次へ進む）
-- =====================================================================
\set ON_ERROR_STOP on
\if :{?schema_re}    \else \set schema_re '.*'    \endif
\if :{?est}          \else \set est on            \endif
\if :{?lock_timeout} \else \set lock_timeout 30s  \endif
\set QUIET on
SET search_path = pg_catalog;
SELECT set_config('lock_timeout', :'lock_timeout', false),
       set_config('struct_check.schema_re', :'schema_re', false) \g /dev/null

DO $$
DECLARE
  r   record;
  cnt bigint;
  st  text;
  buf text := '';
BEGIN
  FOR r IN
    SELECT x.indexrelid AS oid, n.nspname, t.relname, t.relkind, t.relispopulated,
           pg_get_expr(x.indpred, x.indrelid) AS pred
      FROM pg_index x
      JOIN pg_class t ON t.oid = x.indrelid
      JOIN pg_namespace n ON n.oid = t.relnamespace
     WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
       AND n.nspname ~ current_setting('struct_check.schema_re')
  LOOP
    cnt := NULL;
    IF r.relkind = 'p' THEN
      st := 'SKIP: partitioned parent';
    ELSIF r.relkind = 'm' AND NOT r.relispopulated THEN
      st := 'SKIP: not populated';
    ELSE
      BEGIN
        EXECUTE format('SELECT count(*) FROM ONLY %I.%I%s', r.nspname, r.relname,
                       coalesce(' WHERE ' || r.pred, '')) INTO cnt;
        st := 'OK';
      EXCEPTION WHEN OTHERS THEN
        st := 'ERROR: ' || SQLERRM;
      END;
    END IF;
    buf := buf || r.oid || E'\t' || coalesce(cnt::text, '') || E'\t'
               || regexp_replace(st, '[\t\n\r]', ' ', 'g') || E'\n';
  END LOOP;
  PERFORM set_config('struct_check.result', buf, false);
END
$$;
\set QUIET off

SELECT n.nspname  AS schema_name,
       t.relname  AS table_name,
       ic.relname AS index_name,
       am.amname  AS method,
       pg_get_expr(i.indpred, i.indrelid) AS partial_where,
       x.cnt      AS expected_entries,
       CASE WHEN :'est' = 'on' THEN ic.reltuples::bigint END AS est_entries,  -- ANALYZE / VACUUM 時点の推定
       i.indisvalid AS valid,
       i.indisready AS ready,
       x.status
  FROM (SELECT split_part(l, E'\t', 1)::oid                 AS oid,
               nullif(split_part(l, E'\t', 2), '')::bigint AS cnt,
               split_part(l, E'\t', 3)                     AS status
          FROM regexp_split_to_table(current_setting('struct_check.result'), E'\n') AS l
         WHERE l <> '') x
  JOIN pg_index i ON i.indexrelid = x.oid
  JOIN pg_class ic ON ic.oid = i.indexrelid
  JOIN pg_class t  ON t.oid  = i.indrelid
  JOIN pg_namespace n ON n.oid = t.relnamespace
  JOIN pg_am am ON am.oid = ic.relam
 ORDER BY n.nspname COLLATE "C", t.relname COLLATE "C", ic.relname COLLATE "C";
