#!/usr/bin/env python3
"""
Tool_SF_struct_lib.py - Snowflake 構造チェックツール 本体（Tool_SF_struct_snapshot.py / Tool_SF_struct_compare.py から使用）

  移行・復元（クローン / Time Travel / レプリケーション）・リリースの前後や、DEV / PRD の環境間で
  オブジェクト構造（Streamlit のソースファイルを含む）・行数・シーケンス値・権限が過不足なく揃っているかを確認します。
  取得は参照系 SQL のみです（更新系の文はツールが実行を拒否します）。

  Tool_SF_struct_snapshot.py : 現在の構造をディレクトリに保存（sql/Tool_SF_struct_*.sql を実行）
  Tool_SF_struct_compare.py  : 2つのスナップショットを比較してレポートを出力（diff -r でも比較できます）

例:
  # 復元前後の比較（同じDB名）
  python3 Tool_SF_struct_snapshot.py -c prd -d SAMPLE_DB -r -p -o snap/before
  python3 Tool_SF_struct_snapshot.py -c prd -d SAMPLE_DB -r -p -o snap/after
  python3 Tool_SF_struct_compare.py snap/before snap/after

  # クローン元とクローン先（DB名が違う）を比較 → DB名をマスク
  python3 Tool_SF_struct_snapshot.py -c prd -d SAMPLE_DB          --mask-db -r -o snap/src
  python3 Tool_SF_struct_snapshot.py -c prd -d SAMPLE_DB_BK_20261219 --mask-db -r -o snap/clone

  # DEV と PRD（接頭辞が違う）を比較 → 名前を置換
  python3 Tool_SF_struct_snapshot.py -c dev -d DEV_SAMPLE_DB -N DEV_=ENV_ -o snap/dev
  python3 Tool_SF_struct_snapshot.py -c prd -d PRD_SAMPLE_DB -N PRD_=ENV_ -o snap/prd

終了コード: 0=正常（compare は差分なし） 1=一部取得失敗（compare は差分あり） 2=引数・接続エラー
"""
from __future__ import annotations

import argparse
import datetime as _dt
import hashlib
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))          # lib/
sys.path.insert(0, HERE)

import Tool_SF_common as sc  # noqa: E402

SQL_DIR = os.path.join(os.path.dirname(HERE), "sql")       # sql/Tool_SF_struct_*.sql

# 比較時のキー列数（0 = 行全体で比較）と列名
FILES = {
    "objects_count.txt": (3, ["db", "schema", "type", "count"]),
    "objects_list.txt":  (4, ["db", "schema", "type", "name", "attrs", "def_md5", "comment_md5"]),
    "db.txt":            (3, ["db", "section", "key", "value"]),
    "rowcount.txt":      (3, ["db", "schema", "table", "type", "row_count", "exact_count"]),
    "sequence.txt":      (3, ["db", "schema", "sequence", "next_value", "increment"]),
    "hash.txt":          (3, ["db", "schema", "table", "hash_agg"]),
    "grants.txt":        (0, ["db", "schema", "object_type", "object_name", "grantee", "privilege", "grant_option"]),
    "account.txt":       (2, ["section", "name", "attrs"]),
}
NOT_COMPARED = {"meta.txt", "snapshot.log", "objects_inventory.csv"}


def md5(s: str) -> str:
    s = (s or "").rstrip()
    return hashlib.md5(s.encode("utf-8")).hexdigest() if s else "-"


