-- =====================================================================
-- Tool_SF_getconfig_ddl.sql : 2-2 DDL の取得（GET_DDL）
--   → output/yyyymmdd/ddl/
--  ツールが DB / スキーマ / 指定テーブル（TARGET_TABLES）ごとに展開して実行します。
--  GET_DDL の出力は "create or replace" 形式です。再実行用に使う場合は必ず内容を確認してください。
--
--  加えてツールは SHOW の結果から次の DDL を生成します（GET_DDL 非対応のため）:
--    account_warehouses.sql / account_roles_and_grants.sql / account_users.sql（パスワード・鍵は含まない）
-- =====================================================================

-- @@ database_ddl template=yes
SELECT GET_DDL('DATABASE', <% db_fqn_lit %>, TRUE) AS DDL;

-- @@ schema_ddl template=yes
SELECT GET_DDL('SCHEMA', <% schema_fqn_lit %>, TRUE) AS DDL;

-- @@ table_ddl template=yes
SELECT GET_DDL('TABLE', <% table_fqn_lit %>, TRUE) AS DDL;
