#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Tool_SF_def_audit.py - Snowflake 定義監査スクリプト

全データベースの PROCEDURE / FUNCTION(UDF) / TASK / STREAMLIT の定義を
1定義 = 1ファイルで日次取得し、前回スナップショットと比較して
未承認の変更（追加・変更・削除）を検知する。

対応環境 : Python 3.9 以上（RHEL 9 / Windows Server 2025）
依存     : snowflake-connector-python, cryptography, tzdata(Windows)

ファイル名は命名規約（README「4-4. 定義ファイルの命名規約」）に従い、OS・取得順に関係なく一意・不変になります。
  <DB>/<SCHEMA>/<PROCEDURE|FUNCTION|TASK|STREAMLIT>/<名前>[-<引数型>...][~<HASH>].sql|.txt

使い方:
    python Tool_SF_def_audit.py -c Tool_SF_def_audit.ini                 # 取得 + 比較（日次運用）
    python Tool_SF_def_audit.py -c Tool_SF_def_audit.ini --mode snapshot # 取得のみ
    python Tool_SF_def_audit.py -c Tool_SF_def_audit.ini --mode compare --date 20261218 --base-date 20261210
    python Tool_SF_def_audit.py -c Tool_SF_def_audit.ini --mode verify   # 保存済みスナップショットの改ざん検証

終了コード:
    0 : 正常（差分なし、または全差分が承認済み）
    1 : 要対応（未承認の変更あり / 保存スナップショットの改ざん検知）
    2 : 異常終了（接続失敗・設定不備など）
    3 : 要確認（未承認変更はないが、取得できなかった定義・権限不足で見えない疑いの定義がある）
