#!/usr/bin/env python3
"""
Tool_SF_getconfig.py - Snowflake 構成情報 一括取得ツール（実行する SQL は sql/Tool_SF_getconfig_*.sql）

  リファレンス 02章（2-1〜2-5）の構成情報をまとめて取得し、日付ごとのディレクトリに保存します。
  取得は参照系 SQL のみです（更新系の文はツールが実行を拒否します）。

  カテゴリ（順不同・複数可。省略時は全部）:
    objects   2-1 オブジェクト一覧（SHOW の結果）
    ddl       2-2 DDL（GET_DDL ＋ ウェアハウス・ロール/権限・ユーザーの生成DDL）
    table     2-3 テーブル・カラム定義書（CSV ＋ テーブルごとの Markdown）
    priv      2-4 権限構成（ロール・ユーザー・付与・FUTURE GRANTS・ロール継承の展開）
    settings  2-5 パラメータ・アカウント情報（前回取得分との差分つき）

例:
  python3 Tool_SF_getconfig.py -c prd                       # 全カテゴリ
  python3 Tool_SF_getconfig.py -c prd table priv -d SAMPLE_DB -s 'SAMPLE_.*'
  TARGET_DBS=SAMPLE_DB CSV_BOM=yes python3 Tool_SF_getconfig.py -c prd settings

終了コード: 0=全件成功 1=一部失敗 2=設定・接続・引数エラー
"""
from __future__ import annotations

import argparse
import datetime as _dt
import difflib
import glob
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "lib"))

import Tool_SF_common as sc  # noqa: E402

SQL_DIR = os.path.join(HERE, "sql")      # sql/Tool_SF_getconfig_*.sql
CATEGORIES = ["objects", "ddl", "table", "priv", "settings"]
CAT_FILES = {"objects": "Tool_SF_getconfig_objects.sql", "table": "Tool_SF_getconfig_table_def.sql",
             "priv": "Tool_SF_getconfig_privileges.sql", "settings": "Tool_SF_getconfig_settings.sql"}
DIFF_DIRS = ["settings", "privileges"]


class Collector:
    """out= ごとに結果を集め、列の和集合で1つの CSV にまとめる"""

    def __init__(self):
        self.data = {}  # out -> (cols list, rows list[dict])

    def add(self, out: str, res: sc.Result, item_col: str | None = None, item: str | None = None):
        cols, rows = self.data.setdefault(out, ([], []))
        rcols = ([item_col] if item_col else []) + res.columns
        for c in rcols:
            if c not in cols:
                cols.append(c)
        for r in res.rows:
            d = dict(zip(res.columns, r))
            if item_col:
                d[item_col] = item
            rows.append(d)

    def ensure(self, out: str, cols=None):
        self.data.setdefault(out, (list(cols or []), []))

    def get(self, out: str) -> sc.Result:
        cols, rows = self.data.get(out, ([], []))
        return sc.Result(cols, [[d.get(c) for c in cols] for d in rows])


