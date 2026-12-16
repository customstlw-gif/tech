# shellcheck shell=bash
# =============================================================================
#  lib/Tool_DB_common.sh  構成情報取得スクリプト 共通関数
#  各スクリプトから BASE_DIR / OUTPUT_DIR 等を定義したうえで source する。
# =============================================================================

set -o pipefail
umask 077

: "${BASE_DIR:?BASE_DIR must be set before sourcing common.sh}"
SCRIPT_NAME="${SCRIPT_NAME:-$(basename "$0" .sh)}"
OK_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
LOG_FILE="${LOG_FILE:-}"
_PGPASS_TMP=""
_IAM_TOKEN_AT=""
_IAM_TOKEN_HOST=""

# AWS_PROFILE が空文字で export されていると aws CLI がエラーになるため外す
[[ -z "${AWS_PROFILE:-}" ]] && unset AWS_PROFILE

# -----------------------------------------------------------------------------
# ログ
# -----------------------------------------------------------------------------
_ts() { date '+%Y-%m-%d %H:%M:%S'; }
_log() {
  local level="$1"; shift
  local line
  line="$(_ts) [${level}] $*"
  if [[ -n "$LOG_FILE" ]]; then printf '%s\n' "$line" >>"$LOG_FILE"; fi
  if [[ "$level" == "INFO " ]]; then printf '%s\n' "$line"; else printf '%s\n' "$line" >&2; fi
}
log_info()  { _log "INFO " "$@"; }
log_warn()  { _log "WARN " "$@"; }
log_error() { _log "ERROR" "$@"; }
die()       { log_error "$@"; exit 2; }

_cleanup() {
  if [[ -n "$_PGPASS_TMP" && -f "$_PGPASS_TMP" ]]; then rm -f "$_PGPASS_TMP"; fi
}
trap _cleanup EXIT
trap 'log_error "中断されました"; exit 130' INT TERM

require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "必要なコマンドが見つかりません: $c"
  done
}

require_var() {
  local v
  for v in "$@"; do
    [[ -n "${!v:-}" ]] || die "設定が未定義です: $v（スクリプト冒頭の設定欄、または環境変数で指定してください）"
  done
}

# ファイル・ディレクトリ名に使えない文字を _ に置換
safe_name() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

# SQL 文字列リテラル化（シングルクォートをエスケープ）
sql_lit() { local q="'"; printf "'%s'" "${1//$q/$q$q}"; }

# 出力先からの相対パス（ログ表示用）
_rel() { printf '%s' "${1#"$OUT_ROOT"/}"; }

