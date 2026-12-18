#!/usr/bin/env python3
"""
オフライン検証（Snowflake に接続せずに実行）
  1. 全 SQL ファイルのブロック解析・プレースホルダ・読み取り専用チェック
  2. SELECT 文の構文検証（sqlglot の snowflake 方言。pip install sqlglot）
  3. モック接続で snapshot / compare / getconfig を一通り実行し、出力ファイルを確認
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

import sfcommon as sc  # noqa: E402
import sf_struct_check  # noqa: E402
import sf_getconfig  # noqa: E402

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
    for d in ("struct", "config"):
        for f in sorted(os.listdir(os.path.join(ROOT, "sql", d))):
            files.append(os.path.join(ROOT, "sql", d, f))
    known = {"db", "db_lit", "db_fqn_lit", "schema", "schema_lit", "schema_fqn_lit", "role", "user", "user_lit",
             "warehouse", "warehouse_lit", "dbrole", "table", "table_fqn_lit"}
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
    rc = sf_struct_check.main(["snapshot", "-o", a, "-r", "--exact", "-H", "-p", "-a"], lambda: FakeConn(False))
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
    rc = sf_struct_check.main(["snapshot", "-o", b, "-r", "--exact", "-H", "-p", "-a"], lambda: FakeConn(True))
    rc_same = sf_struct_check.main(["compare", a, a])
    check(rc_same == 0, f"同一スナップショットの比較 → 差分なし（rc={rc_same}）")
    rep = os.path.join(tmp, "report.txt")
    rc_diff = sf_struct_check.main(["compare", a, b, "-o", rep])
    txt = open(rep, encoding="utf-8").read()
    check(rc_diff == 1, f"変更ありの比較 → 差分あり（rc={rc_diff}）")
    check("def_md5:" in txt and "row_count:" in txt, "変更列（def_md5 / row_count）を列名つきで表示")
    print("     --- レポート抜粋 ---")
    for ln in txt.splitlines():
        if ln.startswith(("== ", "  ~", "      ")) and len(ln) < 160:
            print("     " + ln)
    # マスク
    m = os.path.join(tmp, "m")
    sf_struct_check.main(["snapshot", "-d", "SAMPLE_DB", "--mask-db", "-o", m], lambda: FakeConn(False))
    ml = open(os.path.join(m, "objects_list.txt"), encoding="utf-8").read()
    check("SAMPLE_DB" not in ml and "<DB>|" in ml, "--mask-db でDB名を <DB> に置換")
    rc = sf_struct_check.main(["snapshot", "-d", "NO_SUCH_DB", "-o", os.path.join(tmp, "x")], lambda: FakeConn(False))
    check(rc == 2, f"存在しないDB → 終了コード2（rc={rc}）")
    rc = sf_struct_check.main(["snapshot", "-s", "([", "-o", os.path.join(tmp, "y")], lambda: FakeConn(False))
    check(rc == 2, f"不正な正規表現 → 終了コード2（rc={rc}）")
    # per-schema
    p = os.path.join(tmp, "p")
    conn = FakeConn(False)
    sf_struct_check.main(["snapshot", "-d", "SAMPLE_DB", "--per-schema", "-x", "WORK", "-o", p], lambda: conn)
    sets = [x for x in conn.log if x.startswith("SET SCHEMA_RE")]
    check("SET SCHEMA_RE = 'PUBLIC'" in sets and "SET SCHEMA_RE = 'SALES'" in sets and "SET SCHEMA_RE = 'WORK'" not in sets,
          "--per-schema でスキーマごとに SCHEMA_RE を設定（除外スキーマは対象外）")
    shutil.rmtree(tmp)


def test_getconfig():
    print("[3] 構成情報 一括取得（モック接続）")
    tmp = tempfile.mkdtemp()
    # 前回分（差分確認用）
    rc0 = sf_getconfig.main(["-o", tmp, "--date", "20261218", "settings", "priv"], lambda: FakeConn(False))
    rc = sf_getconfig.main(["-o", tmp, "--date", "20261219", "-t", 'SAMPLE_DB.SALES."Orders"'], lambda: FakeConn(True))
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
    rc = sf_getconfig.main(["-o", tmp, "foo"], lambda: FakeConn(False))
    check(rc == 2, f"不明なカテゴリ → 終了コード2（rc={rc}）")
    mode = oct(os.stat(os.path.join(base, "privileges/roles.csv")).st_mode & 0o777)
    check(mode == "0o600", f"出力ファイルの権限 {mode}")
    shutil.rmtree(tmp)


if __name__ == "__main__":
    test_sql_files()
    test_struct()
    test_getconfig()
    print()
    print("結果:", "すべて OK" if not FAILS else f"NG {len(FAILS)} 件")
    sys.exit(1 if FAILS else 0)
