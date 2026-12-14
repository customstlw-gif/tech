#!/usr/bin/env bash
# =====================================================================
# struct_snapshot.sh : 構造チェック結果をディレクトリに保存する（前後で取得して diff -r で比較）
#
#   接続先は libpq 環境変数（PGHOST / PGPORT / PGDATABASE / PGUSER / PGSSLMODE）と ~/.pgpass で指定。
#
#   -o DIR   出力先（必須）
#   -s RE    対象スキーマの正規表現（省略時は DB 内の全ユーザスキーマ）
#   -p off   所有者・ACL を出力しない（--no-owner / -x でリストアする場合）
#   -a       全 DB を対象にする（AWS バックアップから復元したクラスタの比較用。DB ごとにサブディレクトリ）
#   -c       クラスタ単位の情報（ロール・DB 一覧・パラメータ）も取得
#
# 例) スキーマ単位 : PGDATABASE=sample_db ./struct_snapshot.sh -o before/sample_schema -s '^sample_schema$' -p off
#     AWS 復元     : ./struct_snapshot.sh -o before_cluster -a -c
#     比較         : diff -r -x meta.txt before/sample_schema after/sample_schema && echo "構造一致"
#
# 出力ファイル: objects_count.txt（種別件数） / objects_list.txt（差分用一覧） /
#               objects_inventory.csv（閲覧用一覧・定義本文つき） / db.txt / [cluster.txt] / meta.txt
# =====================================================================
set -euo pipefail
SQL_DIR=$(cd "$(dirname "$0")" && pwd)   # SQL ファイルはスクリプトと同じフォルダから読む

OUT="" SCHEMA_RE='.*' PRIV=on ALL_DB=0 CLUSTER=0
while getopts "o:s:p:ac" opt; do
  case $opt in
    o) OUT=$OPTARG ;; s) SCHEMA_RE=$OPTARG ;; p) PRIV=$OPTARG ;;
    a) ALL_DB=1 ;; c) CLUSTER=1 ;; *) echo "usage: $0 -o DIR [-s RE] [-p off] [-a] [-c]" >&2; exit 2 ;;
  esac
done
[[ -n $OUT ]] || { echo "-o DIR is required" >&2; exit 2; }

PSQL=(psql -X -q -At -F'|' -v ON_ERROR_STOP=1)

snap_db() {  # $1 = DB 名, $2 = 出力ディレクトリ
  local db=$1 dir=$2
  mkdir -p "$dir"
  "${PSQL[@]}" -d "$db" -v schema_re="$SCHEMA_RE" -v priv="$PRIV" -v mode=count -f "$SQL_DIR/struct_objects.sql" > "$dir/objects_count.txt"
  "${PSQL[@]}" -d "$db" -v schema_re="$SCHEMA_RE" -v priv="$PRIV" -v mode=list  -f "$SQL_DIR/struct_objects.sql" > "$dir/objects_list.txt"
  psql -X -q --csv -v ON_ERROR_STOP=1 -d "$db" -v schema_re="$SCHEMA_RE" -v priv="$PRIV" -v mode=inventory -v def=on \
       -f "$SQL_DIR/struct_objects.sql" > "$dir/objects_inventory.csv"
  "${PSQL[@]}" -d "$db" -v priv="$PRIV" -f "$SQL_DIR/struct_db.sql" > "$dir/db.txt"
  "${PSQL[@]}" -d "$db" -c "SELECT now(), inet_server_addr(), current_database(), current_user, version()" > "$dir/meta.txt"
  echo "saved: $dir ($(wc -l < "$dir/objects_list.txt") objects)"
}

mkdir -p "$OUT"
if (( ALL_DB )); then
  mapfile -t dbs < <("${PSQL[@]}" -c "SELECT datname FROM pg_database
                                       WHERE datallowconn AND NOT datistemplate
                                         AND datname NOT IN ('rdsadmin') ORDER BY 1")
  for db in "${dbs[@]}"; do snap_db "$db" "$OUT/$db"; done
else
  snap_db "${PGDATABASE:-$(id -un)}" "$OUT"
fi
if (( CLUSTER )); then
  "${PSQL[@]}" -f "$SQL_DIR/struct_cluster.sql" > "$OUT/cluster.txt"
  echo "saved: $OUT/cluster.txt"
fi
