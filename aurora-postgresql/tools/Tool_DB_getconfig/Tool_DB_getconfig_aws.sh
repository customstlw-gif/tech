#!/usr/bin/env bash
# =============================================================================
#  Tool_DB_getconfig_aws.sh
#  運用コマンド リファレンス 2-1〜2-3, 2-6: AWS 側の設定を JSON で一括保存
#    2-1 クラスター・インスタンス構成 / 2-2 ネットワーク・周辺構成 /
#    2-3 構成情報のエクスポート（AWS 側） / 2-6 パラメータグループの設定値
# -----------------------------------------------------------------------------
#  出力先 : <スクリプト格納先>/<OUTPUT_DIR>/<yyyymmdd>/aws/
#             cluster/     … クラスター・インスタンス・エンドポイント・保留メンテナンス・エンジン
#             network/     … サブネット・SG・IAM ロール・タグ・グローバル DB・イベント通知・Proxy
#             parameters/  … パラメータグループ
#                parameter_apply_status.tsv        … 再起動待ち（pending-reboot）の確認
#                cluster/<グループ名>/, instance/<グループ名>/
#                   group.json                     … パラメータグループ本体
#                   parameters_user.json / .tsv    … ユーザーが変更したパラメータ
#                   parameters_all.json            … 全パラメータ（INCLUDE_ALL_PARAMS=yes）
#                specific_parameters.tsv           … PARAM_NAMES に指定したパラメータ
#                engine_defaults/                  … エンジン既定値（INCLUDE_ENGINE_DEFAULTS=yes）
#             _diff_from_<前回日付>.txt            … 前回取得分との差分
#  使い方 : ./Tool_DB_getconfig_aws.sh
#           設定は下の「設定」欄を編集するか、同名の環境変数で上書きする
#  必要権限: rds:Describe*, rds:ListTagsForResource, ec2:DescribeSecurityGroups,
#            sts:GetCallerIdentity（すべて参照系）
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
DIFF_WITH_PREVIOUS="${DIFF_WITH_PREVIOUS:-yes}"  # yes: 前回取得分（過去日付）との差分を出力

# パラメータグループ（2-6）
INCLUDE_ALL_PARAMS="${INCLUDE_ALL_PARAMS:-yes}"            # yes: 既定値を含む全パラメータも保存
INCLUDE_ENGINE_DEFAULTS="${INCLUDE_ENGINE_DEFAULTS:-no}"   # yes: エンジン既定値（family 単位）も保存
PARAM_NAMES="${PARAM_NAMES:-}"              # 個別に確認するパラメータ（例: "work_mem max_connections"）
# -----------------------------------------------------------------------------

# shellcheck source=lib/Tool_DB_common.sh
. "${BASE_DIR}/lib/Tool_DB_common.sh"

init_output "aws"
aws_setup

D_CLUSTER="${OUT_DIR}/cluster"
D_NETWORK="${OUT_DIR}/network"
D_PARAM="${OUT_DIR}/parameters"

# ---- 構成から各リソース名を取得 -------------------------------------------------
CLUSTER_ARN="$(aws_val rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].DBClusterArn')"
ENGINE="$(aws_val rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].Engine')"
ENGINE_VERSION="$(aws_val rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].EngineVersion')"
CLUSTER_PG="$(aws_val rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].DBClusterParameterGroup')"
SUBNET_GROUP="$(aws_val rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].DBSubnetGroup')"
read -r -a SG_IDS <<<"$(aws_val rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" \
  --query 'DBClusters[0].VpcSecurityGroups[].VpcSecurityGroupId')"
read -r -a INSTANCE_IDS <<<"$(aws_val rds describe-db-instances --filters "Name=db-cluster-id,Values=${CLUSTER_ID}" \
  --query 'DBInstances[].DBInstanceIdentifier')"
read -r -a INSTANCE_PGS <<<"$(aws_val rds describe-db-instances --filters "Name=db-cluster-id,Values=${CLUSTER_ID}" \
  --query 'DBInstances[].DBParameterGroups[].DBParameterGroupName' | tr '\t' '\n' | sort -u | tr '\n' ' ')"

log_info "engine=${ENGINE} ${ENGINE_VERSION} / instances=${INSTANCE_IDS[*]:-なし} / cluster PG=${CLUSTER_PG} / instance PG=${INSTANCE_PGS[*]:-なし}"

