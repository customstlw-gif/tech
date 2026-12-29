#!/usr/bin/env python3
"""
Tool_SF_test_offline.py - オフライン検証（Snowflake に接続せずに実行）
  1. 全 SQL ファイルのブロック解析・プレースホルダ・読み取り専用チェック
  2. SELECT 文の構文検証（sqlglot の snowflake 方言。pip install sqlglot）
  3. モック接続で snapshot / compare / getconfig / def_audit を一通り実行し、出力ファイルを確認
  4. 定義監査のファイル命名規約（重複しないこと・Windows で使えない文字がないこと）
  5. ツール一式のファイル名規約（Tool_SF_<xxx> で始まり、メインスクリプトごとに分類できること）
"""
import os
import re
import shutil
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)
sys.path.insert(0, os.path.join(ROOT, "lib"))

import Tool_SF_common as sc  # noqa: E402
import Tool_SF_struct_snapshot  # noqa: E402
import Tool_SF_struct_compare  # noqa: E402
import Tool_SF_getconfig  # noqa: E402
import Tool_SF_def_audit as sf_def_audit  # noqa: E402

FAILS = []


def check(cond, msg):
    print(("  OK   " if cond else "  NG   ") + msg)
    if not cond:
        FAILS.append(msg)


# ---------------------------------------------------------------------------
# モック
# ---------------------------------------------------------------------------
SHOW_FIXTURES = {
    "SHOW DATABASES": (["created_on", "name", "is_default", "is_current", "origin", "owner", "comment", "options", "retention_time", "kind"],
                       [["2026-01-01", "SAMPLE_DB", "N", "N", "", "SYSADMIN", "サンプル", "", "1", "STANDARD"],
                        ["2026-01-01", "SNOWFLAKE", "N", "N", "SNOWFLAKE.ACCOUNT_USAGE", "", "", "", "0", "APPLICATION"],
                        ["2026-01-01", "SHARED_DB", "N", "N", "ORG.ACC.SHARE1", "ACCOUNTADMIN", "", "", "0", "IMPORTED DATABASE"]]),
    "SHOW ROLES": (["created_on", "name", "owner", "comment", "granted_to_roles", "granted_roles", "assigned_to_users"],
                   [["x", "SYSADMIN", "", "", 1, 3, 1], ["x", "SAMPLE_DB_RW", "USERADMIN", "RW", 1, 1, 0],
                    ["x", "SAMPLE_DB_RO", "USERADMIN", "RO", 1, 0, 0], ["x", "SAMPLE_DEVELOPER", "USERADMIN", "dev", 1, 1, 1]]),
    "SHOW USERS": (["name", "login_name", "type", "disabled", "default_role", "default_warehouse", "has_password", "has_rsa_public_key", "owner", "comment", "email"],
                   [["SVC_ETL", "SVC_ETL", "SERVICE", "false", "SAMPLE_DB_RW", "SAMPLE_WH", "false", "true", "USERADMIN", "", "x@example.com"]]),
    "SHOW WAREHOUSES": (["name", "state", "type", "size", "min_cluster_count", "max_cluster_count", "auto_suspend", "auto_resume", "scaling_policy", "resource_monitor", "owner", "comment"],
                        [["SAMPLE_WH", "SUSPENDED", "STANDARD", "X-Small", 1, 1, 60, "true", "STANDARD", "null", "SYSADMIN", "BI"]]),
    "SHOW PRIMARY KEYS": (["created_on", "database_name", "schema_name", "table_name", "column_name", "key_sequence", "constraint_name", "rely", "comment"],
                          [["x", "SAMPLE_DB", "SALES", "ORDERS", "ORDER_ID", 1, "PK_ORDERS", "false", ""]]),
}


def grants_to_role(role):
    cols = ["created_on", "privilege", "granted_on", "name", "granted_to", "grantee_name", "grant_option", "granted_by"]
    m = {"SAMPLE_DB_RW": [["x", "USAGE", "ROLE", "SAMPLE_DB_RO", "ROLE", "SAMPLE_DB_RW", "false", "SECURITYADMIN"],
                          ["x", "INSERT", "TABLE", "SAMPLE_DB.SALES.ORDERS", "ROLE", "SAMPLE_DB_RW", "false", "SECURITYADMIN"]],
         "SAMPLE_DEVELOPER": [["x", "USAGE", "ROLE", "SAMPLE_DB_RW", "ROLE", "SAMPLE_DEVELOPER", "false", "SECURITYADMIN"],
                              ["x", "USAGE", "WAREHOUSE", "SAMPLE_WH", "ROLE", "SAMPLE_DEVELOPER", "false", "SECURITYADMIN"]],
         "SYSADMIN": [["x", "USAGE", "ROLE", "SAMPLE_DEVELOPER", "ROLE", "SYSADMIN", "false", "SECURITYADMIN"],
                      ["x", "CREATE DATABASE", "ACCOUNT", "ACME", "ROLE", "SYSADMIN", "false", "ACCOUNTADMIN"],
                      ["x", "OWNERSHIP", "DATABASE", "SAMPLE_DB", "ROLE", "SYSADMIN", "true", "SYSADMIN"]],
         "SAMPLE_DB_RO": [["x", "SELECT", "VIEW", "SAMPLE_DB.SALES.V_ORDERS", "ROLE", "SAMPLE_DB_RO", "false", "SECURITYADMIN"]]}
    return cols, m.get(role, [])


