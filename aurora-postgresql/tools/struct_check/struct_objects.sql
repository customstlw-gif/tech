-- =====================================================================
-- struct_objects.sql : スキーマ内オブジェクトの構造チェック（一覧／種別件数）
--   対象 : PostgreSQL 12 以降 / Aurora PostgreSQL
--   参照 : pg_catalog のみ（information_schema は権限で結果が変わるため不使用）
--          -> CONNECT 権限があれば、どのユーザで実行しても同じ結果になる
--
-- 実行例（psql 必須：\if と変数を使用）
--   スキーマ単位 : psql -X -A -F'|' -P footer=off -v schema_re='^(sample_schema|sample_schema2)$' -v mode=count -f struct_objects.sql
--   DB 単位      : psql -X -A -F'|' -P footer=off                                 -v mode=count -f struct_objects.sql
--   ※ 1 行目に列名のヘッダを出力（ヘッダが不要な場合は -t を付けて -At で実行）
--   一覧（差分用）: -v mode=list   所有者/権限を比較しない場合は -v priv=off を追加
--   一覧（閲覧用）: psql -X --csv -v schema_re='^sample_schema$' -v mode=inventory -f struct_objects.sql > sample_schema_objects.csv
--                   定義本文も出力する場合は -v def=on を追加
--
-- 変数
--   schema_re : 対象スキーマの正規表現（省略時はシステムスキーマ以外の全スキーマ = DB 単位）
--   mode      : count     = スキーマ×種別の件数（DB 合計行つき）
--               list      = オブジェクト一覧（差分比較用。定義・コメントは md5）
--               inventory = オブジェクト一覧（閲覧用。親テーブル・所有者・権限・コメントを平文で出力）
--   def       : inventory で定義本文も出力する場合は on（既定 off。1 行に整形して出力）
--   priv      : on（既定）= owner/acl を出力 / off = 出力しない（--no-owner, -x リストア時）
-- =====================================================================
\set ON_ERROR_STOP on
\if :{?schema_re} \else \set schema_re '.*' \endif
\if :{?mode}      \else \set mode count     \endif
\if :{?priv}      \else \set priv on        \endif
\if :{?def}       \else \set def off        \endif
SELECT (:'mode' = 'count') AS is_count, (:'mode' = 'inventory') AS is_inventory,
       (:'mode' IN ('count', 'list', 'inventory')) AS mode_ok \gset
\if :mode_ok \else
  DO $$ BEGIN RAISE EXCEPTION 'mode は count / list / inventory のいずれかを指定してください'; END $$;
\endif

-- 名前の出力を search_path に依存させない（常にスキーマ修飾される）
\set QUIET on
SET search_path = pg_catalog;

