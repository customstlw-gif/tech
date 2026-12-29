#!/usr/bin/env python3
"""
Tool_SF_struct_snapshot.py - Snowflake 構造チェックツール：スナップショット取得

  本体は lib/Tool_SF_struct_lib.py、実行する SQL は sql/Tool_SF_struct_*.sql です。
例:
  python3 Tool_SF_struct_snapshot.py -c prd -d SAMPLE_DB -r -p -o snap/before
  python3 Tool_SF_struct_snapshot.py -c prd -d SAMPLE_DB --mask-db -r -o snap/src   # クローン元・先の比較用
終了コード: 0=正常 1=一部取得失敗 2=引数・接続エラー
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import Tool_SF_struct_lib  # noqa: E402


def main(argv=None, conn_factory=None) -> int:
    return Tool_SF_struct_lib.run("snapshot", argv, conn_factory, prog=os.path.basename(__file__))


if __name__ == "__main__":
    sys.exit(main())
