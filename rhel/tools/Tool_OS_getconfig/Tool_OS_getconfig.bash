#!/bin/bash
#===============================================================================
# ツール名 : Tool_OS_getconfig.bash
# 概要     : 定義ファイルの指定に従い、RHEL9 サーバの設定情報を取得する
#              [FILE] ファイル/ディレクトリを階層ごとコピー
#                     -> <OUTPUT_DIR>/file_yyyymmdd/<元のフルパス>
#              [FILEOUT] コマンド実行結果を指定ファイル名で出力(存在時は追記)
#                     -> <OUTPUT_DIR>/file_yyyymmdd/<ファイル名>
#                        (絶対パス指定時はそのパス。OUTPUT_DIR 配下に限る)
#              [CMD]  コマンド実行結果を追記
#                     -> <OUTPUT_DIR>/output_cmd_yyyymmdd.txt
#              [CAT]  ファイル内容を cat で追記
#                     -> <OUTPUT_DIR>/output_cat_yyyymmdd.txt
#              [ENV]  取得処理の前に読み込む環境変数定義ファイル / 変数定義
#                     (HULFT・JP1 等のミドルウェアの環境変数を CMD/FILEOUT に反映)
#                     "export 変数名=値" / "変数名=値" の行は変数定義として扱う
# 変数     : [SETTING] で定義した変数を各セクションで {変数名} として参照可能
#              組込変数 : {HOSTNAME} {DATE} {OUTPUT_DIR} {LOG_DIR} {FILE_DIR}
# 使用方法 : Tool_OS_getconfig.bash <定義ファイル> [取得種別]
#              取得種別 : FILE / FILEOUT / CMD / CAT / ALL (大文字小文字不問)
#                         カンマ区切りで複数指定可 (例: FILE,CMD)
#                         省略時は ALL (全種別を取得)
# ログ     : <LOG_DIR>/Tool_OS_getconfig_yyyymmddhhmm.log
#            (LOG_DIR 未指定時は OUTPUT_DIR 配下)
# 戻り値   : 0 = 正常終了
#            1 = 警告終了(取得できなかった項目あり)
#            2 = 異常終了(引数・定義ファイル・出力先の不備など)
# 動作環境 : Red Hat Enterprise Linux 9 系 / bash 5.x
#            全項目を取得するには root での実行を推奨
#===============================================================================

set -u
umask 077   # 取得結果には機密情報が含まれ得るため、実行ユーザのみ参照可とする

readonly TOOL_NAME="Tool_OS_getconfig"
readonly TOOL_VERSION="1.4.0"

#-------------------------------------------------------------------------------
# 実行日時(処理途中で日付をまたいでも出力先が分かれないよう、開始時点で確定)
#-------------------------------------------------------------------------------
START_EPOCH=$(date +%s)
DATE_YMD=$(date +%Y%m%d)
DATE_YMDHM=$(date +%Y%m%d%H%M)
SHORT_HOST=$(hostname -s 2>/dev/null || hostname)
readonly START_EPOCH DATE_YMD DATE_YMDHM SHORT_HOST

#-------------------------------------------------------------------------------
# 設定値(定義ファイルの [SETTING] で上書き)
#-------------------------------------------------------------------------------
OUTPUT_DIR=""
LOG_DIR=""
CMD_TIMEOUT=300     # コマンド1件あたりのタイムアウト秒(0 = 無制限)

#-------------------------------------------------------------------------------
# 内部変数
#-------------------------------------------------------------------------------
DEF_FILE=""
SELECT_ARG="ALL"
DO_FILE=0; DO_FILEOUT=0; DO_CMD=0; DO_CAT=0
LOG_FILE=""
FILE_DIR=""
OUT_CMD=""
OUT_CAT=""
declare -a FILE_LIST=() FILEOUT_LIST=() CMD_LIST=() CAT_LIST=() ENV_LIST=()
declare -a ENV_LOADED=()    # 有効な ENV 項目(記述順) "F:<ファイル>" / "V:<変数定義>"
# 置換用変数({変数名} で参照)。組込変数 + [SETTING] で定義した変数
declare -A SETVARS=([HOSTNAME]="$SHORT_HOST" [DATE]="$DATE_YMD")
readonly RESERVED_VARS=" HOSTNAME DATE FILE_DIR "
declare -a PRE_LOG=()       # ログファイル作成前のメッセージ退避用
declare -a EXPANDED=()
CNT_FILE_OK=0; CNT_FILE_NG=0
CNT_FOUT_OK=0; CNT_FOUT_NG=0
CNT_ENV_OK=0;  CNT_ENV_NG=0
CNT_CMD_OK=0;  CNT_CMD_NG=0
CNT_CAT_OK=0;  CNT_CAT_NG=0

