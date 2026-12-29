#!/usr/bin/env python3
"""
Tool_SF_struct_compare.py - Snowflake 構造チェックツール：2つのスナップショットを比較

  本体は lib/Tool_SF_struct_lib.py、実行する SQL は sql/Tool_SF_struct_*.sql です。
例:
  python3 Tool_SF_struct_compare.py snap/before snap/after -o snap/compare_report.txt
終了コード: 0=差分なし 1=差分あり 2=エラー
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import Tool_SF_struct_lib  # noqa: E402


def main(argv=None, conn_factory=None) -> int:
    return Tool_SF_struct_lib.run("compare", argv, conn_factory, prog=os.path.basename(__file__))


if __name__ == "__main__":
    sys.exit(main())
