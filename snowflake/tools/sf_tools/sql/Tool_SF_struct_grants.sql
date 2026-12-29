-- =====================================================================
-- Tool_SF_struct_grants.sql : DB内オブジェクトの権限（構造チェック -p 指定時）
--  出力列: SCHEMA_NAME, OBJECT_TYPE, OBJECT_NAME, GRANTEE, PRIVILEGE, GRANT_OPTION
--
--  注意：DB をクローンした場合、DB 自体への権限はコピーされません（配下のオブジェクトの権限はコピーされます）。
--        付与者（GRANTOR）は環境で変わりやすいため比較対象から外しています。
--
--  ▼ 直接実行する場合
--    USE DATABASE SAMPLE_DB;  SET SCHEMA_RE = '.*';  SET EXCLUDE_RE = '';
-- =====================================================================

-- @@ object_privileges is=yes
SELECT COALESCE(OBJECT_SCHEMA, '') AS SCHEMA_NAME,
       OBJECT_TYPE,
       OBJECT_NAME,
       GRANTEE,
       PRIVILEGE_TYPE AS PRIVILEGE,
       IS_GRANTABLE   AS GRANT_OPTION
FROM INFORMATION_SCHEMA.OBJECT_PRIVILEGES
WHERE OBJECT_SCHEMA IS NULL
   OR (OBJECT_SCHEMA <> 'INFORMATION_SCHEMA'
       AND REGEXP_LIKE(OBJECT_SCHEMA, $SCHEMA_RE, 'i')
       AND NOT REGEXP_LIKE(OBJECT_SCHEMA, $EXCLUDE_RE, 'i'))
UNION
SELECT TABLE_SCHEMA, 'TABLE', TABLE_NAME, GRANTEE, PRIVILEGE_TYPE, IS_GRANTABLE
FROM INFORMATION_SCHEMA.TABLE_PRIVILEGES
WHERE TABLE_SCHEMA <> 'INFORMATION_SCHEMA'
  AND REGEXP_LIKE(TABLE_SCHEMA, $SCHEMA_RE, 'i')
  AND NOT REGEXP_LIKE(TABLE_SCHEMA, $EXCLUDE_RE, 'i');

-- @@ future_grants_database
SHOW FUTURE GRANTS IN DATABASE <% db %>;
SELECT '' AS SCHEMA_NAME, 'FUTURE ' || "grant_on" AS OBJECT_TYPE, "name" AS OBJECT_NAME,
       "grantee_name" AS GRANTEE, "privilege" AS PRIVILEGE, "grant_option" AS GRANT_OPTION
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

-- @@ future_grants_schema foreach=schema
-- スキーマ単位の FUTURE GRANTS（DB単位より優先される点に注意）
SHOW FUTURE GRANTS IN SCHEMA <% schema %>;
SELECT <% schema_lit %> AS SCHEMA_NAME, 'FUTURE ' || "grant_on" AS OBJECT_TYPE, "name" AS OBJECT_NAME,
       "grantee_name" AS GRANTEE, "privilege" AS PRIVILEGE, "grant_option" AS GRANT_OPTION
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
