#!/usr/bin/env bash
# =====================================================================
# Tool_DB_struct_snapshot.sh : DB の構造（＋任意で件数）をディレクトリに保存する
#                              バックアップ／リストアの前後で取得し、diff -r で比較する
#
# 使い方
#   スキーマ単位 : Tool_DB_struct_snapshot.sh -m schema -s RE -o DIR [-r] [-p on] [-W]
#   指定 DB のみ : Tool_DB_struct_snapshot.sh -m db -d DB     -o DIR [-r] [-c] [-s RE] [-W]
#   AWS 復元     : Tool_DB_struct_snapshot.sh -m aws          -o DIR [-r] [-W]
#
#   -m schema  スキーマ単位（pg_dump -n / pg_restore の前後比較）
#              接続先 DB（-d / PGDATABASE）の -s で指定したスキーマが対象。所有者・ACL は既定で比較しない（-p off）
#   -m db      指定した DB のみ（-d または PGDATABASE で指定した 1 つの DB の全スキーマ。-s で絞り込み可）
#              所有者・ACL も比較（-p on）。-c を付けるとクラスタ単位の情報も取得
#   -m aws     AWS のバックアップ（スナップショット／PITR／AWS Backup）からの復元の前後比較
#              クラスタ内の全 DB（rdsadmin・テンプレートを除く）＋クラスタ単位の情報。所有者・ACL も比較（-p on）
#   -o DIR     出力先（必須）
#   -s RE      対象スキーマの正規表現（-m schema では必須。例: '^sample_schema$'）
#   -d DB      接続先 DB（省略時は PGDATABASE。-m aws では一覧取得用の接続先）
#   -r         テーブル単位・インデックス単位の件数と、シーケンスの現在値も取得
#              （count(*) / シーケンスの読み取りを実行。対象テーブル・シーケンスの SELECT 権限が必要）
#              取得できないもの（権限不足・ロック待ち 30 秒超など）は status 列を ERROR にして次へ進む。
#              未作成データのマテビュー（WITH NO DATA / REFRESH 未実行）は SKIP
#   -p on|off  所有者・ACL を出力するか（各モードの既定値を上書き）
#   -W         パスワードをプロンプトで入力し、PGPASSWORD に設定して実行（対話端末のみ）
#   -a / -c    （上級者向け）-m を使わずに、全 DB／クラスタ単位の取得を個別に指定
#
#   接続先は libpq 環境変数（PGHOST / PGPORT / PGUSER / PGSSLMODE / PGSSLROOTCERT）で指定。
#   パスワードは -W ＞ 環境変数 PGPASSWORD ＞ ~/.pgpass の順。いずれもない場合は入力待ちせずにエラー終了。
#
# 例) スキーマ単位 : PGDATABASE=sample_db ./Tool_DB_struct_snapshot.sh -m schema -s '^sample_schema$' -o before/sample_schema -r
#     指定 DB のみ : ./Tool_DB_struct_snapshot.sh -m db -d sample_db -o before/sample_db -r
#     AWS 復元     : ./Tool_DB_struct_snapshot.sh -m aws -o before_cluster -r
#     比較         : diff -r -x meta.txt before/sample_schema after/sample_schema && echo "一致"
#
# 出力ファイル（DB ごと。-m aws では DB 名のサブディレクトリに出力）
#   ※ 各ファイルの 1 行目は列名のヘッダ（| 区切り。objects_inventory.csv はカンマ区切りの CSV）
#   objects_count.txt      種別ごとのオブジェクト件数
#   objects_list.txt       オブジェクト一覧（差分比較用。定義・コメントは md5）
#   objects_inventory.csv  オブジェクト一覧（閲覧用。定義本文つき）
#   db.txt                 DB 単位（スキーマ外）の情報
#   rowcount.txt           [-r] テーブル単位の件数（count(*)）
#   indexcount.txt         [-r] インデックス単位の件数・有効性
#   sequence.txt           [-r] シーケンス単位の現在値（last_value / is_called）
#   meta.txt               取得日時・接続先（比較対象外）
#   cluster.txt            [-m aws / -c] クラスタ単位の情報（出力先の直下）
#
# 終了コード : 0 = 正常 / 1 = 接続・取得エラーあり / 2 = 引数エラー
# =====================================================================
set -euo pipefail
SQL_DIR=$(cd "$(dirname "$0")" && pwd)   # SQL ファイルはスクリプトと同じフォルダから読む