def value_for(col, n, variant):
    c = col.upper()
    if c in ("SCHEMA_NAME", "TABLE_SCHEMA", "OBJECT_SCHEMA") or c.endswith("_SCHEMA"):
        return "SALES"
    if c.endswith("_CATALOG") or c == "DATABASE_NAME":
        return "SAMPLE_DB"
    if c in ("OBJECT_NAME", "TABLE_NAME", "SEQUENCE_NAME") or c.endswith("_NAME"):
        return f"OBJ{n}"
    if c == "ORDINAL_POSITION":
        return n
    if c in ("ROW_COUNT", "CNT", "NEXT_VALUE"):
        return 100 + n + (1 if variant and n == 1 else 0)
    if c == "DEFINITION":
        return f"select {n} from SAMPLE_DB.SALES.T" + (" -- changed" if variant and n == 2 else "")
    if c == "TABLE_TYPE":
        return "BASE TABLE"
    if c == "DDL":
        return "create or replace database SAMPLE_DB;"
    return f"{c.lower()}_{n}"


class FakeCursor:
    def __init__(self, conn):
        self.conn = conn
        self.description = None
        self._rows = []

    def _set(self, cols, rows):
        self.description = [(c,) for c in cols]
        self._rows = rows

    def execute(self, sql):
        import sqlglot
        self.conn.log.append(sql)
        s = sc.strip_comments(sql).strip()
        up = re.sub(r"\s+", " ", s.upper())
        self.description, self._rows = None, []
        if up.startswith(("SET ", "USE ", "ALTER SESSION")):
            return
        if "LIST_FAIL" in up:
            raise RuntimeError("SQL compilation error: mock failure")
        for k, (cols, rows) in SHOW_FIXTURES.items():
            if up.startswith(k):
                self._set(cols, [list(r) for r in rows])
                return
        m = re.match(r'SHOW GRANTS TO ROLE "(.+)"', s)
        if m:
            self._set(*grants_to_role(m.group(1)))
            return
        m = re.match(r'SHOW GRANTS TO USER "(.+)"', s)
        if m:
            self._set(["created_on", "role", "granted_to", "grantee_name", "granted_by"],
                      [["x", "SAMPLE_DEVELOPER", "USER", m.group(1), "SECURITYADMIN"]])
            return
        if up.startswith("SHOW ALERTS"):
            raise RuntimeError("SQL access control error: Insufficient privileges")
        if up.startswith("SHOW STREAMLITS"):
            self._set(["created_on", "name", "database_name", "schema_name", "title", "owner", "comment", "query_warehouse", "url_id"],
                      [["x", "SALES_APP", "SAMPLE_DB", "SALES", "売上", "SYSADMIN", "", "SAMPLE_WH", "abc"]])
            return
        if up.startswith("DESCRIBE STREAMLIT"):
            self._set(["title", "main_file", "query_warehouse", "url_id", "live_version_location_uri", "last_version_details"],
                      [["売上", "streamlit_app.py", "SAMPLE_WH", "url-" + str(self.conn.variant),
                        "snow://streamlit/SAMPLE_DB.SALES.SALES_APP/versions/live", "v" + str(self.conn.variant)]])
            return
        if up.startswith("LIST 'SNOW://STREAMLIT/"):
            self._set(["name", "size", "md5", "last_modified"],
                      [["versions/live/streamlit_app.py", 120, "md5b" if self.conn.variant else "md5a", "t"],
                       ["versions/live/environment.yml", 20, "md5e", "t"]])
            return
        if up.startswith(("SHOW", "DESC", "LIST")):
            self._set(["created_on", "name", "database_name", "schema_name", "owner", "comment", "kind", "level", "key", "value", "default", "granted_on"],
                      [["x", "SHOWOBJ", "SAMPLE_DB", "SALES", "SYSADMIN", "", "", "DATABASE", "DATA_RETENTION_TIME_IN_DAYS", "1", "1", "ROLE"]])
            return
        if "CURRENT_ORGANIZATION_NAME()" in up:
            self._set(["ORGANIZATION", "ACCOUNT_NAME", "ACCOUNT_LOCATOR", "REGION", "VERSION", "USER_NAME", "ROLE_NAME", "WAREHOUSE_NAME"],
                      [["ORG", "ACME", "AB12345", "AWS_AP_NORTHEAST_1", "9.40.0", "TOOL_USER", "SYSADMIN", "SAMPLE_WH"]])
            return
        if "INFORMATION_SCHEMA.SCHEMATA" in up and up.startswith("SELECT SCHEMA_NAME FROM"):
            self._set(["SCHEMA_NAME"], [["PUBLIC"], ["SALES"], ["WORK"]])
            return
        # 汎用 SELECT：select 句の別名から列を作る
        tree = sqlglot.parse_one(re.sub(r"(?<![\w$])\$(?=[A-Za-z_])", "@", s), read="snowflake")
        cols = []
        for e in tree.selects:
            nm = e.alias_or_name
            cols.append(nm if nm and nm != "*" else f"COL{len(cols) + 1}")
        if any(isinstance(e, sqlglot.exp.Star) for e in tree.selects):
            cols = ["TABLE_CATALOG", "TABLE_SCHEMA", "TABLE_NAME", "COMMENT"]
        self._set(cols, [[value_for(c, n, self.conn.variant) for c in cols] for n in (1, 2)])

    def fetchall(self):
        return self._rows


