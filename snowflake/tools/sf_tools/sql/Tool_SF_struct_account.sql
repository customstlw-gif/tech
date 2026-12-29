-- =====================================================================
-- Tool_SF_struct_account.sql : アカウント単位の構成（構造チェック -a 指定時）
--  出力: account.txt（SECTION|NAME|属性）
--  SHOW の結果から、環境で変わりやすい列（作成日時・状態・最終ログイン等）を除いた列だけを比較します。
--
--  ブロック指定: section=<区分> key=<名前列> cols=<比較する列>
--                foreach=role|user（ロール・ユーザーごとに実行）
--                filter=<列>:<値1>,<値2>（指定列が値に一致する行のみ）
-- =====================================================================

-- @@ databases section=DATABASE key=name cols=kind,origin,retention_time,owner,comment
SHOW DATABASES;

-- @@ warehouses section=WAREHOUSE key=name cols=size,type,min_cluster_count,max_cluster_count,scaling_policy,auto_suspend,auto_resume,resource_monitor,enable_query_acceleration,query_acceleration_max_scale_factor,owner,comment
SHOW WAREHOUSES;

-- @@ roles section=ROLE key=name cols=owner,comment
SHOW ROLES;

-- @@ users section=USER key=name cols=login_name,type,disabled,default_role,default_warehouse,default_namespace,default_secondary_roles,has_password,has_rsa_public_key,owner,comment
SHOW USERS;

-- @@ role_grants foreach=role section=ROLE_GRANT key=@role cols=privilege,granted_on,name,grant_option filter=granted_on:ACCOUNT,ROLE,DATABASE_ROLE,WAREHOUSE,INTEGRATION,RESOURCE_MONITOR,DATABASE,USER,COMPUTE_POOL,EXTERNAL_VOLUME
-- ロールに付与されたロール（階層）とアカウントレベルの権限。DB内オブジェクトの権限は -p（grants.txt）で比較
SHOW GRANTS TO ROLE <% role %>;

-- @@ user_roles foreach=user section=USER_ROLE key=@user cols=role
SHOW GRANTS TO USER <% user %>;

-- @@ resource_monitors section=RESOURCE_MONITOR key=name cols=credit_quota,frequency,level,notify_at,suspend_at,suspend_immediately_at,owner,comment optional=yes
SHOW RESOURCE MONITORS;

-- @@ network_policies section=NETWORK_POLICY key=name cols=entries_in_allowed_ip_list,entries_in_blocked_ip_list,entries_in_allowed_network_rules,entries_in_blocked_network_rules,comment optional=yes
SHOW NETWORK POLICIES;

-- @@ integrations section=INTEGRATION key=name cols=type,category,enabled,comment optional=yes
SHOW INTEGRATIONS;

-- @@ shares section=SHARE key=name cols=kind,database_name,to,owner,comment optional=yes
SHOW SHARES;

-- @@ account_parameters section=ACCOUNT_PARAMETER key=key cols=value filter=level:ACCOUNT
-- アカウントに明示設定されたパラメータのみ
SHOW PARAMETERS IN ACCOUNT;

-- @@ replication_groups section=REPLICATION_GROUP key=name cols=type,is_primary,object_types,allowed_databases,allowed_accounts,replication_schedule optional=yes
SHOW REPLICATION GROUPS;