# -----------------------------------------------------------------------------
# 出力先の初期化:  <BASE_DIR>/<OUTPUT_DIR>/<yyyymmdd>/<サブディレクトリ>
# -----------------------------------------------------------------------------
init_output() {
  local sub="$1" root
  RUN_DATE="${RUN_DATE:-$(date +%Y%m%d)}"
  [[ "$RUN_DATE" =~ ^[0-9]{8}$ ]] || die "RUN_DATE は yyyymmdd 形式で指定してください: $RUN_DATE"
  case "${OUTPUT_DIR:?}" in
    /*) root="$OUTPUT_DIR" ;;
    *)  root="${BASE_DIR}/${OUTPUT_DIR}" ;;
  esac
  # shellcheck disable=SC2034  # 01 で使用
  OUT_BASE="$root"
  OUT_ROOT="${root}/${RUN_DATE}"
  OUT_DIR="${OUT_ROOT}/${sub}"
  mkdir -p "$OUT_DIR" "${OUT_ROOT}/logs" || die "出力先を作成できません: $OUT_DIR"
  chmod 700 "$root" "$OUT_ROOT" 2>/dev/null || true
  LOG_FILE="${OUT_ROOT}/logs/${SCRIPT_NAME}_$(date +%H%M%S).log"
  : >"$LOG_FILE"
  log_info "==== ${SCRIPT_NAME} 開始  出力先: ${OUT_DIR}"
}

finish() {
  log_info "==== ${SCRIPT_NAME} 終了  成功 ${OK_COUNT} / 失敗 ${FAIL_COUNT} / スキップ ${SKIP_COUNT}"
  log_info "ログ: ${LOG_FILE}"
  if (( FAIL_COUNT > 0 )); then exit 1; fi
  exit 0
}

# 一時ファイルを本来の名前に確定（成功時のみファイルが残る）
_commit() {
  local tmp="$1" dest="$2"
  mv -f "$tmp" "$dest"
  chmod 600 "$dest" 2>/dev/null || true
  OK_COUNT=$((OK_COUNT + 1))
  log_info "保存: $(_rel "$dest")"
}
_fail() {
  local tmp="$1" dest="$2" err="$3"
  rm -f "$tmp"
  FAIL_COUNT=$((FAIL_COUNT + 1))
  log_error "失敗: $(_rel "$dest") :: ${err//$'\n'/ }"
}

# -----------------------------------------------------------------------------
# AWS CLI
# -----------------------------------------------------------------------------
aws_cli() {
  local -a opts=(--region "$AWS_REGION" --no-cli-pager)
  [[ -n "${AWS_PROFILE:-}" ]] && opts+=(--profile "$AWS_PROFILE")
  AWS_DEFAULT_OUTPUT=json aws "${opts[@]}" "$@"
}

# 値の取得（--query 付きで呼ぶ）。None / 空は空文字にする
aws_val() {
  local out
  out="$(aws_cli "$@" --output text 2>>"${LOG_FILE:-/dev/null}")" || return 1
  [[ "$out" == "None" ]] && out=""
  printf '%s' "$out"
}

# JSON で保存:  save_aws <出力ファイル> <aws サブコマンドと引数...>
save_aws() {
  local dest="$1"; shift
  local tmp="${dest}.partial" err
  mkdir -p "$(dirname "$dest")"
  if err="$(aws_cli "$@" 2>&1 >"$tmp")"; then
    _commit "$tmp" "$dest"
  else
    _fail "$tmp" "$dest" "aws $* :: $err"
  fi
}

# TSV で保存:  save_aws_tsv <出力ファイル> <ヘッダ(TAB区切り)> <aws 引数...(--query 必須)>
save_aws_tsv() {
  local dest="$1" header="$2"; shift 2
  local tmp="${dest}.partial" err
  mkdir -p "$(dirname "$dest")"
  printf '%s\n' "$header" >"$tmp"
  if err="$(aws_cli "$@" --output text 2>&1 >>"$tmp")"; then
    _commit "$tmp" "$dest"
  else
    _fail "$tmp" "$dest" "aws $* :: $err"
  fi
}

aws_setup() {
  require_cmd aws
  require_var AWS_REGION CLUSTER_ID
  local who
  who="$(aws_val sts get-caller-identity --query Arn)" \
    || die "AWS の認証情報を取得できません（aws sts get-caller-identity が失敗）。プロファイル/ロールを確認してください"
  log_info "AWS: ${who} / region=${AWS_REGION} / cluster=${CLUSTER_ID}"
  aws_val rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" \
    --query 'DBClusters[0].DBClusterIdentifier' >/dev/null \
    || die "クラスターが見つかりません: ${CLUSTER_ID}（region=${AWS_REGION}）"
}

# -----------------------------------------------------------------------------
# PostgreSQL（接続先は libpq 環境変数 PGHOST/PGPORT/PGDATABASE/PGUSER/PGSSLMODE/PGSSLROOTCERT）
# -----------------------------------------------------------------------------
PSQL=(psql -X -w -q -v ON_ERROR_STOP=1 -P pager=off)

_pgpass_escape() { local s="${1//\\/\\\\}"; printf '%s' "${s//:/\\:}"; }

_json_get() {  # stdin の JSON から $1 のキーを取り出す
  if command -v jq >/dev/null 2>&1; then
    jq -r --arg k "$1" '.[$k] // empty'
  else
    python3 -c 'import json,sys; v=json.load(sys.stdin).get(sys.argv[1]); print("" if v is None else v)' "$1"
  fi
}

_auth_from_secret() {
  require_cmd aws
  command -v jq >/dev/null 2>&1 || require_cmd python3
  local json user pass
  json="$(aws_cli secretsmanager get-secret-value --secret-id "$PG_SECRET_ID" \
          --query SecretString --output text 2>>"${LOG_FILE:-/dev/null}")" \
    || die "Secrets Manager からシークレットを取得できません: ${PG_SECRET_ID}"
  user="$(_json_get username <<<"$json")"
  pass="$(_json_get password <<<"$json")"
  [[ -n "$pass" ]] || die "シークレットに password がありません: ${PG_SECRET_ID}"
  if [[ -z "${PGUSER:-}" ]]; then export PGUSER="$user"; fi
  _PGPASS_TMP="$(mktemp)"
  chmod 600 "$_PGPASS_TMP"
  printf '*:*:*:%s:%s\n' "$(_pgpass_escape "$PGUSER")" "$(_pgpass_escape "$pass")" >"$_PGPASS_TMP"
  export PGPASSFILE="$_PGPASS_TMP"
  unset json pass
  log_info "認証: Secrets Manager (${PG_SECRET_ID})"
}

# IAM 認証トークン（有効期限 15 分）を必要に応じて再発行
pg_auth_refresh() {
  [[ "${PG_IAM_AUTH:-no}" == "yes" ]] || return 0
  if [[ -z "$_IAM_TOKEN_AT" || "$_IAM_TOKEN_HOST" != "$PGHOST" ]] || (( SECONDS - _IAM_TOKEN_AT > 600 )); then
    PGPASSWORD="$(aws_cli rds generate-db-auth-token --hostname "$PGHOST" --port "$PGPORT" \
                  --username "$PGUSER" --output text 2>>"${LOG_FILE:-/dev/null}")" \
      || die "IAM 認証トークンを発行できません（host=${PGHOST} user=${PGUSER}）"
    export PGPASSWORD
    _IAM_TOKEN_AT=$SECONDS
    _IAM_TOKEN_HOST="$PGHOST"
  fi
}

pg_setup() {
  require_cmd psql
  if [[ -n "${PG_SECRET_ID:-}" && "${PG_IAM_AUTH:-no}" != "yes" ]]; then _auth_from_secret; fi
  require_var PGHOST PGPORT PGDATABASE PGUSER
  local v
  for v in PGSSLMODE PGSSLROOTCERT; do
    if [[ -z "${!v:-}" ]]; then unset "$v"; else export "${v?}"; fi
  done
  export PGHOST PGPORT PGDATABASE PGUSER
  export PGAPPNAME="${PGAPPNAME:-aurora-config-collector}"
  export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-10}"
  # 取得は参照のみ。誤って更新しないよう読み取り専用トランザクションで実行
  export PGOPTIONS="${PGOPTIONS:-} -c default_transaction_read_only=on -c statement_timeout=${STATEMENT_TIMEOUT_MS:-600000} -c lock_timeout=${LOCK_TIMEOUT_MS:-30000}"

  case "${PGSSLMODE:-prefer}" in
    verify-ca|verify-full)
      [[ -r "${PGSSLROOTCERT:-}" ]] || die "PGSSLROOTCERT が読めません: ${PGSSLROOTCERT:-（未設定）}
  RDS の CA バンドルを取得して配置してください:
  https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem" ;;
    disable|allow|prefer)
      log_warn "PGSSLMODE=${PGSSLMODE:-prefer}: 通信の暗号化/サーバー証明書検証が保証されません（verify-full を推奨）" ;;
  esac

  if [[ "${PG_IAM_AUTH:-no}" == "yes" ]]; then
    require_cmd aws
    log_info "認証: IAM データベース認証"
  elif [[ -z "${PG_SECRET_ID:-}" ]]; then
    log_info "認証: ~/.pgpass / PGPASSFILE / PGPASSWORD（libpq 既定）"
  fi
}

pg_check_connection() {
  local info
  pg_auth_refresh
  info="$("${PSQL[@]}" -At -d "${1:-$PGDATABASE}" -c \
    "SELECT current_user || ' @ ' || current_database() || '  server=' || coalesce(host(inet_server_addr()), 'local')
            || '  version=' || current_setting('server_version')
            || '  ssl=' || coalesce((SELECT ssl::text FROM pg_stat_ssl WHERE pid = pg_backend_pid()), 'n/a')" 2>&1)" \
    || die "DB に接続できません (host=${PGHOST} port=${PGPORT} db=${1:-$PGDATABASE} user=${PGUSER}): ${info}"
  log_info "接続: ${info}"
}

# 1 値（または 1 列）を取得
pg_val() {
  pg_auth_refresh
  "${PSQL[@]}" -At -d "${2:-$PGDATABASE}" -c "$1"
}

# CSV で保存:  save_csv <出力ファイル> <SQL> [DB名]
save_csv() {
  local dest="$1" sql="$2" db="${3:-$PGDATABASE}"
  local tmp="${dest}.partial" err
  mkdir -p "$(dirname "$dest")"
  pg_auth_refresh
  if err="$("${PSQL[@]}" --csv -d "$db" -c "$sql" 2>&1 >"$tmp")"; then
    if [[ "${CSV_BOM:-no}" == "yes" ]]; then
      { printf '\xEF\xBB\xBF'; cat "$tmp"; } >"${tmp}.bom" && mv -f "${tmp}.bom" "$tmp"
    fi
    _commit "$tmp" "$dest"
  else
    _fail "$tmp" "$dest" "$err"
  fi
}

# テキスト（区切りなし・ヘッダなし）で保存
save_text() {
  local dest="$1" sql="$2" db="${3:-$PGDATABASE}"
  local tmp="${dest}.partial" err
  mkdir -p "$(dirname "$dest")"
  pg_auth_refresh
  if err="$("${PSQL[@]}" -At -d "$db" -c "$sql" 2>&1 >"$tmp")"; then
    _commit "$tmp" "$dest"
  else
    _fail "$tmp" "$dest" "$err"
  fi
}

# 対象 DB の解決（TARGET_DBS: カンマ/空白区切り、ALL で接続可能な全 DB）
resolve_target_dbs() {
  TARGET_DB_LIST=()
  local spec="${TARGET_DBS:-$PGDATABASE}"
  if [[ "$spec" == "ALL" ]]; then
    mapfile -t TARGET_DB_LIST < <(pg_val "SELECT datname FROM pg_database
       WHERE datallowconn AND NOT datistemplate AND datname <> 'rdsadmin'
         AND has_database_privilege(datname, 'CONNECT') ORDER BY 1" 2>>"$LOG_FILE")
  else
    read -r -a TARGET_DB_LIST <<<"${spec//,/ }"
  fi
  (( ${#TARGET_DB_LIST[@]} > 0 )) || die "対象 DB がありません（TARGET_DBS=${spec}）"
  log_info "対象 DB: ${TARGET_DB_LIST[*]}"
}

# スキーマの絞り込み条件（$1: スキーマ名の列式。例 n.nspname）
schema_filter() {
  local col="$1" f list
  f="${col} NOT IN ('pg_catalog', 'information_schema') AND ${col} !~ '^pg_(toast|temp_)'"
  if [[ -n "${TARGET_SCHEMAS:-}" ]]; then
    list="$(tr -s ', ' ',,' <<<"$TARGET_SCHEMAS" | sed 's/^,//; s/,$//')"
    f+=" AND ${col} = ANY (string_to_array($(sql_lit "$list"), ','))"
  fi
  if [[ -n "${EXCLUDE_SCHEMAS:-}" ]]; then
    list="$(tr -s ', ' ',,' <<<"$EXCLUDE_SCHEMAS" | sed 's/^,//; s/,$//')"
    f+=" AND NOT (${col} = ANY (string_to_array($(sql_lit "$list"), ',')))"
  fi
  printf '%s' "$f"
}

# クライアント(pg_dump 等)のメジャー版がサーバー以上か確認
check_client_version() {
  local tool="$1" cli srv
  cli="$("$tool" --version | sed -E 's/.* ([0-9]+)(\.[0-9]+)?.*/\1/')"
  srv="$(pg_val "SELECT current_setting('server_version_num')::int / 10000")" || die "サーバーバージョンを取得できません"
  if (( cli < srv )); then
    die "${tool} のメジャー版 (${cli}) がサーバー (${srv}) より古いため実行できません。PostgreSQL ${srv} 以上のクライアントを使用してください"
  fi
  log_info "${tool} ${cli} / server ${srv}"
}