class GetConfig:
    def __init__(self, args, conn, log: sc.Log, base: str):
        self.args = args
        self.log = log
        self.base = base
        self.run = sc.Runner(conn, log)
        self.coll = Collector()
        self.cache = {}
        self.lists = {}
        self.dbs = []
        self.schemas = {}
        self.ok_files = 0

    # -- 実行（同じ SQL は1回だけ実行してキャッシュ） ------------------------
    def exec_block(self, block: sc.Block, vars: dict, label: str = ""):
        key = sc.render(block.sql, vars)
        if key in self.cache:
            return self.cache[key]
        r = self.run.try_block(block, vars, label)
        self.cache[key] = r
        return r

    def items(self, kind: str, db: str | None = None) -> list:
        """反復対象の一覧（role / user / warehouse / schema / dbrole）"""
        k = (kind, db)
        if k in self.lists:
            return self.lists[k]
        out = []
        try:
            if kind == "role":
                out = self.run.list_names("SHOW ROLES")
            elif kind == "user":
                out = self.run.list_names("SHOW USERS")
            elif kind == "warehouse":
                out = self.run.list_names("SHOW WAREHOUSES")
            elif kind == "schema":
                out = self.schemas.get(db) or []
            elif kind == "dbrole":
                out = self.run.list_names(f"SHOW DATABASE ROLES IN DATABASE {sc.qident(db)}")
        except Exception as e:  # noqa
            self.log.warn(f"{kind} 一覧の取得に失敗したためスキップ{(' (' + db + ')') if db else ''}: {e}")
        self.lists[k] = out
        return out

    def postprocess(self, block: sc.Block, r: sc.Result) -> sc.Result:
        scol = block.opt("schema")
        if scol and r.idx(scol) is not None:
            r = sc.Result(r.columns, [row for row in r.rows
                                      if sc.match_schema(sc.fmt(r.get(row, scol)), self.args.schema_re, self.args.exclude_re)])
        cols = block.cols()
        if cols:
            r = r.project(cols, self.log, f"{block.src}:{block.name}")
        return r

    def run_block(self, block: sc.Block):
        out = block.opt("out")
        if not out:
            return
        self.coll.ensure(out)
        fe = block.opt("foreach")
        item_col = block.opt("with_item")

        def one(vars, item, label):
            r = self.exec_block(block, vars, label)
            if r is not None:
                self.coll.add(out, self.postprocess(block, r), item_col, item)

        if block.opt("scope") == "db":
            for db in self.dbs:
                dbv = sc.ident_vars("db", db)
                if not self.enter_db(db):
                    continue
                if fe == "schema":
                    for s in self.items("schema", db):
                        one({**dbv, **sc.ident_vars("schema", db, s)}, f"{db}.{s}", f"{db}.{s}")
                elif fe == "dbrole":
                    for rname in self.items("dbrole", db):
                        one({**dbv, **sc.ident_vars("dbrole", db, rname)}, f"{db}.{rname}", f"{db}.{rname}")
                elif block.opt("is") == "yes" and self.args.per_schema:
                    for s in self.items("schema", db):
                        self.run.set_var("SCHEMA_RE", sc.re_escape_posix(s))
                        self.run.set_var("EXCLUDE_RE", "")
                        one(dbv, db, f"{db}.{s}")
                    self.reset_vars()
                else:
                    one(dbv, db, db)
        elif fe in ("role", "user", "warehouse"):
            for it in self.items(fe):
                one(sc.ident_vars(fe, it), it, it)
        else:
            one({}, None, "")

    def enter_db(self, db) -> bool:
        try:
            self.run.use_database(db)
            return True
        except Exception as e:  # noqa
            self.log.error(f"USE DATABASE {db} に失敗: {e}")
            return False

    def reset_vars(self):
        self.run.set_var("SCHEMA_RE", self.args.schema_re or ".*")
        self.run.set_var("EXCLUDE_RE", self.args.exclude_re or "")

    def write_out(self, prefix: str):
        for out in list(self.coll.data):
            if not out.startswith(prefix + "/"):
                continue
            r = self.coll.get(out)
            path = os.path.join(self.base, out + ".csv")
            n = sc.write_csv(path, r.columns, r.rows, bom=self.args.bom)
            self.ok_files += 1
            self.log.info(f"  出力: {os.path.relpath(path, self.base)} ({n}行)")

    def run_file(self, fname: str) -> list[sc.Block]:
        blocks = sc.parse_sql_file(os.path.join(SQL_DIR, fname))
        for b in blocks:
            if b.opt("template") != "yes":
                self.run_block(b)
        return blocks

    # -- カテゴリ ---------------------------------------------------------------
    def cat_objects(self):
        self.run_file(CAT_FILES["objects"])
        self.write_out("objects")

    def cat_table(self):
        self.run_file(CAT_FILES["table"])
        tables = self.coll.get("table_definitions/tables")
        cols = self.coll.get("table_definitions/columns")
        pks = self.coll.get("table_definitions/primary_keys")
        views = self.coll.get("table_definitions/views")
        # オブジェクト棚卸し件数
        cnt = {}

        def bump(db, sch, typ):
            cnt[(db, sch, typ)] = cnt.get((db, sch, typ), 0) + 1

        for row in tables.rows:
            typ = tables.get(row, "TABLE_TYPE")
            if typ == "BASE TABLE" and tables.get(row, "IS_TRANSIENT") == "YES":
                typ = "TRANSIENT TABLE"
            bump(tables.get(row, "TABLE_CATALOG"), tables.get(row, "TABLE_SCHEMA"), typ)
        for out, typ, dbc, schc in [("functions", "FUNCTION", "FUNCTION_CATALOG", "FUNCTION_SCHEMA"),
                                    ("procedures", "PROCEDURE", "PROCEDURE_CATALOG", "PROCEDURE_SCHEMA"),
                                    ("sequences", "SEQUENCE", "SEQUENCE_CATALOG", "SEQUENCE_SCHEMA"),
                                    ("stages", "STAGE", "STAGE_CATALOG", "STAGE_SCHEMA"),
                                    ("file_formats", "FILE FORMAT", "FILE_FORMAT_CATALOG", "FILE_FORMAT_SCHEMA"),
                                    ("pipes", "PIPE", "PIPE_CATALOG", "PIPE_SCHEMA")]:
            r = self.coll.get(f"table_definitions/{out}")
            for row in r.rows:
                bump(r.get(row, dbc), r.get(row, schc), typ)
        self.coll.data["table_definitions/inventory_count"] = (
            ["DATABASE", "SCHEMA", "OBJECT_TYPE", "COUNT"],
            [{"DATABASE": k[0], "SCHEMA": k[1], "OBJECT_TYPE": k[2], "COUNT": v} for k, v in cnt.items()])
        # 主キーなしテーブル
        pkset = {(pks.get(r, "database_name"), pks.get(r, "schema_name"), pks.get(r, "table_name")) for r in pks.rows}
        nopk = []
        for row in tables.rows:
            k = (tables.get(row, "TABLE_CATALOG"), tables.get(row, "TABLE_SCHEMA"), tables.get(row, "TABLE_NAME"))
            if tables.get(row, "TABLE_TYPE") in ("BASE TABLE",) and k not in pkset:
                nopk.append({"DATABASE": k[0], "SCHEMA": k[1], "TABLE_NAME": k[2],
                             "ROW_COUNT": tables.get(row, "ROW_COUNT"), "COMMENT": tables.get(row, "COMMENT")})
        self.coll.data["table_definitions/tables_without_pk"] = (
            ["DATABASE", "SCHEMA", "TABLE_NAME", "ROW_COUNT", "COMMENT"], nopk)
        self.write_out("table_definitions")
        self.write_markdown(tables, cols, pks, views)

    def write_markdown(self, tables, cols, pks, views):
        pkmap = {}
        for r in pks.rows:
            pkmap.setdefault((pks.get(r, "database_name"), pks.get(r, "schema_name"), pks.get(r, "table_name")),
                             {})[pks.get(r, "column_name")] = pks.get(r, "key_sequence")
        colmap = {}
        for r in cols.rows:
            colmap.setdefault((cols.get(r, "TABLE_CATALOG"), cols.get(r, "TABLE_SCHEMA"), cols.get(r, "TABLE_NAME")), []).append(r)
        vdef = {(views.get(r, "TABLE_CATALOG"), views.get(r, "TABLE_SCHEMA"), views.get(r, "TABLE_NAME")): views.get(r, "VIEW_DEFINITION")
                for r in views.rows}
        index = {}
        n = 0
        for t in sorted(tables.rows, key=lambda r: (sc.fmt(r[0]), sc.fmt(r[1]), sc.fmt(r[2]))):
            g = lambda c: tables.get(t, c)  # noqa: E731
            db, sch, name = g("TABLE_CATALOG"), g("TABLE_SCHEMA"), g("TABLE_NAME")
            key = (db, sch, name)
            pk = pkmap.get(key, {})
            lines = [f"# {db}.{sch}.{name}", "",
                     f"> 取得日時: {_dt.datetime.now().astimezone().isoformat(timespec='seconds')}（Tool_SF_getconfig）", "",
                     "| 項目 | 値 |", "|---|---|"]
            typ = g("TABLE_TYPE")
            if typ == "BASE TABLE" and g("IS_TRANSIENT") == "YES":
                typ = "TRANSIENT TABLE"
            for label, v in [("種別", typ), ("コメント", g("COMMENT")), ("クラスタリングキー", g("CLUSTERING_KEY")),
                             ("自動クラスタリング", g("AUTO_CLUSTERING_ON")), ("行数", g("ROW_COUNT")),
                             ("サイズ(MB)", g("SIZE_MB")), ("Time Travel 保持日数", g("RETENTION_TIME")),
                             ("所有ロール", g("TABLE_OWNER")), ("作成日時", g("CREATED")), ("最終変更日時", g("LAST_ALTERED"))]:
                lines.append(f"| {label} | {sc.md_cell(v)} |")
            lines += ["", "## カラム", "",
                      "| No | カラム名 | データ型 | NULL | デフォルト | PK | コメント |",
                      "|---:|---|---|:--:|---|:--:|---|"]
            for c in sorted(colmap.get(key, []), key=lambda r: int(cols.get(r, "ORDINAL_POSITION") or 0)):
                gc = lambda x: cols.get(c, x)  # noqa: E731
                dt = sc.fmt(gc("DATA_TYPE"))
                if gc("CHARACTER_MAXIMUM_LENGTH") not in (None, ""):
                    dt += f"({sc.fmt(gc('CHARACTER_MAXIMUM_LENGTH'))})"
                elif gc("NUMERIC_PRECISION") not in (None, "") and dt.upper() in ("NUMBER", "DECIMAL", "NUMERIC"):
                    dt += f"({sc.fmt(gc('NUMERIC_PRECISION'))},{sc.fmt(gc('NUMERIC_SCALE'))})"
                elif gc("DATETIME_PRECISION") not in (None, "") and dt.upper().startswith(("TIMESTAMP", "TIME")):
                    dt += f"({sc.fmt(gc('DATETIME_PRECISION'))})"
                cname = gc("COLUMN_NAME")
                lines.append("| {} | {} | {} | {} | {} | {} | {} |".format(
                    sc.md_cell(gc("ORDINAL_POSITION")), sc.md_cell(cname), sc.md_cell(dt),
                    "○" if gc("IS_NULLABLE") == "YES" else "×",
                    sc.md_cell(gc("COLUMN_DEFAULT")) + (" (IDENTITY)" if gc("IS_IDENTITY") == "YES" else ""),
                    sc.md_cell(pk.get(cname, "")), sc.md_cell(gc("COMMENT"))))
            if key in vdef:
                lines += ["", "## 定義", "", "```sql", sc.fmt(vdef[key]) or "（所有ロール以外では参照できません）", "```"]
            path = os.path.join(self.base, "table_definitions", sc.safe_filename(db), sc.safe_filename(sch),
                                sc.safe_filename(name) + ".md")
            sc.write_text(path, "\n".join(lines) + "\n")
            index.setdefault(db, []).append((sch, name, typ, g("COMMENT")))
            n += 1
        for db, items in index.items():
            lines = [f"# テーブル定義書 一覧: {db}", "", "| スキーマ | 名前 | 種別 | コメント |", "|---|---|---|---|"]
            for sch, name, typ, cmt in items:
                link = f"{sc.safe_filename(sch)}/{sc.safe_filename(name)}.md"
                lines.append(f"| {sc.md_cell(sch)} | [{sc.md_cell(name)}]({link}) | {sc.md_cell(typ)} | {sc.md_cell(cmt)} |")
            sc.write_text(os.path.join(self.base, "table_definitions", sc.safe_filename(db), "index.md"), "\n".join(lines) + "\n")
        self.log.info(f"  テーブル定義書（Markdown）: {n} 件")

    def cat_priv(self):
        self.run_file(CAT_FILES["priv"])
        g = self.coll.get("privileges/grants_to_roles")
        # 直接の親子（ロール R に ROLE が USAGE 付与 → R は子ロールを継承）
        edges = set()
        for r in g.rows:
            if sc.fmt(g.get(r, "granted_on")).upper() == "ROLE":
                edges.add((g.get(r, "grantee_name"), g.get(r, "name")))
        self.coll.data["privileges/role_hierarchy"] = (
            ["PARENT_ROLE", "CHILD_ROLE"], [{"PARENT_ROLE": p, "CHILD_ROLE": c} for p, c in edges])
        children = {}
        for p, c in edges:
            children.setdefault(p, set()).add(c)
        inh = []
        roles = {p for p, _ in edges} | {c for _, c in edges} | set(self.items("role"))
        closure = {}
        for role in roles:
            seen, frontier, depth = {}, [role], 0
            while frontier:
                depth += 1
                nxt = []
                for x in frontier:
                    for c in children.get(x, ()):
                        if c not in seen and c != role:
                            seen[c] = depth
                            nxt.append(c)
                frontier = nxt
            closure[role] = seen
            for c, d in seen.items():
                inh.append({"ROLE": role, "INHERITED_ROLE": c, "DEPTH": d})
        self.coll.data["privileges/role_inheritance"] = (["ROLE", "INHERITED_ROLE", "DEPTH"], inh)
        u = self.coll.get("privileges/grants_to_users")
        eff = []
        for r in u.rows:
            user, role = u.get(r, "grantee_name"), u.get(r, "role")
            eff.append({"USER_NAME": user, "ROLE": role, "VIA": "(直接付与)"})
            for c in closure.get(role, {}):
                eff.append({"USER_NAME": user, "ROLE": c, "VIA": role})
        self.coll.data["privileges/user_effective_roles"] = (["USER_NAME", "ROLE", "VIA"], eff)
        self.write_out("privileges")

    def cat_settings(self):
        self.run_file(CAT_FILES["settings"])
        self.write_out("settings")

    def cat_ddl(self):
        blocks = {b.name: b for b in sc.parse_sql_file(os.path.join(SQL_DIR, "Tool_SF_getconfig_ddl.sql"))}
        ddl_dir = os.path.join(self.base, "ddl")
        stamp = _dt.datetime.now().astimezone().isoformat(timespec="seconds")
        head = f"-- 取得日時: {stamp}  Tool_SF_getconfig {sc.TOOL_VERSION}\n-- ※ GET_DDL の出力（create or replace 形式）。再実行に使う場合は内容を必ず確認してください\n\n"
        all_schemas = self.args.schema_re in (None, "", ".*") and not self.args.exclude_re
        for db in self.dbs:
            if all_schemas:
                r = self.exec_block(blocks["database_ddl"], sc.ident_vars("db", db), db)
                if r and r.rows:
                    sc.write_text(os.path.join(ddl_dir, sc.safe_filename(db) + ".sql"), head + sc.fmt(r.rows[0][0]))
            else:
                for s in self.items("schema", db):
                    r = self.exec_block(blocks["schema_ddl"], sc.ident_vars("schema", db, s), f"{db}.{s}")
                    if r and r.rows:
                        sc.write_text(os.path.join(ddl_dir, sc.safe_filename(db), sc.safe_filename(s) + ".sql"),
                                      head + sc.fmt(r.rows[0][0]))
        for t in [x.strip() for x in (self.args.tables or "").split(",") if x.strip()]:
            parts = split_fqn(t)
            if len(parts) != 3:
                self.log.error(f"TARGET_TABLES は DB.SCHEMA.TABLE で指定してください: {t}")
                continue
            r = self.exec_block(blocks["table_ddl"], sc.ident_vars("table", *parts), t)
            if r and r.rows:
                sc.write_text(os.path.join(ddl_dir, "tables", sc.safe_filename(".".join(parts)) + ".sql"), head + sc.fmt(r.rows[0][0]))
        self.generate_account_ddl(ddl_dir, stamp)

    def generate_account_ddl(self, ddl_dir, stamp):
        objs = {b.name: b for b in sc.parse_sql_file(os.path.join(SQL_DIR, "Tool_SF_getconfig_objects.sql"))}
        privs = {b.name: b for b in sc.parse_sql_file(os.path.join(SQL_DIR, "Tool_SF_getconfig_privileges.sql"))}
        gen = f"-- 生成日時: {stamp}  Tool_SF_getconfig {sc.TOOL_VERSION}\n-- SHOW の結果から生成した参照用 DDL です。適用前に内容を確認してください\n\n"
        q = sc.qident
        # ウェアハウス
        r = self.exec_block(objs["warehouses"], {}, "warehouses")
        if r:
            out = [gen, "USE ROLE SYSADMIN;\n"]
            for row in sorted(r.rows, key=lambda x: sc.fmt(r.get(x, "name"))):
                g = lambda c: sc.fmt(r.get(row, c, ""))  # noqa: E731
                opts = [f"WAREHOUSE_SIZE = '{g('size').upper()}'"]
                if g("type"):
                    opts.append(f"WAREHOUSE_TYPE = '{g('type').upper()}'")
                if g("auto_suspend"):
                    opts.append(f"AUTO_SUSPEND = {g('auto_suspend')}")
                if g("auto_resume"):
                    opts.append(f"AUTO_RESUME = {g('auto_resume').upper()}")
                if g("min_cluster_count"):
                    opts.append(f"MIN_CLUSTER_COUNT = {g('min_cluster_count')}")
                if g("max_cluster_count"):
                    opts.append(f"MAX_CLUSTER_COUNT = {g('max_cluster_count')}")
                if g("scaling_policy"):
                    opts.append(f"SCALING_POLICY = '{g('scaling_policy')}'")
                if g("enable_query_acceleration"):
                    opts.append(f"ENABLE_QUERY_ACCELERATION = {g('enable_query_acceleration').upper()}")
                if g("resource_monitor") and g("resource_monitor").lower() != "null":
                    opts.append(f"RESOURCE_MONITOR = {q(g('resource_monitor'))}")
                if g("comment"):
                    opts.append(f"COMMENT = {sc.qlit(g('comment'))}")
                opts.append("INITIALLY_SUSPENDED = TRUE")
                out.append(f"CREATE WAREHOUSE IF NOT EXISTS {q(g('name'))}\n  " + "\n  ".join(opts) + ";\n")
            sc.write_text(os.path.join(ddl_dir, "account_warehouses.sql"), "\n".join(out))
        # ロールと権限
        roles = self.exec_block(privs["roles"], {}, "roles")
        if roles:
            out = [gen, "-- 1. ロール", "USE ROLE USERADMIN;"]
            system = {"ACCOUNTADMIN", "SECURITYADMIN", "USERADMIN", "SYSADMIN", "ORGADMIN", "PUBLIC"}
            names = sorted(sc.fmt(roles.get(r, "name")) for r in roles.rows)
            for n in names:
                if n in system:
                    continue
                cmt = sc.fmt(roles.get(next(r for r in roles.rows if roles.get(r, "name") == n), "comment", ""))
                out.append(f"CREATE ROLE IF NOT EXISTS {q(n)}" + (f" COMMENT = {sc.qlit(cmt)}" if cmt else "") + ";")
            out += ["", "-- 2. ロール階層と権限（OWNERSHIP・関数／プロシージャはコメントとして出力）", "USE ROLE SECURITYADMIN;"]
            for role in names:
                r = self.exec_block(privs["grants_to_roles"], sc.ident_vars("role", role), role)
                if not r:
                    continue
                for row in sorted(r.rows, key=lambda x: (sc.fmt(r.get(x, "granted_on")), sc.fmt(r.get(x, "name")), sc.fmt(r.get(x, "privilege")))):
                    out.append(grant_sql(r, row, role))
            sc.write_text(os.path.join(ddl_dir, "account_roles_and_grants.sql"), "\n".join(out) + "\n")
        # ユーザー（パスワード・鍵は出力しない）
        users = self.exec_block(privs["users"], {}, "users")
        if users:
            out = [gen, "-- パスワード・RSA公開鍵・MFA 設定は含みません。初期設定は別途行ってください", "USE ROLE USERADMIN;"]
            for row in sorted(users.rows, key=lambda x: sc.fmt(users.get(x, "name"))):
                g = lambda c: sc.fmt(users.get(row, c, ""))  # noqa: E731
                opts = []
                if g("login_name"):
                    opts.append(f"LOGIN_NAME = {sc.qlit(g('login_name'))}")
                if g("type") and g("type").upper() != "NULL":
                    opts.append(f"TYPE = {g('type').upper()}")
                if g("default_role"):
                    opts.append(f"DEFAULT_ROLE = {q(g('default_role'))}")
                if g("default_warehouse"):
                    opts.append(f"DEFAULT_WAREHOUSE = {q(g('default_warehouse'))}")
                if g("disabled").lower() == "true":
                    opts.append("DISABLED = TRUE")
                if g("comment"):
                    opts.append(f"COMMENT = {sc.qlit(g('comment'))}")
                out.append(f"CREATE USER IF NOT EXISTS {q(g('name'))}" + ("\n  " + "\n  ".join(opts) if opts else "") + ";")
            out += ["", "USE ROLE SECURITYADMIN;"]
            for row in sorted(users.rows, key=lambda x: sc.fmt(users.get(x, "name"))):
                u = sc.fmt(users.get(row, "name"))
                r = self.exec_block(privs["grants_to_users"], sc.ident_vars("user", u), u)
                if r:
                    for gr in r.rows:
                        out.append(f"GRANT ROLE {q(sc.fmt(r.get(gr, 'role')))} TO USER {q(u)};")
            sc.write_text(os.path.join(ddl_dir, "account_users.sql"), "\n".join(out) + "\n")


