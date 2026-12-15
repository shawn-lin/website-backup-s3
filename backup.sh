#!/usr/bin/env bash
#
# 網站備份腳本
#   1. 將 APP_DIR 目錄與 MYSQL_DATABASE 資料庫打包成 tar.xz
#   2. 上傳到 AWS S3 Bucket 根目錄
#
# 用法：
#   ./backup.sh                      備份 conf.d/*.conf（略過 example.conf）
#   ./backup.sh conf.d/site-a.conf   備份指定的 conf（可指定多個）
#
# 壓縮檔名稱：<conf 檔名去掉 .conf>_YYYYmmdd_HHMMSS.tar.xz
# 壓縮檔結構：<name>/app/ 與 <name>/database/<MYSQL_DATABASE>.sql

set -euo pipefail

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "$SELF")"
CONF_DIR="$SCRIPT_DIR/conf.d"

WORKDIR=""
cleanup() {
    if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then
        rm -rf "$WORKDIR"
    fi
}

log()  { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { log "WARN: $*" >&2; }
err()  { log "ERROR: $*" >&2; }

# 找出可用的 mysqldump 指令，找不到則回傳非 0
find_dump_cmd() {
    local c
    for c in mysqldump mariadb-dump; do
        if command -v "$c" >/dev/null 2>&1; then
            echo "$c"
            return 0
        fi
    done
    return 1
}

check_deps() {
    local missing=0
    command -v tar >/dev/null 2>&1 || { err "找不到 tar"; missing=1; }
    command -v xz >/dev/null 2>&1 || { err "找不到 xz，請先安裝（apt install xz-utils 或 yum install xz）"; missing=1; }
    command -v aws >/dev/null 2>&1 || { err "找不到 aws cli，請先安裝 AWS CLI"; missing=1; }
    if ! find_dump_cmd >/dev/null; then
        err "找不到 mysqldump，請安裝 mysql-client 或 mariadb-client（apt install mysql-client）"
        missing=1
    fi
    return "$missing"
}

# 處理單一 conf（在獨立的 bash 行程中執行，避免 conf 變數互相污染，也讓 set -e 正常運作）
backup_one() {
    local conf="$1"
    [[ -f "$conf" ]] || { err "找不到設定檔：$conf"; return 1; }

    local name perm
    name="$(basename "$conf")"
    name="${name%.conf}"

    perm="$(stat -c '%a' "$conf")"
    if [[ "${perm: -2}" != "00" ]]; then
        warn "$conf 權限為 $perm，含有密碼與金鑰，建議執行 chmod 600 $conf"
    fi

    # 憑證只從 conf 讀取，先清掉繼承的環境變數
    unset APP_DIR APP_EXCLUDE MYSQL_HOST MYSQL_PORT MYSQL_USERNAME MYSQL_PASSWORD \
          MYSQL_DATABASE AWS_S3_BUCKET AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
          AWS_SESSION_TOKEN AWS_PROFILE AWS_DEFAULT_REGION BACKUP_TMP_DIR || true

    # shellcheck disable=SC1090
    source "$conf"

    # 驗證必填欄位（MYSQL_PASSWORD 允許為空）
    local field missing=0
    for field in APP_DIR MYSQL_USERNAME MYSQL_DATABASE AWS_S3_BUCKET \
                 AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION; do
        if [[ -z "${!field:-}" ]]; then
            err "[$name] 設定檔缺少必填欄位：$field"
            missing=1
        fi
    done
    [[ "$missing" -eq 0 ]] || return 1

    local app_dir="${APP_DIR%/}"
    [[ -n "$app_dir" ]] || app_dir="/"
    if [[ ! -d "$app_dir" ]]; then
        err "[$name] APP_DIR 不是有效目錄：$APP_DIR"
        return 1
    fi

    export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION

    local dump_cmd
    dump_cmd="$(find_dump_cmd)"

    local timestamp archive_name tmp_base
    local workdir
    timestamp="$(date '+%Y%m%d_%H%M%S')"
    archive_name="${name}_${timestamp}.tar.xz"
    tmp_base="${BACKUP_TMP_DIR:-/tmp}"
    [[ -d "$tmp_base" ]] || { err "[$name] BACKUP_TMP_DIR 不存在：$tmp_base"; return 1; }

    umask 077
    workdir="$(mktemp -d "${tmp_base%/}/backup.XXXXXX")"
    WORKDIR="$workdir"
    trap cleanup EXIT

    log "[$name] 開始備份"

    # 1. 匯出資料庫（密碼透過暫存的 defaults-extra-file 傳遞，不出現在命令列）
    local db_dir="$workdir/stage/$name/database"
    local db_file="$db_dir/${MYSQL_DATABASE}.sql"
    mkdir -p "$db_dir"

    local cnf="$workdir/my.cnf"
    {
        echo "[client]"
        echo "user=\"${MYSQL_USERNAME//\\/\\\\}\""
        local pw="${MYSQL_PASSWORD:-}"
        pw="${pw//\\/\\\\}"
        pw="${pw//\"/\\\"}"
        echo "password=\"$pw\""
        [[ -n "${MYSQL_HOST:-}" ]] && echo "host=\"$MYSQL_HOST\""
        [[ -n "${MYSQL_PORT:-}" ]] && echo "port=\"$MYSQL_PORT\""
    } > "$cnf"

    log "[$name] 匯出資料庫：$MYSQL_DATABASE"
    if ! "$dump_cmd" --defaults-extra-file="$cnf" \
            --single-transaction --routines --triggers \
            --default-character-set=utf8mb4 \
            --result-file="$db_file" \
            "$MYSQL_DATABASE"; then
        err "[$name] 資料庫匯出失敗"
        return 1
    fi

    # 2. 打包網站目錄與資料庫匯出檔
    local -a tar_args=(--anchored)
    if [[ -n "${APP_EXCLUDE:-}" ]]; then
        local -a excludes
        local item
        IFS=',' read -r -a excludes <<< "$APP_EXCLUDE"
        # ${arr[@]+...} 寫法讓 bash 4.4 以前的版本在陣列為空時不會因 set -u 報錯
        for item in ${excludes[@]+"${excludes[@]}"}; do
            # 去除前後空白
            item="${item#"${item%%[![:space:]]*}"}"
            item="${item%"${item##*[![:space:]]}"}"
            # 一律視為相對於 APP_DIR 根目錄的路徑：去掉開頭的 ./ 或 /、結尾的 /，再加上 ./
            item="${item#./}"
            item="${item#/}"
            item="${item%/}"
            [[ -n "$item" ]] && tar_args+=("--exclude=./$item")
        done
    fi

    # 替換字串中需跳脫的字元（\ & ,），供 tar --transform 使用
    local esc_name="${name//\\/\\\\}"
    esc_name="${esc_name//&/\\&}"
    esc_name="${esc_name//,/\\,}"

    local archive="$workdir/$archive_name"
    log "[$name] 打包：$app_dir -> $archive_name"
    # tar 輸出經管線交給 xz 壓縮（最高壓縮等級 -9、多執行緒 -T0）。
    # --memlimit-compress 限制記憶體用量（-9 每個執行緒約需 700MB），
    # 超過時 xz 會自動減少執行緒數，避免記憶體不足被系統終止。
    if ! tar -cf - \
            ${tar_args[@]+"${tar_args[@]}"} \
            --transform "s,^\./,${esc_name}/app/," \
            --transform "s,^\.\$,${esc_name}/app," \
            -C "$app_dir" . \
            -C "$workdir/stage" "$name" \
        | xz -9 -T0 --memlimit-compress=50% > "$archive"; then
        err "[$name] 打包失敗"
        return 1
    fi

    # 3. 上傳到 S3 Bucket 根目錄
    log "[$name] 上傳到 s3://$AWS_S3_BUCKET/$archive_name"
    if ! aws s3 cp "$archive" "s3://$AWS_S3_BUCKET/$archive_name" --only-show-errors; then
        err "[$name] 上傳 S3 失敗"
        return 1
    fi

    log "[$name] 完成：s3://$AWS_S3_BUCKET/$archive_name"
}

main() {
    # 子行程模式：只處理單一 conf
    if [[ "${BACKUP_WORKER:-}" == "1" ]]; then
        backup_one "$1"
        return
    fi

    check_deps || exit 1

    local -a confs=()
    if [[ $# -gt 0 ]]; then
        confs=("$@")
    else
        local f
        shopt -s nullglob
        for f in "$CONF_DIR"/*.conf; do
            [[ "$(basename "$f")" == "example.conf" ]] && continue
            confs+=("$f")
        done
        shopt -u nullglob
        if [[ ${#confs[@]} -eq 0 ]]; then
            err "$CONF_DIR 內沒有可用的 .conf 設定檔（example.conf 會被略過）"
            exit 1
        fi
    fi

    local total=${#confs[@]} failed=0 conf
    for conf in "${confs[@]}"; do
        # 每個網站獨立行程，單一失敗不影響其他網站
        if ! BACKUP_WORKER=1 bash "$SELF" "$conf"; then
            failed=$((failed + 1))
        fi
    done

    log "全部完成：成功 $((total - failed))，失敗 $failed（共 $total）"
    [[ "$failed" -eq 0 ]]
}

main "$@"