class FakeConn:
    def __init__(self, variant=False):
        self.variant = variant
        self.log = []

    def cursor(self):
        return FakeCursor(self)

    def close(self):
        pass


# ---------------------------------------------------------------------------
def test_sql_files():
    import sqlglot
    print("[1] SQL ファイルの解析・構文検証")
    files = []
    for f in sorted(os.listdir(os.path.join(ROOT, "sql"))):
        if f.startswith(("Tool_SF_struct_", "Tool_SF_getconfig_")):   # Tool_SF_def_audit_setup_role.sql は GRANT を含む手作業用
            files.append(os.path.join(ROOT, "sql", f))
    known = {"db", "db_lit", "db_fqn_lit", "schema", "schema_lit", "schema_fqn_lit", "role", "user", "user_lit",
             "warehouse", "warehouse_lit", "dbrole", "table", "table_fqn_lit", "streamlit", "location_lit"}
    nblk = nsel = 0
    for path in files:
        blocks = sc.parse_sql_file(path)
        check(len(blocks) > 0, f"{os.path.basename(path)}: {len(blocks)} ブロック")
        for b in blocks:
            nblk += 1
            ph = sc.placeholders(b.sql)
            if ph - known:
                check(False, f"{b}: 未定義のプレースホルダ {ph - known}")
            vars = {k: '"X"' if not k.endswith("lit") else "'X'" for k in known}
            stmts = sc.split_statements(sc.render(b.sql, vars))
            if not stmts:
                check(False, f"{b}: 文がありません")
            for st in stmts:
                try:
                    sc.assert_readonly(st)
                except sc.ToolError as e:
                    check(False, f"{b}: {e}")
                body = sc.strip_comments(st).strip()
                if body.upper().startswith(("SELECT", "WITH")):
                    nsel += 1
                    try:
                        sqlglot.parse_one(re.sub(r"(?<![\w$])\$(?=[A-Za-z_])", "@", body), read="snowflake")
                    except Exception as e:  # noqa
                        check(False, f"{b}: 構文エラー {e}")
    check(True, f"ブロック {nblk} / SELECT 文 {nsel} を検証")
    # 読み取り専用チェックの確認
    for bad in ["DROP TABLE X", "  -- c\n DELETE FROM X", "GRANT ROLE A TO ROLE B", "ALTER WAREHOUSE W SUSPEND", "CREATE TABLE T(A INT)"]:
        try:
            sc.assert_readonly(bad)
            check(False, f"拒否されるべき文が通過: {bad!r}")
        except sc.ToolError:
            pass
    check(True, "更新系 SQL（DROP/DELETE/GRANT/ALTER WAREHOUSE/CREATE）は拒否される")
    st = sc.split_statements("SHOW X; SELECT 'a;b' AS \"c;d\" -- ;\n FROM t; $$ a;b $$;")
    check(len(st) == 3, f"文の分割（文字列・識別子・コメント・$$ 内の ; を無視）: {len(st)} 文")


