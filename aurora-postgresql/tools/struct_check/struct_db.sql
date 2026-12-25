-- =====================================================================
-- struct_db.sql : データベース単位（スキーマに属さない）オブジェクトの構造チェック
--   対象 DB に接続して実行。pg_catalog のみ参照するため CONNECT 権限があれば実行可。
--   出力形式 : section | name | detail   （psql -X -A -F'|' -P footer=off -f struct_db.sql）
--   ※ 1 行目に列名のヘッダを出力（ヘッダが不要な場合は -t を付けて -At で実行）
--   所有者・権限を比較しない場合は -v priv=off
-- =====================================================================
\set ON_ERROR_STOP on
\set QUIET on
\if :{?priv} \else \set priv on \endif
SET search_path = pg_catalog;

WITH r(section, name, detail) AS (
    -- データベース属性（エンコーディング・照合順序はデータの並び順やハッシュ結果に影響する）
    SELECT 'database', d.datname::text,
           concat_ws('|', pg_encoding_to_char(d.encoding), d.datcollate, d.datctype,
                     CASE WHEN :'priv' = 'on' THEN pg_get_userbyid(d.datdba)::text END,
                     CASE WHEN :'priv' = 'on' THEN (SELECT string_agg(a::text, ',' ORDER BY a::text)
                                                       FROM unnest(d.datacl) a) END)
      FROM pg_database d WHERE d.datname = current_database()

    UNION ALL  -- DB 単位／ロール×DB 単位のパラメータ（ALTER DATABASE / ALTER ROLE ... IN DATABASE ... SET）
    SELECT 'db setting', coalesce(pg_get_userbyid(nullif(s.setrole, 0))::text, '(all roles)'),
           array_to_string(ARRAY(SELECT x FROM unnest(s.setconfig) x ORDER BY x), ',')
      FROM pg_db_role_setting s
     WHERE s.setdatabase = (SELECT oid FROM pg_database WHERE datname = current_database())

    UNION ALL  -- スキーマ一覧（システムスキーマ以外）
    SELECT 'schema', n.nspname::text,
           concat_ws('|',
             CASE WHEN :'priv' = 'on' THEN pg_get_userbyid(n.nspowner)::text END,
             CASE WHEN :'priv' = 'on' THEN (SELECT string_agg(a::text, ',' ORDER BY a::text)
                                               FROM unnest(n.nspacl) a) END)
      FROM pg_namespace n
     WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'

    UNION ALL  -- 拡張機能（-n 指定のダンプには含まれないため、リストア先での事前作成を確認）
    SELECT 'extension', e.extname::text, e.extversion || '|' || e.extnamespace::regnamespace::text
      FROM pg_extension e

    UNION ALL  -- 手続き言語（組込み以外）
    SELECT 'language', l.lanname::text, l.lanpltrusted::text
      FROM pg_language l WHERE l.lanname NOT IN ('internal', 'c', 'sql')

    UNION ALL  -- ユーザ定義キャスト
    SELECT 'cast', format_type(c.castsource, NULL) || ' AS ' || format_type(c.casttarget, NULL),
           concat_ws('|', c.castfunc::regprocedure, c.castcontext, c.castmethod)
      FROM pg_cast c WHERE c.oid >= 16384

    UNION ALL  -- イベントトリガ
    SELECT 'event trigger', t.evtname::text,
           concat_ws('|', t.evtevent, t.evtfoid::regprocedure, t.evtenabled, t.evttags)
      FROM pg_event_trigger t

    UNION ALL  -- 外部データラッパ / 外部サーバ（ユーザマッピングは権限上取得しない）
    SELECT 'foreign data wrapper', w.fdwname::text, w.fdwhandler::regproc::text
      FROM pg_foreign_data_wrapper w
    UNION ALL
    SELECT 'foreign server', s.srvname::text,
           concat_ws('|', (SELECT fdwname FROM pg_foreign_data_wrapper WHERE oid = s.srvfdw),
                     s.srvtype, s.srvversion,
                     array_to_string(ARRAY(SELECT x FROM unnest(s.srvoptions) x ORDER BY x), ','))
      FROM pg_foreign_server s

    UNION ALL  -- 論理レプリケーション（パブリケーション / サブスクリプション）
    SELECT 'publication', p.pubname::text,
           concat_ws('|', p.puballtables, p.pubinsert, p.pubupdate, p.pubdelete, p.pubtruncate,
                     (SELECT count(*) FROM pg_publication_rel pr WHERE pr.prpubid = p.oid))
      FROM pg_publication p
    UNION ALL
    SELECT 'subscription', s.subname::text, s.subenabled::text
      FROM pg_subscription s
     WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())

    UNION ALL  -- DB 全体のデフォルト権限（IN SCHEMA 指定なし）
    SELECT 'default privileges (global)',
           pg_get_userbyid(da.defaclrole) || ' ON ' || da.defaclobjtype::text,
           (SELECT string_agg(a::text, ',' ORDER BY a::text) FROM unnest(da.defaclacl) a)
      FROM pg_default_acl da WHERE da.defaclnamespace = 0

    UNION ALL  -- ラージオブジェクト（DB 全体で 1 つの扱い。所有者ごとの件数）
    SELECT 'large object', CASE WHEN :'priv' = 'on' THEN pg_get_userbyid(m.lomowner)::text ELSE '(all)' END,
           count(*)::text
      FROM pg_largeobject_metadata m
     GROUP BY 1, 2
)
SELECT section, name, detail
  FROM r
 ORDER BY section COLLATE "C", name COLLATE "C", detail COLLATE "C";
