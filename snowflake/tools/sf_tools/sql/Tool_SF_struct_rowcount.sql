-- =====================================================================
-- Tool_SF_struct_rowcount.sql : テーブル行数・シーケンス値（構造チェック -r 指定時）
--
--  ROW_COUNT は Snowflake のメタデータ値で、通常テーブルでは正確な件数です
--  （PostgreSQL の推定件数とは異なります）。--exact を指定すると COUNT(*) も実行します。
--  --hash を指定すると HASH_AGG(*) でテーブル内容の一致も確認します（全件スキャン）。
--
--  ▼ 直接実行する場合
--    USE DATABASE SAMPLE_DB;  SET SCHEMA_RE = '.*';  SET EXCLUDE_RE = '';
-- =====================================================================

-- @@ rowcount is=yes
-- 出力列: SCHEMA_NAME, TABLE_NAME, TABLE_TYPE, ROW_COUNT
SELECT TABLE_SCHEMA AS SCHEMA_NAME,
       TABLE_NAME,
       IFF(IS_TRANSIENT = 'YES' AND TABLE_TYPE = 'BASE TABLE', 'TRANSIENT TABLE', TABLE_TYPE) AS TABLE_TYPE,
       ROW_COUNT
FROM INFORMATION_SCHEMA.TABLES
WHERE TABLE_TYPE IN ('BASE TABLE', 'EVENT TABLE')
  AND TABLE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(TABLE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(TABLE_SCHEMA, $EXCLUDE_RE, 'i');

-- @@ sequence is=yes
-- 出力列: SCHEMA_NAME, SEQUENCE_NAME, NEXT_VALUE, INCREMENT
-- 注意：Snowflake のシーケンスは連番の欠番を許容します。NEXT_VALUE が復元元以上であることを確認してください
SELECT SEQUENCE_SCHEMA AS SCHEMA_NAME,
       SEQUENCE_NAME,
       NEXT_VALUE,
       INCREMENT
FROM INFORMATION_SCHEMA.SEQUENCES
WHERE SEQUENCE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(SEQUENCE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(SEQUENCE_SCHEMA, $EXCLUDE_RE, 'i');

-- @@ exact_count template=yes
-- ツールがテーブルごとに生成して実行（<% table %> は "DB"."SCHEMA"."TABLE"）
SELECT COUNT(*) AS CNT FROM <% table %>;

-- @@ table_hash template=yes
SELECT HASH_AGG(*) AS H FROM <% table %>;
