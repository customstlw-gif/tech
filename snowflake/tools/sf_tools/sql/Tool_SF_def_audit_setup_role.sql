-- ============================================================
-- 定義監査用ロール・サービスユーザーの作成（サンプル）
--   <DB_NAME> は対象DBごとに置換して実行してください
--   ※ 権限の要否はエディション・機能のリリース状況で変わるため、検証環境で確認のこと
-- ============================================================

-- 1. ロール・ユーザー -------------------------------------------------
USE ROLE USERADMIN;
CREATE ROLE IF NOT EXISTS DEF_AUDIT_ROLE COMMENT = '定義監査（参照専用）';

CREATE USER IF NOT EXISTS SVC_DEF_AUDIT
  TYPE = SERVICE
  RSA_PUBLIC_KEY = '<公開鍵（ヘッダ/フッタ除く）>'
  DEFAULT_ROLE = DEF_AUDIT_ROLE
  COMMENT = '定義監査バッチ用';

USE ROLE SECURITYADMIN;
GRANT ROLE DEF_AUDIT_ROLE TO USER SVC_DEF_AUDIT;
-- 監査ロールは SYSADMIN 配下に置き、管理者から参照できるようにする
GRANT ROLE DEF_AUDIT_ROLE TO ROLE SYSADMIN;

-- バッチサーバの IP のみ許可（既存ポリシーがあれば流用）
-- CREATE NETWORK POLICY IF NOT EXISTS DEF_AUDIT_NP ALLOWED_IP_LIST = ('<RHELサーバIP>', '<Windowsサーバ IP>');
-- ALTER USER SVC_DEF_AUDIT SET NETWORK_POLICY = DEF_AUDIT_NP;

-- 2. DB ごとの参照権限（方式A：最小権限）-------------------------------
--   ※ 管理アクセススキーマ（MANAGED ACCESS）ではスキーマ所有者か
--     MANAGE GRANTS 権限を持つロールで付与すること
GRANT USAGE   ON DATABASE <DB_NAME>                      TO ROLE DEF_AUDIT_ROLE;
GRANT USAGE   ON ALL SCHEMAS       IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;
GRANT USAGE   ON FUTURE SCHEMAS    IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;

-- PROCEDURE / FUNCTION：USAGE が必要（＝CALL できる点に注意。所有者権限のプロシージャは所有者の権限で動く）
--   SECURE 指定のものは USAGE では本文が見えない（所有ロールのみ）
GRANT USAGE   ON ALL PROCEDURES    IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;
GRANT USAGE   ON FUTURE PROCEDURES IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;
GRANT USAGE   ON ALL FUNCTIONS     IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;
GRANT USAGE   ON FUTURE FUNCTIONS  IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;

-- TASK：MONITOR（実行・停止はできない）
GRANT MONITOR ON ALL TASKS         IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;
GRANT MONITOR ON FUTURE TASKS      IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;

-- STREAMLIT：USAGE
GRANT USAGE   ON ALL STREAMLITS    IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;
GRANT USAGE   ON FUTURE STREAMLITS IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;

-- 旧方式（ROOT_LOCATION = ステージ）で作られた Streamlit のソース一覧取得用
GRANT READ    ON ALL STAGES        IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;
GRANT READ    ON FUTURE STAGES     IN DATABASE <DB_NAME> TO ROLE DEF_AUDIT_ROLE;

-- 注意：同じDBにスキーマ単位の FUTURE GRANTS がある場合はそちらが優先され、
--       上記の DB 単位 FUTURE GRANTS は効かない。スキーマ単位でも付与すること。

-- 3. 件数の突き合わせ用（[completeness]）-----------------------------
--   ACCOUNT_USAGE.PROCEDURES / FUNCTIONS は監査ロールの権限に関係なく全オブジェクトを返すため、
--   2. の付与漏れ（見えない定義）を検出できる。参照にはウェアハウスが必要
USE ROLE ACCOUNTADMIN;
GRANT DATABASE ROLE SNOWFLAKE.OBJECT_VIEWER TO ROLE DEF_AUDIT_ROLE;
-- GRANT USAGE ON WAREHOUSE AUDIT_WH TO ROLE DEF_AUDIT_ROLE;
--   ※ ウェアハウスを付与すると、USAGE を持つプロシージャを CALL して SQL を実行できる状態になる。
--     実行させたくない場合は突き合わせを無効にするか、別ロール・別ユーザーで実施する

-- 4. 確認 --------------------------------------------------------------
-- SHOW GRANTS TO ROLE DEF_AUDIT_ROLE;
-- USE ROLE DEF_AUDIT_ROLE;
-- SHOW PROCEDURES IN DATABASE <DB_NAME>;
-- SELECT GET_DDL('PROCEDURE', '<DB_NAME>.<SCHEMA>.<PROC>(<引数型>)', TRUE);