"""
from __future__ import annotations

import argparse
import configparser
import csv
import datetime as dt
import difflib
import fnmatch
import hashlib
import json
import logging
import os
import re
import shutil
import sys
import tempfile
import time
import unicodedata
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

try:
    from zoneinfo import ZoneInfo
except ImportError:  # pragma: no cover
    ZoneInfo = None  # type: ignore

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "lib"))
import Tool_SF_common as sc  # noqa: E402  参照系 SQL のみ許可する安全装置を共用

TOOL_NAME = "SF_DEF_AUDIT"
TOOL_VERSION = "1.2.0"
QUERY_TAG = "Tool_SF_def_audit"
NAMING_RULE = "2"   # README「4-4. 定義ファイルの命名規約」

SUPPORTED_TYPES = ("PROCEDURE", "FUNCTION", "TASK", "STREAMLIT")
TYPE_DIR = {t: t for t in SUPPORTED_TYPES}   # 種別ディレクトリ = GET_DDL の第1引数と同じ大文字キーワード
SHOW_SQL = {
    "PROCEDURE": "SHOW PROCEDURES IN {scope}",
    "FUNCTION": "SHOW USER FUNCTIONS IN {scope}",
    "TASK": "SHOW TASKS IN {scope}",
    "STREAMLIT": "SHOW STREAMLITS IN {scope}",
}
SHOW_ROW_LIMIT = 10000  # SHOW コマンドの最大返却行数

EXIT_OK = 0
EXIT_ALERT = 1
EXIT_ERROR = 2
EXIT_PARTIAL = 3

SNAP_DIR_RE = re.compile(r"^\d{8}$")
MANIFEST = "_manifest.json"
MANIFEST_HASH = "_manifest.sha256"

APPROVABLE = ("ADDED", "MODIFIED", "DELETED")
NEEDS_CHECK = ("FETCH_ERROR", "UNVERIFIED", "NO_BASELINE", "INVISIBLE")

STATUS_JA = {
    "ADDED": "追加",
    "MODIFIED": "変更",
    "DELETED": "削除",
    "FETCH_ERROR": "取得失敗",
    "UNVERIFIED": "未確認(一覧取得失敗)",
    "NO_BASELINE": "比較元なし",
    "INVISIBLE": "取得漏れの疑い(権限不足)",
}

DEFAULTS: Dict[str, Dict[str, str]] = {
    "snowflake": {
        "connection_name": "",
        "account": "",
        "user": "",
        "role": "",
        "warehouse": "",
        "authenticator": "SNOWFLAKE_JWT",
        "private_key_file": "",
        "private_key_passphrase_env": "SF_AUDIT_PK_PASSPHRASE",
        "password_env": "SF_AUDIT_PASSWORD",
        "login_timeout": "60",
        "network_timeout": "300",
    },
    "target": {
        "include_databases": "",
        "exclude_databases": "SNOWFLAKE,SNOWFLAKE_SAMPLE_DATA",
        "include_kinds": "STANDARD",
        "object_types": "PROCEDURE,FUNCTION,TASK,STREAMLIT",
        "exclude_schemas": "INFORMATION_SCHEMA",
    },
    "streamlit": {
        "list_source_files": "true",
        "embed_source": "false",
        "embed_max_bytes": "1048576",
        "volatile_describe_keys": "last_version_details",
    },
    "output": {
        "base_dir": "./Tool_SF_def_audit_data",
        "retention_days": "0",
        "max_workers": "4",
        "timezone": "Asia/Tokyo",
    },
    "approval": {
        "approved_changes_file": "",
    },
    "completeness": {
        "enabled": "true",
        "warehouse": "",
    },
    "logging": {
        "log_dir": "./logs",
        "level": "INFO",
    },
}


# ---------------------------------------------------------------------------
# 共通ユーティリティ
# ---------------------------------------------------------------------------
def clist(value: str) -> List[str]:
    return [v.strip() for v in (value or "").split(",") if v.strip()]


def qi(ident: str) -> str:
    """識別子を二重引用符で囲む（大文字小文字・特殊文字をそのまま扱う）"""
    return '"' + str(ident).replace('"', '""') + '"'


def sql_str(value: str) -> str:
    """SQL 文字列リテラル用にシングルクォートをエスケープ"""
    return str(value).replace("\\", "\\\\").replace("'", "\\'")


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def normalize_text(text: str) -> str:
    """改行コードを LF に統一し、末尾改行を1つにする（OS 間で比較結果を揃える）"""
    t = str(text).replace("\r\n", "\n").replace("\r", "\n")
    return t.rstrip("\n") + "\n"


# ---------------------------------------------------------------------------
# ファイル命名規約（NAMING_RULE=2）
#   <DB>/<SCHEMA>/<種別>/<名前>[-<引数型1>-<引数型2>...][~<HASH>].<sql|txt>
#   - 標準識別子（^[A-Z_][A-Z0-9_]*$ かつ Windows 予約名でない）はそのまま
#   - それ以外は NFC 正規化 → 英数字・_・ASCII 以外の文字以外を _ に置換 → ~HASH8 を付ける
#   - 引数型に単純な型（VARCHAR / VECTOR(FLOAT, 256) など）以外があれば ~HASH8 を付ける
#   - 上限（ディレクトリ 100 / ファイル名 120 バイト）超過は切り詰めて ~HASH8
#   - HASH = 変換前の正確な文字列の SHA-256 先頭8桁。同じディレクトリで衝突したら、衝突した全員を16桁にする
#   - '-' '~' '.' は区切り専用（名前・引数型の中には出現しない）
# ---------------------------------------------------------------------------
_RESERVED = {"CON", "PRN", "AUX", "NUL"} | {f"COM{i}" for i in range(1, 10)} | {
    f"LPT{i}" for i in range(1, 10)
}
STD_IDENT = re.compile(r"^[A-Z_][A-Z0-9_]*$")
SIMPLE_TYPE = re.compile(r"^[A-Z][A-Z0-9_]*(\([A-Z0-9_ ,]*\))?$")
DIR_MAX_BYTES = 100
FILE_MAX_BYTES = 120  # 拡張子を除く


def is_standard_ident(name: str) -> bool:
    return bool(STD_IDENT.match(name)) and name not in _RESERVED


def sanitize_ident(name: str) -> str:
    t = unicodedata.normalize("NFC", str(name))
    out = []
    for c in t:
        if c.isascii():
            out.append(c if (c.isalnum() or c == "_") else "_")
        else:
            out.append(c if c.isprintable() else "_")
    return "".join(out) or "_"


def name_hash(text: str, length: int = 8) -> str:
    return hashlib.sha256(str(text).encode("utf-8")).hexdigest()[:length]


def type_token(t: str) -> Tuple[str, bool]:
    """引数型 → ファイル名用トークン。戻り値の2つ目は「変換で情報が欠けるか（ハッシュが必要か）」"""
    raw = re.sub(r"\s+", " ", str(t).strip())
    tok = re.sub(r"\s+", "", raw.upper()).replace("(", "_").replace(",", "_").replace(")", "")
    tok = re.sub(r"[^A-Z0-9_]", "_", tok)
    return tok, not SIMPLE_TYPE.match(raw)


def _fit(base: str, max_bytes: int, hash_input: str, need_hash: bool, hlen: int) -> str:
    if not need_hash and len(base.encode("utf-8")) <= max_bytes:
        return base
    suffix = "~" + name_hash(hash_input, hlen)
    b = base
    while b and len((b + suffix).encode("utf-8")) > max_bytes:
        b = b[:-1]
    return b + suffix


def dir_component(ident: str, hlen: int = 8) -> str:
    std = is_standard_ident(ident)
    base = ident if std else sanitize_ident(ident)
    return _fit(base, DIR_MAX_BYTES, ident, not std, hlen)


def file_base(ref: "ObjRef", hlen: int = 8) -> str:
    std = is_standard_ident(ref.name)
    base = ref.name if std else sanitize_ident(ref.name)
    lossy = False
    if ref.arg_types:
        toks = []
        for t in ref.arg_types:
            tok, l = type_token(t)
            toks.append(tok)
            lossy = lossy or l
        base += "-" + "-".join(toks)
    return _fit(base, FILE_MAX_BYTES, ref.display_name, (not std) or lossy, hlen)


def unique_names(items: Dict[str, Any], fn) -> Dict[str, str]:
    """items（キー → 名前の元）に fn を適用し、大文字小文字を区別せず一意な名前を返す。
    衝突した場合は衝突した全員のハッシュを16桁にする（取得順に左右されない）"""
    names = {k: fn(v, 8) for k, v in items.items()}
    groups: Dict[str, List[str]] = {}
    for k, n in names.items():
        groups.setdefault(n.lower(), []).append(k)
    for ks in groups.values():
        if len(ks) > 1:
            for k in ks:
                names[k] = fn(items[k], 16)
    seen: Dict[str, str] = {}
    for k, n in names.items():
        if n.lower() in seen:
            raise RuntimeError(f"ファイル名が一意になりません: {seen[n.lower()]} / {k} → {n}")
        seen[n.lower()] = k
    return names


def split_top_level(s: str, sep: str = ",") -> List[str]:
    """括弧・二重引用符の内側を無視して区切る"""
    parts, depth, buf, quoted = [], 0, [], False
    for ch in s:
        if ch == '"':
            quoted = not quoted
        elif not quoted and ch == "(":
            depth += 1
        elif not quoted and ch == ")":
            depth -= 1
        if ch == sep and depth == 0 and not quoted:
            parts.append("".join(buf))
            buf = []
        else:
            buf.append(ch)
    parts.append("".join(buf))
    return parts


def parse_arg_list(name: str, arguments: str) -> List[str]:
    """
    SHOW PROCEDURES / FUNCTIONS の arguments 列から引数型の一覧を作る（省略可能引数の [ ] は外す）
    例) 'SP_X(VARCHAR, [NUMBER]) RETURN VARCHAR' -> ['VARCHAR', 'NUMBER']
    """
    if not arguments:
        return []
    offset = len(name) if arguments.startswith(name) else 0
    start = arguments.find("(", offset)
    if start < 0:
        return []
    depth, end, quoted = 0, -1, False
    for i in range(start, len(arguments)):
        c = arguments[i]
        if c == '"':
            quoted = not quoted
        elif quoted:
            continue
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                end = i
                break
    if end < 0:
        raise ValueError(f"引数リストを解析できません: {arguments}")
    inner = arguments[start + 1:end]
    if not inner.strip():
        return []
    types = []
    for t in split_top_level(inner):
        t = t.strip()
        if t.startswith("[") and t.endswith("]"):
            t = t[1:-1].strip()
        types.append(re.sub(r"\s+", " ", t))
    return types


def parse_arg_types(name: str, arguments: str) -> str:
    """GET_DDL 用の引数型リスト文字列 例) '(VARCHAR, NUMBER)'"""
    return "(" + ", ".join(parse_arg_list(name, arguments)) + ")"


def is_transient(exc: BaseException) -> bool:
    """リトライ対象（通信系）のエラーか"""
    try:
        from snowflake.connector.errors import InterfaceError, OperationalError
        return isinstance(exc, (OperationalError, InterfaceError))
    except ImportError:  # pragma: no cover
        return False


def with_retry(fn, *args, retries: int = 3, **kwargs):
    for attempt in range(1, retries + 1):
        try:
            return fn(*args, **kwargs)
        except Exception as e:  # noqa: BLE001
            if not is_transient(e) or attempt == retries:
                raise
            time.sleep(2 ** attempt)
    return None  # pragma: no cover


def now_iso(tz) -> str:
    return dt.datetime.now(tz).isoformat(timespec="seconds")


# ---------------------------------------------------------------------------
# 設定・ログ・排他
# ---------------------------------------------------------------------------
def load_config(path: Path) -> configparser.ConfigParser:
    cp = configparser.ConfigParser(interpolation=None, inline_comment_prefixes=(";", "#"))
    cp.read_dict(DEFAULTS)
    with open(path, encoding="utf-8-sig") as f:  # メモ帳保存の BOM 付きにも対応
        cp.read_file(f)
    return cp


def resolve_path(base: Path, value: str) -> Path:
    p = Path(os.path.expandvars(os.path.expanduser(value)))
    return p if p.is_absolute() else (base / p).resolve()


def setup_logging(log_dir: Path, run_date: str, level: str) -> logging.Logger:
    log_dir.mkdir(parents=True, exist_ok=True)
    logger = logging.getLogger(TOOL_NAME)
    logger.setLevel(getattr(logging, level.upper(), logging.INFO))
    logger.handlers.clear()
    fmt = logging.Formatter("%(asctime)s [%(levelname)s] %(message)s")
    fh = logging.FileHandler(log_dir / f"Tool_SF_def_audit_{run_date}.log", encoding="utf-8")
    fh.setFormatter(fmt)
    sh = logging.StreamHandler(sys.stdout)
    sh.setFormatter(fmt)
    logger.addHandler(fh)
    logger.addHandler(sh)
    # コネクタのデバッグログは抑止（認証情報の混入防止）
    logging.getLogger("snowflake.connector").setLevel(logging.WARNING)
    return logger


class RunLock:
    """多重起動防止（stale_hours を超えた古いロックは破棄）"""

    def __init__(self, path: Path, stale_hours: int = 12):
        self.path = path
        self.stale = stale_hours * 3600

    def __enter__(self):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        for _ in range(2):
            try:
                fd = os.open(str(self.path), os.O_CREAT | os.O_EXCL | os.O_WRONLY)
                with os.fdopen(fd, "w") as f:
                    f.write(str(os.getpid()))
                return self
            except FileExistsError:
                if time.time() - self.path.stat().st_mtime > self.stale:
                    self.path.unlink()
                    continue
                raise RuntimeError(f"他のプロセスが実行中です（ロック: {self.path}）")
        raise RuntimeError("ロックを取得できません")

    def __exit__(self, *exc):
        try:
            self.path.unlink()
        except FileNotFoundError:
            pass


@dataclass
class Paths:
    base: Path

    @property
    def snapshots(self) -> Path:
        return self.base / "snapshots"

    @property
    def reports(self) -> Path:
        return self.base / "reports"


# ---------------------------------------------------------------------------
# Snowflake 接続
# ---------------------------------------------------------------------------
class SnowflakeClient:
    """参照系 SQL（SHOW / SELECT / DESCRIBE / LIST）だけを実行する接続。
    更新系の文は Tool_SF_common.assert_readonly で実行前に拒否する（GET はソース取得用に個別に許可）"""

    def __init__(self, cfg: configparser.ConfigParser, cfg_dir: Path, logger: logging.Logger):
        import snowflake.connector
        from snowflake.connector import DictCursor

        self._dict_cursor = DictCursor
        scfg = cfg["snowflake"]
        params: Dict[str, Any] = {
            "login_timeout": scfg.getint("login_timeout"),
            "network_timeout": scfg.getint("network_timeout"),
            "session_parameters": {"QUERY_TAG": QUERY_TAG},
            "client_session_keep_alive": False,
        }
        if scfg.get("role"):
            params["role"] = scfg["role"]
        if scfg.get("warehouse"):
            params["warehouse"] = scfg["warehouse"]

        if scfg.get("connection_name"):
            # Tool_SF_struct_* / Tool_SF_getconfig と同じ ~/.snowflake/connections.toml の接続名を使う
            params["connection_name"] = scfg["connection_name"]
            logger.info("Snowflake へ接続します (connection=%s, role=%s)",
                        scfg["connection_name"], scfg.get("role") or "(接続定義の既定)")
            self.conn = snowflake.connector.connect(**params)
            return

        if not scfg.get("account") or not scfg.get("user"):
            raise ValueError("config の [snowflake] connection_name、または account / user を指定してください")
        params["account"] = scfg["account"]
        params["user"] = scfg["user"]
        auth = scfg.get("authenticator", "SNOWFLAKE_JWT").upper()
        if auth == "SNOWFLAKE_JWT":
            from cryptography.hazmat.primitives import serialization

            key_path = resolve_path(cfg_dir, scfg["private_key_file"])
            passphrase = os.environ.get(scfg["private_key_passphrase_env"])
            with open(key_path, "rb") as f:
                pkey = serialization.load_pem_private_key(
                    f.read(), password=passphrase.encode() if passphrase else None
                )
            params["authenticator"] = "SNOWFLAKE_JWT"
            params["private_key"] = pkey.private_bytes(
                encoding=serialization.Encoding.DER,
                format=serialization.PrivateFormat.PKCS8,
                encryption_algorithm=serialization.NoEncryption(),
            )
        elif auth == "SNOWFLAKE":
            # 検証用。TYPE=SERVICE のユーザーはパスワードでサインインできない
            pw = os.environ.get(scfg["password_env"])
            if not pw:
                raise ValueError(f"環境変数 {scfg['password_env']} にパスワードが設定されていません")
            params["password"] = pw
        else:
            params["authenticator"] = scfg["authenticator"]

        logger.info("Snowflake へ接続します (account=%s, user=%s, role=%s)",
                    scfg["account"], scfg["user"], scfg.get("role") or "(default)")
        self.conn = snowflake.connector.connect(**params)

    def show(self, sql: str) -> List[Dict[str, Any]]:
        sc.assert_readonly(sql)
        with self.conn.cursor(self._dict_cursor) as cur:
            cur.execute(sql)
            return [{str(k).lower(): v for k, v in row.items()} for row in cur.fetchall()]

    def scalar(self, sql: str, params: Optional[tuple] = None) -> Any:
        sc.assert_readonly(sql)
        with self.conn.cursor() as cur:
            cur.execute(sql, params)
            row = cur.fetchone()
            return row[0] if row else None

    def get_files(self, location: str, local_dir: Path) -> None:
        with self.conn.cursor() as cur:
            cur.execute(f"GET '{sql_str(location)}' 'file://{local_dir.as_posix()}/'")

    def context(self) -> Dict[str, Any]:
        rows = self.show(
            "SELECT CURRENT_ACCOUNT() AS account, CURRENT_REGION() AS region, "
            "CURRENT_USER() AS user_name, CURRENT_ROLE() AS role_name, "
            "CURRENT_VERSION() AS sf_version"
        )
        return rows[0] if rows else {}

    def close(self) -> None:
        try:
            self.conn.close()
        except Exception:  # noqa: BLE001
            pass


# ---------------------------------------------------------------------------
# オブジェクト一覧・定義取得
# ---------------------------------------------------------------------------
@dataclass
class ObjRef:
    otype: str
    db: str
    schema: str
    name: str
    args: str = ""
    owner: str = ""
    created_on: str = ""
    rel_path: str = ""
    arg_types: List[str] = field(default_factory=list)
    secure: bool = False

    @property
    def display_name(self) -> str:
        return f"{self.name}{self.args}"

    @property
    def key(self) -> str:
        return f"{self.otype}|{self.db}|{self.schema}|{self.display_name}"

    @property
    def fqn(self) -> str:
        return f"{qi(self.db)}.{qi(self.schema)}.{qi(self.name)}{self.args}"


def list_databases(client, tcfg, logger) -> List[str]:
    inc = {d.upper() for d in clist(tcfg["include_databases"])}
    exc = {d.upper() for d in clist(tcfg["exclude_databases"])}
    kinds = {k.upper() for k in clist(tcfg["include_kinds"])}
    out = []
    for r in client.show("SHOW DATABASES"):
        name = str(r.get("name"))
        kind = str(r.get("kind") or "STANDARD").upper()
        if kinds and kind not in kinds:
            logger.debug("対象外(kind=%s): %s", kind, name)
            continue
        if inc and name.upper() not in inc:
            continue
        if name.upper() in exc:
            continue
        out.append(name)
    return sorted(out)


def list_objects(client, db: str, otype: str, exclude_schemas: set, logger) -> List[ObjRef]:
    rows = client.show(SHOW_SQL[otype].format(scope="DATABASE " + qi(db)))
    if len(rows) >= SHOW_ROW_LIMIT:
        logger.warning("%s の %s が %d 件以上のためスキーマ単位で再取得します", db, otype, SHOW_ROW_LIMIT)
        rows = []
        for s in client.show(f"SHOW SCHEMAS IN DATABASE {qi(db)}"):
            sname = str(s.get("name"))
            if sname.upper() in exclude_schemas:
                continue
            r2 = client.show(SHOW_SQL[otype].format(scope=f"SCHEMA {qi(db)}.{qi(sname)}"))
            if len(r2) >= SHOW_ROW_LIMIT:
                raise RuntimeError(f"{db}.{sname} の {otype} が {SHOW_ROW_LIMIT} 件以上あり全件取得できません")
            rows.extend(r2)

    refs: Dict[str, ObjRef] = {}
    for r in rows:
        schema = str(r.get("schema_name") or "")
        if not schema or schema.upper() in exclude_schemas:
            continue
        if str(r.get("is_builtin", "N")).upper() == "Y":
            continue
        name = str(r.get("name"))
        args, arg_types = "", []
        if otype in ("PROCEDURE", "FUNCTION"):
            arg_types = parse_arg_list(name, str(r.get("arguments") or ""))
            args = "(" + ", ".join(arg_types) + ")"
        ref = ObjRef(
            otype=otype, db=db, schema=schema, name=name, args=args,
            owner=str(r.get("owner") or ""), created_on=str(r.get("created_on") or ""),
            arg_types=arg_types, secure=str(r.get("is_secure", "N")).upper() in ("Y", "TRUE"),
        )
        refs[ref.key] = ref
    return list(refs.values())


def assign_paths(refs: List[ObjRef]) -> None:
    """命名規約に従って 1定義 = 1ファイルのパスを決める。
    DB・スキーマ・ファイルの各階層で、大文字小文字を区別しない一意性を確認する"""
    db_dirs = unique_names({r.db: r.db for r in refs}, dir_component)
    sch_dirs: Dict[Tuple[str, str], str] = {}
    for db in {r.db for r in refs}:
        names = unique_names({r.schema: r.schema for r in refs if r.db == db}, dir_component)
        for k, v in names.items():
            sch_dirs[(db, k)] = v
    groups: Dict[Tuple[str, str, str], Dict[str, ObjRef]] = {}
    for r in refs:
        groups.setdefault((r.db, r.schema, r.otype), {})[r.key] = r
    for (db, schema, otype), members in groups.items():
        files = unique_names(members, file_base)
        ext = ".txt" if otype == "STREAMLIT" else ".sql"
        for k, ref in members.items():
            ref.rel_path = "/".join([db_dirs[db], sch_dirs[(db, schema)], TYPE_DIR[otype], files[k] + ext])


def render_file(ref: ObjRef, body: str) -> str:
    header = [
        f"-- object_type : {ref.otype}",
        f"-- database    : {ref.db}",
        f"-- schema      : {ref.schema}",
        f"-- object_name : {ref.display_name}",
    ]
    if ref.owner:
        header.append(f"-- owner       : {ref.owner}")
    header.append("-- " + "-" * 60)
    return normalize_text("\n".join(header) + "\n" + normalize_text(body))


def _streamlit_location(props: Dict[str, Any]) -> Optional[str]:
    for k in ("live_version_location_uri", "root_location"):
        v = props.get(k)
        if v and str(v).strip().lower() not in ("null", "none", ""):
            loc = str(v).strip()
            return loc if loc.endswith("/") else loc + "/"
    return None


def fetch_streamlit(client, ref: ObjRef, scfg: Dict[str, Any], logger) -> str:
    sections: List[str] = []

    # 1) GET_DDL（対応している環境のみ）
    try:
        ddl = client.scalar("SELECT GET_DDL('STREAMLIT', %s, TRUE)", (ref.fqn,))
        if ddl:
            sections.append("### GET_DDL\n" + normalize_text(ddl).rstrip("\n"))
    except Exception as e:  # noqa: BLE001
        if is_transient(e):
            raise
        logger.debug("GET_DDL(STREAMLIT) 非対応/失敗 %s: %s", ref.key, e)

    # 2) DESCRIBE（実行ごとに変わる値は除外）
    desc = client.show(f"DESCRIBE STREAMLIT {ref.fqn}")
    props = desc[0] if desc else {}
    lines = ["### DESCRIBE STREAMLIT"]
    for k in sorted(props):
        if k in scfg["volatile"]:
            continue
        lines.append(f"{k} = {props[k]}")
    sections.append("\n".join(lines))

    # 3) ソースファイル一覧（md5 でコード変更を検知）
    loc = _streamlit_location(props)
    if loc and scfg["list_source_files"]:
        try:
            files = client.show(f"LIST '{sql_str(loc)}'")
        except Exception as e:  # noqa: BLE001
            if is_transient(e):
                raise
            raise RuntimeError(f"ソースファイル一覧の取得に失敗しました ({loc}): {e}") from e
        lines = [f"### SOURCE FILES ({loc})", "path | size | md5"]
        for f in sorted(files, key=lambda x: str(x.get("name"))):
            lines.append(f"{f.get('name')} | {f.get('size')} | {f.get('md5')}")
        sections.append("\n".join(lines))

        # 4) ソース本体の埋め込み（任意）
        if scfg["embed_source"]:
            with tempfile.TemporaryDirectory(prefix="sfaudit_") as td:
                tdir = Path(td)
                client.get_files(loc, tdir)
                for p in sorted(x for x in tdir.rglob("*") if x.is_file()):
                    rel = p.relative_to(tdir).as_posix()
                    data = p.read_bytes()
                    if len(data) > scfg["embed_max_bytes"]:
                        body = f"(サイズ超過のため省略 size={len(data)} sha256={sha256_bytes(data)})"
                    else:
                        try:
                            body = normalize_text(data.decode("utf-8")).rstrip("\n")
                        except UnicodeDecodeError:
                            body = f"(バイナリ size={len(data)} sha256={sha256_bytes(data)})"
                    sections.append(f"### SOURCE: {rel}\n{body}")
    elif not loc:
        sections.append("### SOURCE FILES\n(ソース格納場所を DESCRIBE から特定できませんでした)")

    return "\n\n".join(sections)


def fetch_definition(client, ref: ObjRef, scfg: Dict[str, Any], logger) -> str:
    if ref.otype == "STREAMLIT":
        body = fetch_streamlit(client, ref, scfg, logger)
    else:
        body = client.scalar("SELECT GET_DDL(%s, %s, TRUE)", (ref.otype, ref.fqn))
        if body is None:
            raise RuntimeError("GET_DDL が NULL を返しました")
    return render_file(ref, body)


# ---------------------------------------------------------------------------
# スナップショット
# ---------------------------------------------------------------------------
def list_snapshot_dates(paths: Paths) -> List[str]:
    if not paths.snapshots.exists():
        return []
    return sorted(
        d.name for d in paths.snapshots.iterdir()
        if d.is_dir() and SNAP_DIR_RE.match(d.name) and (d / MANIFEST).exists()
    )


def find_previous(paths: Paths, run_date: str) -> Optional[str]:
    prev = [d for d in list_snapshot_dates(paths) if d < run_date]
    return prev[-1] if prev else None


def load_manifest(snap_dir: Path) -> Dict[str, Any]:
    with open(snap_dir / MANIFEST, encoding="utf-8") as f:
        return json.load(f)


def streamlit_cfg(cfg) -> Dict[str, Any]:
    s = cfg["streamlit"]
    return {
        "list_source_files": s.getboolean("list_source_files"),
        "embed_source": s.getboolean("embed_source"),
        "embed_max_bytes": s.getint("embed_max_bytes"),
        "volatile": {k.lower() for k in clist(s["volatile_describe_keys"])},
    }


# ACCOUNT_USAGE は実行ロールの権限に関係なくアカウント内の全オブジェクトを返す（反映は最大数時間遅れる）
AU_COUNT_SQL = {
    "PROCEDURE": ("SELECT PROCEDURE_CATALOG AS DB_NAME, PROCEDURE_SCHEMA AS SCHEMA_NAME, PROCEDURE_NAME AS OBJ_NAME, "
                  "COUNT(*) AS CNT FROM SNOWFLAKE.ACCOUNT_USAGE.PROCEDURES WHERE DELETED IS NULL GROUP BY 1, 2, 3"),
    "FUNCTION": ("SELECT FUNCTION_CATALOG AS DB_NAME, FUNCTION_SCHEMA AS SCHEMA_NAME, FUNCTION_NAME AS OBJ_NAME, "
                 "COUNT(*) AS CNT FROM SNOWFLAKE.ACCOUNT_USAGE.FUNCTIONS WHERE DELETED IS NULL GROUP BY 1, 2, 3"),
}


def completeness_check(client, cfg, dbs: List[str], refs: List[ObjRef], failed_scopes, types: List[str],
                       exclude_schemas: set, logger) -> Dict[str, Any]:
    """ACCOUNT_USAGE の件数と取得件数を突き合わせ、権限不足で見えていない定義を洗い出す（PROCEDURE / FUNCTION）"""
    c = cfg["completeness"]
    result: Dict[str, Any] = {"enabled": c.getboolean("enabled"), "checked": [], "invisible": [], "notes": []}
    if not result["enabled"]:
        result["notes"].append("件数の突き合わせは無効です（[completeness] enabled=false）")
        return result
    if c.get("warehouse"):
        try:
            client.show(f"USE WAREHOUSE {qi(c['warehouse'])}")
        except Exception as e:  # noqa: BLE001
            result["notes"].append(f"ウェアハウス {c['warehouse']} を使用できません: {e}")
            return result
    seen: Dict[Tuple[str, str, str, str], int] = {}
    for r in refs:
        k = (r.otype, r.db, r.schema, r.name)
        seen[k] = seen.get(k, 0) + 1
    dbset = set(dbs)
    for otype, sql in AU_COUNT_SQL.items():
        if otype not in types:
            continue
        try:
            rows = client.show(sql)
        except Exception as e:  # noqa: BLE001
            if is_transient(e):
                raise
            result["notes"].append(f"{otype}: ACCOUNT_USAGE を参照できないため突き合わせできません（{str(e).splitlines()[0]}）")
            logger.warning("件数の突き合わせ（%s）をスキップ: %s", otype, e)
            continue
        result["checked"].append(otype)
        for r in rows:
            db, sch, name = str(r.get("db_name")), str(r.get("schema_name")), str(r.get("obj_name"))
            if db not in dbset or sch.upper() in exclude_schemas or _scope_failed(failed_scopes, db, otype):
                continue
            cnt, have = int(r.get("cnt") or 0), seen.get((otype, db, sch, name), 0)
            if cnt > have:
                result["invisible"].append({"object_type": otype, "database": db, "schema": sch, "object_name": name,
                                            "account_usage_count": cnt, "visible_count": have})
    if result["invisible"]:
        logger.warning("権限不足で見えていない可能性のある定義: %d 件", len(result["invisible"]))
    return result


def take_snapshot(client, cfg, run_date: str, paths: Paths, tz, logger) -> Tuple[Path, Dict[str, Any]]:
    tcfg = cfg["target"]
    types = [t.upper() for t in clist(tcfg["object_types"])]
    for t in types:
        if t not in SUPPORTED_TYPES:
            raise ValueError(f"未対応の object_types です: {t}")
    exclude_schemas = {s.upper() for s in clist(tcfg["exclude_schemas"])}
    scfg = streamlit_cfg(cfg)
    max_workers = max(1, cfg["output"].getint("max_workers"))

    started = now_iso(tz)
    ctx = client.context()
    logger.info("接続情報: %s", {k: ctx.get(k) for k in ("account", "region", "user_name", "role_name")})

    paths.snapshots.mkdir(parents=True, exist_ok=True)
    tmp = paths.snapshots / f"{run_date}.tmp"
    if tmp.exists():
        shutil.rmtree(tmp)
    tmp.mkdir(parents=True)

    dbs = list_databases(client, tcfg, logger)
    logger.info("対象データベース: %d 件", len(dbs))

    failed_scopes: List[Dict[str, str]] = []
    refs: List[ObjRef] = []
    for db in dbs:
        for otype in types:
            try:
                found = list_objects(client, db, otype, exclude_schemas, logger)
                refs.extend(found)
                logger.info("  %-30s %-10s %5d 件", db, otype, len(found))
            except Exception as e:  # noqa: BLE001
                logger.error("一覧取得失敗 %s / %s: %s", db, otype, e)
                failed_scopes.append({"database": db, "object_type": otype, "error": str(e)})

    assign_paths(refs)
    logger.info("定義取得開始: %d 件 (並列数 %d)", len(refs), max_workers)

    def work(ref: ObjRef) -> str:
        content = with_retry(fetch_definition, client, ref, scfg, logger)
        out = tmp / ref.rel_path
        out.parent.mkdir(parents=True, exist_ok=True)
        data = content.encode("utf-8")
        out.write_bytes(data)  # 改行 LF 固定で書き込み
        return sha256_bytes(data)

    objects: Dict[str, Dict[str, Any]] = {}
    with ThreadPoolExecutor(max_workers=max_workers) as ex:
        futures = {ex.submit(work, r): r for r in refs}
        for n, fut in enumerate(as_completed(futures), 1):
            ref = futures[fut]
            entry: Dict[str, Any] = {
                "object_type": ref.otype,
                "database": ref.db,
                "schema": ref.schema,
                "object_name": ref.display_name,
                "owner": ref.owner,
                "created_on": ref.created_on,
                "path": ref.rel_path,
            }
            if ref.secure:
                entry["secure"] = True
            try:
                entry["sha256"] = fut.result()
            except Exception as e:  # noqa: BLE001
                entry["path"] = None
                entry["error"] = f"{type(e).__name__}: {e}"
                logger.error("定義取得失敗 %s: %s", ref.key, e)
            objects[ref.key] = entry
            if n % 500 == 0:
                logger.info("  ... %d / %d 件", n, len(refs))

    completeness = completeness_check(client, cfg, dbs, refs, failed_scopes, types, exclude_schemas, logger)

    prev_date = find_previous(paths, run_date)
    prev_hash = None
    if prev_date:
        prev_hash = sha256_file(paths.snapshots / prev_date / MANIFEST)

    manifest = {
        "tool": TOOL_NAME,
        "tool_version": TOOL_VERSION,
        "naming_rule": NAMING_RULE,
        "run_date": run_date,
        "started_at": started,
        "finished_at": now_iso(tz),
        "context": {k: (str(v) if v is not None else None) for k, v in ctx.items()},
        "target": {
            "include_databases": clist(tcfg["include_databases"]),
            "exclude_databases": clist(tcfg["exclude_databases"]),
            "include_kinds": clist(tcfg["include_kinds"]),
            "object_types": types,
            "exclude_schemas": clist(tcfg["exclude_schemas"]),
        },
        "databases": dbs,
        "failed_scopes": failed_scopes,
        "completeness": completeness,
        "prev_snapshot": prev_date,
        "prev_manifest_sha256": prev_hash,
        "object_count": len(objects),
        "error_count": sum(1 for o in objects.values() if o.get("error")),
        "objects": dict(sorted(objects.items())),
    }
    mdata = json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=False).encode("utf-8")
    (tmp / MANIFEST).write_bytes(mdata)
    (tmp / MANIFEST_HASH).write_text(f"{sha256_bytes(mdata)}  {MANIFEST}\n", encoding="utf-8")

    final = paths.snapshots / run_date
    if final.exists():
        # 同日再実行時は旧結果を削除せず退避（監査証跡として保持）
        moved = paths.snapshots / f"{run_date}.superseded_{dt.datetime.now(tz).strftime('%H%M%S')}"
        final.rename(moved)
        logger.warning("同日のスナップショットが存在したため退避しました: %s", moved.name)
    tmp.rename(final)
    logger.info("スナップショット保存: %s (定義 %d 件 / 失敗 %d 件)",
                final, manifest["object_count"], manifest["error_count"])
    return final, manifest


# ---------------------------------------------------------------------------
# 改ざん検証
# ---------------------------------------------------------------------------
def verify_snapshot(snap_dir: Path) -> List[str]:
    problems: List[str] = []
    mpath, hpath = snap_dir / MANIFEST, snap_dir / MANIFEST_HASH
    if not mpath.exists() or not hpath.exists():
        return [f"{snap_dir.name}: マニフェストまたはハッシュファイルがありません"]
    data = mpath.read_bytes()
    expected = hpath.read_text(encoding="utf-8").split()[0] if hpath.read_text(encoding="utf-8").strip() else ""
    if sha256_bytes(data) != expected:
        problems.append(f"{snap_dir.name}: マニフェストのハッシュが一致しません")
    try:
        m = json.loads(data)
    except json.JSONDecodeError:
        return problems + [f"{snap_dir.name}: マニフェストが破損しています"]
    known = set()
    for key, e in m.get("objects", {}).items():
        if not e.get("path"):
            continue
        known.add(e["path"].lower())
        p = snap_dir / e["path"]
        if not p.exists():
            problems.append(f"{snap_dir.name}: ファイル欠落 {e['path']}")
        elif sha256_file(p) != e.get("sha256"):
            problems.append(f"{snap_dir.name}: ファイル内容不一致 {e['path']}")
    for f in snap_dir.rglob("*"):
        if f.is_file() and f.name not in (MANIFEST, MANIFEST_HASH):
            rel = f.relative_to(snap_dir).as_posix()
            if rel.lower() not in known:
                problems.append(f"{snap_dir.name}: マニフェストにないファイル {rel}")
    return problems


def verify_chain(paths: Paths) -> List[str]:
    """全スナップショットの内容とハッシュチェーン（前回マニフェストの sha256）を検証"""
    problems: List[str] = []
    dates = list_snapshot_dates(paths)
    for i, d in enumerate(dates):
        snap = paths.snapshots / d
        problems.extend(verify_snapshot(snap))
        if i == 0:
            continue
        try:
            m = load_manifest(snap)
        except Exception:  # noqa: BLE001
            continue
        prev = dates[i - 1]
        if m.get("prev_snapshot") == prev:
            actual = sha256_file(paths.snapshots / prev / MANIFEST)
            if m.get("prev_manifest_sha256") != actual:
                problems.append(f"{d}: 前回({prev})マニフェストのハッシュがチェーンと一致しません")
        else:
            problems.append(f"{d}: チェーン上の前回が {m.get('prev_snapshot')} ですが、実在する前回は {prev} です（削除・差し替えの可能性）")
    return problems


# ---------------------------------------------------------------------------
# 比較・承認照合・レポート
# ---------------------------------------------------------------------------
@dataclass
class Change:
    status: str
    key: str
    prev: Optional[Dict[str, Any]]
    cur: Optional[Dict[str, Any]]
    diff_file: str = ""
    approved: bool = False
    ticket: str = ""
    note: str = ""

    @property
    def entry(self) -> Dict[str, Any]:
        return self.cur or self.prev or {}


def _scope_failed(failed: List[Dict[str, str]], db: str, otype: str) -> bool:
    return any(f.get("database") == db and f.get("object_type") in (None, "", otype) for f in failed)


def _read_text(path: Optional[Path]) -> List[str]:
    if path is None or not path.exists():
        return []
    return path.read_text(encoding="utf-8").splitlines(keepends=True)


def compare_snapshots(prev_date: str, prev_m: Dict[str, Any], cur_date: str, cur_m: Dict[str, Any],
                      paths: Paths, report_dir: Path) -> List[Change]:
    P, C = prev_m.get("objects", {}), cur_m.get("objects", {})
    pfail, cfail = prev_m.get("failed_scopes", []), cur_m.get("failed_scopes", [])
    prev_dir, cur_dir = paths.snapshots / prev_date, paths.snapshots / cur_date
    changes: List[Change] = []

    for key in sorted(set(P) | set(C)):
        p, c = P.get(key), C.get(key)
        otype, db = key.split("|")[0], key.split("|")[1]
        if c is not None and c.get("error"):
            changes.append(Change("FETCH_ERROR", key, p, c, note=c["error"]))
            continue
        if c is None:
            if _scope_failed(cfail, db, otype):
                changes.append(Change("UNVERIFIED", key, p, None, note="今回の一覧取得に失敗したため存在を確認できません"))
            else:
                changes.append(Change("DELETED", key, p, None))
            continue
        if p is None:
            if _scope_failed(pfail, db, otype):
                changes.append(Change("NO_BASELINE", key, None, c, note="前回の一覧取得に失敗していたため比較できません"))
            else:
                changes.append(Change("ADDED", key, None, c))
            continue
        if p.get("error") or not p.get("sha256"):
            changes.append(Change("NO_BASELINE", key, p, c, note="前回の定義取得に失敗していたため比較できません"))
            continue
        if p["sha256"] != c["sha256"]:
            changes.append(Change("MODIFIED", key, p, c))

    diff_root = report_dir / "diffs"
    for ch in changes:
        if ch.status in ("FETCH_ERROR", "UNVERIFIED", "INVISIBLE"):
            continue
        ppath = prev_dir / ch.prev["path"] if ch.prev and ch.prev.get("path") else None
        cpath = cur_dir / ch.cur["path"] if ch.cur and ch.cur.get("path") else None
        rel = (ch.cur or ch.prev or {}).get("path")
        if not rel:
            continue
        a = _read_text(ppath) if ch.status in ("MODIFIED", "DELETED") else []
        b = _read_text(cpath) if ch.status != "DELETED" else []
        diff = difflib.unified_diff(a, b, fromfile=f"{prev_date}/{rel}", tofile=f"{cur_date}/{rel}", n=3)
        out = diff_root / (rel + ".diff")
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes("".join(diff).encode("utf-8"))
        ch.diff_file = out.relative_to(report_dir).as_posix()
    return changes


@dataclass
class Approval:
    valid_from: dt.date
    valid_to: dt.date
    object_type: str
    database: str
    schema: str
    object_name: str
    change_type: str
    ticket: str


def load_approvals(path: Optional[Path], logger) -> List[Approval]:
    if not path:
        return []
    if not path.exists():
        logger.warning("承認ファイルが見つかりません: %s（全変更を未承認として扱います）", path)
        return []
    out: List[Approval] = []
    with open(path, encoding="utf-8-sig", newline="") as f:
        rows = [line for line in f if line.strip() and not line.lstrip().startswith("#")]
    for i, r in enumerate(csv.DictReader(rows), 2):
        try:
            vf = dt.date.fromisoformat((r.get("valid_from") or "").strip())
            vt = dt.date.fromisoformat((r.get("valid_to") or "").strip() or str(vf))
            out.append(Approval(
                vf, vt,
                (r.get("object_type") or "*").strip() or "*",
                (r.get("database") or "*").strip() or "*",
                (r.get("schema") or "*").strip() or "*",
                (r.get("object_name") or "*").strip() or "*",
                (r.get("change_type") or "*").strip() or "*",
                (r.get("ticket") or "").strip(),
            ))
        except ValueError as e:
            logger.warning("承認ファイル %d 行目を読み飛ばしました: %s", i, e)
    return out


def _fm(value: str, pattern: str) -> bool:
    return fnmatch.fnmatchcase(str(value).upper(), str(pattern).upper())


def apply_approvals(changes: List[Change], approvals: List[Approval], run_day: dt.date) -> None:
    for ch in changes:
        if ch.status not in APPROVABLE:
            continue
        e = ch.entry
        name = e.get("object_name", "")
        for a in approvals:
            if not (a.valid_from <= run_day <= a.valid_to):
                continue
            if not (_fm(e.get("object_type", ""), a.object_type) and _fm(e.get("database", ""), a.database)
                    and _fm(e.get("schema", ""), a.schema) and _fm(ch.status, a.change_type)):
                continue
            if _fm(name, a.object_name) or _fm(name.split("(")[0], a.object_name):
                ch.approved, ch.ticket = True, a.ticket
                break


def write_report(report_dir: Path, run_date: str, prev_date: Optional[str], cur_m: Dict[str, Any],
                 changes: List[Change], integrity: List[str], warnings: List[str], verdict: str) -> None:
    report_dir.mkdir(parents=True, exist_ok=True)

    with open(report_dir / "changes.csv", "w", encoding="utf-8-sig", newline="") as f:
        w = csv.writer(f)
        w.writerow(["run_date", "base_date", "status", "status_ja", "approved", "ticket",
                    "object_type", "database", "schema", "object_name", "owner",
                    "created_on", "prev_sha256", "curr_sha256", "diff_file", "note"])
        for ch in changes:
            e = ch.entry
            w.writerow([
                run_date, prev_date or "", ch.status, STATUS_JA.get(ch.status, ch.status),
                ("承認済" if ch.approved else "未承認") if ch.status in APPROVABLE else "要確認",
                ch.ticket, e.get("object_type"), e.get("database"), e.get("schema"), e.get("object_name"),
                (ch.cur or {}).get("owner") or (ch.prev or {}).get("owner") or "",
                (ch.cur or {}).get("created_on", ""),
                (ch.prev or {}).get("sha256", ""), (ch.cur or {}).get("sha256", ""),
                ch.diff_file, ch.note,
            ])

    counts: Dict[str, int] = {}
    for o in cur_m.get("objects", {}).values():
        counts[o["object_type"]] = counts.get(o["object_type"], 0) + 1
    ctx = cur_m.get("context", {})
    L: List[str] = []
    L.append("=" * 70)
    L.append(" Snowflake 定義監査レポート")
    L.append("=" * 70)
    L.append(f"実行日        : {run_date}")
    L.append(f"比較元        : {prev_date or '(なし: 初回取得)'}")
    L.append(f"判定          : {verdict}")
    L.append(f"アカウント    : {ctx.get('account')} ({ctx.get('region')})")
    L.append(f"実行ユーザー  : {ctx.get('user_name')} / ロール: {ctx.get('role_name')}")
    L.append(f"取得時刻      : {cur_m.get('started_at')} - {cur_m.get('finished_at')}")
    L.append(f"対象DB数      : {len(cur_m.get('databases', []))}")
    L.append("取得定義数    : " + ", ".join(f"{t}={counts.get(t, 0)}" for t in SUPPORTED_TYPES)
             + f" (取得失敗 {cur_m.get('error_count', 0)})")
    nsec = sum(1 for o in cur_m.get("objects", {}).values() if o.get("secure"))
    if nsec:
        L.append(f"SECURE 指定  : {nsec} 件（所有ロール以外では本文が取得できないため、本文の変更は検知できない場合があります）")
    comp = cur_m.get("completeness") or {}
    L.append("件数突き合わせ: " + (("実施（" + ", ".join(comp.get("checked") or []) + "）") if comp.get("checked") else "未実施"))
    L.append("")
    L.append("-" * 70)
    L.append(" 差分集計")
    L.append("-" * 70)
    for st in APPROVABLE + NEEDS_CHECK:
        items = [c for c in changes if c.status == st]
        if st in APPROVABLE:
            un = sum(1 for c in items if not c.approved)
            L.append(f"  {STATUS_JA[st]:<16}: {len(items):5d} 件 (未承認 {un} 件)")
        else:
            L.append(f"  {STATUS_JA[st]:<16}: {len(items):5d} 件")
    L.append("")
    L.append("-" * 70)
    L.append(" 保存スナップショットの完全性検証")
    L.append("-" * 70)
    L.extend([f"  [NG] {p}" for p in integrity] or ["  OK"])
    if warnings:
        L.append("")
        L.append("-" * 70)
        L.append(" 警告")
        L.append("-" * 70)
        L.extend(f"  - {w}" for w in warnings)

    def block(title: str, items: List[Change]) -> None:
        if not items:
            return
        L.append("")
        L.append("-" * 70)
        L.append(f" {title} ({len(items)} 件)")
        L.append("-" * 70)
        for c in items:
            e = c.entry
            line = f"  [{STATUS_JA.get(c.status, c.status)}] {e.get('object_type')} {e.get('database')}.{e.get('schema')}.{e.get('object_name')}"
            if c.ticket:
                line += f"  (承認: {c.ticket})"
            L.append(line)
            if c.diff_file:
                L.append(f"      差分: {c.diff_file}")
            if c.note:
                L.append(f"      備考: {c.note}")

    block("未承認の変更", [c for c in changes if c.status in APPROVABLE and not c.approved])
    block("要確認（取得失敗・比較不可）", [c for c in changes if c.status in NEEDS_CHECK])
    if cur_m.get("failed_scopes"):
        L.append("")
        L.append(" 一覧取得に失敗した範囲:")
        for fs in cur_m["failed_scopes"]:
            L.append(f"  - {fs['database']} / {fs['object_type']}: {fs['error']}")
    block("承認済みの変更", [c for c in changes if c.status in APPROVABLE and c.approved])
    (report_dir / "summary.txt").write_text("\n".join(L) + "\n", encoding="utf-8")

    result = {
        "run_date": run_date,
        "base_date": prev_date,
        "verdict": verdict,
        "counts": {st: sum(1 for c in changes if c.status == st) for st in APPROVABLE + NEEDS_CHECK},
        "unapproved": sum(1 for c in changes if c.status in APPROVABLE and not c.approved),
        "integrity_problems": integrity,
        "warnings": warnings,
    }
    (report_dir / "result.json").write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")


def invisible_changes(cur_m: Dict[str, Any], prev_m: Optional[Dict[str, Any]]) -> List[Change]:
    """件数の突き合わせ結果を「取得漏れの疑い」に変換する。
    前回は見えていて今回消えたもの（ACCOUNT_USAGE の反映遅れで、削除直後に残っているもの）は「削除」側で報告済みなので除く"""
    out: List[Change] = []
    prev_keys = list((prev_m or {}).get("objects", {}).keys())
    for it in (cur_m.get("completeness") or {}).get("invisible", []):
        prefix = f"{it['object_type']}|{it['database']}|{it['schema']}|{it['object_name']}("
        if any(k.startswith(prefix) for k in prev_keys) and it.get("visible_count", 0) == 0:
            continue
        entry = {"object_type": it["object_type"], "database": it["database"], "schema": it["schema"],
                 "object_name": it["object_name"]}
        out.append(Change("INVISIBLE", prefix[:-1], None, entry,
                          note=(f"ACCOUNT_USAGE では {it['account_usage_count']} 件、取得できたのは {it['visible_count']} 件。"
                                "監査ロールに USAGE が付与されていない可能性があります")))
    return out


def apply_retention(paths: Paths, run_day: dt.date, days: int, logger) -> None:
    if days <= 0:
        return
    cutoff = (run_day - dt.timedelta(days=days)).strftime("%Y%m%d")
    for root in (paths.snapshots, paths.reports):
        if not root.exists():
            continue
        for d in root.iterdir():
            m = re.match(r"^(\d{8})", d.name)
            if d.is_dir() and m and m.group(1) < cutoff:
                shutil.rmtree(d)
                logger.info("保持期間超過のため削除: %s", d)


# ---------------------------------------------------------------------------
# メイン
# ---------------------------------------------------------------------------
def run_compare(paths: Paths, run_date: str, base_date: Optional[str], cfg, cfg_dir: Path,
                logger) -> int:
    cur_dir = paths.snapshots / run_date
    if not (cur_dir / MANIFEST).exists():
        raise FileNotFoundError(f"比較対象のスナップショットがありません: {cur_dir}")
    cur_m = load_manifest(cur_dir)
    prev_date = base_date or find_previous(paths, run_date)
    report_dir = paths.reports / run_date
    if report_dir.exists():
        shutil.rmtree(report_dir)
    report_dir.mkdir(parents=True)

    integrity = verify_snapshot(cur_dir)
    warnings: List[str] = []
    changes: List[Change] = []
    if prev_date:
        prev_dir = paths.snapshots / prev_date
        if not (prev_dir / MANIFEST).exists():
            raise FileNotFoundError(f"比較元のスナップショットがありません: {prev_dir}")
        integrity += verify_snapshot(prev_dir)
        prev_m = load_manifest(prev_dir)
        if prev_m.get("target") != cur_m.get("target"):
            warnings.append("前回と取得対象の設定（target）が異なります。対象外になった定義は「削除」と表示されます。")
        if (prev_m.get("context") or {}).get("role_name") != (cur_m.get("context") or {}).get("role_name"):
            warnings.append("前回と実行ロールが異なります。参照権限の差により追加・削除が出ている可能性があります。")
        expected_prev = (cur_m.get("prev_snapshot"), cur_m.get("prev_manifest_sha256"))
        if base_date is None and expected_prev[0] == prev_date and expected_prev[1] != sha256_file(prev_dir / MANIFEST):
            integrity.append(f"{prev_date}: 取得時点から前回マニフェストが変更されています")
        changes = compare_snapshots(prev_date, prev_m, run_date, cur_m, paths, report_dir)
        appr_file = cfg["approval"].get("approved_changes_file", "")
        approvals = load_approvals(resolve_path(cfg_dir, appr_file) if appr_file else None, logger)
        apply_approvals(changes, approvals, dt.datetime.strptime(run_date, "%Y%m%d").date())
    else:
        warnings.append("比較元のスナップショットがないため、今回の取得結果をベースラインとして保存しました。")
    changes.extend(invisible_changes(cur_m, prev_m if prev_date else None))
    comp = cur_m.get("completeness") or {}
    warnings.extend(comp.get("notes") or [])

    unapproved = [c for c in changes if c.status in APPROVABLE and not c.approved]
    needs_check = [c for c in changes if c.status in NEEDS_CHECK] or cur_m.get("failed_scopes")
    if integrity or unapproved:
        verdict, code = "ALERT（未承認の変更 / 改ざんの疑いあり）", EXIT_ALERT
    elif needs_check:
        verdict, code = "WARNING（一部の定義を取得・比較できませんでした）", EXIT_PARTIAL
    else:
        verdict, code = "OK（未承認の変更なし）", EXIT_OK

    write_report(report_dir, run_date, prev_date, cur_m, changes, integrity, warnings, verdict)
    logger.info("比較完了: 比較元=%s 差分=%d 件 未承認=%d 件 判定=%s",
                prev_date, len(changes), len(unapproved), verdict)
    logger.info("レポート: %s", report_dir / "summary.txt")
    return code


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="Snowflake 定義監査（PROCEDURE/UDF/TASK/STREAMLIT）")
    ap.add_argument("-c", "--config", required=True, help="設定ファイル (config.ini)")
    ap.add_argument("--mode", choices=["all", "snapshot", "compare", "verify"], default="all",
                    help="all=取得+比較(既定) / snapshot=取得のみ / compare=比較のみ / verify=改ざん検証")
    ap.add_argument("--date", help="実行日 YYYYMMDD（既定: 本日）")
    ap.add_argument("--base-date", help="比較元の日付 YYYYMMDD（既定: 直近の過去スナップショット）")
    args = ap.parse_args(argv)

    cfg_path = Path(args.config).resolve()
    cfg = load_config(cfg_path)
    cfg_dir = cfg_path.parent
    tzname = cfg["output"]["timezone"]
    tz = ZoneInfo(tzname) if ZoneInfo else None
    run_date = args.date or dt.datetime.now(tz).strftime("%Y%m%d")
    if not SNAP_DIR_RE.match(run_date):
        print("--date は YYYYMMDD 形式で指定してください", file=sys.stderr)
        return EXIT_ERROR

    paths = Paths(resolve_path(cfg_dir, cfg["output"]["base_dir"]))
    logger = setup_logging(resolve_path(cfg_dir, cfg["logging"]["log_dir"]), run_date, cfg["logging"]["level"])
    logger.info("%s v%s 開始 mode=%s date=%s", TOOL_NAME, TOOL_VERSION, args.mode, run_date)

    try:
        with RunLock(paths.base / ".lock"):
            if args.mode == "verify":
                problems = verify_chain(paths)
                for p in problems:
                    logger.error("[改ざん検証NG] %s", p)
                logger.info("改ざん検証: %s", "NG" if problems else "OK")
                return EXIT_ALERT if problems else EXIT_OK

            if args.mode in ("all", "snapshot"):
                client = SnowflakeClient(cfg, cfg_dir, logger)
                try:
                    _, manifest = take_snapshot(client, cfg, run_date, paths, tz, logger)
                finally:
                    client.close()
                if args.mode == "snapshot":
                    partial = manifest["error_count"] or manifest["failed_scopes"]
                    return EXIT_PARTIAL if partial else EXIT_OK

            code = run_compare(paths, run_date, args.base_date, cfg, cfg_dir, logger)
            apply_retention(paths, dt.datetime.strptime(run_date, "%Y%m%d").date(),
                            cfg["output"].getint("retention_days"), logger)
            return code
    except Exception as e:  # noqa: BLE001
        logger.exception("異常終了: %s", e)
        return EXIT_ERROR
    finally:
        logger.info("%s 終了", TOOL_NAME)


if __name__ == "__main__":
    sys.exit(main())