def grant_sql(r: sc.Result, row, role: str) -> str:
    g = lambda c: sc.fmt(r.get(row, c, ""))  # noqa: E731
    priv, on, name = g("privilege"), g("granted_on").upper(), g("name")
    opt = " WITH GRANT OPTION" if g("grant_option").lower() == "true" else ""
    to = f"TO ROLE {sc.qident(role)}"
    if on == "ACCOUNT":
        stmt = f"GRANT {priv} ON ACCOUNT {to}{opt};"
    elif on == "ROLE" and priv == "USAGE":
        stmt = f"GRANT ROLE {sc.qident(name)} {to};"
    elif on == "DATABASE_ROLE" and priv == "USAGE":
        stmt = f"GRANT DATABASE ROLE {name} {to};"
    else:
        stmt = f"GRANT {priv} ON {on.replace('_', ' ')} {name} {to}{opt};"
    if priv == "OWNERSHIP" or on in ("FUNCTION", "PROCEDURE"):
        return "-- " + stmt
    return stmt


def split_fqn(s: str) -> list[str]:
    """DB.SCHEMA."Table" を分割（引用符付きは大文字小文字を保持、なしは大文字化）"""
    parts = re.findall(r'"((?:[^"]|"")*)"|([^.]+)', s)
    return [a.replace('""', '"') if a else b.strip().upper() for a, b in parts]