#===============================================================================
# ログ出力
#   log <LEVEL> <message>
#   画面(標準出力)とログファイルの両方に出力する。
#   ログファイル作成前は PRE_LOG に退避し、作成後にまとめて書き出す。
#===============================================================================
log() {
    local level="$1"; shift
    local line
    line=$(printf '%s [%-5s] %s' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$*")
    printf '%s\n' "$line"
    if [[ -n "$LOG_FILE" ]]; then
        printf '%s\n' "$line" >> "$LOG_FILE"
    else
        PRE_LOG+=("$line")
    fi
}
log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@"; }

# 複数行のメッセージ(コマンドのエラー出力など)を1行ずつログへ
log_lines() {
    local level="$1" text="$2" l
    [[ -z "$text" ]] && return 0
    while IFS= read -r l; do
        log "$level" "    ${l}"
    done <<< "$text"
}

usage() {
    cat <<USAGE
使用方法: $(basename "$0") <定義ファイル> [取得種別]
  取得種別 : FILE / FILEOUT / CMD / CAT / ALL (省略時 ALL)
             カンマ区切りで複数指定可 (例: FILE,CMD)
USAGE
}

#===============================================================================
# 取得種別(第2引数)の解析
#===============================================================================
parse_select() {
    local arg="$1" item
    local -a items=()
    arg="${arg// /}"
    if [[ -z "$arg" ]]; then
        return 1
    fi
    IFS=',' read -r -a items <<< "${arg^^}"
    for item in "${items[@]}"; do
        case "$item" in
            ALL)  DO_FILE=1; DO_FILEOUT=1; DO_CMD=1; DO_CAT=1 ;;
            FILE) DO_FILE=1 ;;
            FILEOUT) DO_FILEOUT=1 ;;
            CMD)  DO_CMD=1 ;;
            CAT)  DO_CAT=1 ;;
            *)    return 1 ;;
        esac
    done
    return 0
}

# 選択された取得種別を表示用文字列で返す
selected_names() {
    local -a n=()
    [[ $DO_FILE -eq 1 ]] && n+=("FILE")
    [[ $DO_FILEOUT -eq 1 ]] && n+=("FILEOUT")
    [[ $DO_CMD  -eq 1 ]] && n+=("CMD")
    [[ $DO_CAT  -eq 1 ]] && n+=("CAT")
    local IFS=','
    printf '%s' "${n[*]}"
}

#===============================================================================
# 文字列前後の空白を除去
#===============================================================================
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

#===============================================================================
# 変数置換
#   expand_vars <文字列>
#   {変数名} を SETVARS の値に置換して出力する。
#   ・未定義の変数名はそのまま残す(awk の {print} 等を壊さないため)
#   ・直前が $ または % の場合は置換しない(${VAR} や rpm の %{NAME} を保護)
#   ・置換後の値は再度置換しない
#===============================================================================
expand_vars() {
    local s="$1" out="" pre name post
    while [[ "$s" =~ ^(.*)\{([A-Za-z_][A-Za-z0-9_]*)\}(.*)$ ]]; do
        pre="${BASH_REMATCH[1]}"; name="${BASH_REMATCH[2]}"; post="${BASH_REMATCH[3]}"
        if [[ -n "${SETVARS[$name]+x}" && "$pre" != *\$ && "$pre" != *% ]]; then
            out="${SETVARS[$name]}${post}${out}"
        else
            out="{${name}}${post}${out}"
        fi
        s="$pre"
    done
    printf '%s' "${s}${out}"
}

# 配列の各要素を変数置換する  expand_list <配列名>
expand_list() {
    local -n __arr="$1"
    local i
    for i in "${!__arr[@]}"; do
        __arr[i]=$(expand_vars "${__arr[i]}")
    done
}

#===============================================================================
# [FILEOUT] 行の分解・チェック
#   書式: <ファイル名>,<コマンド>  (最初のカンマで分割)
#   結果は FO_NAME / FO_CMD に格納。不正時は FO_ERR に理由を格納し 1 を返す。
#   ここでは書式のみチェックする。出力先の解決は resolve_fileout で行う。
#===============================================================================
FO_NAME=""; FO_CMD=""; FO_ERR=""; FO_PATH=""
check_fileout() {
    local line="$1" part
    local -a parts=()
    FO_NAME=""; FO_CMD=""; FO_ERR=""
    if [[ "$line" != *,* ]]; then
        FO_ERR="<ファイル名>,<コマンド> の形式で記述してください"
        return 1
    fi
    FO_NAME=$(trim "${line%%,*}")
    FO_CMD=$(trim "${line#*,}")
    if [[ -z "$FO_NAME" || "$FO_NAME" == */ ]]; then
        FO_ERR="ファイル名が指定されていません"
        return 1
    fi
    if [[ -z "$FO_CMD" ]]; then
        FO_ERR="コマンドが指定されていません"
        return 1
    fi
    return 0
}