class Normalizer:
    """DB名のマスク（--mask-db）と名前の置換（-N 旧=新）"""

    def __init__(self, mask_db: bool, pairs: list[str]):
        self.mask_db = mask_db
        self.rules = []
        for p in pairs or []:
            if "=" not in p:
                raise sc.ToolError(f"-N は 旧=新 の形式で指定してください: {p}")
            a, b = p.split("=", 1)
            if not a:
                raise sc.ToolError(f"-N の置換前が空です: {p}")
            self.rules.append((re.compile(re.escape(a), re.I), b))
        self.db = None
        self._db_re = None

    def set_db(self, db: str):
        self.db = db
        self._db_re = re.compile(r"(?<![A-Za-z0-9_$])" + re.escape(db) + r"(?![A-Za-z0-9_$])", re.I) if self.mask_db else None

    def __call__(self, v) -> str:
        s = sc.fmt(v)
        if self._db_re is not None:
            s = self._db_re.sub("<DB>", s)
        for rx, b in self.rules:
            s = rx.sub(b, s)
        return s


def kv(res: sc.Result, row, cols) -> str:
    return ";".join(f"{c}={sc.fmt(res.get(row, c, ''))}" for c in cols)


def streamlit_definition(run: sc.Runner, log: sc.Log, helpers: dict, db: str, sch: str, name: str) -> str:
    """Streamlit の比較用定義: DESCRIBE の主要項目 + ソースファイル一覧（パス|サイズ|md5）"""
    bd, bf = helpers.get("streamlit_desc"), helpers.get("streamlit_files")
    if bd is None:
        return ""
    fq = {"streamlit": ".".join(sc.qident(x) for x in (db, sch, name))}
    r = run.try_block(bd, fq, label=f"{sch}.{name}")
    if not r or not r.rows:
        return "(DESCRIBE STREAMLIT 取得不可)"
    props = {c.lower(): r.rows[0][i] for i, c in enumerate(r.columns)}
    lines = [f"{k}={sc.fmt(props.get(k))}" for k in (bd.cols("keys") or []) if k in props]
    loc = ""
    for k in ("live_version_location_uri", "root_location"):
        v = sc.fmt(props.get(k)).strip()
        if v and v.lower() not in ("null", "none"):
            loc = v if v.endswith("/") else v + "/"
            break
    if not loc:
        lines.append("-- files: (格納場所不明)")
    elif bf is not None:
        rf = run.try_block(bf, {"location_lit": sc.qlit(loc)}, label=f"{sch}.{name}")
        if rf is None:
            lines.append("-- files: (一覧取得不可)")
        else:
            files = sorted(f"{sc.fmt(rf.get(x, 'name', ''))}|{sc.fmt(rf.get(x, 'size', ''))}|{sc.fmt(rf.get(x, 'md5', ''))}"
                           for x in rf.rows)
            # 格納場所（DB名・ステージ名・バージョンを含む）を除いた相対パスで比較
            stage_path = loc.split("/", 1)[1].lower() if (loc.startswith("@") and "/" in loc) else ""
            rel = []
            for f in files:
                p = f.split("|", 1)
                n0 = p[0]
                i = n0.lower().find("versions/live/")
                if i >= 0:
                    n0 = n0[i + len("versions/live/"):]
                elif loc.startswith("@"):
                    n0 = n0.split("/", 1)[1] if "/" in n0 else n0      # 先頭のステージ名
                    if stage_path and n0.lower().startswith(stage_path):
                        n0 = n0[len(stage_path):]
                rel.append(n0 + "|" + p[1])
            lines.append("-- files:")
            lines.extend(sorted(rel))
    return "\n".join(lines)


def row_filter(block: sc.Block, res: sc.Result, row) -> bool:
    f = block.opt("filter")
    if not f:
        return True
    col, vals = f.split(":", 1)
    allowed = {v.upper() for v in vals.split(",")}
    return sc.fmt(res.get(row, col, "")).upper() in allowed