WITH ns AS (
    SELECT oid, nspname
      FROM pg_namespace
     WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'
       AND nspname ~ :'schema_re'
),
-- 各オブジェクト: 種別 / 名前 / 定義文字列 / コメント / 所有者 / ACL / 拡張機能判定の基準オブジェクト
objs AS (
    -- スキーマ自体
    SELECT n.nspname AS schema_name, 'schema' AS object_type, n.nspname::text AS object_name,
           NULL::text AS def, obj_description(n.oid, 'pg_namespace') AS cmt,
           s.nspowner AS owner_oid, s.nspacl AS acl,
           'pg_namespace'::regclass AS anchor_class, n.oid AS anchor_oid
      FROM ns n JOIN pg_namespace s ON s.oid = n.oid

    UNION ALL  -- テーブル / ビュー / マテビュー / シーケンス / 外部テーブル / インデックス / 複合型
    SELECT n.nspname,
           CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'table (partitioned)'
                          WHEN 'v' THEN 'view'  WHEN 'm' THEN 'materialized view'
                          WHEN 'S' THEN 'sequence' WHEN 'f' THEN 'foreign table'
                          WHEN 'i' THEN 'index' WHEN 'I' THEN 'index (partitioned)'
                          WHEN 'c' THEN 'type (composite)' END,
           c.relname::text,
           CASE
             WHEN c.relkind IN ('v','m') THEN pg_get_viewdef(c.oid)
             WHEN c.relkind IN ('i','I') THEN pg_get_indexdef(c.oid)
             WHEN c.relkind = 'S' THEN (
                  SELECT concat_ws(' ', 'AS ' || q.seqtypid::regtype, 'START ' || q.seqstart,
                                   'INCREMENT ' || q.seqincrement, 'MINVALUE ' || q.seqmin,
                                   'MAXVALUE ' || q.seqmax, 'CACHE ' || q.seqcache,
                                   CASE WHEN q.seqcycle THEN 'CYCLE' END,
                                   (SELECT 'OWNED BY ' || d.refobjid::regclass || '.' || a.attname
                                      FROM pg_depend d
                                      JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
                                     WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid
                                       AND d.refclassid = 'pg_class'::regclass AND d.deptype IN ('a','i')
                                     LIMIT 1))
                    FROM pg_sequence q WHERE q.seqrelid = c.oid)
             WHEN c.relkind IN ('r','p','f') THEN concat_ws(' ',
                  CASE c.relpersistence WHEN 'u' THEN 'UNLOGGED' WHEN 't' THEN 'TEMPORARY' END,
                  (SELECT CASE WHEN c.relispartition THEN 'PARTITION OF ' ELSE 'INHERITS ' END
                          || string_agg(i.inhparent::regclass::text, ', ' ORDER BY i.inhseqno)
                     FROM pg_inherits i WHERE i.inhrelid = c.oid),
                  pg_get_expr(c.relpartbound, c.oid),
                  'PARTITION BY ' || pg_get_partkeydef(c.oid),
                  'WITH (' || array_to_string(c.reloptions, ', ') || ')',
                  CASE WHEN c.relrowsecurity THEN 'ROW LEVEL SECURITY' END,
                  CASE WHEN c.relforcerowsecurity THEN 'FORCE ROW LEVEL SECURITY' END,
                  CASE c.relreplident WHEN 'n' THEN 'REPLICA IDENTITY NOTHING'
                                      WHEN 'f' THEN 'REPLICA IDENTITY FULL'
                                      WHEN 'i' THEN 'REPLICA IDENTITY USING INDEX' END)
           END,
           obj_description(c.oid, 'pg_class'),
           c.relowner, c.relacl,
           'pg_class'::regclass,
           CASE WHEN c.relkind IN ('i','I') THEN (SELECT x.indrelid FROM pg_index x WHERE x.indexrelid = c.oid)
                ELSE c.oid END
      FROM pg_class c JOIN ns n ON n.oid = c.relnamespace
     WHERE c.relkind IN ('r','p','v','m','S','f','i','I','c')

    UNION ALL  -- 列（順序は削除済み列を除いた並び順で比較。attnum はリストアで詰まるため使わない）
    SELECT n.nspname, 'column', c.relname || '.' || a.attname,
           concat_ws(' ',
             '#' || row_number() OVER (PARTITION BY a.attrelid ORDER BY a.attnum),
             format_type(a.atttypid, a.atttypmod),
             CASE WHEN a.attcollation <> t.typcollation THEN 'COLLATE ' || a.attcollation::regcollation END,
             CASE WHEN a.attnotnull THEN 'NOT NULL' END,
             CASE WHEN a.attgenerated = 's' THEN 'GENERATED ALWAYS AS (' || pg_get_expr(ad.adbin, ad.adrelid) || ') STORED'
                  ELSE 'DEFAULT ' || pg_get_expr(ad.adbin, ad.adrelid) END,
             CASE a.attidentity WHEN 'a' THEN 'GENERATED ALWAYS AS IDENTITY'
                                WHEN 'd' THEN 'GENERATED BY DEFAULT AS IDENTITY' END),
           col_description(c.oid, a.attnum),
           NULL, a.attacl,
           'pg_class'::regclass, c.oid
      FROM pg_attribute a
      JOIN pg_class c ON c.oid = a.attrelid
      JOIN ns n ON n.oid = c.relnamespace
      JOIN pg_type t ON t.oid = a.atttypid
      LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
     WHERE c.relkind IN ('r','p','v','m','f','c') AND a.attnum > 0 AND NOT a.attisdropped

    UNION ALL  -- 制約（テーブル制約・ドメイン制約）
    SELECT n.nspname,
           'constraint (' || CASE k.contype WHEN 'p' THEN 'primary key' WHEN 'f' THEN 'foreign key'
                                            WHEN 'u' THEN 'unique' WHEN 'c' THEN 'check'
                                            WHEN 'x' THEN 'exclusion' WHEN 't' THEN 'trigger'
                                            WHEN 'n' THEN 'not null' ELSE k.contype::text END || ')',
           coalesce((SELECT r.relname::text FROM pg_class r WHERE r.oid = k.conrelid),
                    (SELECT t.typname::text FROM pg_type t WHERE t.oid = k.contypid)) || '.' || k.conname,
           pg_get_constraintdef(k.oid) || CASE WHEN k.convalidated THEN '' ELSE ' (NOT VALID)' END,
           obj_description(k.oid, 'pg_constraint'),
           NULL, NULL,
           CASE WHEN k.conrelid <> 0 THEN 'pg_class'::regclass ELSE 'pg_type'::regclass END,
           CASE WHEN k.conrelid <> 0 THEN k.conrelid ELSE k.contypid END
      FROM pg_constraint k JOIN ns n ON n.oid = k.connamespace

    UNION ALL  -- トリガ（内部トリガ＝FK 実装用は除外）
    SELECT n.nspname, 'trigger', c.relname || '.' || g.tgname,
           pg_get_triggerdef(g.oid) || ' [enabled=' || g.tgenabled::text || ']',
           obj_description(g.oid, 'pg_trigger'),
           NULL, NULL, 'pg_class'::regclass, c.oid
      FROM pg_trigger g JOIN pg_class c ON c.oid = g.tgrelid JOIN ns n ON n.oid = c.relnamespace
     WHERE NOT g.tgisinternal

    UNION ALL  -- 関数 / プロシージャ / 集約関数 / ウィンドウ関数
    SELECT n.nspname,
           CASE p.prokind WHEN 'f' THEN 'function' WHEN 'p' THEN 'procedure'
                          WHEN 'a' THEN 'function (aggregate)' WHEN 'w' THEN 'function (window)' END,
           p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
           CASE WHEN p.prokind = 'a'
                THEN (SELECT concat_ws('|', g.aggkind, g.aggtransfn, g.aggfinalfn, g.aggcombinefn,
                                       g.aggtranstype::regtype, g.agginitval)
                        FROM pg_aggregate g WHERE g.aggfnoid = p.oid)
                ELSE pg_get_functiondef(p.oid) END,
           obj_description(p.oid, 'pg_proc'),
           p.proowner, p.proacl, 'pg_proc'::regclass, p.oid
      FROM pg_proc p JOIN ns n ON n.oid = p.pronamespace

    UNION ALL  -- 型（列挙 / ドメイン / 範囲 / 基本 / 疑似）。配列型・テーブル行型は除外
    SELECT n.nspname,
           'type (' || CASE t.typtype WHEN 'e' THEN 'enum' WHEN 'd' THEN 'domain' WHEN 'r' THEN 'range'
                                      WHEN 'm' THEN 'multirange' WHEN 'b' THEN 'base' WHEN 'p' THEN 'pseudo'
                                      ELSE t.typtype::text END || ')',
           t.typname::text,
           CASE t.typtype
             WHEN 'e' THEN (SELECT string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder)
                              FROM pg_enum e WHERE e.enumtypid = t.oid)
             WHEN 'd' THEN concat_ws(' ', 'AS ' || format_type(t.typbasetype, t.typtypmod),
                                     CASE WHEN t.typcollation <> b.typcollation THEN 'COLLATE ' || t.typcollation::regcollation END,
                                     CASE WHEN t.typnotnull THEN 'NOT NULL' END, 'DEFAULT ' || t.typdefault)
             WHEN 'r' THEN (SELECT concat_ws('|', r.rngsubtype::regtype, r.rngcollation, r.rngsubopc,
                                             r.rngcanonical, r.rngsubdiff)
                              FROM pg_range r WHERE r.rngtypid = t.oid)
             ELSE concat_ws('|', t.typinput, t.typoutput, t.typlen, t.typalign, t.typstorage)
           END,
           obj_description(t.oid, 'pg_type'),
           t.typowner, t.typacl, 'pg_type'::regclass, t.oid
      FROM pg_type t JOIN ns n ON n.oid = t.typnamespace
      LEFT JOIN pg_type b ON b.oid = t.typbasetype
     WHERE t.typtype <> 'c'
       AND NOT EXISTS (SELECT 1 FROM pg_type a WHERE a.typarray = t.oid)

    UNION ALL  -- 行レベルセキュリティのポリシー
    SELECT n.nspname, 'policy', c.relname || '.' || pol.polname,
           concat_ws('|', pol.polcmd, pol.polpermissive,
                     (SELECT string_agg(CASE WHEN r = 0 THEN 'public' ELSE pg_get_userbyid(r)::text END, ','
                                        ORDER BY 1) FROM unnest(pol.polroles) r),
                     pg_get_expr(pol.polqual, pol.polrelid), pg_get_expr(pol.polwithcheck, pol.polrelid)),
           obj_description(pol.oid, 'pg_policy'),
           NULL, NULL, 'pg_class'::regclass, c.oid
      FROM pg_policy pol JOIN pg_class c ON c.oid = pol.polrelid JOIN ns n ON n.oid = c.relnamespace

    UNION ALL  -- ルール（ビュー本体の _RETURN は除外）
    SELECT n.nspname, 'rule', c.relname || '.' || w.rulename,
           pg_get_ruledef(w.oid), obj_description(w.oid, 'pg_rewrite'),
           NULL, NULL, 'pg_class'::regclass, c.oid
      FROM pg_rewrite w JOIN pg_class c ON c.oid = w.ev_class JOIN ns n ON n.oid = c.relnamespace
     WHERE w.rulename <> '_RETURN'

    UNION ALL  -- 拡張統計
    SELECT n.nspname, 'extended statistics', x.stxname::text,
           pg_get_statisticsobjdef(x.oid), obj_description(x.oid, 'pg_statistic_ext'),
           x.stxowner, NULL, 'pg_statistic_ext'::regclass, x.oid
      FROM pg_statistic_ext x JOIN ns n ON n.oid = x.stxnamespace

    UNION ALL  -- 照合順序
    SELECT n.nspname, 'collation', co.collname::text,
           (to_jsonb(co) - ARRAY['oid','collnamespace','collowner','collversion'])::text,
           obj_description(co.oid, 'pg_collation'),
           co.collowner, NULL, 'pg_collation'::regclass, co.oid
      FROM pg_collation co JOIN ns n ON n.oid = co.collnamespace

    UNION ALL  -- 演算子
    SELECT n.nspname, 'operator',
           o.oprname || '(' || coalesce(format_type(o.oprleft, NULL), 'NONE') || ','
                            || coalesce(format_type(o.oprright, NULL), 'NONE') || ')',
           concat_ws('|', o.oprcode, o.oprresult::regtype, o.oprcom, o.oprnegate, o.oprrest, o.oprjoin),
           obj_description(o.oid, 'pg_operator'),
           o.oprowner, NULL, 'pg_operator'::regclass, o.oid
      FROM pg_operator o JOIN ns n ON n.oid = o.oprnamespace

    UNION ALL  -- 演算子クラス / 演算子族
    SELECT n.nspname, 'operator class', oc.opcname || ' USING ' || am.amname,
           concat_ws('|', oc.opcintype::regtype, oc.opcdefault),
           obj_description(oc.oid, 'pg_opclass'),
           oc.opcowner, NULL, 'pg_opclass'::regclass, oc.oid
      FROM pg_opclass oc JOIN pg_am am ON am.oid = oc.opcmethod JOIN ns n ON n.oid = oc.opcnamespace
    UNION ALL
    SELECT n.nspname, 'operator family', f.opfname || ' USING ' || am.amname, NULL,
           obj_description(f.oid, 'pg_opfamily'),
           f.opfowner, NULL, 'pg_opfamily'::regclass, f.oid
      FROM pg_opfamily f JOIN pg_am am ON am.oid = f.opfmethod JOIN ns n ON n.oid = f.opfnamespace

    UNION ALL  -- 全文検索 構成 / 辞書、文字コード変換
    SELECT n.nspname, 'text search configuration', cf.cfgname::text, cf.cfgparser::text,
           obj_description(cf.oid, 'pg_ts_config'),
           cf.cfgowner, NULL, 'pg_ts_config'::regclass, cf.oid
      FROM pg_ts_config cf JOIN ns n ON n.oid = cf.cfgnamespace
    UNION ALL
    SELECT n.nspname, 'text search dictionary', d.dictname::text,
           concat_ws('|', d.dicttemplate, d.dictinitoption),
           obj_description(d.oid, 'pg_ts_dict'),
           d.dictowner, NULL, 'pg_ts_dict'::regclass, d.oid
      FROM pg_ts_dict d JOIN ns n ON n.oid = d.dictnamespace
    UNION ALL
    SELECT n.nspname, 'conversion', cv.conname::text,
           concat_ws('|', pg_encoding_to_char(cv.conforencoding), pg_encoding_to_char(cv.contoencoding),
                     cv.conproc, cv.condefault),
           obj_description(cv.oid, 'pg_conversion'),
           cv.conowner, NULL, 'pg_conversion'::regclass, cv.oid
      FROM pg_conversion cv JOIN ns n ON n.oid = cv.connamespace

    UNION ALL  -- デフォルト権限（ALTER DEFAULT PRIVILEGES IN SCHEMA ...）
    SELECT n.nspname, 'default privileges',
           pg_get_userbyid(da.defaclrole) || ' ON ' ||
           CASE da.defaclobjtype WHEN 'r' THEN 'TABLES' WHEN 'S' THEN 'SEQUENCES' WHEN 'f' THEN 'FUNCTIONS'
                                 WHEN 'T' THEN 'TYPES' WHEN 'n' THEN 'SCHEMAS' END,
           NULL, NULL, NULL, da.defaclacl, 'pg_default_acl'::regclass, da.oid
      FROM pg_default_acl da JOIN ns n ON n.oid = da.defaclnamespace
),
res AS (
    SELECT o.schema_name, o.object_type, o.object_name,
           EXISTS (SELECT 1 FROM pg_depend d
                    WHERE d.classid = o.anchor_class AND d.objid = o.anchor_oid AND d.deptype = 'e')
             AS ext_member,
           md5(coalesce(o.def, '')) AS def_md5,
           CASE WHEN o.cmt IS NULL THEN '-' ELSE md5(o.cmt) END AS comment_md5,
           CASE WHEN :'priv' = 'on' THEN coalesce(pg_get_userbyid(o.owner_oid)::text, '-') END AS owner,
           CASE WHEN :'priv' = 'on'
                THEN coalesce((SELECT string_agg(a::text, ',' ORDER BY a::text) FROM unnest(o.acl) a), '-')
           END AS acl,
           o.def, o.cmt
      FROM objs o
)
\if :is_count
-- ---- 件数モード：スキーマ×種別、および DB 合計（schema_name = '(TOTAL)'）----
--      ext_cnt = 拡張機能に属するオブジェクト（pg_dump -n ではダンプされないため別計上）
SELECT CASE WHEN grouping(schema_name) = 1 THEN '(TOTAL)' ELSE schema_name END AS schema_name,
       object_type,
       count(*) FILTER (WHERE NOT ext_member) AS cnt,
       count(*) FILTER (WHERE ext_member)     AS ext_cnt
  FROM res
 GROUP BY GROUPING SETS ((schema_name, object_type), (object_type))
 ORDER BY grouping(schema_name), schema_name COLLATE "C", object_type COLLATE "C";
