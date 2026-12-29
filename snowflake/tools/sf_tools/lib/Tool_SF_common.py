"""
Tool_SF_common.py - Snowflake ツール（Tool_SF_struct_* / Tool_SF_getconfig / Tool_SF_def_audit）共通ライブラリ

  - SQL ファイルのブロック解析（-- @@ name key=value ...）
  - 文の分割・読み取り専用チェック（SHOW / SELECT / DESC / USE / SET / ALTER SESSION のみ許可）
  - プレースホルダ <% name %> の展開（Snowflake CLI の -D と同じ書式）
  - 接続（~/.snowflake/connections.toml / config.toml の接続名を利用）
  - 反復（スキーマ・ロール・ユーザー・ウェアハウス・DBロール）
  - 出力（| 区切り / CSV / Markdown）
"""
from __future__ import annotations

import csv
import datetime as _dt
import decimal
import os
import re
import sys
import time

TOOL_VERSION = "1.2.0"

EXIT_OK = 0
EXIT_PARTIAL = 1
EXIT_ARG = 2

SYSTEM_DBS = {"SNOWFLAKE", "SNOWFLAKE_SAMPLE_DATA"}


class ToolError(Exception):
    """設定・接続・引数エラー（終了コード 2）"""


# ---------------------------------------------------------------------------
# SQL ブロック解析
# ---------------------------------------------------------------------------
class Block:
    def __init__(self, name: str, opts: dict, sql: str, src: str):
        self.name = name
        self.opts = opts
        self.sql = sql
        self.src = src

    def opt(self, key, default=None):
        return self.opts.get(key, default)

    def cols(self, key="cols"):
        v = self.opts.get(key)
        return [c.strip() for c in v.split(",") if c.strip()] if v else None

    def __repr__(self):
        return f"Block({self.src}:{self.name} {self.opts})"


_BLOCK_RE = re.compile(r"^--\s*@@\s+(\S+)(.*)$")


def parse_sql_file(path: str) -> list[Block]:
    """`-- @@ name key=value ...` を区切りとして SQL ファイルをブロックに分割する。
    最初のマーカーより前（ヘッダーコメント）は無視する。"""
    blocks: list[Block] = []
    cur = None
    buf: list[str] = []
    src = os.path.basename(path)
    with open(path, encoding="utf-8") as f:
        for line in f:
            m = _BLOCK_RE.match(line.rstrip("\n"))
            if m:
                if cur:
                    blocks.append(Block(cur[0], cur[1], "".join(buf).strip(), src))
                opts = {}
                for tok in m.group(2).split():
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        opts[k.strip()] = v.strip()
                    else:
                        opts[tok.strip()] = "yes"
                cur = (m.group(1), opts)
                buf = []
            elif cur:
                buf.append(line)
    if cur:
        blocks.append(Block(cur[0], cur[1], "".join(buf).strip(), src))
    return blocks


def split_statements(sql: str) -> list[str]:
    """セミコロンで文を分割する（文字列・識別子・コメント・$$ブロック内は無視）。
    コメントのみの文は除外する。"""
    out, cur = [], []
    i, n = 0, len(sql)
    state = None  # None / "'" / '"' / '--' / '/*' / '$$'
    while i < n:
        ch = sql[i]
        nxt = sql[i + 1] if i + 1 < n else ""
        if state is None:
            if ch == "'":
                state = "'"
            elif ch == '"':
                state = '"'
            elif ch == "-" and nxt == "-":
                state = "--"
            elif ch == "/" and nxt == "*":
                state = "/*"
            elif ch == "$" and nxt == "$":
                state = "$$"
                cur.append("$$")
                i += 2
                continue
            elif ch == ";":
                out.append("".join(cur))
                cur = []
                i += 1
                continue
            cur.append(ch)
        elif state == "'":
            cur.append(ch)
            if ch == "\\" and nxt:
                cur.append(nxt)
                i += 2
                continue
            if ch == "'":
                if nxt == "'":
                    cur.append(nxt)
                    i += 2
                    continue
                state = None
        elif state == '"':
            cur.append(ch)
            if ch == '"':
                if nxt == '"':
                    cur.append(nxt)
                    i += 2
                    continue
                state = None
        elif state == "--":
            cur.append(ch)
            if ch == "\n":
                state = None
        elif state == "/*":
            cur.append(ch)
            if ch == "*" and nxt == "/":
                cur.append(nxt)
                i += 2
                state = None
                continue
        elif state == "$$":
            if ch == "$" and nxt == "$":
                cur.append("$$")
                i += 2
                state = None
                continue
            cur.append(ch)
        i += 1
    out.append("".join(cur))
    return [s.strip() for s in out if strip_comments(s).strip()]