# ---------------------------------------------------------------------------
# snapshot
# ---------------------------------------------------------------------------
def snapshot(args, conn_factory=None) -> int:
    sc.validate_regex(args.schema_re, "-s/--schema-re")
    sc.validate_regex(args.exclude_re, "-x/--exclude-re")
    norm = Normalizer(args.mask_db, args.normalize)
    out = args.outdir
    os.umask(0o077)
    sc.ensure_dir(out)
    log_path = os.path.join(out, "snapshot.log")
    if os.path.exists(log_path):
        os.remove(log_path)
    log = sc.Log(log_path, args.verbose)
    started = _dt.datetime.now().astimezone()
    log.step(f"構造チェック snapshot 開始 → {out}")

    conn = (conn_factory or (lambda: sc.connect(args, "Tool_SF_struct")))()
    run = sc.Runner(conn, log)
    ctx = run.context()
    if not ctx.get("WAREHOUSE_NAME"):
        log.warn("ウェアハウスが選択されていません。INFORMATION_SCHEMA の参照に失敗する場合は --warehouse を指定してください")
    dbs = sc.resolve_databases(run, args.databases, log)
    if not dbs:
        raise sc.ToolError("対象データベースがありません")
    if args.mask_db and len(dbs) > 1:
        raise sc.ToolError("--mask-db は対象DBが1つのときだけ指定できます（-d で1つに絞ってください）")
    log.step(f"対象DB: {', '.join(dbs)}")

    b_obj = sc.parse_sql_file(os.path.join(SQL_DIR, "Tool_SF_struct_objects.sql"))
    b_db = sc.parse_sql_file(os.path.join(SQL_DIR, "Tool_SF_struct_db.sql"))
    b_rc = {b.name: b for b in sc.parse_sql_file(os.path.join(SQL_DIR, "Tool_SF_struct_rowcount.sql"))}
    b_gr = sc.parse_sql_file(os.path.join(SQL_DIR, "Tool_SF_struct_grants.sql"))

    objects, inventory, dbrows, rowcounts, seqs, hashes, grants = [], [], [], [], [], [], []

    for db in dbs:
        log.step(f"[{db}] 取得中")
        norm.set_db(db)
        N = norm
        try:
            run.use_database(db)
        except Exception as e:  # noqa
            log.error(f"[{db}] USE DATABASE に失敗: {e}")
            continue
        schemas = run.list_schemas(db, args.schema_re, args.exclude_re)
        dbv = sc.ident_vars("db", db)

        # INFORMATION_SCHEMA 系ブロックの実行単位（通常は1回、--per-schema ならスキーマごと）
        if args.per_schema:
            passes = [(sc.re_escape_posix(s), "", s) for s in schemas]
        else:
            passes = [(args.schema_re or ".*", args.exclude_re or "", "")]

        def run_is(block, sink, label=""):
            for sre, xre, lbl in passes:
                run.set_var("SCHEMA_RE", sre)
                run.set_var("EXCLUDE_RE", xre)
                r = run.try_block(block, dbv, label=lbl or label)
                if r:
                    sink(r)

        def run_foreach_schema(block, sink):
            for s in schemas:
                r = run.try_block(block, {**dbv, **sc.ident_vars("schema", db, s)}, label=s)
                if r:
                    sink(r)

        # -- オブジェクト ------------------------------------------------------
        def add_obj(r: sc.Result):
            for row in r.rows:
                sch, typ, name, attrs, defi, cmt = (row + [None] * 6)[:6]
                objects.append([N(db), N(sch), N(typ), N(name), N(attrs), md5(N(defi)), md5(N(cmt))])
                inventory.append([N(db), N(sch), N(typ), N(name), N(attrs), N(defi), N(cmt)])

        run.set_var("SCHEMA_RE", args.schema_re or ".*")
        run.set_var("EXCLUDE_RE", args.exclude_re or "")
        helpers = {b.name: b for b in b_obj if b.opt("helper") == "yes"}
        for b in b_obj:
            if b.opt("helper") == "yes":
                continue
            if b.opt("is") == "yes":
                run_is(b, add_obj)
            elif b.opt("show") == "yes":
                r = run.try_block(b, dbv)
                if not r:
                    continue
                typ = b.opt("type", b.name.upper()).replace("_", " ")
                scol = b.opt("schema")
                cols = b.cols() or []
                for row in r.rows:
                    sch = sc.fmt(r.get(row, scol, "")) if scol else ""
                    if scol and not sc.match_schema(sch, args.schema_re, args.exclude_re):
                        continue
                    name = r.get(row, b.opt("key", "name"), "")
                    attrs = kv(r, row, cols)
                    defi = r.get(row, b.opt("def"), "") if b.opt("def") else ""
                    if b.opt("detail") == "streamlit":
                        defi = streamlit_definition(run, log, helpers, db, sch, sc.fmt(name))
                    cmt = r.get(row, b.opt("comment"), "") if b.opt("comment") else ""
                    add_obj(sc.Result([], [[sch, typ, name, attrs, defi, cmt]]))

        # -- DB属性・パラメータ -------------------------------------------------
        def add_db(r: sc.Result):
            for row in r.rows:
                dbrows.append([N(db)] + [N(c) for c in row[:3]])

        run.set_var("SCHEMA_RE", args.schema_re or ".*")
        run.set_var("EXCLUDE_RE", args.exclude_re or "")
        for b in b_db:
            if b.opt("foreach") == "schema":
                run_foreach_schema(b, add_db)
            else:
                r = run.try_block(b, dbv)
                if r:
                    add_db(r)

        # -- 行数・シーケンス ---------------------------------------------------
        if args.rowcount or args.exact or args.hash:
            tables = []

            def add_rc(r: sc.Result):
                for row in r.rows:
                    tables.append(row[:4])

            run_is(b_rc["rowcount"], add_rc)
            for sch, tbl, typ, cnt in tables:
                exact = ""
                fq = {"table": ".".join(sc.qident(x) for x in (db, sch, tbl))}
                if args.exact:
                    r = run.try_block(b_rc["exact_count"], fq, label=f"{sch}.{tbl}")
                    exact = r.rows[0][0] if r and r.rows else "ERROR"
                if args.rowcount or args.exact:
                    rowcounts.append([N(db), N(sch), N(tbl), N(typ), N(cnt), N(exact)])
                if args.hash:
                    r = run.try_block(b_rc["table_hash"], fq, label=f"{sch}.{tbl}")
                    hashes.append([N(db), N(sch), N(tbl), N(r.rows[0][0] if r and r.rows else "ERROR")])
            if args.rowcount or args.exact:
                run_is(b_rc["sequence"], lambda r: seqs.extend([[N(db)] + [N(c) for c in row[:4]] for row in r.rows]))

        # -- 権限 ---------------------------------------------------------------
        if args.privileges:
            def add_gr(r: sc.Result):
                for row in r.rows:
                    grants.append([N(db)] + [N(c) for c in row[:6]])
            run.set_var("SCHEMA_RE", args.schema_re or ".*")
            run.set_var("EXCLUDE_RE", args.exclude_re or "")
            for b in b_gr:
                if b.opt("is") == "yes":
                    run_is(b, add_gr)
                elif b.opt("foreach") == "schema":
                    run_foreach_schema(b, add_gr)
                else:
                    r = run.try_block(b, dbv)
                    if r:
                        add_gr(r)

    # -- アカウント -----------------------------------------------------------
    account = []
    if args.account:
        log.step("アカウント構成を取得中")
        norm.set_db(dbs[0]) if args.mask_db else None
        lists = {}
        for b in sc.parse_sql_file(os.path.join(SQL_DIR, "Tool_SF_struct_account.sql")):
            fe = b.opt("foreach")
            items = [None]
            if fe in ("role", "user"):
                if fe not in lists:
                    try:
                        lists[fe] = run.list_names("SHOW ROLES" if fe == "role" else "SHOW USERS")
                    except Exception as e:  # noqa
                        log.error(f"{fe} 一覧の取得に失敗: {e}")
                        lists[fe] = []
                items = lists[fe]
            for it in items:
                vars = sc.ident_vars(fe, it) if it is not None else {}
                r = run.try_block(b, vars, label=it or "")
                if not r:
                    continue
                cols = b.cols() or []
                key = b.opt("key", "name")
                for row in r.rows:
                    if not row_filter(b, r, row):
                        continue
                    name = it if key.startswith("@") else r.get(row, key, "")
                    account.append([b.opt("section", b.name.upper()), norm(name), norm(kv(r, row, cols))])

    # -- 書き出し -------------------------------------------------------------
    counts = {}
    for o in objects:
        k = (o[0], o[1], o[2])
        counts[k] = counts.get(k, 0) + 1
    written = {}
    written["objects_count.txt"] = sc.write_psv(os.path.join(out, "objects_count.txt"), [list(k) + [v] for k, v in counts.items()])
    written["objects_list.txt"] = sc.write_psv(os.path.join(out, "objects_list.txt"), objects)
    sc.write_csv(os.path.join(out, "objects_inventory.csv"),
                 ["db", "schema", "type", "name", "attrs", "definition", "comment"], inventory, bom=args.bom)
    written["db.txt"] = sc.write_psv(os.path.join(out, "db.txt"), dbrows)
    if args.rowcount or args.exact:
        written["rowcount.txt"] = sc.write_psv(os.path.join(out, "rowcount.txt"), rowcounts)
        written["sequence.txt"] = sc.write_psv(os.path.join(out, "sequence.txt"), seqs)
    if args.hash:
        written["hash.txt"] = sc.write_psv(os.path.join(out, "hash.txt"), hashes)
    if args.privileges:
        written["grants.txt"] = sc.write_psv(os.path.join(out, "grants.txt"), grants)
    if args.account:
        written["account.txt"] = sc.write_psv(os.path.join(out, "account.txt"), account)

    meta = [
        f"tool=Tool_SF_struct {sc.TOOL_VERSION}",
        f"started_at={started.isoformat(timespec='seconds')}",
        f"finished_at={_dt.datetime.now().astimezone().isoformat(timespec='seconds')}",
    ] + [f"{k.lower()}={sc.fmt(v)}" for k, v in ctx.items()] + [
        f"databases={','.join(dbs)}",
        f"schema_re={args.schema_re or '.*'}",
        f"exclude_re={args.exclude_re or ''}",
        f"options=rowcount:{args.rowcount} exact:{args.exact} hash:{args.hash} privileges:{args.privileges} "
        f"account:{args.account} per_schema:{args.per_schema} mask_db:{args.mask_db} normalize:{args.normalize or []}",
        f"statements={run.stmt_count}",
        f"errors={log.errors}",
        f"warnings={log.warnings}",
    ] + [f"rows.{k}={v}" for k, v in written.items()]
    sc.write_text(os.path.join(out, "meta.txt"), "\n".join(meta) + "\n")

    try:
        conn.close()
    except Exception:  # noqa
        pass
    summary = ", ".join(f"{k}={v}" for k, v in written.items())
    if log.errors:
        log.step(f"完了（一部取得失敗 {log.errors} 件。{log_path} を確認してください）: {summary}")
        log.close()
        return sc.EXIT_PARTIAL
    log.step(f"完了: {summary}")
    log.close()
    return sc.EXIT_OK


