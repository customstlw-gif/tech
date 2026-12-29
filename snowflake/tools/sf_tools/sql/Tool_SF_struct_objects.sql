-- =====================================================================
-- Tool_SF_struct_objects.sql : DB内オブジェクトの一覧（構造チェック用）
--
--  ・ツール（Tool_SF_struct_snapshot.py）が対象DBごとに USE DATABASE して実行します。
--  ・定義（DEFINITION）とコメントはツール側で md5 化して objects_list.txt に、
--    本文は objects_inventory.csv に出力します。
--  ・INFORMATION_SCHEMA を使うため反映はほぼリアルタイムです
--    （ACCOUNT_USAGE のような最大数時間の遅延がなく、移行・復元の直後に使えます）。
--
--  ▼ Snowsight 等で直接実行する場合は、先に以下を実行してください
--    USE DATABASE SAMPLE_DB;
--    SET SCHEMA_RE  = '.*';   -- 対象スキーマ（正規表現・完全一致・大文字小文字無視）
--    SET EXCLUDE_RE = '';     -- 除外スキーマ（正規表現・完全一致）
--
--  出力列（全ブロック共通）:
--    SCHEMA_NAME, OBJECT_TYPE, OBJECT_NAME, ATTRS, DEFINITION, COMMENT
--
--  ブロック指定: -- @@ <名前> [is=yes]（INFORMATION_SCHEMA系。--per-schema 時はスキーマ単位で実行）
--                [show=yes type=.. schema=.. key=.. cols=.. def=.. comment=..]
--                （SHOW 系。列の取り出しとスキーマ絞り込みはツール側で行う）
-- =====================================================================

-- @@ schemas is=yes
SELECT SCHEMA_NAME                                       AS SCHEMA_NAME,
       'SCHEMA'                                          AS OBJECT_TYPE,
       SCHEMA_NAME                                       AS OBJECT_NAME,
       'transient='       || COALESCE(IS_TRANSIENT, '')
       || ';managed_access=' || COALESCE(IS_MANAGED_ACCESS, '')
       || ';retention='   || COALESCE(TO_VARCHAR(RETENTION_TIME), '') AS ATTRS,
       NULL                                              AS DEFINITION,
       COMMENT                                           AS COMMENT