def test_struct():
    print("[2] 構造チェック snapshot / compare（モック接続）")
    tmp = tempfile.mkdtemp()
    a, b = os.path.join(tmp, "a"), os.path.join(tmp, "b")
    rc = Tool_SF_struct_snapshot.main(["-o", a, "-r", "--exact", "-H", "-p", "-a"], lambda: FakeConn(False))
    check(rc == 0, f"snapshot A 終了コード={rc}（SHOW ALERTS の権限エラーは optional のため警告のみ）")
    log = open(os.path.join(a, "snapshot.log"), encoding="utf-8").read()
    errs = [ln for ln in log.splitlines() if "[ERROR]" in ln]
    print("     ERROR 行:", errs[:3])
    for f in ["meta.txt", "objects_count.txt", "objects_list.txt", "objects_inventory.csv", "db.txt", "rowcount.txt",
              "sequence.txt", "hash.txt", "grants.txt", "account.txt"]:
        check(os.path.exists(os.path.join(a, f)), f"出力 {f}")
    ol = open(os.path.join(a, "objects_list.txt"), encoding="utf-8").read().splitlines()
    check(all(len(sc.psv_split(x)) == 7 for x in ol), f"objects_list.txt は7列 ({len(ol)}行)")
    check(not any("SHARED_DB" in x or x.startswith("SNOWFLAKE|") for x in ol), "共有DB・システムDBは対象外")
    acc = open(os.path.join(a, "account.txt"), encoding="utf-8").read()
    check("ROLE_GRANT|SAMPLE_DB_RW|privilege=USAGE;granted_on=ROLE;name=SAMPLE_DB_RO" in acc, "ロール階層が account.txt に出力")
    check("granted_on=TABLE" not in acc, "account.txt の role_grants は filter でDB内オブジェクトを除外")
    check("email" not in acc, "account.txt に email 列は出力しない")
    st = [x for x in ol if "|STREAMLIT|SALES_APP|" in x]
    check(len(st) == 1, "STREAMLIT が objects_list.txt に出力")
    inv = open(os.path.join(a, "objects_inventory.csv"), encoding="utf-8").read()
    check("streamlit_app.py|120|md5a" in inv and "url-" not in inv and "last_version_details" not in inv,
          "STREAMLIT の定義 = DESCRIBE の主要項目 + ソース一覧（url_id など環境で変わる項目は除外）")
    rc = Tool_SF_struct_snapshot.main(["-o", b, "-r", "--exact", "-H", "-p", "-a"], lambda: FakeConn(True))
    rc_same = Tool_SF_struct_compare.main([a, a])
    check(rc_same == 0, f"同一スナップショットの比較 → 差分なし（rc={rc_same}）")
    rep = os.path.join(tmp, "report.txt")
    rc_diff = Tool_SF_struct_compare.main([a, b, "-o", rep])
    txt = open(rep, encoding="utf-8").read()
    check(rc_diff == 1, f"変更ありの比較 → 差分あり（rc={rc_diff}）")
    check("def_md5:" in txt and "row_count:" in txt, "変更列（def_md5 / row_count）を列名つきで表示")
    check("~ SAMPLE_DB.SALES.STREAMLIT.SALES_APP" in txt, "Streamlit のソース変更（md5）を差分として検知")
    print("     --- レポート抜粋 ---")
    for ln in txt.splitlines():
        if ln.startswith(("== ", "  ~", "      ")) and len(ln) < 160:
            print("     " + ln)
    # マスク
    m = os.path.join(tmp, "m")
    Tool_SF_struct_snapshot.main(["-d", "SAMPLE_DB", "--mask-db", "-o", m], lambda: FakeConn(False))
    ml = open(os.path.join(m, "objects_list.txt"), encoding="utf-8").read()
    check("SAMPLE_DB" not in ml and "<DB>|" in ml, "--mask-db でDB名を <DB> に置換")
    rc = Tool_SF_struct_snapshot.main(["-d", "NO_SUCH_DB", "-o", os.path.join(tmp, "x")], lambda: FakeConn(False))
    check(rc == 2, f"存在しないDB → 終了コード2（rc={rc}）")
    rc = Tool_SF_struct_snapshot.main(["-s", "([", "-o", os.path.join(tmp, "y")], lambda: FakeConn(False))
    check(rc == 2, f"不正な正規表現 → 終了コード2（rc={rc}）")
    # per-schema
    p = os.path.join(tmp, "p")
    conn = FakeConn(False)
    Tool_SF_struct_snapshot.main(["-d", "SAMPLE_DB", "--per-schema", "-x", "WORK", "-o", p], lambda: conn)
    sets = [x for x in conn.log if x.startswith("SET SCHEMA_RE")]
    check("SET SCHEMA_RE = 'PUBLIC'" in sets and "SET SCHEMA_RE = 'SALES'" in sets and "SET SCHEMA_RE = 'WORK'" not in sets,
          "--per-schema でスキーマごとに SCHEMA_RE を設定（除外スキーマは対象外）")
    shutil.rmtree(tmp)