\elif :is_inventory
-- ---- 一覧モード（閲覧用）：1 行 1 オブジェクト ----
--      parent     : 列・制約・インデックス・トリガ・ポリシー・ルールの所属テーブル（ドメイン制約はドメイン）
--      definition : -v def=on のときのみ。改行・連続空白は 1 つの空白に整形
SELECT schema_name,
       object_type,
       CASE WHEN object_type ~ '^(column|constraint|trigger|policy|rule)'
            THEN substr(object_name, strpos(object_name, '.') + 1) ELSE object_name END                 AS object_name,
       CASE WHEN object_type ~ '^(column|constraint|trigger|policy|rule)'
            THEN split_part(object_name, '.', 1)
            WHEN object_type ~ '^index'
            THEN substring(def FROM ' ON (?:ONLY )?(?:\S+\.)?(\S+) USING ')                    END AS parent,
       ext_member,
       owner,
       acl,
       cmt                                                                             AS comment,
       CASE WHEN :'def' = 'on' THEN regexp_replace(def, '\s+', ' ', 'g') END           AS definition
  FROM res
 ORDER BY schema_name COLLATE "C", object_type COLLATE "C", object_name COLLATE "C";
\else
-- ---- 一覧モード（差分用）：1 行 1 オブジェクト。定義とコメントは md5 で比較 ----
SELECT schema_name, object_type, object_name, ext_member, def_md5, comment_md5, owner, acl
  FROM res
 ORDER BY schema_name COLLATE "C", object_type COLLATE "C", object_name COLLATE "C";
\endif
