#!/usr/bin/env bash
# Tool_SF_def_audit_run.sh - Tool_SF_def_audit.py の起動スクリプト（RHEL: cron / systemd timer から日次実行）
#   例) ./Tool_SF_def_audit_run.sh                    # 取得 + 前回比較（Tool_SF_def_audit.ini）
#       ./Tool_SF_def_audit_run.sh --mode verify      # 保存済みスナップショットの改ざん検証
#   終了コード: 0=正常 1=未承認の変更・改ざん検知 2=異常終了 3=要確認（取得失敗・取得漏れの疑い）
set -uo pipefail
cd "$(dirname "$0")"
CONF="${SF_DEF_AUDIT_CONF:-Tool_SF_def_audit.ini}"
python3 Tool_SF_def_audit.py -c "$CONF" "$@"
RC=$?
command -v logger >/dev/null 2>&1 && logger -t Tool_SF_def_audit "finished rc=$RC"
exit $RC
