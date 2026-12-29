-- =====================================================================
-- Tool_SF_struct_db.sql : データベース単位の属性・パラメータ（構造チェック用）
--  出力列: SECTION, KEY, VALUE   → db.txt（DB名|SECTION|KEY|VALUE）
--
--  ▼ 直接実行する場合
--    USE DATABASE SAMPLE_DB;
--    snow sql -f struct_db.sql -D "db=SAMPLE_DB" のように <% db %> を渡すか、手で置き換えてください
-- =====================================================================

-- @@ database_attrs
SELECT 'DATABASE' AS SECTION, 'transient' AS KEY, COALESCE(IS_TRANSIENT, '') AS VALUE
FROM INFORMATION_SCHEMA.DATABASES WHERE DATABASE_NAME = CURRENT_DATABASE()
UNION ALL
SELECT 'DATABASE', 'retention_time', COALESCE(TO_VARCHAR(RETENTION_TIME), '')
FROM INFORMATION_SCHEMA.DATABASES WHERE DATABASE_NAME = CURRENT_DATABASE()
UNION ALL
SELECT 'DATABASE', 'comment', COALESCE(COMMENT, '')
FROM INFORMATION_SCHEMA.DATABASES WHERE DATABASE_NAME = CURRENT_DATABASE();

-- @@ database_parameters
-- DB に明示設定されたパラメータ（level = DATABASE）のみ
SHOW PARAMETERS IN DATABASE <% db %>;
SELECT 'DB_PARAMETER' AS SECTION, "key" AS KEY, "value" AS VALUE
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "level" = 'DATABASE';

-- @@ schema_parameters foreach=schema
-- スキーマに明示設定されたパラメータ（level = SCHEMA）
SHOW PARAMETERS IN SCHEMA <% schema %>;
SELECT 'SCHEMA_PARAMETER' AS SECTION, <% schema_lit %> || '.' || "key" AS KEY, "value" AS VALUE
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "level" = 'SCHEMA';