def previous_diff(out_root: str, today: str, base: str, log: sc.Log):
    prev = sorted(d for d in os.listdir(out_root)
                  if re.fullmatch(r"\d{8}", d) and d < today and os.path.isdir(os.path.join(out_root, d)))
    if not prev:
        log.info("前回の取得結果がないため差分は作成しません")
        return
    p = prev[-1]
    pbase = os.path.join(out_root, p)
    lines, changed = [f"前回（{p}）との差分  対象: {', '.join(DIFF_DIRS)}", ""], 0
    for sub in DIFF_DIRS:
        files = {os.path.relpath(f, base) for f in glob.glob(os.path.join(base, sub, "*.csv"))} | \
                {os.path.relpath(f, pbase) for f in glob.glob(os.path.join(pbase, sub, "*.csv"))}
        for rel in sorted(files):
            a, b = os.path.join(pbase, rel), os.path.join(base, rel)
            la = open(a, encoding="utf-8-sig").read().splitlines() if os.path.exists(a) else []
            lb = open(b, encoding="utf-8-sig").read().splitlines() if os.path.exists(b) else []
            d = list(difflib.unified_diff(la, lb, f"{p}/{rel}", f"{today}/{rel}", lineterm="", n=0))
            if d:
                changed += 1
                lines += d + [""]
    if not changed:
        lines.append("差分はありません")
    path = os.path.join(base, "logs", f"diff_from_{p}.txt")
    sc.write_text(path, "\n".join(lines) + "\n")
    log.step(f"前回（{p}）との差分: {changed} ファイル → {os.path.relpath(path, base)}")


