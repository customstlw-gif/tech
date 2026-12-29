-- =====================================================================
-- Tool_SF_getconfig_privileges.sql : 2-4 権限構成
--   → output/yyyymmdd/privileges/
--  SHOW GRANTS をロール・ユーザーごとに実行するため、ACCOUNT_USAGE（最大2時間程度の遅延）と違い
--  実行時点の権限が取得できます。ロール・ユーザーが多いと時間がかかります。
--  ツールはこの結果から role_hierarchy.csv（直接の親子）・role_inheritance.csv（継承の展開）・
--  user_effective_roles.csv（ユーザーが実質的に使えるロール）も作成します。
--
--  ブロック指定（Tool_SF_getconfig_objects.sql の説明に加えて）:
--    foreach=role|user|schema|dbrole  一覧の要素ごとに実行（<% role %> などに "名前" が入る）
--    cols=<列,...>                    出力する列（作成日時など比較の妨げになる列を除く）
--    with_item=<列名>                 反復中の要素名を先頭列として追加
-- =====================================================================

-- @@ roles out=privileges/roles cols=name,owner,comment,granted_to_roles,granted_roles,assigned_to_users
SHOW ROLES;

-- @@ grants_to_roles out=privileges/grants_to_roles foreach=role cols=grantee_name,privilege,granted_on,name,grant_option,granted_by
SHOW GRANTS TO ROLE <% role %>;

-- @@ users out=privileges/users cols=name,login_name,type,disabled,default_role,default_warehouse,default_namespace,default_secondary_roles,has_password,has_rsa_public_key,has_mfa,owner,comment
-- メールアドレス・氏名・最終ログイン日時などは出力しません（ユーザー棚卸しは 05章の ACCOUNT_USAGE.USERS を利用）
SHOW USERS;

-- @@ grants_to_users out=privileges/grants_to_users foreach=user cols=grantee_name,role,granted_by
SHOW GRANTS TO USER <% user %>;

-- @@ database_roles out=privileges/database_roles scope=db with_item=database_name cols=name,owner,comment,granted_to_roles,granted_to_database_roles,granted_database_roles optional=yes
SHOW DATABASE ROLES IN DATABASE <% db %>;

-- @@ grants_to_database_roles out=privileges/grants_to_database_roles scope=db foreach=dbrole cols=grantee_name,privilege,granted_on,name,grant_option,granted_by optional=yes
SHOW GRANTS TO DATABASE ROLE <% dbrole %>;

-- @@ future_grants_database out=privileges/future_grants scope=db with_item=scope cols=privilege,grant_on,name,grant_to,grantee_name,grant_option
SHOW FUTURE GRANTS IN DATABASE <% db %>;

-- @@ future_grants_schema out=privileges/future_grants scope=db foreach=schema with_item=scope cols=privilege,grant_on,name,grant_to,grantee_name,grant_option
-- スキーマ単位の FUTURE GRANTS がある場合、同じ種類のオブジェクトには DB 単位の FUTURE GRANTS は適用されません
SHOW FUTURE GRANTS IN SCHEMA <% schema %>;

-- @@ object_privileges out=privileges/object_privileges scope=db is=yes
-- DB・スキーマ・オブジェクトへの権限（INFORMATION_SCHEMA）
SELECT GRANTOR, GRANTEE, OBJECT_CATALOG, OBJECT_SCHEMA, OBJECT_NAME, OBJECT_TYPE, PRIVILEGE_TYPE, IS_GRANTABLE
FROM INFORMATION_SCHEMA.OBJECT_PRIVILEGES
WHERE OBJECT_SCHEMA IS NULL
   OR (OBJECT_SCHEMA <> 'INFORMATION_SCHEMA'
       AND REGEXP_LIKE(OBJECT_SCHEMA, $SCHEMA_RE, 'i')
       AND NOT REGEXP_LIKE(OBJECT_SCHEMA, $EXCLUDE_RE, 'i'))
ORDER BY OBJECT_SCHEMA, OBJECT_NAME, GRANTEE, PRIVILEGE_TYPE;

-- @@ policy_references out=privileges/policy_references optional=yes
-- マスキング／行アクセス等のポリシー適用先（ACCOUNT_USAGE のため反映に最大2時間程度の遅延あり。要 GOVERNANCE_VIEWER 等）
SELECT POLICY_DB, POLICY_SCHEMA, POLICY_NAME, POLICY_KIND,
       REF_DATABASE_NAME, REF_SCHEMA_NAME, REF_ENTITY_NAME, REF_ENTITY_DOMAIN,
       REF_COLUMN_NAME, REF_ARG_COLUMN_NAMES, TAG_DATABASE, TAG_SCHEMA, TAG_NAME, POLICY_STATUS
FROM SNOWFLAKE.ACCOUNT_USAGE.POLICY_REFERENCES
ORDER BY POLICY_DB, POLICY_SCHEMA, POLICY_NAME, REF_DATABASE_NAME, REF_SCHEMA_NAME, REF_ENTITY_NAME, REF_COLUMN_NAME;