usage() { sed -n '5,26p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

MODE="" OUT="" SCHEMA_RE="" DB_ARG="" PRIV="" ALL_DB=0 CLUSTER=0 ROWCOUNT=0 ASK_PW=0
while getopts "m:o:s:d:p:racWh" opt; do
  case $opt in
    m) MODE=$OPTARG ;; o) OUT=$OPTARG ;; s) SCHEMA_RE=$OPTARG ;; d) DB_ARG=$OPTARG ;;
    p) PRIV=$OPTARG ;; r) ROWCOUNT=1 ;; a) ALL_DB=1 ;; c) CLUSTER=1 ;; W) ASK_PW=1 ;;
    *) usage ;;
  esac
done
[[ -n $OUT ]] || { echo "ERROR: -o DIR を指定してください" >&2; usage; }

case $MODE in
  schema)
    [[ -n $SCHEMA_RE ]] || { echo "ERROR: -m schema では -s（対象スキーマの正規表現）が必須です" >&2; exit 2; }
    (( ALL_DB == 0 && CLUSTER == 0 )) || { echo "ERROR: -m schema と -a / -c は同時に指定できません" >&2; exit 2; }
    PRIV=${PRIV:-off} ;;
  db)
    [[ -n $DB_ARG || -n ${PGDATABASE:-} ]] || { echo "ERROR: -m db では -d（または PGDATABASE）で DB を指定してください" >&2; exit 2; }
    (( ALL_DB == 0 )) || { echo "ERROR: -m db と -a は同時に指定できません（全 DB は -m aws）" >&2; exit 2; }
    PRIV=${PRIV:-on} ;;
  aws)
    [[ -z $SCHEMA_RE ]] || { echo "ERROR: -m aws ではクラスタ全体が対象のため -s は指定できません" >&2; exit 2; }
    ALL_DB=1; CLUSTER=1; PRIV=${PRIV:-on} ;;
  "") PRIV=${PRIV:-on} ;;
  *)  echo "ERROR: -m は schema / db / aws のいずれかを指定してください" >&2; exit 2 ;;
esac
[[ $PRIV == on || $PRIV == off ]] || { echo "ERROR: -p は on または off を指定してください" >&2; exit 2; }
SCHEMA_RE=${SCHEMA_RE:-.*}
DB=${DB_ARG:-${PGDATABASE:-$(id -un)}}

# ---- パスワード: -W > PGPASSWORD > ~/.pgpass ----
if (( ASK_PW )); then
  [[ -t 0 ]] || { echo "ERROR: -W は対話端末でのみ使用できます（ジョブでは PGPASSWORD か ~/.pgpass を使用）" >&2; exit 2; }
  read -rsp "Password for ${PGUSER:-$(id -un)}: " PGPASSWORD; echo >&2
  export PGPASSWORD
fi

# -w : パスワード入力を待たない（未設定・誤りの場合は即エラー）
PSQL=(psql -X -q -w -At -F'|' -v ON_ERROR_STOP=1)                # 内部処理用（ヘッダなし）
PSQL_OUT=(psql -X -q -w -A -F'|' -P footer=off -v ON_ERROR_STOP=1)  # 結果ファイル用（1 行目に列名のヘッダ、件数行なし）

# ---- 接続確認（認証エラーを分かりやすく表示）----
if ! err=$("${PSQL[@]}" -d "$DB" -c 'SELECT 1' 2>&1 >/dev/null); then
  echo "ERROR: 接続できません: $err" >&2
  if [[ $err == *password* || $err == *authentication* ]]; then
    echo "  パスワードは -W、環境変数 PGPASSWORD、~/.pgpass のいずれかで指定してください" >&2
  fi
  exit 1
fi

RC=0
run_sql() {  # $1 = 出力ファイル, 以降 = psql の引数。失敗してもほかの取得は続け、最後に終了コード 1 を返す
  local out=$1; shift
  if ! "$@" > "$out" 2> "$out.err"; then
    echo "  ERROR: $(basename "$out") の取得に失敗: $(grep -m1 ERROR "$out.err" || head -1 "$out.err")" >&2
    RC=1
  else
    rm -f "$out.err"
  fi
}

rows() {  # ヘッダ行を除いたデータ行数
  local n; n=$(wc -l < "$1" 2>/dev/null || echo 0); (( n > 0 )) && echo $(( n - 1 )) || echo 0
}