def build_parser():
    p = argparse.ArgumentParser(description="Snowflake 構成情報 一括取得ツール",
                                formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    p.add_argument("categories", nargs="*", metavar="カテゴリ", help=f"{' / '.join(CATEGORIES)}（省略時は全部）")
    sc.common_args(p)
    p.add_argument("-d", "--databases", default=os.environ.get("TARGET_DBS"),
                   help="対象DB（カンマ区切り。省略時は共有・システムDB以外の全DB。環境変数 TARGET_DBS）")
    p.add_argument("-s", "--schema-re", default=os.environ.get("TARGET_SCHEMAS", ".*"),
                   help="対象スキーマの正規表現（完全一致。環境変数 TARGET_SCHEMAS）")
    p.add_argument("-x", "--exclude-re", default=os.environ.get("EXCLUDE_SCHEMAS", ""),
                   help="除外スキーマの正規表現（環境変数 EXCLUDE_SCHEMAS）")
    p.add_argument("-t", "--tables", default=os.environ.get("TARGET_TABLES"),
                   help="DDL を個別に取得するテーブル DB.SCHEMA.TABLE（カンマ区切り。環境変数 TARGET_TABLES）")
    p.add_argument("-o", "--outdir", default=os.environ.get("OUTPUT_DIR", "output"),
                   help="出力ルート（既定 ./output → output/yyyymmdd/）")
    p.add_argument("--date", help="出力ディレクトリの日付（既定は今日 yyyymmdd）")
    p.add_argument("--per-schema", action="store_true", help="INFORMATION_SCHEMA をスキーマ単位で問い合わせる（大規模DB向け）")
    p.add_argument("--bom", action="store_true", default=os.environ.get("CSV_BOM", "").lower() == "yes",
                   help="CSV を BOM 付きで出力（Excel 向け。CSV_BOM=yes でも可）")
    p.add_argument("--no-diff", action="store_true", help="前回取得分との差分を作成しない")
    return p


def main(argv=None, conn_factory=None) -> int:
    p = build_parser()
    try:
        args = p.parse_args(argv)
    except SystemExit as e:
        return sc.EXIT_ARG if e.code else sc.EXIT_OK
    try:
        cats = [c.lower() for c in args.categories] or CATEGORIES
        bad = [c for c in cats if c not in CATEGORIES]
        if bad:
            raise sc.ToolError(f"不明なカテゴリ: {', '.join(bad)}（指定可能: {', '.join(CATEGORIES)}）")
        cats = [c for c in CATEGORIES if c in cats]
        sc.validate_regex(args.schema_re, "TARGET_SCHEMAS")
        sc.validate_regex(args.exclude_re, "EXCLUDE_SCHEMAS")
        today = args.date or _dt.date.today().strftime("%Y%m%d")
        if not re.fullmatch(r"\d{8}", today):
            raise sc.ToolError(f"--date は yyyymmdd で指定してください: {today}")
        os.umask(0o077)
        base = os.path.join(args.outdir, today)
        sc.ensure_dir(base)
        log = sc.Log(os.path.join(base, "logs", "getconfig.log"), args.verbose)
        log.step(f"構成情報 一括取得 開始: {', '.join(cats)} → {base}")
        conn = (conn_factory or (lambda: sc.connect(args, "Tool_SF_getconfig")))()
        gc = GetConfig(args, conn, log, base)
        ctx = gc.run.context()
        log.step(f"接続: account={ctx.get('ACCOUNT_NAME')} user={ctx.get('USER_NAME')} role={ctx.get('ROLE_NAME')} "
                 f"warehouse={ctx.get('WAREHOUSE_NAME')}")
        if not ctx.get("WAREHOUSE_NAME"):
            log.warn("ウェアハウスが選択されていません。INFORMATION_SCHEMA の参照に失敗する場合は --warehouse を指定してください")
        gc.dbs = sc.resolve_databases(gc.run, args.databases, log)
        log.step(f"対象DB: {', '.join(gc.dbs) or '(なし)'}")
        gc.reset_vars()
        for db in gc.dbs:
            try:
                gc.schemas[db] = gc.run.list_schemas(db, args.schema_re, args.exclude_re)
            except Exception as e:  # noqa
                log.error(f"{db} のスキーマ一覧取得に失敗: {e}")
                gc.schemas[db] = []
        for c in cats:
            log.step(f"[{c}] 取得中")
            getattr(gc, f"cat_{c}")()
        if not args.no_diff:
            previous_diff(args.outdir, today, base, log)
        try:
            conn.close()
        except Exception:  # noqa
            pass
        msg = f"SQL {gc.run.stmt_count} 文 / CSV {gc.ok_files} ファイル / エラー {log.errors} / 警告 {log.warnings}"
        if log.errors:
            log.step(f"完了（一部失敗）: {msg}。logs/getconfig.log を確認してください")
            log.close()
            return sc.EXIT_PARTIAL
        log.step(f"完了: {msg}")
        log.close()
        return sc.EXIT_OK
    except sc.ToolError as e:
        print(f"[ERROR] {e}", file=sys.stderr)
        return sc.EXIT_ARG


if __name__ == "__main__":
    sys.exit(main())