FROM INFORMATION_SCHEMA.SCHEMATA
WHERE SCHEMA_NAME <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(SCHEMA_NAME, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(SCHEMA_NAME, $EXCLUDE_RE, 'i');

-- @@ tables is=yes
-- テーブル（通常・TRANSIENT・外部・イベント・ダイナミック等）。列定義を1つの文字列にまとめて比較する
WITH c AS (
  SELECT TABLE_SCHEMA, TABLE_NAME,
         COUNT(*) AS COL_CNT,
         LISTAGG(
             COLUMN_NAME || ' ' || DATA_TYPE
             || COALESCE('(' || CHARACTER_MAXIMUM_LENGTH || ')',
                         '(' || NUMERIC_PRECISION || ',' || NUMERIC_SCALE || ')',
                         '(' || DATETIME_PRECISION || ')', '')
             || IFF(IS_NULLABLE = 'NO', ' NOT NULL', '')
             || COALESCE(' DEFAULT ' || COLUMN_DEFAULT, '')
             || IFF(IS_IDENTITY = 'YES', ' IDENTITY', '')
             || COALESCE(' COLLATE ' || NULLIF(COLLATION_NAME, ''), '')
             || COALESCE(' COMMENT ''' || COMMENT || '''', ''),
             '\n') WITHIN GROUP (ORDER BY ORDINAL_POSITION) AS COLS
  FROM INFORMATION_SCHEMA.COLUMNS
  WHERE TABLE_SCHEMA <> 'INFORMATION_SCHEMA'
    AND REGEXP_LIKE(TABLE_SCHEMA, $SCHEMA_RE, 'i')
    AND NOT REGEXP_LIKE(TABLE_SCHEMA, $EXCLUDE_RE, 'i')
  GROUP BY TABLE_SCHEMA, TABLE_NAME
)
SELECT t.TABLE_SCHEMA                                     AS SCHEMA_NAME,
       IFF(t.IS_TRANSIENT = 'YES' AND t.TABLE_TYPE = 'BASE TABLE',
           'TRANSIENT TABLE', t.TABLE_TYPE)               AS OBJECT_TYPE,
       t.TABLE_NAME                                       AS OBJECT_NAME,
       'cols='        || COALESCE(c.COL_CNT, 0)
       || ';cluster_by=' || COALESCE(t.CLUSTERING_KEY, '')
       || ';retention='  || COALESCE(TO_VARCHAR(t.RETENTION_TIME), '') AS ATTRS,
       c.COLS                                             AS DEFINITION,
       t.COMMENT                                          AS COMMENT
FROM INFORMATION_SCHEMA.TABLES t
LEFT JOIN c
  ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
WHERE t.TABLE_TYPE NOT IN ('VIEW', 'MATERIALIZED VIEW', 'TEMPORARY TABLE', 'LOCAL TEMPORARY')
  AND t.TABLE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(t.TABLE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(t.TABLE_SCHEMA, $EXCLUDE_RE, 'i');

-- @@ views is=yes
-- ビュー・マテリアライズドビュー。VIEW_DEFINITION は所有ロール以外では NULL になるため、
-- 列定義も併せて比較対象にする
WITH c AS (
  SELECT TABLE_SCHEMA, TABLE_NAME,
         COUNT(*) AS COL_CNT,
         LISTAGG(COLUMN_NAME || ' ' || DATA_TYPE, '\n')
           WITHIN GROUP (ORDER BY ORDINAL_POSITION) AS COLS
  FROM INFORMATION_SCHEMA.COLUMNS
  WHERE TABLE_SCHEMA <> 'INFORMATION_SCHEMA'
    AND REGEXP_LIKE(TABLE_SCHEMA, $SCHEMA_RE, 'i')
    AND NOT REGEXP_LIKE(TABLE_SCHEMA, $EXCLUDE_RE, 'i')
  GROUP BY TABLE_SCHEMA, TABLE_NAME
)
SELECT t.TABLE_SCHEMA                                     AS SCHEMA_NAME,
       t.TABLE_TYPE                                       AS OBJECT_TYPE,
       t.TABLE_NAME                                       AS OBJECT_NAME,
       'cols='     || COALESCE(c.COL_CNT, 0)
       || ';secure=' || COALESCE(v.IS_SECURE, '')         AS ATTRS,
       COALESCE(v.VIEW_DEFINITION, '(定義参照不可)')
         || '\n-- columns:\n' || COALESCE(c.COLS, '')     AS DEFINITION,
       t.COMMENT                                          AS COMMENT
FROM INFORMATION_SCHEMA.TABLES t
LEFT JOIN INFORMATION_SCHEMA.VIEWS v
  ON v.TABLE_SCHEMA = t.TABLE_SCHEMA AND v.TABLE_NAME = t.TABLE_NAME
LEFT JOIN c
  ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
WHERE t.TABLE_TYPE IN ('VIEW', 'MATERIALIZED VIEW')
  AND t.TABLE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(t.TABLE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(t.TABLE_SCHEMA, $EXCLUDE_RE, 'i');

-- @@ functions is=yes
SELECT FUNCTION_SCHEMA                                    AS SCHEMA_NAME,
       'FUNCTION'                                         AS OBJECT_TYPE,
       FUNCTION_NAME || COALESCE(ARGUMENT_SIGNATURE, '')  AS OBJECT_NAME,
       'returns='     || COALESCE(DATA_TYPE, '')
       || ';language=' || COALESCE(FUNCTION_LANGUAGE, '')
       || ';secure='   || COALESCE(IS_SECURE, '')          AS ATTRS,
       FUNCTION_DEFINITION                                AS DEFINITION,
       COMMENT                                            AS COMMENT
FROM INFORMATION_SCHEMA.FUNCTIONS
WHERE FUNCTION_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(FUNCTION_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(FUNCTION_SCHEMA, $EXCLUDE_RE, 'i');

-- @@ procedures is=yes
SELECT PROCEDURE_SCHEMA                                   AS SCHEMA_NAME,
       'PROCEDURE'                                        AS OBJECT_TYPE,
       PROCEDURE_NAME || COALESCE(ARGUMENT_SIGNATURE, '') AS OBJECT_NAME,
       'returns='     || COALESCE(DATA_TYPE, '')
       || ';language=' || COALESCE(PROCEDURE_LANGUAGE, '') AS ATTRS,
       PROCEDURE_DEFINITION                               AS DEFINITION,
       COMMENT                                            AS COMMENT
FROM INFORMATION_SCHEMA.PROCEDURES
WHERE PROCEDURE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(PROCEDURE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(PROCEDURE_SCHEMA, $EXCLUDE_RE, 'i');

-- @@ sequences is=yes
-- 現在値（NEXT_VALUE）は sequence.txt（-r 指定時）で比較する
SELECT SEQUENCE_SCHEMA                                    AS SCHEMA_NAME,
       'SEQUENCE'                                         AS OBJECT_TYPE,
       SEQUENCE_NAME                                      AS OBJECT_NAME,
       'type='       || COALESCE(DATA_TYPE, '')
       || ';start='   || COALESCE(TO_VARCHAR(START_VALUE), '')
       || ';increment=' || COALESCE(TO_VARCHAR(INCREMENT), '')
       || ';min='     || COALESCE(TO_VARCHAR(MINIMUM_VALUE), '')
       || ';max='     || COALESCE(TO_VARCHAR(MAXIMUM_VALUE), '')
       || ';cycle='   || COALESCE(CYCLE_OPTION, '')        AS ATTRS,
       NULL                                               AS DEFINITION,
       COMMENT                                            AS COMMENT
FROM INFORMATION_SCHEMA.SEQUENCES
WHERE SEQUENCE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(SEQUENCE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(SEQUENCE_SCHEMA, $EXCLUDE_RE, 'i');

-- @@ stages is=yes
SELECT STAGE_SCHEMA                                       AS SCHEMA_NAME,
       'STAGE'                                            AS OBJECT_TYPE,
       STAGE_NAME                                         AS OBJECT_NAME,
       'type='      || COALESCE(STAGE_TYPE, '')
       || ';url='    || COALESCE(STAGE_URL, '')
       || ';region=' || COALESCE(STAGE_REGION, '')        AS ATTRS,
       NULL                                               AS DEFINITION,
       COMMENT                                            AS COMMENT
FROM INFORMATION_SCHEMA.STAGES
WHERE STAGE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(STAGE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(STAGE_SCHEMA, $EXCLUDE_RE, 'i');

-- @@ file_formats is=yes
SELECT FILE_FORMAT_SCHEMA                                 AS SCHEMA_NAME,
       'FILE FORMAT'                                      AS OBJECT_TYPE,
       FILE_FORMAT_NAME                                   AS OBJECT_NAME,
       'type=' || COALESCE(FILE_FORMAT_TYPE, '')          AS ATTRS,
       TO_VARCHAR(OBJECT_CONSTRUCT_KEEP_NULL(
         'FIELD_DELIMITER',               FIELD_DELIMITER,
         'RECORD_DELIMITER',              RECORD_DELIMITER,
         'SKIP_HEADER',                   SKIP_HEADER,
         'FIELD_OPTIONALLY_ENCLOSED_BY',  FIELD_OPTIONALLY_ENCLOSED_BY,
         'ESCAPE',                        ESCAPE,
         'ESCAPE_UNENCLOSED_FIELD',       ESCAPE_UNENCLOSED_FIELD,
         'NULL_IF',                       NULL_IF,
         'TRIM_SPACE',                    TRIM_SPACE,
         'COMPRESSION',                   COMPRESSION,
         'DATE_FORMAT',                   DATE_FORMAT,
         'TIME_FORMAT',                   TIME_FORMAT,
         'TIMESTAMP_FORMAT',              TIMESTAMP_FORMAT,
         'BINARY_FORMAT',                 BINARY_FORMAT,
         'ERROR_ON_COLUMN_COUNT_MISMATCH', ERROR_ON_COLUMN_COUNT_MISMATCH)) AS DEFINITION,
       COMMENT                                            AS COMMENT
FROM INFORMATION_SCHEMA.FILE_FORMATS
WHERE FILE_FORMAT_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(FILE_FORMAT_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(FILE_FORMAT_SCHEMA, $EXCLUDE_RE, 'i');

-- @@ pipes is=yes
SELECT PIPE_SCHEMA                                        AS SCHEMA_NAME,
       'PIPE'                                             AS OBJECT_TYPE,
       PIPE_NAME                                          AS OBJECT_NAME,
       'auto_ingest=' || COALESCE(TO_VARCHAR(IS_AUTOINGEST_ENABLED), '') AS ATTRS,
       DEFINITION                                         AS DEFINITION,
       COMMENT                                            AS COMMENT
FROM INFORMATION_SCHEMA.PIPES
WHERE PIPE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(PIPE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(PIPE_SCHEMA, $EXCLUDE_RE, 'i');

-- ---------------------------------------------------------------------
-- 以下は SHOW 系（INFORMATION_SCHEMA にビューがないオブジェクト）
--   IN DATABASE の後ろの名前を省略すると、カレントデータベースが対象になります
-- ---------------------------------------------------------------------

-- @@ streams show=yes type=STREAM schema=schema_name key=name cols=source_type,type,mode def=table_name comment=comment
SHOW STREAMS IN DATABASE;

-- @@ tasks show=yes type=TASK schema=schema_name key=name cols=warehouse,schedule,predecessors,condition,allow_overlapping_execution,state def=definition comment=comment
-- 注意：クローン直後のタスクは SUSPENDED になるため、state の差分は想定どおりの場合があります
SHOW TASKS IN DATABASE;

-- @@ dynamic_tables show=yes type=DYNAMIC_TABLE_DEF schema=schema_name key=name cols=target_lag,warehouse,refresh_mode def=text comment=comment
-- ダイナミックテーブルは tables ブロックにも（列定義として）出力されます。こちらは定義SQL・ラグ
SHOW DYNAMIC TABLES IN DATABASE;

-- @@ alerts show=yes type=ALERT schema=schema_name key=name cols=warehouse,schedule,state def=condition comment=comment optional=yes
SHOW ALERTS IN DATABASE;

-- @@ masking_policies show=yes type=MASKING_POLICY schema=schema_name key=name cols=kind comment=comment optional=yes
SHOW MASKING POLICIES IN DATABASE;

-- @@ row_access_policies show=yes type=ROW_ACCESS_POLICY schema=schema_name key=name cols=kind comment=comment optional=yes
SHOW ROW ACCESS POLICIES IN DATABASE;

-- @@ tags show=yes type=TAG schema=schema_name key=name cols=allowed_values comment=comment optional=yes
SHOW TAGS IN DATABASE;

-- @@ database_roles show=yes type=DATABASE_ROLE key=name comment=comment optional=yes
SHOW DATABASE ROLES IN DATABASE <% db %>;

-- @@ streamlits show=yes type=STREAMLIT schema=schema_name key=name cols=title,query_warehouse comment=comment optional=yes detail=streamlit
-- Streamlit アプリ。定義（def_md5）には、下の streamlit_desc の主要項目と
-- streamlit_files のソースファイル一覧（パス・サイズ・md5）を使います（アプリのコード変更を検知）
SHOW STREAMLITS IN DATABASE;

-- @@ streamlit_desc helper=yes keys=title,main_file,query_warehouse,root_location,default_version,default_packages,user_packages,import_urls,external_access_integrations,external_access_secrets
-- streamlits の各行に対してツールが実行（keys に挙げた項目だけ比較。url_id など環境で変わる項目は除外）
DESCRIBE STREAMLIT <% streamlit %>;

-- @@ streamlit_files helper=yes
-- DESCRIBE の live_version_location_uri（新方式）または root_location（旧方式 = ステージ）を一覧
--   旧方式はステージの READ 権限が必要。取得できない場合は警告にして一覧なしで比較します
LIST <% location_lit %>;