# ---------------------------------------------------------------------------
# compare
# ---------------------------------------------------------------------------
def read_lines(path):
    with open(path, encoding="utf-8") as f:
        return [ln.rstrip("\n") for ln in f if ln.strip()]


def compare_file(name, a_lines, b_lines, width):
    nkey, cols = FILES.get(name, (0, []))
    sa, sb = set(a_lines), set(b_lines)
    only_a = sorted(sa - sb)
    only_b = sorted(sb - sa)
    changed = []
    if nkey:
        def key(ln):
            return tuple(sc.psv_split(ln)[:nkey])
        ka, kb = {}, {}
        for ln in only_a:
            ka.setdefault(key(ln), []).append(ln)
        for ln in only_b:
            kb.setdefault(key(ln), []).append(ln)
        for k in sorted(set(ka) & set(kb)):
            if len(ka[k]) == 1 and len(kb[k]) == 1:
                la, lb = ka[k][0], kb[k][0]
                fa, fb = sc.psv_split(la), sc.psv_split(lb)
                diffs = []
                for i in range(nkey, max(len(fa), len(fb))):
                    va = fa[i] if i < len(fa) else ""
                    vb = fb[i] if i < len(fb) else ""
                    if va != vb:
                        cname = cols[i] if i < len(cols) else f"col{i + 1}"
                        diffs.append((cname, va, vb))
                changed.append((k, diffs))
                only_a.remove(la)
                only_b.remove(lb)
    out = []
    status = "一致" if not (only_a or only_b or changed) else "差分あり"
    out.append(f"== {name}  A:{len(a_lines)}行 / B:{len(b_lines)}行  → {status}")
    for k, diffs in changed:
        out.append(f"  ~ {'.'.join(k)}")
        for c, va, vb in diffs:
            out.append(f"      {c}: {short(va, width)}  →  {short(vb, width)}")
    for ln in only_a:
        out.append(f"  - (Aのみ) {short(ln, width * 2)}")
    for ln in only_b:
        out.append(f"  + (Bのみ) {short(ln, width * 2)}")
    return status != "一致", out, (len(only_a), len(only_b), len(changed))


