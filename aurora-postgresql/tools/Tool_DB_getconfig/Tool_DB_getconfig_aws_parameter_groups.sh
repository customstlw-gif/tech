#!/usr/bin/env bash
# =============================================================================
#  Tool_DB_getconfig_aws_parameter_groups.sh
#  運用コマンド リファレンス 2-6: パラメータグループの設定値（AWS 側）
# -----------------------------------------------------------------------------
#  出力先 : <スクリプト格納先>/<OUTPUT_DIR>/<yyyymmdd>/parameters/aws/
#             parameter_apply_status.tsv          … 再起動待ち（pending-reboot）の確認
#             cluster/<グループ名>/ , instance/<グループ名>/
#                group.json                      … パラメータグループ本体
#                parameters_user.json / .tsv     … ユーザーが変更したパラメータ
#                parameters_all.json             … 全パラメータ（INCLUDE_ALL_PARAMS=yes）
#             specific_parameters.tsv             … PARAM_NAMES に指定したパラメータ
#  使い方 : ./Tool_DB_getconfig_aws_parameter_groups.sh
#           設定は下の「設定」欄を編集するか、同名の環境変数で上書きする
#  必要権限: rds:DescribeDBClusters / DescribeDBInstances / DescribeDBClusterParameterGroups /
#            DescribeDBClusterParameters / DescribeDBParameterGroups / DescribeDBParameters /
#            DescribeEngineDefault*Parameters, sts:GetCallerIdentity
# =============================================================================
set -u
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# -----------------------------------------------------------------------------
# 設定（同名の環境変数が設定されていればそちらを優先）
# -----------------------------------------------------------------------------
AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-ap-northeast-1}}"
AWS_PROFILE="${AWS_PROFILE:-}"              # 空なら既定の認証情報（インスタンスロール等）
CLUSTER_ID="${CLUSTER_ID:-}"                # 例: sample-aurora-cluster

OUTPUT_DIR="${OUTPUT_DIR:-output}"          # 相対パスはスクリプト格納先から
INCLUDE_ALL_PARAMS="${INCLUDE_ALL_PARAMS:-yes}"            # yes: 既定値を含む全パラメータも保存
INCLUDE_ENGINE_DEFAULTS="${INCLUDE_ENGINE_DEFAULTS:-no}"   # yes: エンジン既定値（family 単位）も保存
PARAM_NAMES="${PARAM_NAMES:-}"              # 個別に確認するパラメータ（例: "work_mem max_connections"）
# -----------------------------------------------------------------------------

# shellcheck source=lib/common.sh
. "${BASE_DIR}/lib/common.sh"

init_output "parameters/aws"
aws_setup

PARAM_COLS='[ParameterName,ParameterValue,Source,ApplyType,ApplyMethod,IsModifiable,AllowedValues]'
PARAM_HEADER=$'ParameterName\tParameterValue\tSource\tApplyType\tApplyMethod\tIsModifiable\tAllowedValues'

CLUSTER_PG="$(aws_val rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].DBClusterParameterGroup')"
read -r -a INSTANCE_PGS <<<"$(aws_val rds describe-db-instances --filters "Name=db-cluster-id,Values=${CLUSTER_ID}" \
  --query 'DBInstances[].DBParameterGroups[].DBParameterGroupName' | tr '\t' '\n' | sort -u | tr '\n' ' ')"
log_info "cluster PG=${CLUSTER_PG:-なし} / instance PG=${INSTANCE_PGS[*]:-なし}"

# ---- 適用状況（再起動待ちかどうか） ------------------------------------------------
save_aws_tsv "${OUT_DIR}/parameter_apply_status.tsv" \
  $'Level\tIdentifier\tParameterGroup\tStatus\tIsClusterWriter' \
  rds describe-db-instances --filters "Name=db-cluster-id,Values=${CLUSTER_ID}" \
  --query "DBInstances[].['instance',DBInstanceIdentifier,DBParameterGroups[0].DBParameterGroupName,DBParameterGroups[0].ParameterApplyStatus,'-']"
# クラスターパラメータグループの適用状況（メンバーごと）を追記
tmp="$(mktemp)"
if aws_cli rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" \
     --query "DBClusters[0].DBClusterMembers[].['cluster',DBInstanceIdentifier,'${CLUSTER_PG}',DBClusterParameterGroupStatus,IsClusterWriter]" \
     --output text >"$tmp" 2>>"$LOG_FILE"; then
  [[ -f "${OUT_DIR}/parameter_apply_status.tsv" ]] && cat "$tmp" >>"${OUT_DIR}/parameter_apply_status.tsv"
