-- =====================================================================
-- Tool_SF_getconfig_table_def.sql : 2-3 テーブル・カラム定義書
--   → output/yyyymmdd/table_definitions/
--  INFORMATION_SCHEMA（リアルタイム）を DB ごとに参照します。
--  ツールはこの結果から inventory_count.csv / tables_without_pk.csv と
--  テーブルごとの定義書（Markdown）も作成します。
--
--  ▼ 直接実行する場合
--    USE DATABASE SAMPLE_DB;  SET SCHEMA_RE = '.*';  SET EXCLUDE_RE = '';
--    （<% db %> は "SAMPLE_DB" に置き換え）
-- =====================================================================

-- @@ tables out=table_definitions/tables scope=db is=yes
SELECT TABLE_CATALOG, TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE, IS_TRANSIENT,
       CLUSTERING_KEY, AUTO_CLUSTERING_ON, ROW_COUNT, BYTES,
       ROUND(BYTES / 1024 / 1024, 2) AS SIZE_MB,
       RETENTION_TIME, TABLE_OWNER, COMMENT, CREATED, LAST_ALTERED
FROM INFORMATION_SCHEMA.TABLES
WHERE TABLE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND TABLE_TYPE NOT IN ('TEMPORARY TABLE', 'LOCAL TEMPORARY')
  AND REGEXP_LIKE(TABLE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(TABLE_SCHEMA, $EXCLUDE_RE, 'i')
ORDER BY TABLE_SCHEMA, TABLE_NAME;

-- @@ columns out=table_definitions/columns scope=db is=yes
SELECT TABLE_CATALOG, TABLE_SCHEMA, TABLE_NAME, ORDINAL_POSITION, COLUMN_NAME,
       DATA_TYPE, CHARACTER_MAXIMUM_LENGTH, NUMERIC_PRECISION, NUMERIC_SCALE, DATETIME_PRECISION,
       IS_NULLABLE, COLUMN_DEFAULT, IS_IDENTITY, IDENTITY_START, IDENTITY_INCREMENT,
       COLLATION_NAME, COMMENT
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(TABLE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(TABLE_SCHEMA, $EXCLUDE_RE, 'i')
ORDER BY TABLE_SCHEMA, TABLE_NAME, ORDINAL_POSITION;

-- @@ views out=table_definitions/views scope=db is=yes
SELECT TABLE_CATALOG, TABLE_SCHEMA, TABLE_NAME, IS_SECURE, TABLE_OWNER,
       VIEW_DEFINITION, COMMENT, CREATED, LAST_ALTERED
FROM INFORMATION_SCHEMA.VIEWS
WHERE TABLE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(TABLE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(TABLE_SCHEMA, $EXCLUDE_RE, 'i')
ORDER BY TABLE_SCHEMA, TABLE_NAME;

-- @@ table_constraints out=table_definitions/table_constraints scope=db is=yes
-- Snowflake の制約は NOT NULL 以外は情報制約（強制されない）です
SELECT CONSTRAINT_CATALOG, CONSTRAINT_SCHEMA, CONSTRAINT_NAME,
       TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_TYPE, ENFORCED, COMMENT
FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS
WHERE TABLE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(TABLE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(TABLE_SCHEMA, $EXCLUDE_RE, 'i')
ORDER BY TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_NAME;

-- @@ primary_keys out=table_definitions/primary_keys scope=db schema=schema_name cols=database_name,schema_name,table_name,column_name,key_sequence,constraint_name,rely,comment
SHOW PRIMARY KEYS IN DATABASE <% db %>;

-- @@ unique_keys out=table_definitions/unique_keys scope=db schema=schema_name cols=database_name,schema_name,table_name,column_name,key_sequence,constraint_name,rely,comment optional=yes
SHOW UNIQUE KEYS IN DATABASE <% db %>;

-- @@ foreign_keys out=table_definitions/foreign_keys scope=db schema=fk_schema_name cols=fk_database_name,fk_schema_name,fk_table_name,fk_column_name,key_sequence,fk_name,pk_database_name,pk_schema_name,pk_table_name,pk_column_name,pk_name,update_rule,delete_rule,rely,comment
SHOW IMPORTED KEYS IN DATABASE <% db %>;

-- @@ functions out=table_definitions/functions scope=db is=yes
SELECT *
FROM INFORMATION_SCHEMA.FUNCTIONS
WHERE FUNCTION_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(FUNCTION_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(FUNCTION_SCHEMA, $EXCLUDE_RE, 'i')
ORDER BY FUNCTION_SCHEMA, FUNCTION_NAME, ARGUMENT_SIGNATURE;

-- @@ procedures out=table_definitions/procedures scope=db is=yes
SELECT *
FROM INFORMATION_SCHEMA.PROCEDURES
WHERE PROCEDURE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(PROCEDURE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(PROCEDURE_SCHEMA, $EXCLUDE_RE, 'i')
ORDER BY PROCEDURE_SCHEMA, PROCEDURE_NAME, ARGUMENT_SIGNATURE;

-- @@ sequences out=table_definitions/sequences scope=db is=yes
SELECT *
FROM INFORMATION_SCHEMA.SEQUENCES
WHERE SEQUENCE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(SEQUENCE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(SEQUENCE_SCHEMA, $EXCLUDE_RE, 'i')
ORDER BY SEQUENCE_SCHEMA, SEQUENCE_NAME;

-- @@ stages out=table_definitions/stages scope=db is=yes
SELECT *
FROM INFORMATION_SCHEMA.STAGES
WHERE STAGE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(STAGE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(STAGE_SCHEMA, $EXCLUDE_RE, 'i')
ORDER BY STAGE_SCHEMA, STAGE_NAME;

-- @@ file_formats out=table_definitions/file_formats scope=db is=yes
SELECT *
FROM INFORMATION_SCHEMA.FILE_FORMATS
WHERE FILE_FORMAT_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(FILE_FORMAT_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(FILE_FORMAT_SCHEMA, $EXCLUDE_RE, 'i')
ORDER BY FILE_FORMAT_SCHEMA, FILE_FORMAT_NAME;

-- @@ pipes out=table_definitions/pipes scope=db is=yes
SELECT *
FROM INFORMATION_SCHEMA.PIPES
WHERE PIPE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(PIPE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(PIPE_SCHEMA, $EXCLUDE_RE, 'i')
ORDER BY PIPE_SCHEMA, PIPE_NAME;