def test_getconfig():
    print("[3] 構成情報 一括取得（モック接続）")
    tmp = tempfile.mkdtemp()
    # 前回分（差分確認用）
    rc0 = Tool_SF_getconfig.main(["-o", tmp, "--date", "20261218", "settings", "priv"], lambda: FakeConn(False))
    rc = Tool_SF_getconfig.main(["-o", tmp, "--date", "20261219", "-t", 'SAMPLE_DB.SALES."Orders"'], lambda: FakeConn(True))
    base = os.path.join(tmp, "20261219")
    check(rc in (0, 1), f"終了コード={rc}（前回分 rc={rc0}）")
    expect = ["objects/warehouses.csv", "objects/tables.csv", "objects/schemas.csv",
              "ddl/SAMPLE_DB.sql", "ddl/account_warehouses.sql", "ddl/account_roles_and_grants.sql", "ddl/account_users.sql",
              "ddl/tables/SAMPLE_DB.SALES.Orders.sql",
              "table_definitions/tables.csv", "table_definitions/columns.csv", "table_definitions/inventory_count.csv",
              "table_definitions/tables_without_pk.csv", "table_definitions/SAMPLE_DB/index.md",
              "privileges/roles.csv", "privileges/grants_to_roles.csv", "privileges/role_hierarchy.csv",
              "privileges/role_inheritance.csv", "privileges/user_effective_roles.csv", "privileges/future_grants.csv",
              "settings/account_info.csv", "settings/parameters_account.csv", "settings/parameters_override.csv",
              "logs/getconfig.log", "logs/diff_from_20261218.txt"]
    for e in expect:
        check(os.path.exists(os.path.join(base, e)), f"出力 {e}")
    inh = open(os.path.join(base, "privileges/role_inheritance.csv"), encoding="utf-8").read()
    check("SYSADMIN,SAMPLE_DB_RO,3" in inh, "ロール継承の展開（SYSADMIN → DEVELOPER → RW → RO の深さ3）")
    eff = open(os.path.join(base, "privileges/user_effective_roles.csv"), encoding="utf-8").read()
    check("SVC_ETL,SAMPLE_DB_RO,SAMPLE_DEVELOPER" in eff, "ユーザーが実質使えるロールの展開")
    users = open(os.path.join(base, "privileges/users.csv"), encoding="utf-8").read()
    check("example.com" not in users, "users.csv にメールアドレスを出力しない")
    g = open(os.path.join(base, "ddl/account_roles_and_grants.sql"), encoding="utf-8").read()
    check('GRANT ROLE "SAMPLE_DB_RO" TO ROLE "SAMPLE_DB_RW";' in g and "-- GRANT OWNERSHIP" in g,
          "ロール・権限DDLの生成（OWNERSHIP はコメント）")
    w = open(os.path.join(base, "ddl/account_warehouses.sql"), encoding="utf-8").read()
    check("WAREHOUSE_SIZE = 'X-SMALL'" in w and "RESOURCE_MONITOR" not in w, "ウェアハウスDDLの生成")
    mds = [f for f in os.listdir(os.path.join(base, "table_definitions", "SAMPLE_DB", "SALES"))]
    check(len(mds) >= 1, f"テーブル定義書 Markdown: {len(mds)} 件")
    print("     --- Markdown 例 ---")
    print("     " + open(os.path.join(base, "table_definitions", "SAMPLE_DB", "SALES", mds[0]), encoding="utf-8").read()[:400].replace("\n", "\n     "))
    log = open(os.path.join(base, "logs/getconfig.log"), encoding="utf-8").read()
    check("[WARN]" in log and "SHOW ALERTS" not in [x for x in log.splitlines() if "[ERROR]" in x], "optional ブロックの失敗は警告扱い")
    d = open(os.path.join(base, "logs/diff_from_20261218.txt"), encoding="utf-8").read()
    check("@@" in d or "差分はありません" in d, "前回分との差分ファイル")
    rc = Tool_SF_getconfig.main(["-o", tmp, "foo"], lambda: FakeConn(False))
    check(rc == 2, f"不明なカテゴリ → 終了コード2（rc={rc}）")
    mode = oct(os.stat(os.path.join(base, "privileges/roles.csv")).st_mode & 0o777)
    check(mode == "0o600", f"出力ファイルの権限 {mode}")
    shutil.rmtree(tmp)