else
  log_warn "クラスターパラメータグループの適用状況を取得できませんでした"
fi
rm -f "$tmp"

# ---- クラスターパラメータグループ ------------------------------------------------
if [[ -n "$CLUSTER_PG" ]]; then
  d="${OUT_DIR}/cluster/$(safe_name "$CLUSTER_PG")"
  save_aws     "${d}/group.json"           rds describe-db-cluster-parameter-groups --db-cluster-parameter-group-name "$CLUSTER_PG"
  save_aws     "${d}/parameters_user.json" rds describe-db-cluster-parameters --db-cluster-parameter-group-name "$CLUSTER_PG" --source user
  save_aws_tsv "${d}/parameters_user.tsv"  "$PARAM_HEADER" \
               rds describe-db-cluster-parameters --db-cluster-parameter-group-name "$CLUSTER_PG" --source user \
               --query "Parameters[].${PARAM_COLS}"
  if [[ "$INCLUDE_ALL_PARAMS" == "yes" ]]; then
    save_aws   "${d}/parameters_all.json"  rds describe-db-cluster-parameters --db-cluster-parameter-group-name "$CLUSTER_PG"
  fi
fi

# ---- インスタンスパラメータグループ ----------------------------------------------
for pg in "${INSTANCE_PGS[@]}"; do
  d="${OUT_DIR}/instance/$(safe_name "$pg")"
  save_aws     "${d}/group.json"           rds describe-db-parameter-groups --db-parameter-group-name "$pg"
  save_aws     "${d}/parameters_user.json" rds describe-db-parameters --db-parameter-group-name "$pg" --source user
  save_aws_tsv "${d}/parameters_user.tsv"  "$PARAM_HEADER" \
               rds describe-db-parameters --db-parameter-group-name "$pg" --source user \
               --query "Parameters[].${PARAM_COLS}"
  if [[ "$INCLUDE_ALL_PARAMS" == "yes" ]]; then
    save_aws   "${d}/parameters_all.json"  rds describe-db-parameters --db-parameter-group-name "$pg"
  fi
done

# ---- エンジン既定値（任意） ------------------------------------------------------
if [[ "$INCLUDE_ENGINE_DEFAULTS" == "yes" ]]; then
  FAMILY="$(aws_val rds describe-db-cluster-parameter-groups --db-cluster-parameter-group-name "$CLUSTER_PG" \
            --query 'DBClusterParameterGroups[0].DBParameterGroupFamily')"
  if [[ -n "$FAMILY" ]]; then
    save_aws "${OUT_DIR}/engine_defaults/cluster_${FAMILY}.json"  rds describe-engine-default-cluster-parameters --db-parameter-group-family "$FAMILY"
    save_aws "${OUT_DIR}/engine_defaults/instance_${FAMILY}.json" rds describe-engine-default-parameters --db-parameter-group-family "$FAMILY"
  else
    log_warn "パラメータグループファミリーを取得できないため、エンジン既定値はスキップします"
    SKIP_COUNT=$((SKIP_COUNT + 1))
  fi
fi

# ---- 個別パラメータ（任意） ------------------------------------------------------
if [[ -n "$PARAM_NAMES" ]]; then
  dest="${OUT_DIR}/specific_parameters.tsv"
  tmp="${dest}.partial"
  printf 'Level\tParameterGroup\t%s\n' "$PARAM_HEADER" >"$tmp"
  ok=1
  for name in ${PARAM_NAMES//,/ }; do
    q="Parameters[?ParameterName=='${name}'].${PARAM_COLS}"
    if [[ -n "$CLUSTER_PG" ]]; then
      out="$(aws_val rds describe-db-cluster-parameters --db-cluster-parameter-group-name "$CLUSTER_PG" --query "$q")" || ok=0
      [[ -n "$out" ]] && printf 'cluster\t%s\t%s\n' "$CLUSTER_PG" "$out" >>"$tmp"
    fi
    for pg in "${INSTANCE_PGS[@]}"; do
      out="$(aws_val rds describe-db-parameters --db-parameter-group-name "$pg" --query "$q")" || ok=0
      [[ -n "$out" ]] && printf 'instance\t%s\t%s\n' "$pg" "$out" >>"$tmp"
    done
  done
  if (( ok )); then _commit "$tmp" "$dest"; else _fail "$tmp" "$dest" "一部のパラメータを取得できませんでした（ログ参照）"; fi
fi

finish
