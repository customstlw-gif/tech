-- =====================================================================
-- Tool_SF_getconfig_objects.sql : 2-1 オブジェクト一覧（SHOW の結果をそのまま CSV に保存）
--   → output/yyyymmdd/objects/<名前>.csv
--
--  ブロック指定:
--    out=<出力先>      出力ファイル（output/yyyymmdd/ からの相対・拡張子なし）
--    scope=db          対象DBごとに実行して1ファイルにまとめる（<% db %> = "DB名"）
--    schema=<列名>     その列でスキーマ絞り込み（TARGET_SCHEMAS / EXCLUDE_SCHEMAS）
--    optional=yes      権限不足・未提供機能などで失敗しても警告のみ
-- =====================================================================

-- ---- アカウント単位 --------------------------------------------------
-- @@ warehouses out=objects/warehouses
SHOW WAREHOUSES;

-- @@ databases out=objects/databases
SHOW DATABASES;

-- @@ resource_monitors out=objects/resource_monitors optional=yes
SHOW RESOURCE MONITORS;

-- @@ integrations out=objects/integrations optional=yes
SHOW INTEGRATIONS;

-- @@ network_policies out=objects/network_policies optional=yes
SHOW NETWORK POLICIES;

-- @@ shares out=objects/shares optional=yes
SHOW SHARES;

-- @@ replication_groups out=objects/replication_groups optional=yes
SHOW REPLICATION GROUPS;

-- @@ failover_groups out=objects/failover_groups optional=yes
SHOW FAILOVER GROUPS;

-- @@ compute_pools out=objects/compute_pools optional=yes
SHOW COMPUTE POOLS;

-- @@ external_volumes out=objects/external_volumes optional=yes
SHOW EXTERNAL VOLUMES;

-- ---- DB単位（TARGET_DBS の各DB） ------------------------------------
-- @@ schemas out=objects/schemas scope=db schema=name
SHOW SCHEMAS IN DATABASE <% db %>;

-- @@ tables out=objects/tables scope=db schema=schema_name
SHOW TABLES IN DATABASE <% db %>;

-- @@ views out=objects/views scope=db schema=schema_name
SHOW VIEWS IN DATABASE <% db %>;

-- @@ materialized_views out=objects/materialized_views scope=db schema=schema_name optional=yes
SHOW MATERIALIZED VIEWS IN DATABASE <% db %>;

-- @@ dynamic_tables out=objects/dynamic_tables scope=db schema=schema_name optional=yes
SHOW DYNAMIC TABLES IN DATABASE <% db %>;

-- @@ external_tables out=objects/external_tables scope=db schema=schema_name optional=yes
SHOW EXTERNAL TABLES IN DATABASE <% db %>;

-- @@ stages out=objects/stages scope=db schema=schema_name
SHOW STAGES IN DATABASE <% db %>;

-- @@ file_formats out=objects/file_formats scope=db schema=schema_name
SHOW FILE FORMATS IN DATABASE <% db %>;

-- @@ pipes out=objects/pipes scope=db schema=schema_name
SHOW PIPES IN DATABASE <% db %>;

-- @@ streams out=objects/streams scope=db schema=schema_name
SHOW STREAMS IN DATABASE <% db %>;

-- @@ tasks out=objects/tasks scope=db schema=schema_name
SHOW TASKS IN DATABASE <% db %>;

-- @@ alerts out=objects/alerts scope=db schema=schema_name optional=yes
SHOW ALERTS IN DATABASE <% db %>;

-- @@ sequences out=objects/sequences scope=db schema=schema_name
SHOW SEQUENCES IN DATABASE <% db %>;

-- @@ user_functions out=objects/user_functions scope=db schema=schema_name optional=yes
SHOW USER FUNCTIONS IN DATABASE <% db %>;

-- @@ user_procedures out=objects/user_procedures scope=db schema=schema_name optional=yes
SHOW USER PROCEDURES IN DATABASE <% db %>;

-- @@ masking_policies out=objects/masking_policies scope=db schema=schema_name optional=yes
SHOW MASKING POLICIES IN DATABASE <% db %>;

-- @@ row_access_policies out=objects/row_access_policies scope=db schema=schema_name optional=yes
SHOW ROW ACCESS POLICIES IN DATABASE <% db %>;

-- @@ tags out=objects/tags scope=db schema=schema_name optional=yes
SHOW TAGS IN DATABASE <% db %>;

-- @@ network_rules out=objects/network_rules scope=db schema=schema_name optional=yes
SHOW NETWORK RULES IN DATABASE <% db %>;

-- @@ secrets out=objects/secrets scope=db schema=schema_name optional=yes
-- シークレットの値そのものは SHOW では表示されません
SHOW SECRETS IN DATABASE <% db %>;

-- @@ git_repositories out=objects/git_repositories scope=db schema=schema_name optional=yes
SHOW GIT REPOSITORIES IN DATABASE <% db %>;

-- @@ streamlits out=objects/streamlits scope=db schema=schema_name optional=yes
SHOW STREAMLITS IN DATABASE <% db %>;