def strip_comments(stmt: str) -> str:
    """-- と /* */ のコメントを除去する（文字列・引用符付き識別子・$$ 内は保持）"""
    out = []
    i, n = 0, len(stmt)
    state = None
    while i < n:
        ch = stmt[i]
        nxt = stmt[i + 1] if i + 1 < n else ""
        if state is None:
            if ch == "-" and nxt == "-":
                j = stmt.find("\n", i)
                i = n if j < 0 else j
                continue
            if ch == "/" and nxt == "*":
                j = stmt.find("*/", i + 2)
                out.append(" ")
                i = n if j < 0 else j + 2
                continue
            if ch in ("'", '"'):
                state = ch
            elif ch == "$" and nxt == "$":
                state = "$$"
                out.append("$$")
                i += 2
                continue
            out.append(ch)
        elif state in ("'", '"'):
            out.append(ch)
            if state == "'" and ch == "\\" and nxt:
                out.append(nxt)
                i += 2
                continue
            if ch == state:
                if nxt == state:
                    out.append(nxt)
                    i += 2
                    continue
                state = None
        else:  # $$
            if ch == "$" and nxt == "$":
                out.append("$$")
                i += 2
                state = None
                continue
            out.append(ch)
        i += 1
    return "".join(out)


_ALLOWED = ("SELECT", "WITH", "SHOW", "DESC", "DESCRIBE", "USE", "SET", "UNSET", "LIST", "LS")


def assert_readonly(stmt: str):
    """参照系以外の文を拒否する（誤って更新系の SQL を流さないための安全装置）"""
    head = strip_comments(stmt).strip().upper()
    if not head:
        return
    first = re.split(r"\s+", head, maxsplit=2)
    if first[0] in _ALLOWED:
        return
    if first[0] == "ALTER" and len(first) > 1 and first[1] == "SESSION":
        return
    raise ToolError(f"参照系以外の SQL は実行できません: {head[:80]}")


_PH_RE = re.compile(r"<%\s*([A-Za-z_][A-Za-z0-9_]*)\s*%>")


def render(sql: str, vars: dict) -> str:
    def rep(m):
        k = m.group(1)
        if k not in vars:
            raise ToolError(f"プレースホルダ <% {k} %> の値がありません")
        return vars[k]
    return _PH_RE.sub(rep, sql)


def placeholders(sql: str) -> set:
    return set(_PH_RE.findall(sql))


# ---------------------------------------------------------------------------
# 識別子・リテラル
# ---------------------------------------------------------------------------
def qident(name: str) -> str:
    return '"' + str(name).replace('"', '""') + '"'


def qlit(s: str) -> str:
    return "'" + str(s).replace("\\", "\\\\").replace("'", "''") + "'"


def re_escape_posix(s: str) -> str:
    """Snowflake（POSIX ERE）向けに正規表現の特殊文字をエスケープ"""
    return re.sub(r"([.^$*+?()\[\]{}|\\])", r"\\\1", s)


def ident_vars(prefix: str, *parts) -> dict:
    """<% x %>(引用符付き識別子) / <% x_lit %>(文字列リテラル) / <% x_name %>(生の名前) を作る"""
    fqn = ".".join(qident(p) for p in parts)
    return {prefix: fqn, prefix + "_lit": qlit(parts[-1]), prefix + "_name": parts[-1],
            prefix + "_fqn": fqn, prefix + "_fqn_lit": qlit(fqn)}


# ---------------------------------------------------------------------------
# 値の整形・出力
# ---------------------------------------------------------------------------
def fmt(v) -> str:
    if v is None:
        return ""
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (_dt.datetime, _dt.date, _dt.time)):
        return v.isoformat()
    if isinstance(v, decimal.Decimal):
        return format(v, "f") if v == v.to_integral_value() else str(v)
    if isinstance(v, (bytes, bytearray)):
        return v.hex()
    return str(v)


def psv_escape(s: str) -> str:
    return s.replace("\\", "\\\\").replace("|", "\\|").replace("\r", "\\r").replace("\n", "\\n")


def psv_split(line: str) -> list[str]:
    parts = re.split(r"(?<!\\)\|", line)
    return parts


def write_psv(path: str, rows: list[list]):
    lines = sorted(set("|".join(psv_escape(fmt(c)) for c in r) for r in rows))
    ensure_dir(os.path.dirname(path))
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        for ln in lines:
            f.write(ln + "\n")
    return len(lines)