# ---- 2-1. クラスター・インスタンス構成 ------------------------------------------
save_aws "${D_CLUSTER}/cluster.json"            rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID"
save_aws "${D_CLUSTER}/instances.json"          rds describe-db-instances --filters "Name=db-cluster-id,Values=${CLUSTER_ID}"
save_aws "${D_CLUSTER}/endpoints.json"          rds describe-db-cluster-endpoints --db-cluster-identifier "$CLUSTER_ID"
save_aws "${D_CLUSTER}/pending_maintenance_cluster.json" \
  rds describe-pending-maintenance-actions --filters "Name=db-cluster-id,Values=${CLUSTER_ARN}"
if (( ${#INSTANCE_IDS[@]} > 0 )); then
  ids_csv="$(IFS=,; printf '%s' "${INSTANCE_IDS[*]}")"
  save_aws "${D_CLUSTER}/pending_maintenance_instances.json" \
    rds describe-pending-maintenance-actions --filters "Name=db-instance-id,Values=${ids_csv}"
fi
# 現行エンジンバージョンの情報（アップグレード可能なバージョン ValidUpgradeTarget を含む）
save_aws "${D_CLUSTER}/engine_version.json" \
  rds describe-db-engine-versions --engine "${ENGINE:-aurora-postgresql}" --engine-version "$ENGINE_VERSION"

# ---- 2-2. ネットワーク・周辺構成 ------------------------------------------------
if [[ -n "$SUBNET_GROUP" ]]; then
  save_aws "${D_NETWORK}/subnet_group.json"     rds describe-db-subnet-groups --db-subnet-group-name "$SUBNET_GROUP"
fi
if (( ${#SG_IDS[@]} > 0 )); then
  save_aws "${D_NETWORK}/security_groups.json"  ec2 describe-security-groups --group-ids "${SG_IDS[@]}"
fi
save_aws "${D_NETWORK}/associated_iam_roles.json" \
  rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].AssociatedRoles'
save_aws "${D_NETWORK}/cluster_tags.json"       rds list-tags-for-resource --resource-name "$CLUSTER_ARN"
save_aws "${D_NETWORK}/global_cluster.json" \
  rds describe-global-clusters --filters "Name=db-cluster-id,Values=${CLUSTER_ARN}"
save_aws "${D_NETWORK}/event_subscriptions.json" rds describe-event-subscriptions

# RDS Proxy: このクラスターをターゲットにしているものだけ保存
proxy_found=0
if proxy_list="$(aws_val rds describe-db-proxies --query "DBProxies[?EngineFamily=='POSTGRESQL'].DBProxyName")"; then
  read -r -a PROXIES <<<"$proxy_list"
else
  PROXIES=()
  FAIL_COUNT=$((FAIL_COUNT + 1))
  log_error "失敗: RDS Proxy の一覧を取得できません（rds:DescribeDBProxies の権限を確認してください）"
fi
for p in "${PROXIES[@]}"; do
  n="$(aws_val rds describe-db-proxy-targets --db-proxy-name "$p" \
        --query "length(Targets[?RdsResourceId=='${CLUSTER_ID}' || TrackedClusterId=='${CLUSTER_ID}'])")" || n=0
  if [[ "${n:-0}" =~ ^[0-9]+$ ]] && (( n > 0 )); then
    proxy_found=1
    fn="$(safe_name "$p")"
    save_aws "${D_NETWORK}/proxy/${fn}.json"               rds describe-db-proxies --db-proxy-name "$p"
    save_aws "${D_NETWORK}/proxy/${fn}_targets.json"       rds describe-db-proxy-targets --db-proxy-name "$p"
    save_aws "${D_NETWORK}/proxy/${fn}_target_groups.json" rds describe-db-proxy-target-groups --db-proxy-name "$p"
  fi
done
(( proxy_found == 0 )) && log_info "RDS Proxy: このクラスターをターゲットとする Proxy はありません"

# ---- 2-3, 2-6. パラメータグループ（変更したパラメータ・全パラメータ・適用状況） -----
PARAM_COLS='[ParameterName,ParameterValue,Source,ApplyType,ApplyMethod,IsModifiable,AllowedValues]'
PARAM_HEADER=$'ParameterName\tParameterValue\tSource\tApplyType\tApplyMethod\tIsModifiable\tAllowedValues'

# ---- 適用状況（再起動待ちかどうか） ------------------------------------------------
save_aws_tsv "${D_PARAM}/parameter_apply_status.tsv" \
  $'Level\tIdentifier\tParameterGroup\tStatus\tIsClusterWriter' \
  rds describe-db-instances --filters "Name=db-cluster-id,Values=${CLUSTER_ID}" \
  --query "DBInstances[].['instance',DBInstanceIdentifier,DBParameterGroups[0].DBParameterGroupName,DBParameterGroups[0].ParameterApplyStatus,'-']"
# クラスターパラメータグループの適用状況（メンバーごと）を追記
tmp="$(mktemp)"
if aws_cli rds describe-db-clusters --db-cluster-identifier "$CLUSTER_ID" \
     --query "DBClusters[0].DBClusterMembers[].['cluster',DBInstanceIdentifier,'${CLUSTER_PG}',DBClusterParameterGroupStatus,IsClusterWriter]" \
     --output text >"$tmp" 2>>"$LOG_FILE"; then
  [[ -f "${D_PARAM}/parameter_apply_status.tsv" ]] && cat "$tmp" >>"${D_PARAM}/parameter_apply_status.tsv"
else
  log_warn "クラスターパラメータグループの適用状況を取得できませんでした"
fi
rm -f "$tmp"

# ---- クラスターパラメータグループ ------------------------------------------------
if [[ -n "$CLUSTER_PG" ]]; then
  d="${D_PARAM}/cluster/$(safe_name "$CLUSTER_PG")"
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
  d="${D_PARAM}/instance/$(safe_name "$pg")"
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
    save_aws "${D_PARAM}/engine_defaults/cluster_${FAMILY}.json"  rds describe-engine-default-cluster-parameters --db-parameter-group-family "$FAMILY"
    save_aws "${D_PARAM}/engine_defaults/instance_${FAMILY}.json" rds describe-engine-default-parameters --db-parameter-group-family "$FAMILY"
  else
    log_warn "パラメータグループファミリーを取得できないため、エンジン既定値はスキップします"
    SKIP_COUNT=$((SKIP_COUNT + 1))
  fi
fi

# ---- 個別パラメータ（任意） ------------------------------------------------------
if [[ -n "$PARAM_NAMES" ]]; then
  dest="${D_PARAM}/specific_parameters.tsv"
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

# ---- 前回取得分との差分 ----------------------------------------------------------
if [[ "$DIFF_WITH_PREVIOUS" == "yes" ]]; then
  prev=""
  for d in "$OUT_BASE"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]; do
    [[ -d "${d}/aws" ]] || continue
    b="$(basename "$d")"
    [[ "$b" < "$RUN_DATE" ]] && prev="$b"
  done
  if [[ -z "$prev" ]]; then
    log_info "差分: 比較対象となる過去の取得分がありません"
  else
    diff_file="${OUT_DIR}/_diff_from_${prev}.txt"
    # 取得のたびに変わる項目は比較対象外
    jq_norm='walk(if type == "object" then del(.LatestRestorableTime, .EarliestRestorableTime) else . end)'
    use_jq=0; command -v jq >/dev/null 2>&1 && use_jq=1
    changed=0
    {
      echo "# 差分: ${prev} -> ${RUN_DATE}  (${CLUSTER_ID})"
      (( use_jq == 0 )) && echo "# jq が無いため整形なしで比較しています"
      while IFS= read -r -d '' f; do
        rel="${f#"$OUT_DIR"/}"
        old="${OUT_BASE}/${prev}/aws/${rel}"
        if [[ ! -f "$old" ]]; then echo "## 追加: ${rel}"; changed=$((changed + 1)); continue; fi
        if (( use_jq )); then
          out="$(diff -u --label "${prev}/${rel}" --label "${RUN_DATE}/${rel}" \
                  <(jq -S "$jq_norm" "$old") <(jq -S "$jq_norm" "$f"))"
        else
          out="$(diff -u "$old" "$f")"
        fi
        if [[ -n "$out" ]]; then echo "## 変更: ${rel}"; echo "$out"; changed=$((changed + 1)); fi
      done < <(find "$OUT_DIR" -name '*.json' -type f -print0 | sort -z)
      while IFS= read -r -d '' f; do
        rel="${f#"${OUT_BASE}/${prev}/aws/"}"
        [[ -f "${OUT_DIR}/${rel}" ]] || { echo "## 削除: ${rel}"; changed=$((changed + 1)); }
      done < <(find "${OUT_BASE}/${prev}/aws" -name '*.json' -type f -print0 | sort -z)
      echo "# 変更ファイル数: ${changed}"
    } >"$diff_file"
    log_info "差分: $(_rel "$diff_file")（$(tail -1 "$diff_file" | sed 's/^# //')）"
  fi
fi

finish