def short(s, n):
    return s if len(s) <= n else s[: n - 3] + "..."


def compare(args) -> int:
    a, b = args.dir_a, args.dir_b
    for d in (a, b):
        if not os.path.isdir(d):
            raise sc.ToolError(f"ディレクトリがありません: {d}")
    fa = {f for f in os.listdir(a) if f not in NOT_COMPARED and f.endswith(".txt")}
    fb = {f for f in os.listdir(b) if f not in NOT_COMPARED and f.endswith(".txt")}
    lines = [f"構造チェック 比較レポート  ({_dt.datetime.now().astimezone().isoformat(timespec='seconds')})",
             f"  A: {os.path.abspath(a)}", f"  B: {os.path.abspath(b)}", ""]
    for d, label in ((a, "A"), (b, "B")):
        mp = os.path.join(d, "meta.txt")
        if os.path.exists(mp):
            meta = dict(ln.split("=", 1) for ln in read_lines(mp) if "=" in ln)
            lines.append(f"  {label}: {meta.get('started_at', '')}  account={meta.get('account_name', '')} "
                         f"db={meta.get('databases', '')}  errors={meta.get('errors', '?')}")
            if meta.get("errors", "0") != "0":
                lines.append(f"     ※ {label} は一部取得に失敗しています（snapshot.log を確認）")
    lines.append("")
    summary = []
    any_diff = False
    order = [f for f in FILES if f in fa | fb] + sorted((fa | fb) - set(FILES))
    for f in order:
        if f not in fa or f not in fb:
            any_diff = True
            lines.append(f"== {f}  → {'Aのみ' if f in fa else 'Bのみ'}に存在（取得オプションの違いを確認）")
            summary.append((f, "片方のみ", "", "", ""))
            continue
        diff, out, (na, nb, nc) = compare_file(f, read_lines(os.path.join(a, f)), read_lines(os.path.join(b, f)), args.width)
        any_diff |= diff
        lines += out
        summary.append((f, "差分あり" if diff else "一致", na, nb, nc))
    head = ["", "---- サマリ ----", f"{'ファイル':<20} {'結果':<8} {'Aのみ':>6} {'Bのみ':>6} {'変更':>6}"]
    for f, st, na, nb, nc in summary:
        head.append(f"{f:<22} {st:<8} {na!s:>6} {nb!s:>6} {nc!s:>6}")
    head.append(f"判定: {'差分あり' if any_diff else '差分なし'}")
    report = "\n".join(lines + head) + "\n"
    if args.output:
        sc.write_text(args.output, report)
        print(f"レポートを出力しました: {args.output}", file=sys.stderr)
    print(report if not args.output or args.print else "\n".join(head))
    return sc.EXIT_PARTIAL if any_diff else sc.EXIT_OK