# ---------------------------------------------------------------------------
# 定義監査（sf_def_audit）
# ---------------------------------------------------------------------------
class AuditFake:
    """sf_def_audit.SnowflakeClient の代わり（show / scalar / context / get_files / close）"""
    state = {}

    def show(self, sql):
        sc.assert_readonly(sql)
        st = AuditFake.state
        if sql == "SHOW DATABASES":
            return [{"name": "DB1", "kind": "STANDARD"}, {"name": "SNOWFLAKE", "kind": "APPLICATION"},
                    {"name": "SHARED", "kind": "IMPORTED DATABASE"}]
        if sql.startswith("SHOW PROCEDURES"):
            return [{"name": "SP_A", "schema_name": "PUB", "is_builtin": "N", "arguments": "SP_A(VARCHAR, [NUMBER]) RETURN VARCHAR"},
                    {"name": "SP_A", "schema_name": "PUB", "is_builtin": "N", "arguments": "SP_A() RETURN VARCHAR"},
                    {"name": "sp_a", "schema_name": "PUB", "is_builtin": "N", "arguments": "sp_a() RETURN VARCHAR"},
                    {"name": "SP_OBJ", "schema_name": "PUB", "is_builtin": "N",
                     "arguments": 'SP_OBJ(OBJECT("my-key" VARCHAR, n NUMBER)) RETURN VARCHAR'},
                    {"name": "X", "schema_name": "INFORMATION_SCHEMA", "is_builtin": "N", "arguments": "X()"}]
        if sql.startswith("SHOW USER FUNCTIONS"):
            r = [{"name": "F_VEC", "schema_name": "Raw Data", "is_builtin": "N", "is_secure": "Y",
                  "arguments": "F_VEC(VECTOR(FLOAT, 256), NUMBER) RETURN TABLE (A NUMBER)"}]
            if st.get("add_func"):
                r.append({"name": "F_NEW", "schema_name": "PUB", "is_builtin": "N", "arguments": "F_NEW() RETURN NUMBER"})
            return r
        if sql.startswith("SHOW TASKS"):
            if st.get("task_error"):
                raise RuntimeError("Insufficient privileges")
            return [] if st.get("drop_task") else [{"name": "CON", "schema_name": "PUB", "owner": "SYSADMIN"},
                                                   {"name": "日次_売上集計", "schema_name": "PUB", "owner": "SYSADMIN"}]
        if sql.startswith("SHOW STREAMLITS"):
            return [{"name": "Sales App:v2", "schema_name": "PUB", "owner": "SYSADMIN"}]
        if sql.startswith("DESCRIBE STREAMLIT"):
            return [{"title": "app", "main_file": "streamlit_app.py", "last_version_details": "volatile",
                     "live_version_location_uri": "snow://streamlit/DB1.PUB.APP/versions/live"}]
        if sql.startswith("LIST"):
            return [{"name": "versions/live/streamlit_app.py", "size": 10, "md5": st.get("md5", "abc"), "last_modified": "t"}]
        if "ACCOUNT_USAGE.PROCEDURES" in sql:
            return [{"db_name": "DB1", "schema_name": "PUB", "obj_name": "SP_A", "cnt": 2},
                    {"db_name": "DB1", "schema_name": "PUB", "obj_name": "SP_HIDDEN", "cnt": 1},
                    {"db_name": "OTHER", "schema_name": "PUB", "obj_name": "SP_Z", "cnt": 1}]
        if "ACCOUNT_USAGE.FUNCTIONS" in sql:
            raise RuntimeError("Object 'SNOWFLAKE.ACCOUNT_USAGE.FUNCTIONS' does not exist or not authorized.")
        if sql.startswith("USE WAREHOUSE"):
            return []
        raise RuntimeError("unexpected: " + sql)

    def scalar(self, sql, params=None):
        sc.assert_readonly(sql)
        t, name = params if len(params) == 2 else ("STREAMLIT", params[0])
        if t == "STREAMLIT":
            raise ValueError("unsupported")
        if t == "FUNCTION" and AuditFake.state.get("func_error"):
            raise RuntimeError("does not exist or not authorized")
        body = AuditFake.state.get("sp_body", "return 1;") if t == "PROCEDURE" else "x"
        return f"create or replace {t} {name} as '{body}'\r\n;"

    def context(self):
        return {"account": "ACC", "region": "AWS_AP_NORTHEAST_1", "user_name": "SVC", "role_name": "R"}

    def get_files(self, loc, d):
        pass

    def close(self):
        pass