def write_csv(path: str, header: list[str], rows: list[list], bom: bool = False, sort: bool = True):
    ensure_dir(os.path.dirname(path))
    data = [[fmt(c) for c in r] for r in rows]
    if sort:
        data.sort()
    with open(path, "w", encoding="utf-8-sig" if bom else "utf-8", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(header)
        w.writerows(data)
    return len(data)


def write_text(path: str, text: str):
    ensure_dir(os.path.dirname(path))
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


def ensure_dir(d: str):
    if d:
        os.makedirs(d, mode=0o700, exist_ok=True)


def md_cell(s) -> str:
    return fmt(s).replace("|", "\\|").replace("\r", "").replace("\n", "<br>")


def safe_filename(s: str) -> str:
    return re.sub(r"[^\w.\-$]", "_", s)


# ---------------------------------------------------------------------------
# ログ
# ---------------------------------------------------------------------------
class Log:
    def __init__(self, path: str | None = None, verbose: bool = False):
        self.path = path
        self.verbose = verbose
        self.errors = 0
        self.warnings = 0
        self._fh = None
        if path:
            ensure_dir(os.path.dirname(path))
            self._fh = open(path, "a", encoding="utf-8")

    def _w(self, level, msg, console):
        ts = _dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        line = f"{ts} [{level}] {msg}"
        if self._fh:
            self._fh.write(line + "\n")
            self._fh.flush()
        if console:
            print(line, file=sys.stderr)

    def info(self, msg):
        self._w("INFO", msg, self.verbose)

    def step(self, msg):
        self._w("INFO", msg, True)

    def warn(self, msg):
        self.warnings += 1
        self._w("WARN", msg, True)

    def error(self, msg):
        self.errors += 1
        self._w("ERROR", msg, True)

    def close(self):
        if self._fh:
            self._fh.close()


# ---------------------------------------------------------------------------
# 接続
# ---------------------------------------------------------------------------
def connect(args, query_tag: str):
    """connections.toml / config.toml の接続定義で接続する。パスワードは引数・ファイルに書かない。"""
    try:
        import snowflake.connector  # noqa
    except ImportError:
        raise ToolError("snowflake-connector-python がありません: pip install -r requirements.txt")
    import snowflake.connector
    kw = {}
    conn_name = args.connection or os.environ.get("SF_CONNECTION")
    if conn_name:
        kw["connection_name"] = conn_name
    role = args.role or os.environ.get("SF_ROLE")
    wh = args.warehouse or os.environ.get("SF_WAREHOUSE")
    if role:
        kw["role"] = role
    if wh:
        kw["warehouse"] = wh
    kw["session_parameters"] = {
        "QUERY_TAG": query_tag,
        "STATEMENT_TIMEOUT_IN_SECONDS": int(args.timeout),
    }
    kw["client_session_keep_alive"] = False
    try:
        return snowflake.connector.connect(**kw)
    except Exception as e:  # noqa
        raise ToolError(f"接続に失敗しました（接続名: {conn_name or '既定'}）: {e}")


# ---------------------------------------------------------------------------
# 実行
# ---------------------------------------------------------------------------
class Result:
    def __init__(self, columns, rows):
        self.columns = list(columns or [])
        self.rows = [list(r) for r in (rows or [])]

    def idx(self, name):
        u = name.upper()
        for i, c in enumerate(self.columns):
            if c.upper() == u:
                return i
        return None

    def get(self, row, name, default=None):
        i = self.idx(name)
        return row[i] if i is not None else default

    def dicts(self):
        return [{c: r[i] for i, c in enumerate(self.columns)} for r in self.rows]

    def project(self, cols, log=None, where=""):
        """指定列だけ取り出す（存在しない列は空欄。Snowflake のバージョン差を吸収）"""
        idxs = []
        missing = []
        for c in cols:
            i = self.idx(c)
            if i is None:
                missing.append(c)
            idxs.append(i)
        if missing and log:
            log.info(f"{where}: 列が見つからないため空欄にします: {', '.join(missing)}")
        rows = [[(r[i] if i is not None else None) for i in idxs] for r in self.rows]
        return Result(cols, rows)


class Runner:
    def __init__(self, conn, log: Log):
        self.conn = conn
        self.log = log
        self.cur = conn.cursor()
        self.stmt_count = 0

    def execute(self, sql: str) -> Result:
        """複数文を順に実行し、最後に結果セットを返した文の結果を返す"""
        last = Result([], [])
        for stmt in split_statements(sql):
            assert_readonly(stmt)
            t0 = time.time()
            self.cur.execute(stmt)
            self.stmt_count += 1
            if self.cur.description is not None:
                cols = [d[0] for d in self.cur.description]
                rows = self.cur.fetchall()
                last = Result(cols, rows)
            self.log.info(f"  ({time.time() - t0:.2f}s) {strip_comments(stmt).strip()[:120]!r}")
        return last

    def run_block(self, block: Block, vars: dict | None = None) -> Result:
        return self.execute(render(block.sql, vars or {}))

    def try_block(self, block: Block, vars: dict | None = None, label: str = "") -> Result | None:
        """失敗時はログに記録して None を返す（optional=yes なら警告扱い）"""
        try:
            return self.run_block(block, vars)
        except ToolError:
            raise
        except Exception as e:  # noqa
            msg = f"{block.src}:{block.name}{(' [' + label + ']') if label else ''}: {str(e).strip().splitlines()[0] if str(e).strip() else e!r}"
            if block.opt("optional") == "yes":
                self.log.warn(msg + "（任意項目のためスキップ）")
            else:
                self.log.error(msg)
            return None

    def set_var(self, name: str, value: str):
        self.execute(f"SET {name} = {qlit(value)}")

    def use_database(self, db: str):
        self.execute(f"USE DATABASE {qident(db)}")

    # -- 反復用の一覧 --------------------------------------------------------
    def list_databases(self) -> list[dict]:
        r = self.execute("SHOW DATABASES")
        return r.dicts()

    def list_schemas(self, db: str, schema_re: str, exclude_re: str) -> list[str]:
        r = self.execute(
            f"SELECT SCHEMA_NAME FROM {qident(db)}.INFORMATION_SCHEMA.SCHEMATA "
            f"WHERE SCHEMA_NAME <> 'INFORMATION_SCHEMA' ORDER BY SCHEMA_NAME")
        return [s for s in (row[0] for row in r.rows) if match_schema(s, schema_re, exclude_re)]

    def list_names(self, show_sql: str) -> list[str]:
        r = self.execute(show_sql)
        i = r.idx("name")
        return sorted(row[i] for row in r.rows) if i is not None else []

    def context(self) -> dict:
        r = self.execute(
            "SELECT CURRENT_ORGANIZATION_NAME() AS ORGANIZATION, CURRENT_ACCOUNT_NAME() AS ACCOUNT_NAME, "
            "CURRENT_ACCOUNT() AS ACCOUNT_LOCATOR, CURRENT_REGION() AS REGION, CURRENT_VERSION() AS VERSION, "
            "CURRENT_USER() AS USER_NAME, CURRENT_ROLE() AS ROLE_NAME, CURRENT_WAREHOUSE() AS WAREHOUSE_NAME")
        return r.dicts()[0] if r.rows else {}


def match_schema(name: str, schema_re: str, exclude_re: str) -> bool:
    if name is None:
        return True
    if name.upper() == "INFORMATION_SCHEMA":
        return False
    if schema_re and not re.fullmatch(schema_re, name, flags=re.I):
        return False
    if exclude_re and re.fullmatch(exclude_re, name, flags=re.I):
        return False
    return True


def resolve_databases(runner: Runner, spec: str | None, log: Log) -> list[str]:
    """対象 DB を決定する。未指定なら共有DB（インポート）・システムDB以外の全DB。"""
    dbs = runner.list_databases()
    names = {d.get("name"): d for d in dbs}
    if spec:
        out = []
        for item in [s.strip() for s in spec.split(",") if s.strip()]:
            hit = [n for n in names if n == item] or [n for n in names if n.upper() == item.upper()]
            if not hit:
                raise ToolError(f"データベースが見つからないか参照権限がありません: {item}")
            out.append(hit[0])
        return out
    out = []
    for n, d in names.items():
        kind = (d.get("kind") or "STANDARD").upper()
        origin = d.get("origin") or ""
        if (n in SYSTEM_DBS or n.upper().startswith("USER$") or origin
                or kind in ("IMPORTED DATABASE", "APPLICATION", "APPLICATION PACKAGE", "PERSONAL DATABASE")):
            log.info(f"対象外: {n} (kind={kind}, origin={origin})")
            continue
        out.append(n)
    return sorted(out)


def validate_regex(r: str, label: str):
    if r is None:
        return
    try:
        re.compile(r)
    except re.error as e:
        raise ToolError(f"{label} の正規表現が不正です: {r} ({e})")


def common_args(p):
    p.add_argument("-c", "--connection", help="接続名（~/.snowflake/connections.toml）。省略時は SF_CONNECTION か既定接続")
    p.add_argument("--role", help="使用ロール（省略時は接続定義の既定。環境変数 SF_ROLE）")
    p.add_argument("--warehouse", help="使用ウェアハウス（INFORMATION_SCHEMA 参照に必要。環境変数 SF_WAREHOUSE）")
    p.add_argument("--timeout", type=int, default=int(os.environ.get("SF_STATEMENT_TIMEOUT", "300")),
                   help="1文あたりのタイムアウト秒（既定 300）")
    p.add_argument("-v", "--verbose", action="store_true", help="実行した SQL をすべて表示")
