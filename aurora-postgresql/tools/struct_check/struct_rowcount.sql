-- =====================================================================
-- struct_rowcount.sql : テーブル単位の件数（正確な件数 count(*) と統計上の推定件数）
--   対象 : PostgreSQL 12 以降 / Aurora PostgreSQL（psql 必須）
--   権限 : 対象テーブルの SELECT 権限が必要（count(*) を実行するため）
--
-- 実行例
--   スキーマ単位 : psql -X -A -F'|' -P footer=off -v schema_re='^sample_schema$' -f struct_rowcount.sql
--   DB 単位      : psql -X -A -F'|' -P footer=off -f struct_rowcount.sql
--   ※ 1 行目に列名のヘッダを出力（ヘッダが不要な場合は -t を付けて -At で実行）
--   比較用       : -v est=off を付けると推定値（est_rows / live_tup）を出力しない
--
-- 変数
--   schema_re    : 対象スキーマの正規表現（省略時はシステムスキーマ以外の全スキーマ = DB 単位）
--   est          : on（既定）= 推定値も出力 / off = 出力しない（ANALYZE 等で変わるため比較から外す）
--   lock_timeout : テーブルのロック待ちの上限（既定 30s）。超えた場合はそのテーブルを ERROR として次へ進む
--
-- status 列
--   OK                    : 件数を取得
--   SKIP: not populated   : 未作成データのマテビュー（WITH NO DATA / REFRESH 未実行）。count(*) できないためスキップ
--   ERROR: <メッセージ>   : 権限不足・ロック待ちタイムアウト等。そのテーブルのみエラーとし、次のテーブルへ進む
--
-- 注意 : パーティション親（kind=partitioned）の件数は配下パーティションの合計。
--        count(*) はテーブル全体を読むため、大きなテーブルでは時間と I/O がかかる。
--        一時オブジェクトを作らないため、リーダーエンドポイントでも実行可能。
-- =====================================================================
\set ON_ERROR_STOP on
\if :{?schema_re}    \else \set schema_re '.*'    \endif
\if :{?est}          \else \set est on            \endif
\if :{?lock_timeout} \else \set lock_timeout 30s  \endif
\set QUIET on
SET search_path = pg_catalog;
SELECT set_config('lock_timeout', :'lock_timeout', false),
       set_config('struct_check.schema_re', :'schema_re', false) \g /dev/null

-- テーブルごとに例外処理つきで count(*) を実行し、結果をセッション変数に蓄積する
DO $$
DECLARE
  r   record;
  cnt bigint;
  st  text;
  buf text := '';
BEGIN
  FOR r IN
    SELECT c.oid, n.nspname, c.relname, c.relkind, c.relispopulated
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind IN ('r','p','m')
       AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
       AND n.nspname ~ current_setting('struct_check.schema_re')
       AND NOT EXISTS (SELECT 1 FROM pg_depend d                   -- 拡張機能のテーブルは除外
                        WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')
  LOOP
    cnt := NULL;
    IF r.relkind = 'm' AND NOT r.relispopulated THEN
      st := 'SKIP: not populated';
    ELSE
      BEGIN
        EXECUTE format('SELECT count(*) FROM %I.%I', r.nspname, r.relname) INTO cnt;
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

SELECT n.nspname AS schema_name,
       c.relname AS table_name,
       CASE c.relkind WHEN 'p' THEN 'partitioned' WHEN 'm' THEN 'matview'
                      ELSE CASE WHEN c.relispartition THEN 'partition' ELSE 'table' END END AS kind,
       x.cnt     AS exact_rows,
       CASE WHEN :'est' = 'on' THEN c.reltuples::bigint END AS est_rows,   -- ANALYZE 時点の推定（-1 = 未 ANALYZE）
       CASE WHEN :'est' = 'on' THEN s.n_live_tup END        AS live_tup,   -- 統計情報上の生存行数（推定）
       x.status
  FROM (SELECT split_part(l, E'\t', 1)::oid                 AS oid,
               nullif(split_part(l, E'\t', 2), '')::bigint AS cnt,
               split_part(l, E'\t', 3)                     AS status
          FROM regexp_split_to_table(current_setting('struct_check.result'), E'\n') AS l
         WHERE l <> '') x
  JOIN pg_class c ON c.oid = x.oid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid
 ORDER BY n.nspname COLLATE "C", c.relname COLLATE "C";