def test_def_audit():
    print("[4] 定義監査 sf_def_audit（モック接続）")
    tmp = tempfile.mkdtemp()
    cfgp = os.path.join(tmp, "audit.ini")
    with open(cfgp, "w", encoding="utf-8") as f:
        f.write("[snowflake]\nconnection_name=prd\n[output]\nbase_dir=./data\n[approval]\napproved_changes_file=./approved.csv\n"
                "[completeness]\nwarehouse=AUDIT_WH\n[logging]\nlog_dir=./logs\n")
    with open(os.path.join(tmp, "approved.csv"), "w", encoding="utf-8") as f:
        f.write("# comment\nvalid_from,valid_to,object_type,database,schema,object_name,change_type,ticket\n"
                "2026-12-18,2026-12-18,FUNCTION,DB1,PUB,F_NEW,ADDED,CHG-001\n")
    orig = sf_def_audit.SnowflakeClient
    sf_def_audit.SnowflakeClient = lambda cfg, d, lg: AuditFake()
    try:
        AuditFake.state = {}
        rc1 = sf_def_audit.main(["-c", cfgp, "--date", "20261217"])
        check(rc1 == 3, f"初回（ベースライン）終了コード={rc1}（取得漏れの疑い SP_HIDDEN があるため 3）")
        snap = os.path.join(tmp, "data", "snapshots", "20261217")
        files = sorted(os.path.relpath(os.path.join(d, f), snap).replace(os.sep, "/")
                       for d, _, fs in os.walk(snap) for f in fs if not f.startswith("_manifest"))
        expect = [
            "DB1/PUB/PROCEDURE/SP_A-VARCHAR-NUMBER.sql",
            "DB1/PUB/PROCEDURE/SP_A.sql",
            "DB1/PUB/PROCEDURE/sp_a~" + sf_def_audit.name_hash("sp_a()") + ".sql",
            "DB1/PUB/PROCEDURE/SP_OBJ-OBJECT__MY_KEY_VARCHAR_NNUMBER~" + sf_def_audit.name_hash('SP_OBJ(OBJECT("my-key" VARCHAR, n NUMBER))') + ".sql",
            "DB1/Raw_Data~f7820579/FUNCTION/F_VEC-VECTOR_FLOAT_256-NUMBER.sql",
            "DB1/PUB/TASK/CON~a3dbc4b6.sql",
            "DB1/PUB/TASK/日次_売上集計~d72b22fb.sql",
            "DB1/PUB/STREAMLIT/Sales_App_v2~bd0046c8.txt",
        ]
        for e in expect:
            check(e in files, f"命名規約どおりのパス: {e}")
        check(len(files) == len(expect), f"定義ファイル数 {len(files)}（INFORMATION_SCHEMA・共有DB・アプリDBは対象外）")
        bad = [f for f in files if re.search(r'[\\:*?"<>|]', f)]
        check(not bad, "Windows で使えない文字を含むファイル名はない")
        m = __import__("json").load(open(os.path.join(snap, "_manifest.json"), encoding="utf-8"))
        check(m["naming_rule"] == "2" and m["completeness"]["checked"] == ["PROCEDURE"], "マニフェストに命名規約版・突き合わせ結果を記録")
        inv = [x["object_name"] for x in m["completeness"]["invisible"]]
        check(inv == ["SP_HIDDEN"], f"ACCOUNT_USAGE にあり SHOW で見えない定義を検出: {inv}")
        check(any(o.get("secure") for o in m["objects"].values()), "SECURE 指定を記録")
        AuditFake.state = {"sp_body": "DROP TABLE x;", "drop_task": True, "add_func": True, "md5": "def"}
        rc2 = sf_def_audit.main(["-c", cfgp, "--date", "20261218"])
        check(rc2 == 1, f"未承認の変更あり → 終了コード1（rc={rc2}）")
        rep = os.path.join(tmp, "data", "reports", "20261218")
        csvt = open(os.path.join(rep, "changes.csv"), encoding="utf-8-sig").read()
        check("ADDED,追加,承認済,CHG-001,FUNCTION" in csvt, "承認ファイルと照合（F_NEW は承認済）")
        check(csvt.count("MODIFIED,変更,未承認") == 5, "プロシージャ4件・Streamlit 1件の変更を未承認として検知")
        check(csvt.count("DELETED,削除,未承認") == 2, "タスク2件の削除を検知")
        check("INVISIBLE" in csvt, "取得漏れの疑いを要確認として報告")
        check(os.path.exists(os.path.join(rep, "diffs", "DB1", "PUB", "PROCEDURE", "SP_A-VARCHAR-NUMBER.sql.diff")),
              "差分ファイルは定義ファイルと同じ相対パス + .diff")
        AuditFake.state = {"sp_body": "DROP TABLE x;", "drop_task": True, "add_func": True, "md5": "def",
                           "task_error": True, "func_error": True}
        rc3 = sf_def_audit.main(["-c", cfgp, "--date", "20261219"])
        csvt = open(os.path.join(tmp, "data", "reports", "20261219", "changes.csv"), encoding="utf-8-sig").read()
        check(rc3 == 3 and "DELETED" not in csvt and "FETCH_ERROR" in csvt,
              f"取得失敗は削除と判定せず要確認（rc={rc3}）")
        rc4 = sf_def_audit.main(["-c", cfgp, "--mode", "verify"])
        check(rc4 == 0, f"改ざん検証 OK（rc={rc4}）")
        p = os.path.join(snap, "DB1", "PUB", "PROCEDURE", "SP_A.sql")
        with open(p, "a", encoding="utf-8") as f:
            f.write("--x\n")
        rc5 = sf_def_audit.main(["-c", cfgp, "--mode", "verify"])
        check(rc5 == 1, f"保存ファイルの改ざんを検知（rc={rc5}）")
    finally:
        sf_def_audit.SnowflakeClient = orig
        logging_reset()
    shutil.rmtree(tmp, ignore_errors=True)


def logging_reset():
    import logging
    lg = logging.getLogger(sf_def_audit.TOOL_NAME)
    for h in list(lg.handlers):
        h.close()
        lg.removeHandler(h)


