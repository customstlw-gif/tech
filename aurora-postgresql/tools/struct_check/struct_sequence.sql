-- =====================================================================
-- struct_sequence.sql : シーケンス単位の現在値（last_value / is_called）
--   対象 : PostgreSQL 12 以降 / Aurora PostgreSQL（psql 必須）
--   権限 : 対象シーケンスの SELECT 権限が必要（現在値を読むため）
--
-- 実行例
--   スキーマ単位 : psql -X -A -F'|' -P footer=off -v schema_re='^sample_schema$' -f struct_sequence.sql
--   DB 単位      : psql -X -A -F'|' -P footer=off -f struct_sequence.sql
--   ※ 1 行目に列名のヘッダを出力（ヘッダが不要な場合は -t を付けて -At で実行）
--
-- 列
--   data_type   : シーケンスの型（smallint / integer / bigint）
--   last_value  : 最後に払い出した値（is_called = f の場合は、次の nextval で返る値）
--   is_called   : t = last_value は払い出し済み / f = 未払い出し（作成直後や setval(..., false) 後）
--   remaining   : 最大値（増分が負の場合は最小値）までの残り払い出し可能数（枯渇の目安）
--   owned_by    : 紐付く列（serial / identity 列。OWNED BY）。独立したシーケンスは空欄
--   status      : OK / ERROR: <メッセージ>（権限不足・ロック待ちタイムアウト等。そのシーケンスのみエラーとし次へ進む）
--
-- 変数
--   schema_re / lock_timeout : struct_rowcount.sql と同じ
--
-- 注意 : リストア（pg_restore）は setval(last_value, is_called) で現在値を復元するため、
--        バックアップ取得時点の値と一致するのが正常。アプリが稼働中の DB では取得時点の違いで差分が出る。
--        一時オブジェクトを作らないため、リーダーエンドポイントでも実行可能。
-- =====================================================================
\set ON_ERROR_STOP on
\if :{?schema_re}    \else \set schema_re '.*'    \endif
\if :{?lock_timeout} \else \set lock_timeout 30s  \endif
\set QUIET on
SET search_path = pg_catalog;
SELECT set_config('lock_timeout', :'lock_timeout', false),
       set_config('struct_check.schema_re', :'schema_re', false) \g /dev/null

-- シーケンスごとに例外処理つきで現在値を読み、結果をセッション変数に蓄積する
DO $$
DECLARE
  r   record;
  lv  bigint;
  ic  boolean;
  st  text;
  buf text := '';
BEGIN
  FOR r IN
    SELECT c.oid, n.nspname, c.relname
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind = 'S'
       AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
       AND n.nspname ~ current_setting('struct_check.schema_re')
       AND NOT EXISTS (SELECT 1 FROM pg_depend d                   -- 拡張機能のシーケンスは除外
                        WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')
  LOOP
    lv := NULL; ic := NULL;
    BEGIN
      EXECUTE format('SELECT last_value, is_called FROM %I.%I', r.nspname, r.relname) INTO lv, ic;
      st := 'OK';
    EXCEPTION WHEN OTHERS THEN
      st := 'ERROR: ' || SQLERRM;
    END;
    buf := buf || r.oid || E'\t' || coalesce(lv::text, '') || E'\t' || coalesce(ic::text, '') || E'\t'
               || regexp_replace(st, '[\t\n\r]', ' ', 'g') || E'\n';
  END LOOP;
  PERFORM set_config('struct_check.result', buf, false);
END
$$;
\set QUIET off

SELECT n.nspname  AS schema_name,
       c.relname  AS sequence_name,
       format_type(q.seqtypid, NULL) AS data_type,
       x.lv       AS last_value,
       CASE x.ic WHEN 'true' THEN 't' WHEN 'false' THEN 'f' END AS is_called,
       floor(CASE WHEN x.lv IS NULL THEN NULL
                  WHEN q.seqincrement > 0
                       THEN (q.seqmax::numeric - x.lv
                             + CASE WHEN x.ic = 'true' THEN 0 ELSE q.seqincrement END) / q.seqincrement
                  ELSE      (x.lv - q.seqmin::numeric
                             + CASE WHEN x.ic = 'true' THEN 0 ELSE -q.seqincrement END) / -q.seqincrement
             END)::bigint AS remaining,
       (SELECT d.refobjid::regclass || '.' || a.attname
          FROM pg_depend d
          JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
         WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid
           AND d.refclassid = 'pg_class'::regclass AND d.deptype IN ('a','i')
         LIMIT 1) AS owned_by,
       x.status
  FROM (SELECT split_part(l, E'\t', 1)::oid                 AS oid,
               nullif(split_part(l, E'\t', 2), '')::bigint AS lv,
               split_part(l, E'\t', 3)                     AS ic,
               split_part(l, E'\t', 4)                     AS status
          FROM regexp_split_to_table(current_setting('struct_check.result'), E'\n') AS l
         WHERE l <> '') x
  JOIN pg_class c ON c.oid = x.oid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_sequence q ON q.seqrelid = c.oid
 ORDER BY n.nspname COLLATE "C", c.relname COLLATE "C";
