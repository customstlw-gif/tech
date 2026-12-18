@echo off
rem Snowflake 定義監査（sf_def_audit.py のラッパー。タスク スケジューラから日次実行）
rem   例) Tool_SF_def_audit.bat                 取得 + 前回比較（sf_def_audit.ini）
rem       Tool_SF_def_audit.bat --mode verify   保存済みスナップショットの改ざん検証
rem   終了コード: 0=正常 1=未承認の変更・改ざん検知 2=異常終了 3=要確認（取得失敗・取得漏れの疑い）
setlocal
cd /d "%~dp0"
chcp 65001 > nul
set PYTHONUTF8=1
if "%SF_DEF_AUDIT_CONF%"=="" set SF_DEF_AUDIT_CONF=sf_def_audit.ini
python sf_def_audit.py -c "%SF_DEF_AUDIT_CONF%" %*
set RC=%ERRORLEVEL%
endlocal & exit /b %RC%