def test_naming():
    print("[5] 命名規約の網羅検証（紛らわしい名前で重複・不正文字がないこと）")
    import itertools
    alpha = list("aAbB_-.~ :$\"'()1") + ["日", "次", "ア"]
    names = set()
    for n in range(1, 4):
        for t in itertools.product(alpha[:10], repeat=n):
            names.add("".join(t))
    names |= {"SP_A", "sp_a", "Sp_A", "CON", "con", "X" * 300, "X" * 299 + "Y", "日次_売上集計", "が", "か\u3099",
              "Raw Data", "Raw_Data", "Raw-Data", "SP$CALC", "SP_CALC", "A" * 130}
    names = {x for x in names if x.strip()}
    types = [[], ["VARCHAR"], ["NUMBER"], ["VARCHAR", "NUMBER"], ["NUMBER", "VARCHAR"], ["VECTOR(FLOAT, 256)"],
             ["VECTOR(INT, 256)"], ["TIMESTAMP_NTZ"], ['OBJECT("my-key" VARCHAR)'], ["OBJECT(A ARRAY(NUMBER), B VARCHAR)"],
             ["OBJECT(A ARRAY(NUMBER, B VARCHAR))"], ["MAP(VARCHAR, ARRAY(NUMBER))"]]
    refs = []
    for nm in names:
        for a in types:
            refs.append(sf_def_audit.ObjRef("PROCEDURE", "DB1", "PUB", nm, "(" + ", ".join(a) + ")", arg_types=a))
    for nm in names:
        refs.append(sf_def_audit.ObjRef("TASK", "DB1", "PUB", nm))
        refs.append(sf_def_audit.ObjRef("TASK", nm, nm, "T1"))
    sf_def_audit.assign_paths(refs)
    paths = [r.rel_path for r in refs]
    check(len({p.lower() for p in paths}) == len(refs), f"{len(refs)} 定義で、大文字小文字を区別しなくてもパスが重複しない")
    check(not [p for p in paths if re.search(r'[\\:*?"<>|\x00-\x1f]', p)], "Windows で使えない文字がない")
    bad = [p for p in paths for c in p.split("/") if len(c.encode("utf-8")) > 124]
    check(not bad, "各階層の長さが上限以内（ディレクトリ 100 / ファイル名 120 + 拡張子）")
    check(not [p for p in paths for c in p.split("/") if c.split(".")[0].upper() in sf_def_audit._RESERVED],
          "Windows 予約名（CON 等）そのままのファイル名はない")
    # 区切り '-' で名前と引数型を分解できる（ハッシュ無しのファイル）
    for r in refs:
        f = r.rel_path.split("/")[-1].rsplit(".", 1)[0]
        if "~" not in f and r.otype == "PROCEDURE":
            parts = f.split("-")
            if parts[0] != r.name or len(parts) - 1 != len(r.arg_types):
                check(False, f"区切りで分解できない: {f}")
                break
    else:
        check(True, "ハッシュなしのファイル名は '-' で名前・引数型に分解できる")
    # 衝突時は衝突した全員を16桁に
    got = sf_def_audit.unique_names({"a": "x", "b": "y"}, lambda v, n: "SAME" if n == 8 else f"{v}~{'0' * n}")
    check(got == {"a": "x~" + "0" * 16, "b": "y~" + "0" * 16}, "ハッシュ衝突時は衝突した全員を16桁にする")


def test_file_naming():
    print("[6] ツール一式のファイル名規約（Tool_SF_<xxx>）")
    mains = {"struct": ["Tool_SF_struct_snapshot.py", "Tool_SF_struct_compare.py"],
             "getconfig": ["Tool_SF_getconfig.py"], "def_audit": ["Tool_SF_def_audit.py"]}
    for xxx, files in mains.items():
        for f in files:
            check(os.path.exists(os.path.join(ROOT, f)), f"メインスクリプト {f}")
    allowed = {"README.md", "requirements.txt"}
    bad, groups = [], {}
    for d, _, fs in os.walk(ROOT):
        if "__pycache__" in d:
            continue
        for f in fs:
            if f in allowed or f.endswith(".pyc"):
                continue
            if not f.startswith("Tool_SF_"):
                bad.append(os.path.relpath(os.path.join(d, f), ROOT))
                continue
            xxx = next((k for k in ("struct", "getconfig", "def_audit", "common", "test") if f.startswith(f"Tool_SF_{k}")), None)
            groups.setdefault(xxx, []).append(f)
    check(not bad, "すべてのファイルが Tool_SF_ で始まる" + (f"（違反: {bad}）" if bad else ""))
    check(None not in groups, "すべてのファイルが <xxx>（struct / getconfig / def_audit / common / test）に分類できる")
    for k in ("struct", "getconfig", "def_audit"):
        print(f"     {k:<10}: " + ", ".join(sorted(groups.get(k, []))))


if __name__ == "__main__":
    test_sql_files()
    test_struct()
    test_getconfig()
    test_def_audit()
    test_naming()
    test_file_naming()
    print()
    print("結果:", "すべて OK" if not FAILS else f"NG {len(FAILS)} 件")
    sys.exit(1 if FAILS else 0)