check_status() {  # $1 = rowcount.txt / indexcount.txt。最終列 status を確認
  local f=$1 n_err n_skip
  # rowcount.txt / indexcount.txt / sequence.txt の最終列 status を確認
  [[ -s $f ]] || return 0
  n_err=$(grep -c '|ERROR: ' "$f" || true)
  n_skip=$(grep -c '|SKIP: not populated$' "$f" || true)
  if (( n_err > 0 )); then
    echo "  ERROR: $(basename "$f") で ${n_err} 件の取得に失敗（その行の status 列を参照。ほかは取得済み）:" >&2
    grep '|ERROR: ' "$f" | head -5 | sed 's/^/    /' >&2
    RC=1
  fi
  if (( n_skip > 0 )); then
    echo "  INFO : $(basename "$f") で未作成データのマテビュー ${n_skip} 件をスキップ（REFRESH MATERIALIZED VIEW 未実行）" >&2
  fi
}

snap_db() {  # $1 = DB 名, $2 = 出力ディレクトリ
  local db=$1 dir=$2
  local common=(-d "$db" -v schema_re="$SCHEMA_RE" -v priv="$PRIV")
  mkdir -p "$dir"
  run_sql "$dir/objects_count.txt"     "${PSQL_OUT[@]}" "${common[@]}" -v mode=count -f "$SQL_DIR/struct_objects.sql"
  run_sql "$dir/objects_list.txt"      "${PSQL_OUT[@]}" "${common[@]}" -v mode=list  -f "$SQL_DIR/struct_objects.sql"
  run_sql "$dir/objects_inventory.csv" psql -X -q -w --csv -v ON_ERROR_STOP=1 "${common[@]}" -v mode=inventory -v def=on \
                                       -f "$SQL_DIR/struct_objects.sql"
  run_sql "$dir/db.txt"                "${PSQL_OUT[@]}" -d "$db" -v priv="$PRIV" -f "$SQL_DIR/struct_db.sql"
  if (( ROWCOUNT )); then
    run_sql "$dir/rowcount.txt"        "${PSQL_OUT[@]}" -d "$db" -v schema_re="$SCHEMA_RE" -v est=off -f "$SQL_DIR/struct_rowcount.sql"
    run_sql "$dir/indexcount.txt"      "${PSQL_OUT[@]}" -d "$db" -v schema_re="$SCHEMA_RE" -v est=off -f "$SQL_DIR/struct_indexcount.sql"
    run_sql "$dir/sequence.txt"        "${PSQL_OUT[@]}" -d "$db" -v schema_re="$SCHEMA_RE" -f "$SQL_DIR/struct_sequence.sql"
    check_status "$dir/rowcount.txt"   # status 列の ERROR / SKIP を報告（エラーでも次のテーブルへ進んで取得済み）
    check_status "$dir/indexcount.txt"
    check_status "$dir/sequence.txt"
  fi
  "${PSQL_OUT[@]}" -d "$db" -c "SELECT now() AS acquired_at, inet_server_addr() AS server_addr, current_database() AS database,
                                         current_user AS login_user, version() AS version" > "$dir/meta.txt"
  echo "  mode=${MODE:-custom} priv=$PRIV rowcount=$ROWCOUNT schema_re=$SCHEMA_RE" >> "$dir/meta.txt"
  echo "saved: $dir ($(rows "$dir/objects_list.txt") objects$( (( ROWCOUNT )) && echo ", $(rows "$dir/rowcount.txt") tables, $(rows "$dir/sequence.txt") sequences"))"
}

mkdir -p "$OUT"
if (( ALL_DB )); then
  mapfile -t dbs < <("${PSQL[@]}" -d "$DB" -c "SELECT datname FROM pg_database
                                                 WHERE datallowconn AND NOT datistemplate
                                                   AND datname NOT IN ('rdsadmin') ORDER BY 1")
  for db in "${dbs[@]}"; do snap_db "$db" "$OUT/$db"; done
else
  snap_db "$DB" "$OUT"
fi
if (( CLUSTER )); then
  run_sql "$OUT/cluster.txt" "${PSQL_OUT[@]}" -d "$DB" -f "$SQL_DIR/struct_cluster.sql"
  echo "saved: $OUT/cluster.txt"
fi
(( RC == 0 )) || echo "一部の取得に失敗しました（*.err、または rowcount.txt / indexcount.txt / sequence.txt の status 列を確認してください）" >&2
exit $RC