#===============================================================================
# [FILEOUT] 出力先の解決
#   ファイル名・コマンドの {変数名} を置換し、出力先を FO_PATH に格納する。
#     相対パス : <OUTPUT_DIR>/file_yyyymmdd/<ファイル名>
#     絶対パス : そのパス ({OUTPUT_DIR}/xxx.txt 等)
#   出力先は OUTPUT_DIR 配下に限る。.. を含むファイル名は不可。
#===============================================================================
resolve_fileout() {
    local part path real_path real_out
    local -a parts=()
    FO_PATH=""
    check_fileout "$1" || return 1
    FO_NAME=$(expand_vars "$FO_NAME")
    FO_CMD=$(expand_vars "$FO_CMD")

    IFS='/' read -r -a parts <<< "$FO_NAME"
    for part in "${parts[@]}"; do
        if [[ "$part" == ".." ]]; then
            FO_ERR="ファイル名に .. は使用できません (${FO_NAME})"
            return 1
        fi
    done

    if [[ "$FO_NAME" == /* ]]; then
        path="$FO_NAME"
    else
        path="${FILE_DIR}/${FO_NAME}"
    fi
    real_path=$(realpath -m -- "$path")
    real_out=$(realpath -m -- "$OUTPUT_DIR")
    if [[ "$real_path" != "${real_out}/"* ]]; then
        FO_ERR="出力先が OUTPUT_DIR (${OUTPUT_DIR}) の外を指しています (${FO_NAME})"
        return 1
    fi
    FO_PATH="$real_path"
    return 0
}

#===============================================================================
# コマンド実行(CMD / FILEOUT 共通)
#   exec_cmd <コマンド>
#   有効な ENV 項目(ファイル読込・変数定義)を記述順に set -a で反映した子シェルで実行し、
#   標準出力・標準エラーを呼出し元の標準出力へ出す。戻り値はコマンドの rc。
#   ※ツール本体の変数を上書きしないよう、環境変数は子シェル内でのみ反映する。
#===============================================================================
exec_cmd() {
    local cmd="$1"
    # shellcheck disable=SC2016
    local runner='set -a
for __env_item in "${@:2}"; do
    case "$__env_item" in
        F:*) . "${__env_item#F:}" > /dev/null 2>&1 ;;
        V:*) eval "${__env_item#V:}" > /dev/null 2>&1 ;;
    esac
done
unset __env_item
set +a
eval "$1"'
    if [[ "$CMD_TIMEOUT" -gt 0 ]]; then
        timeout -k 10 "$CMD_TIMEOUT" bash -c "$runner" _ "$cmd" "${ENV_LOADED[@]}" < /dev/null 2>&1
    else
        bash -c "$runner" _ "$cmd" "${ENV_LOADED[@]}" < /dev/null 2>&1
    fi
}

#===============================================================================
# コマンド rc の判定とログ出力
#   judge_rc <ラベル> <表示文字列> <rc>   戻り値: 0=OK / 1=NG
#===============================================================================
judge_rc() {
    local label="$1" disp="$2" rc="$3"
    if [[ $rc -eq 0 ]]; then
        log_info "${label} OK : ${disp}"
        return 0
    elif [[ $rc -eq 124 || $rc -eq 137 ]] && [[ "$CMD_TIMEOUT" -gt 0 ]]; then
        log_error "${label} NG : ${disp} (タイムアウト ${CMD_TIMEOUT}秒)"
    elif [[ $rc -eq 127 ]]; then
        log_error "${label} NG : ${disp} (コマンドが見つかりません rc=127)"
    else
        log_warn "${label} NG : ${disp} (rc=${rc})"
    fi
    return 1
}

#===============================================================================
# 環境変数定義ファイルの読込確認
#   各ファイルを子シェルで set -a 付きで読み込み、正常に最後まで読めたものを
#   ENV_LOADED に登録する。設定された変数名をログに出力する(値は出力しない)。
#   "export 変数名=値" / "変数名=値" の行は変数定義として構文チェックのうえ登録し、
#   コマンド実行時にファイル読込と合わせて記述順に反映する。
#===============================================================================
load_env_files() {
    local f out err err_file vars
    log_info "---------- [ENV] 環境変数読込 開始 (${#ENV_LIST[@]}件) ----------"
    for f in "${ENV_LIST[@]}"; do
        # 変数定義行 (export 変数名=値 / 変数名=値)
        if [[ "$f" =~ ^(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)= ]]; then
            local assign="${f#export}"
            assign=$(trim "$assign")
            if err=$(bash -n -c "$assign" 2>&1); then
                ENV_LOADED+=("V:${assign}")
                CNT_ENV_OK=$((CNT_ENV_OK + 1))
                log_info "[ENV]  OK : 変数定義 ${BASH_REMATCH[2]} (実行時に展開)"
            else
                log_error "[ENV]  NG : 変数定義の構文が不正です: ${f}"
                log_lines "ERROR" "$err"
                CNT_ENV_NG=$((CNT_ENV_NG + 1))
            fi
            continue
        fi
        if [[ ! -f "$f" ]]; then
            log_warn "[ENV]  NG : ファイルが存在しません: ${f}"
            CNT_ENV_NG=$((CNT_ENV_NG + 1))
            continue
        fi
        if [[ ! -r "$f" ]]; then
            log_error "[ENV]  NG : 読取権限がありません: ${f}"
            CNT_ENV_NG=$((CNT_ENV_NG + 1))
            continue
        fi
        # 読込前後の環境変数名を比較し、追加・変更された変数名を取得する
        # (exit 等で途中終了した場合は __ENV_OK__ が出力されないため NG とする)
        err_file=$(mktemp) || { log_error "[ENV]  一時ファイルを作成できません"; CNT_ENV_NG=$((CNT_ENV_NG + 1)); continue; }
        # shellcheck disable=SC2016
        out=$(bash -c '
            declare -A __old=()
            for __v in $(compgen -e); do __old[$__v]="${!__v}"; done
            set -a
            . "$1" > /dev/null
            set +a
            for __v in $(compgen -e); do
                [[ "${__old[$__v]+x}" == x && "${__old[$__v]}" == "${!__v}" ]] || printf "%s " "$__v"
            done
            printf "__ENV_OK__"
        ' _ "$f" < /dev/null 2> "$err_file")
        err=$(cat -- "$err_file"); rm -f -- "$err_file"
        if [[ "$out" == *__ENV_OK__ ]]; then
            vars=$(trim "${out%__ENV_OK__}")
            ENV_LOADED+=("F:${f}")
            CNT_ENV_OK=$((CNT_ENV_OK + 1))
            log_info "[ENV]  OK : ${f}"
            log_info "    設定された変数: ${vars:-(なし)}"
            if [[ -n "$err" ]]; then
                log_warn "    読込時にエラー出力がありました(内容を確認してください)"
                log_lines "WARN" "$err"
            fi
        else
            log_error "[ENV]  NG : 読込が途中で終了しました(exit 等): ${f}"
            log_lines "ERROR" "$err"
            CNT_ENV_NG=$((CNT_ENV_NG + 1))
        fi
    done
    log_info "---------- [ENV] 環境変数読込 終了 (OK:${CNT_ENV_OK} NG:${CNT_ENV_NG}) ----------"
}

#===============================================================================
# 定義ファイル読込
#===============================================================================
parse_def() {
    local line section="" lineno=0 key val rc=0

    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"            # Windows で編集された CRLF に対応
        line=$(trim "$line")

        # 空行・コメント行(行頭 #)はスキップ
        [[ -z "$line" || "$line" == \#* ]] && continue

        # セクション行
        if [[ "$line" =~ ^\[([A-Za-z_]+)\]$ ]]; then
            section="${BASH_REMATCH[1]^^}"
            case "$section" in
                SETTING|ENV|FILE|FILEOUT|CMD|CAT) ;;
                *)
                    log_error "定義ファイル ${lineno}行目: 不明なセクションです [${BASH_REMATCH[1]}]"
                    rc=1
                    section="__INVALID__"
                    ;;
            esac
            continue
        fi

        case "$section" in
            SETTING)
                if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
                    key="${BASH_REMATCH[1]^^}"
                    val="${BASH_REMATCH[2]}"
                    # 前後の引用符を除去
                    if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then
                        val="${BASH_REMATCH[1]}"
                    fi
                    # 先に定義された変数・組込変数を置換
                    val=$(expand_vars "$val")
                    if [[ "$RESERVED_VARS" == *" ${key} "* ]]; then
                        log_error "定義ファイル ${lineno}行目: ${key} は組込変数のため定義できません"
                        rc=1
                        continue
                    fi
                    case "$key" in
                        OUTPUT_DIR)  OUTPUT_DIR="$val"; SETVARS[OUTPUT_DIR]="$val" ;;
                        LOG_DIR)     LOG_DIR="$val";    SETVARS[LOG_DIR]="$val" ;;
                        CMD_TIMEOUT)
                            if [[ "$val" =~ ^[0-9]+$ ]]; then
                                CMD_TIMEOUT="$val"
                            else
                                log_error "定義ファイル ${lineno}行目: CMD_TIMEOUT は0以上の整数で指定してください [${val}]"
                                rc=1
                            fi
                            ;;
                        *)
                            # ユーザ定義変数
                            SETVARS[$key]="$val"
                            ;;
                    esac
                else
                    log_error "定義ファイル ${lineno}行目: [SETTING] は KEY=VALUE 形式で記述してください [${line}]"
                    rc=1
                fi
                ;;
            ENV)  ENV_LIST+=("$line") ;;
            FILE) FILE_LIST+=("$line") ;;
            FILEOUT)
                if check_fileout "$line"; then   # 書式のみ(出力先は main で解決)
                    FILEOUT_LIST+=("$line")
                else
                    log_error "定義ファイル ${lineno}行目: [FILEOUT] ${FO_ERR} [${line}]"
                    rc=1
                fi
                ;;
            CMD)  CMD_LIST+=("$line") ;;
            CAT)  CAT_LIST+=("$line") ;;
            __INVALID__) ;;   # 不明セクション配下は無視(エラーは出力済み)
            *)
                log_error "定義ファイル ${lineno}行目: セクション外に記述されています [${line}]"
                rc=1
                ;;
        esac
    done < "$DEF_FILE"

    return $rc
}

#===============================================================================
# パス展開(ワイルドカード対応)
#   結果は配列 EXPANDED に格納。該当なしの場合は空配列。
#===============================================================================
expand_path() {
    local pattern="$1" p
    local -a tmp=()
    EXPANDED=()

    # 末尾の / を除去(ルート "/" を除く)
    while [[ "$pattern" != "/" && "$pattern" == */ ]]; do
        pattern="${pattern%/}"
    done

    if [[ "$pattern" == *[\*\?\[]* ]]; then
        # IFS を空にして単語分割を抑止し、グロブ展開のみ行う(空白入りパス対応)
        local IFS=''
        shopt -s nullglob
        # shellcheck disable=SC2206
        tmp=( $pattern )
        shopt -u nullglob
    else
        tmp=( "$pattern" )
    fi

    for p in "${tmp[@]}"; do
        [[ -e "$p" || -L "$p" ]] && EXPANDED+=("$p")
    done
}

#===============================================================================
# ① ファイルコピー
#===============================================================================
collect_files() {
    local entry target err

    log_info "---------- [FILE] ファイルコピー 開始 (${#FILE_LIST[@]}件) ----------"
    log_info "コピー先: ${FILE_DIR}"

    for entry in "${FILE_LIST[@]}"; do
        if [[ "$entry" != /* ]]; then
            log_error "[FILE] 絶対パスで指定してください: ${entry}"
            CNT_FILE_NG=$((CNT_FILE_NG + 1))
            continue
        fi

        expand_path "$entry"
        if [[ ${#EXPANDED[@]} -eq 0 ]]; then
            log_warn "[FILE] 対象が存在しません: ${entry}"
            CNT_FILE_NG=$((CNT_FILE_NG + 1))
            continue
        fi

        for target in "${EXPANDED[@]}"; do
            # -a: 権限・所有者・タイムスタンプ・SELinuxコンテキスト等を保持(ディレクトリは再帰)
            # --parents: 元の階層を保ってコピー
            if err=$(cp -a --parents -- "$target" "${FILE_DIR}/" 2>&1); then
                if [[ -d "$target" && ! -L "$target" ]]; then
                    log_info "[FILE] OK : ${target} (ディレクトリ)"
                else
                    log_info "[FILE] OK : ${target}"
                fi
                CNT_FILE_OK=$((CNT_FILE_OK + 1))
            else
                log_error "[FILE] NG : ${target}"
                log_lines "ERROR" "$err"
                CNT_FILE_NG=$((CNT_FILE_NG + 1))
            fi
        done
    done

    log_info "---------- [FILE] ファイルコピー 終了 (OK:${CNT_FILE_OK} NG:${CNT_FILE_NG}) ----------"
}

#===============================================================================
# ①' コマンド実行結果をファイル名指定で出力 [FILEOUT]
#===============================================================================
collect_fileouts() {
    local entry out_file rc

    log_info "---------- [FILEOUT] コマンド結果ファイル出力 開始 (${#FILEOUT_LIST[@]}件) ----------"
    log_info "出力先: ${FILE_DIR} (絶対パス指定時は OUTPUT_DIR 配下の指定パス)"

    for entry in "${FILEOUT_LIST[@]}"; do
        resolve_fileout "$entry"        # main でチェック済み。FO_PATH/FO_CMD を取得
        out_file="$FO_PATH"

        if [[ -d "$out_file" ]]; then
            log_error "[FILEOUT] NG : 同名のディレクトリが存在します: ${out_file}"
            CNT_FOUT_NG=$((CNT_FOUT_NG + 1))
            continue
        fi
        if ! mkdir -p -- "$(dirname -- "$out_file")" 2>/dev/null; then
            log_error "[FILEOUT] NG : 出力先ディレクトリを作成できません: $(dirname -- "$out_file")"
            CNT_FOUT_NG=$((CNT_FOUT_NG + 1))
            continue
        fi
        [[ -e "$out_file" ]] && log_info "[FILEOUT] 既存ファイルに追記します: ${out_file}"

        exec_cmd "$FO_CMD" >> "$out_file"
        rc=$?

        if judge_rc "[FILEOUT]" "${out_file} <- ${FO_CMD}" "$rc"; then
            CNT_FOUT_OK=$((CNT_FOUT_OK + 1))
        else
            CNT_FOUT_NG=$((CNT_FOUT_NG + 1))
        fi
    done

    log_info "---------- [FILEOUT] コマンド結果ファイル出力 終了 (OK:${CNT_FOUT_OK} NG:${CNT_FOUT_NG}) ----------"
}

#===============================================================================
# ② コマンド実行結果出力
#===============================================================================
collect_cmds() {
    local cmd rc

    log_info "---------- [CMD] コマンド実行 開始 (${#CMD_LIST[@]}件) ----------"
    log_info "出力先: ${OUT_CMD} (タイムアウト: ${CMD_TIMEOUT}秒)"

    for cmd in "${CMD_LIST[@]}"; do
        {
            printf '========== %s ==========\n' "$cmd"
            exec_cmd "$cmd"
            rc=$?
            printf '\n'
        } >> "$OUT_CMD"

        if judge_rc "[CMD] " "$cmd" "$rc"; then
            CNT_CMD_OK=$((CNT_CMD_OK + 1))
        else
            CNT_CMD_NG=$((CNT_CMD_NG + 1))
        fi
    done

    log_info "---------- [CMD] コマンド実行 終了 (OK:${CNT_CMD_OK} NG:${CNT_CMD_NG}) ----------"
}

#===============================================================================
# ③ cat によるファイル内容出力
#===============================================================================
collect_cats() {
    local entry target err

    log_info "---------- [CAT] ファイル内容出力 開始 (${#CAT_LIST[@]}件) ----------"
    log_info "出力先: ${OUT_CAT}"

    for entry in "${CAT_LIST[@]}"; do
        if [[ "$entry" != /* ]]; then
            log_error "[CAT] 絶対パスで指定してください: ${entry}"
            CNT_CAT_NG=$((CNT_CAT_NG + 1))
            continue
        fi

        expand_path "$entry"
        if [[ ${#EXPANDED[@]} -eq 0 ]]; then
            log_warn "[CAT] 対象が存在しません: ${entry}"
            CNT_CAT_NG=$((CNT_CAT_NG + 1))
            continue
        fi

        for target in "${EXPANDED[@]}"; do
            if [[ -d "$target" ]]; then
                log_warn "[CAT] ディレクトリのためスキップします: ${target}"
                CNT_CAT_NG=$((CNT_CAT_NG + 1))
                continue
            fi
            if [[ ! -r "$target" ]]; then
                log_error "[CAT] 読取権限がありません: ${target}"
                CNT_CAT_NG=$((CNT_CAT_NG + 1))
                continue
            fi

            printf '========== %s ==========\n' "$target" >> "$OUT_CAT"
            if err=$(cat -- "$target" 2>&1 >> "$OUT_CAT"); then
                # 末尾に改行が無いファイルでも次の区切りが行頭に来るようにする
                if [[ -s "$target" && -n "$(tail -c 1 -- "$target" 2>/dev/null)" ]]; then
                    printf '\n' >> "$OUT_CAT"
                fi
                printf '\n' >> "$OUT_CAT"
                log_info "[CAT]  OK : ${target}"
                CNT_CAT_OK=$((CNT_CAT_OK + 1))
            else
                printf '\n' >> "$OUT_CAT"
                log_error "[CAT]  NG : ${target}"
                log_lines "ERROR" "$err"
                CNT_CAT_NG=$((CNT_CAT_NG + 1))
            fi
        done
    done

    log_info "---------- [CAT] ファイル内容出力 終了 (OK:${CNT_CAT_OK} NG:${CNT_CAT_NG}) ----------"
}

#===============================================================================
# 取得種別ごとの実行判定
#   run_section <種別名> <選択フラグ> <定義件数> <処理関数>
#===============================================================================
run_section() {
    local name="$1" selected="$2" count="$3" func="$4"
    if [[ "$selected" -ne 1 ]]; then
        log_info "[${name}] 取得種別の指定外のためスキップします"
    elif [[ "$count" -eq 0 ]]; then
        log_info "[${name}] 定義ファイルに対象が定義されていないためスキップします"
    else
        "$func"
    fi
}

#===============================================================================
# メイン処理
#===============================================================================
main() {
    local line dir elapsed total_ng exit_code

    # --- 引数チェック ---
    if [[ $# -lt 1 || $# -gt 2 ]]; then
        usage
        exit 2
    fi
    DEF_FILE="$1"
    [[ $# -eq 2 ]] && SELECT_ARG="$2"
    if ! parse_select "$SELECT_ARG"; then
        echo "ERROR: 取得種別の指定が不正です: ${SELECT_ARG}" >&2
        usage >&2
        exit 2
    fi
    if [[ ! -f "$DEF_FILE" ]]; then
        echo "ERROR: 定義ファイルが存在しません: ${DEF_FILE}" >&2
        exit 2
    fi
    if [[ ! -r "$DEF_FILE" ]]; then
        echo "ERROR: 定義ファイルを読み込めません: ${DEF_FILE}" >&2
        exit 2
    fi
    DEF_FILE=$(readlink -f -- "$DEF_FILE")

    # --- 定義ファイル読込 ---
    if ! parse_def; then
        log_error "定義ファイルに誤りがあるため処理を中止します: ${DEF_FILE}"
        exit 2
    fi

    # --- 出力先チェック ---
    if [[ -z "$OUTPUT_DIR" ]]; then
        log_error "[SETTING] OUTPUT_DIR が定義されていません"
        exit 2
    fi
    OUTPUT_DIR="${OUTPUT_DIR//\{HOSTNAME\}/$SHORT_HOST}"
    LOG_DIR="${LOG_DIR//\{HOSTNAME\}/$SHORT_HOST}"
    [[ -z "$LOG_DIR" ]] && LOG_DIR="$OUTPUT_DIR"
    if [[ "$OUTPUT_DIR" != /* || "$LOG_DIR" != /* ]]; then
        log_error "OUTPUT_DIR / LOG_DIR は絶対パスで指定してください (OUTPUT_DIR=${OUTPUT_DIR} LOG_DIR=${LOG_DIR})"
        exit 2
    fi

    FILE_DIR="${OUTPUT_DIR}/file_${DATE_YMD}"
    SETVARS[OUTPUT_DIR]="$OUTPUT_DIR"
    SETVARS[LOG_DIR]="$LOG_DIR"
    SETVARS[FILE_DIR]="$FILE_DIR"

    # --- 各セクションの {変数名} を置換 ---
    expand_list ENV_LIST
    expand_list FILE_LIST
    expand_list CMD_LIST
    expand_list CAT_LIST

    # --- [FILEOUT] 出力先チェック(OUTPUT_DIR 配下に限る) ---
    local fo_ng=0 entry
    for entry in "${FILEOUT_LIST[@]}"; do
        if ! resolve_fileout "$entry"; then
            log_error "[FILEOUT] ${FO_ERR} [${entry}]"
            fo_ng=1
        fi
    done
    if [[ $fo_ng -ne 0 ]]; then
        log_error "定義ファイルに誤りがあるため処理を中止します: ${DEF_FILE}"
        exit 2
    fi

    OUT_CMD="${OUTPUT_DIR}/output_cmd_${DATE_YMD}.txt"
    OUT_CAT="${OUTPUT_DIR}/output_cat_${DATE_YMD}.txt"

    local -a mk_dirs=("$OUTPUT_DIR" "$LOG_DIR")
    [[ $DO_FILE -eq 1 || $DO_FILEOUT -eq 1 ]] && mk_dirs+=("$FILE_DIR")
    for dir in "${mk_dirs[@]}"; do
        if ! mkdir -p -- "$dir" 2>/dev/null; then
            log_error "ディレクトリを作成できません: ${dir}"
            exit 2
        fi
        if [[ ! -w "$dir" ]]; then
            log_error "ディレクトリに書込権限がありません: ${dir}"
            exit 2
        fi
    done

    # --- ログファイル作成・退避メッセージ書出し ---
    LOG_FILE="${LOG_DIR}/${TOOL_NAME}_${DATE_YMDHM}.log"
    if ! : >> "$LOG_FILE" 2>/dev/null; then
        LOG_FILE=""
        log_error "ログファイルを作成できません: ${LOG_DIR}/${TOOL_NAME}_${DATE_YMDHM}.log"
        exit 2
    fi
    for line in "${PRE_LOG[@]}"; do
        printf '%s\n' "$line" >> "$LOG_FILE"
    done
    PRE_LOG=()

    # --- 開始ログ ---
    log_info "========== ${TOOL_NAME} 開始 (Ver.${TOOL_VERSION}) =========="
    log_info "ホスト名     : $(hostname)"
    log_info "OS           : $(cat /etc/redhat-release 2>/dev/null || echo '不明')"
    log_info "実行ユーザ   : $(id -un) (uid=$(id -u))"
    log_info "定義ファイル : ${DEF_FILE}"
    log_info "出力先       : ${OUTPUT_DIR}"
    log_info "ログファイル : ${LOG_FILE}"
    log_info "取得種別     : $(selected_names) (指定値: ${SELECT_ARG})"
    local k
    for k in $(printf '%s\n' "${!SETVARS[@]}" | sort); do
        log_info "変数         : {${k}} = ${SETVARS[$k]}"
    done
    log_info "定義件数     : ENV=${#ENV_LIST[@]} FILE=${#FILE_LIST[@]} FILEOUT=${#FILEOUT_LIST[@]} CMD=${#CMD_LIST[@]} CAT=${#CAT_LIST[@]}"
    if [[ $(id -u) -ne 0 ]]; then
        log_warn "root 以外で実行しています。権限不足により取得できない項目が発生する可能性があります"
    fi

    # --- 取得処理 ---
    # 環境変数定義ファイルは取得種別に関わらず最初に読み込む(CMD/FILEOUT に反映)
    [[ ${#ENV_LIST[@]} -gt 0 ]] && load_env_files

    run_section FILE    "$DO_FILE"    "${#FILE_LIST[@]}"    collect_files
    run_section FILEOUT "$DO_FILEOUT" "${#FILEOUT_LIST[@]}" collect_fileouts
    run_section CMD  "$DO_CMD"  "${#CMD_LIST[@]}"  collect_cmds
    run_section CAT  "$DO_CAT"  "${#CAT_LIST[@]}"  collect_cats

    # --- 終了処理 ---
    elapsed=$(( $(date +%s) - START_EPOCH ))
    total_ng=$((CNT_ENV_NG + CNT_FILE_NG + CNT_FOUT_NG + CNT_CMD_NG + CNT_CAT_NG))

    log_info "========== 実行結果サマリ =========="
    [[ ${#ENV_LIST[@]} -gt 0 ]] && log_info "[ENV]  OK:${CNT_ENV_OK} NG:${CNT_ENV_NG}"
    if [[ $DO_FILE -eq 1 ]]; then log_info "[FILE] OK:${CNT_FILE_OK} NG:${CNT_FILE_NG}"; else log_info "[FILE] 対象外"; fi
    if [[ $DO_FILEOUT -eq 1 ]]; then log_info "[FILEOUT] OK:${CNT_FOUT_OK} NG:${CNT_FOUT_NG}"; else log_info "[FILEOUT] 対象外"; fi
    if [[ $DO_CMD  -eq 1 ]]; then log_info "[CMD]  OK:${CNT_CMD_OK} NG:${CNT_CMD_NG}";  else log_info "[CMD]  対象外"; fi
    if [[ $DO_CAT  -eq 1 ]]; then log_info "[CAT]  OK:${CNT_CAT_OK} NG:${CNT_CAT_NG}";  else log_info "[CAT]  対象外"; fi
    log_info "処理時間: ${elapsed}秒"

    if [[ $total_ng -eq 0 ]]; then
        exit_code=0
        log_info "========== ${TOOL_NAME} 正常終了 (rc=${exit_code}) =========="
    else
        exit_code=1
        log_warn "========== ${TOOL_NAME} 警告終了 (NG ${total_ng}件 / rc=${exit_code}) =========="
    fi
    exit $exit_code
}

main "$@"