# ---------------------------------------------------------------------------
def build_parser(cmd: str, prog: str | None = None):
    """cmd = snapshot / compare ごとの引数定義"""
    if cmd == "snapshot":
        s = argparse.ArgumentParser(prog=prog, description="Snowflake 構造チェック：スナップショット取得",
                                    formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
        sc.common_args(s)
        s.add_argument("-d", "--databases", default=os.environ.get("TARGET_DBS"),
                       help="対象DB（カンマ区切り）。省略時は共有・システムDB以外の全DB（環境変数 TARGET_DBS）")
        s.add_argument("-s", "--schema-re", default=os.environ.get("TARGET_SCHEMAS", ".*"),
                       help="対象スキーマの正規表現（完全一致・大文字小文字無視。既定 .*）")
        s.add_argument("-x", "--exclude-re", default=os.environ.get("EXCLUDE_SCHEMAS", ""),
                       help="除外スキーマの正規表現（例: 'WORK|TMP_.*'）")
        s.add_argument("-o", "--outdir", required=True, help="出力先ディレクトリ")
        s.add_argument("-r", "--rowcount", action="store_true", help="行数（メタデータ）とシーケンス値も取得")
        s.add_argument("--exact", action="store_true", help="COUNT(*) でも件数を取得（-r を含む）")
        s.add_argument("-H", "--hash", action="store_true", help="HASH_AGG(*) でテーブル内容の一致も確認（全件スキャン・課金注意）")
        s.add_argument("-p", "--privileges", action="store_true", help="DB内の権限・FUTURE GRANTS も比較")
        s.add_argument("-a", "--account", action="store_true", help="アカウント単位の構成（WH・ロール・ユーザー・パラメータ等）も取得")
        s.add_argument("--per-schema", action="store_true",
                       help="INFORMATION_SCHEMA をスキーマ単位で問い合わせる（オブジェクトが多く『too much data』エラーになる場合）")
        s.add_argument("--mask-db", action="store_true", help="出力中のDB名を <DB> に置き換える（クローン元・先の比較用）")
        s.add_argument("-N", "--normalize", action="append", metavar="旧=新", help="出力中の文字列を置換（例: -N DEV_=ENV_。複数可）")
        s.add_argument("--bom", action="store_true", default=os.environ.get("CSV_BOM", "").lower() == "yes",
                       help="objects_inventory.csv を BOM 付きで出力（Excel 向け。CSV_BOM=yes でも可）")
        return s
    c = argparse.ArgumentParser(prog=prog, description="Snowflake 構造チェック：2つのスナップショットを比較",
                                formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    c.add_argument("dir_a")
    c.add_argument("dir_b")
    c.add_argument("-o", "--output", help="レポートの出力先ファイル（省略時は標準出力）")
    c.add_argument("--print", action="store_true", help="-o 指定時も全文を標準出力に表示")
    c.add_argument("--width", type=int, default=80, help="差分表示の最大幅")
    return c


def run(cmd: str, argv=None, conn_factory=None, prog: str | None = None) -> int:
    """Tool_SF_struct_snapshot.py（cmd=snapshot）/ Tool_SF_struct_compare.py（cmd=compare）の本体"""
    p = build_parser(cmd, prog)
    try:
        args = p.parse_args(argv)
    except SystemExit as e:
        return sc.EXIT_ARG if e.code else sc.EXIT_OK
    args.cmd = cmd
    try:
        if cmd == "snapshot":
            if args.exact:
                args.rowcount = True
            return snapshot(args, conn_factory)
        return compare(args)
    except sc.ToolError as e:
        print(f"[ERROR] {e}", file=sys.stderr)
        return sc.EXIT_ARG
