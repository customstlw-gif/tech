-- =====================================================================
-- struct_cluster.sql : クラスタ単位の構造チェック
--   AWS のバックアップ（スナップショット／PITR／AWS Backup）から復元した場合の比較用。
--   ロール・DB 一覧・パラメータはクラスタ全体の情報なので、任意の DB に 1 回接続して実行。
--   出力形式 : section | name | detail   （psql -X -A -F'|' -P footer=off -f struct_cluster.sql）
--   ※ 1 行目に列名のヘッダを出力（ヘッダが不要な場合は -t を付けて -At で実行）
-- =====================================================================
\set ON_ERROR_STOP on
\set QUIET on
SET search_path = pg_catalog;

WITH r(section, name, detail) AS (
    SELECT 'server', 'server_version_num', current_setting('server_version_num')

    UNION ALL  -- データベース一覧
    SELECT 'database', d.datname::text,
           concat_ws('|', pg_get_userbyid(d.datdba), pg_encoding_to_char(d.encoding),
                     d.datcollate, d.datctype, d.datallowconn, d.datconnlimit,
                     (SELECT string_agg(a::text, ',' ORDER BY a::text) FROM unnest(d.datacl) a))
      FROM pg_database d WHERE NOT d.datistemplate

    UNION ALL  -- ロール（パスワードは比較しない。pg_roles は誰でも参照可）
    SELECT 'role', r.rolname::text,
           concat_ws('|', r.rolsuper, r.rolinherit, r.rolcreaterole, r.rolcreatedb, r.rolcanlogin,
                     r.rolreplication, r.rolbypassrls, r.rolconnlimit, r.rolvaliduntil)
      FROM pg_roles r WHERE r.rolname !~ '^pg_'

    UNION ALL  -- ロールのメンバーシップ
    SELECT 'role membership', pg_get_userbyid(m.member) || ' -> ' || pg_get_userbyid(m.roleid),
           concat_ws('|', pg_get_userbyid(m.grantor), m.admin_option)
      FROM pg_auth_members m

    UNION ALL  -- ロール単位のパラメータ（ALTER ROLE ... SET。DB 指定なし）
    SELECT 'role setting', pg_get_userbyid(s.setrole)::text,
           array_to_string(ARRAY(SELECT x FROM unnest(s.setconfig) x ORDER BY x), ',')
      FROM pg_db_role_setting s WHERE s.setdatabase = 0

    UNION ALL  -- テーブル空間
    SELECT 'tablespace', t.spcname::text, pg_get_userbyid(t.spcowner)::text
      FROM pg_tablespace t

    UNION ALL  -- 既定値から変更されているパラメータ（パラメータグループの指定漏れ検出）
    SELECT 'parameter', s.name::text, coalesce(s.setting, '') || '|' || s.source
      FROM pg_settings s
     WHERE s.source IN ('configuration file', 'command line', 'database', 'user', 'database user')
       AND s.name NOT IN ('application_name', 'transaction_read_only')
)
SELECT section, name, detail
  FROM r
 ORDER BY section COLLATE "C", name COLLATE "C", detail COLLATE "C";
