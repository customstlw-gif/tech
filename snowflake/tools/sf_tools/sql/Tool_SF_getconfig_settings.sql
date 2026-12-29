-- =====================================================================
-- Tool_SF_getconfig_settings.sql : 2-5 パラメータ・アカウント情報
--   → output/yyyymmdd/settings/
--  前回の取得結果があれば、ツールが差分を logs/diff_from_<前回日付>.txt に出力します。
-- =====================================================================

-- @@ account_info out=settings/account_info
SELECT CURRENT_ORGANIZATION_NAME() AS ORGANIZATION_NAME,
       CURRENT_ACCOUNT_NAME()      AS ACCOUNT_NAME,
       CURRENT_ACCOUNT()           AS ACCOUNT_LOCATOR,
       CURRENT_REGION()            AS REGION,
       CURRENT_VERSION()           AS VERSION,
       CURRENT_USER()              AS USER_NAME,
       CURRENT_ROLE()              AS ROLE_NAME,
       CURRENT_WAREHOUSE()         AS WAREHOUSE_NAME;

-- @@ parameters_account out=settings/parameters_account cols=key,value,default,level,type,description
-- アカウントのパラメータ全件
SHOW PARAMETERS IN ACCOUNT;

-- @@ parameters_account_changed out=settings/parameters_account_changed
-- 既定値から変更された（またはアカウントで明示設定された）パラメータ
SHOW PARAMETERS IN ACCOUNT;
SELECT "key" AS KEY, "value" AS VALUE, "default" AS DEFAULT_VALUE, "level" AS LEVEL
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "level" = 'ACCOUNT' OR "value" <> "default"
ORDER BY "key";

-- @@ parameters_database out=settings/parameters_override scope=db
-- DB で上書きされたパラメータ
SHOW PARAMETERS IN DATABASE <% db %>;
SELECT 'DATABASE' AS OBJECT_TYPE, <% db_lit %> AS OBJECT_NAME,
       "key" AS KEY, "value" AS VALUE, "default" AS DEFAULT_VALUE
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "level" = 'DATABASE';

-- @@ parameters_schema out=settings/parameters_override scope=db foreach=schema
SHOW PARAMETERS IN SCHEMA <% schema %>;
SELECT 'SCHEMA' AS OBJECT_TYPE, <% schema_fqn_lit %> AS OBJECT_NAME,
       "key" AS KEY, "value" AS VALUE, "default" AS DEFAULT_VALUE
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "level" = 'SCHEMA';

-- @@ parameters_warehouse out=settings/parameters_override foreach=warehouse
SHOW PARAMETERS IN WAREHOUSE <% warehouse %>;
SELECT 'WAREHOUSE' AS OBJECT_TYPE, <% warehouse_lit %> AS OBJECT_NAME,
       "key" AS KEY, "value" AS VALUE, "default" AS DEFAULT_VALUE
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "level" = 'WAREHOUSE';

-- @@ parameters_user out=settings/parameters_override foreach=user optional=yes
-- ユーザー単位の上書き（TIMEZONE・NETWORK_POLICY など）
SHOW PARAMETERS IN USER <% user %>;
SELECT 'USER' AS OBJECT_TYPE, <% user_lit %> AS OBJECT_NAME,
       "key" AS KEY, "value" AS VALUE, "default" AS DEFAULT_VALUE
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "level" = 'USER';

-- @@ behavior_change_bundles out=settings/behavior_change_bundles optional=yes
SELECT SYSTEM$SHOW_ACTIVE_BEHAVIOR_CHANGE_BUNDLES() AS ACTIVE_BUNDLES;

-- @@ replication_accounts out=settings/replication_accounts optional=yes
SHOW REPLICATION ACCOUNTS;
