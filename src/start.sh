#!/bin/sh
# shellcheck shell=bash

readonly SCRIPT_VERSION="0.3.1"
readonly XRAY_MIN_VERSION="26.10.31"
readonly SCHEME_NAMES="reality-raw reality-xhttp reality-split hy2 reality-hy2 ss enc dual triple enc-split"
ACTION=menu ASSUME_YES=0 FORCE=0 CLI_SCHEME='' CLI_CORE_TAG='' CLI_MLDSA=0 CLI_DOMAIN='' CLI_PAGE='' CLI_IMPORT=''

usage() {
    cat <<EOF
Xray Manager v$SCRIPT_VERSION

用法：sh xray-manager.sh [选项]
      zxray [选项]

支持 Debian 和 Ubuntu，需启用 systemd。不加选项时打开主页。

选项：
  --install            安装或修改配置。加 --yes 时使用指定方案和默认参数
  --scheme 方案        选择安装方案（默认 reality-raw），可省略 --install
                       reality-raw  reality-xhttp  reality-split
                       hy2  reality-hy2  ss  enc  dual  triple  enc-split
  --domain 域名        hy2 使用的域名，须已解析到本机且为「仅 DNS」
                       用于 reality-raw、reality-xhttp、triple 时，
                       REALITY 改为偷自己，不再借用其他站点
                       配合 --yes 使用。设置环境变量 CF_Token 时
                       改用 Cloudflare API 验证，不占用 80 端口
  --page 网页          域名上显示的伪装网页，需与 --domain 同用
                       cat、drive、search（默认 cat），或自己的 HTML：
                       /root/index.html、含 index.html 的文件夹、https:// 网址
  --core-version 版本  选择 Xray 版本，可省略 --install
                       默认 latest，可指定 v$XRAY_MIN_VERSION 或更高版本
                       使用 SS-Rust 时仅保存此偏好
  --mldsa65            安装时开启 ML-DSA-65 验证，需与 --yes 同用
                       只选用证书链够长的伪装站点，方案须包含 REALITY
  --update             更新当前方案使用的组件，保留配置
  --update-cores       同 --update（旧命令）
  --renew-cert         检查域名证书，快到期时续期（由定时任务运行）
  --export             输出迁移文本（含私钥和密码），重装后可重建相同节点
  --import 文件        读取迁移文本并重建节点。加 --yes 时跳过预览
  --nodes              查看分享链接。加 --yes 或重定向输出时列出全部链接
  --uninstall          卸载托管组件和配置
                       加 --yes 时保留域名证书，加 --force 时一起删除
  -y, --yes            跳过确认，须同时指定操作（如 --install）
                       覆盖已有安装还需 --force
  --force              跳过确认。用于安装和导入时允许覆盖已有安装，
                       用于卸载时同时删除域名证书
  -V, --version        显示脚本版本
  -h, --help           显示帮助
EOF
}

# Help and version also work through /bin/sh before Bash starts.
cli_known_scheme() (
    for value in $SCHEME_NAMES; do [ "$value" != "$1" ] || return 0; done
    return 1
)

cli_xray_tag_ok() {
    printf '%s\n' "$1" | LC_ALL=C awk -v minimum="$XRAY_MIN_VERSION" '
        NR == 1 && /^v?[0-9]+\.[0-9]+\.[0-9]+$/ {
            sub(/^v/, ""); split($0, v, "[.]"); split(minimum, m, "[.]"); valid=1
            for (i=1; i<=3; i++) {
                if (v[i]+0 > m[i]+0) break
                if (v[i]+0 < m[i]+0) {too_old=1; break}
            }
        }
        END {if (NR != 1 || !valid) exit 1; if (too_old) exit 2}'
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case $1 in
            -h|--help) usage; exit 0 ;;
            -V|--version) printf 'Xray Manager v%s\n' "$SCRIPT_VERSION"; exit 0 ;;
            --install|--update|--update-cores|--uninstall|--nodes|--renew-cert|--export|--import)
                cli_action=${1#--}
                [ "$cli_action" != update-cores ] || cli_action=update
                if [ "$ACTION" != menu ] && [ "$ACTION" != "$cli_action" ]; then
                    printf '不能同时执行 --%s 和 %s。\n' "$ACTION" "$1" >&2; return 1
                fi
                ACTION=$cli_action
                if [ "$ACTION" = import ]; then
                    if [ "$#" -lt 2 ] || [ -z "$2" ]; then printf '%s 缺少文件路径。\n' "$1" >&2; return 1; fi
                    CLI_IMPORT=$2; shift
                fi ;;
            --yes|-y) ASSUME_YES=1 ;;
            --force) ASSUME_YES=1 FORCE=1 ;;
            --mldsa65) CLI_MLDSA=1 ;;
            --domain)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then printf '%s 缺少参数。\n' "$1" >&2; return 1; fi
                CLI_DOMAIN=$2; shift ;;
            --page)
                case ${2:-} in
                    cat|drive|search|/*|https://*) CLI_PAGE=$2; shift ;;
                    *) printf '%s\n' '--page 须为 cat、drive、search、/ 开头的路径或 https:// 网址。' >&2; return 1 ;;
                esac ;;
            --scheme|--core-version)
                if [ "$#" -lt 2 ]; then printf '%s 缺少参数。\n' "$1" >&2; return 1; fi
                if [ "$1" = --scheme ]; then
                    cli_known_scheme "$2" || { printf '未知方案：%s\n' "$2" >&2; return 1; }
                    CLI_SCHEME=$2
                elif [ "$2" = latest ]; then CLI_CORE_TAG=latest
                elif cli_xray_tag_ok "$2"; then CLI_CORE_TAG=v${2#v}
                else
                    case $? in
                        2) printf '%s 最低 v%s。\n' "$1" "$XRAY_MIN_VERSION" >&2 ;;
                        *) printf '%s 需要三段版本号，例如 v%s。\n' "$1" "$XRAY_MIN_VERSION" >&2 ;;
                    esac
                    return 1
                fi
                shift ;;
            *) printf '未知参数：%s（--help 查看用法）\n' "$1" >&2; return 1 ;;
        esac
        shift
    done
    if [ -n "$CLI_SCHEME" ] || [ -n "$CLI_CORE_TAG" ]; then
        if [ "$ACTION" != menu ] && [ "$ACTION" != install ]; then
            printf '%s 仅用于安装，不能与 --%s 同用。\n' '--scheme 和 --core-version' "$ACTION" >&2; return 1
        fi
        ACTION=install
    fi
    case $CLI_SCHEME in
        hy2|reality-hy2)
            if [ "$ASSUME_YES" != 1 ] && [ -n "$CLI_DOMAIN$CLI_PAGE" ]; then
                printf '%s\n' '--domain 和 --page 须与 --yes 同用。手动安装时，请在预览页填写。' >&2; return 1
            fi
            if [ "$ASSUME_YES" = 1 ] && [ -z "$CLI_DOMAIN" ]; then
                printf '%s\n' '这个方案需要域名，请加上 --domain 你的域名。' >&2; return 1
            fi ;;
        ''|reality-raw|reality-xhttp|triple)
            if [ -n "$CLI_DOMAIN$CLI_PAGE" ] && { [ "$ACTION" != install ] || [ "$ASSUME_YES" != 1 ] || [ -z "$CLI_DOMAIN" ]; }; then
                printf '%s\n' '--domain 和 --page 须与 --install、--yes 同用，且不能缺少 --domain。' >&2; return 1
            fi
            if [ -n "$CLI_DOMAIN" ] && [ "$CLI_MLDSA" = 1 ]; then
                printf '%s\n' '--mldsa65 不能与 --domain 同用：偷自己的证书放不下这个签名。' >&2; return 1
            fi ;;
        *)
            if [ -n "$CLI_DOMAIN$CLI_PAGE" ]; then
                printf '%s\n' '--domain 和 --page 不能用于这个方案。' >&2; return 1
            fi ;;
    esac
    if [ "$CLI_MLDSA" = 1 ]; then
        if [ "$ACTION" != menu ] && [ "$ACTION" != install ]; then
            printf '%s 仅用于安装，不能与 --%s 同用。\n' '--mldsa65' "$ACTION" >&2; return 1
        fi
        if [ "$ASSUME_YES" != 1 ]; then
            printf '%s\n' '--mldsa65 需与 --yes 同用。手动安装时，请在预览页开启 ML-DSA-65。' >&2; return 1
        fi
        case $CLI_SCHEME in
            hy2|reality-hy2|ss|enc|dual|enc-split) printf '%s\n' '--mldsa65 仅用于借用其他站点的 REALITY 方案。' >&2; return 1 ;;
        esac
        ACTION=install
    fi
    if [ "$FORCE" = 1 ]; then
        case $ACTION in install|import|uninstall) ;; *)
            printf '%s\n' '--force 仅用于安装、导入和卸载。其他操作跳过确认请用 --yes。' >&2; return 1 ;;
        esac
    fi
    if [ "$ASSUME_YES" = 1 ] && [ "$ACTION" = menu ]; then
        printf '%s\n' '--yes 须同时指定操作，例如 --install、--update 或 --uninstall。' >&2; return 1
    fi
    return 0
}

if [ -z "${BASH_VERSION:-}" ]; then
    parse_args "$@" || exit 1
    if [ ! -f "$0" ]; then
        echo "请先把脚本下载为文件，再运行：sh xray-manager.sh" >&2
        exit 1
    fi
    if ! command -v bash >/dev/null 2>&1; then
        echo "仅支持 Debian 和 Ubuntu，需要 Bash 4.4 或更新版本。" >&2
        exit 1
    fi
    exec bash "$0" "$@"
fi
set +o posix

if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
    echo "需要 Bash 4.4 或更新版本。" >&2
    exit 1
fi

case "${BASH_SOURCE[0]:-}" in
    ''|/dev/stdin|/dev/fd/*|/proc/self/fd/*|/proc/[0-9]*/fd/*)
        echo "请先把脚本下载为文件，再运行：sh xray-manager.sh" >&2
        exit 1
        ;;
esac

set -Eeuo pipefail
umask 077
exec 4>&1 5>&2

readonly SCRIPT_MARKER="ZXRAY_MANAGER"
readonly STATE_SCHEMA=5
readonly DEFAULT_BLOCK_DOMAIN=ping0.cc
readonly SERVICE_USER="zxray"
readonly MANAGED_TAG="# Managed by Xray Manager"
readonly RC_QUIET=10 RC_RELOAD=21
# REALITY pads its reply to the size of the site's. With the ML-DSA-65 signature its
# certificate needs 3509 bytes; behind a site that sends less, no client can connect.
# Xray documents the limit as a certificate chain of more than 3500 bytes.
readonly MLDSA_MIN_CHAIN=3500 MLDSA_SPLIT_REPLY=3544 MLDSA_JOINED_REPLY=3662
IFS=' ' read -r -a SCHEMES <<< "$SCHEME_NAMES"
readonly -a SCHEMES

init_paths() {
    ROOT=${1:-}
    DATA_DIR=$ROOT/usr/local/share/zxray
    SELF_DIR=$ROOT/usr/local/lib/zxray
    SELF_SCRIPT_PATH=$SELF_DIR/zxray.sh
    QUICK_BIN=$ROOT/usr/local/bin/zxray
    PUBLIC_XRAY=$ROOT/usr/local/bin/xray
    STATE=$DATA_DIR/state.json
    CONFIG_DIR=$ROOT/usr/local/etc/xray
    CONFIG_FILE=$CONFIG_DIR/config.json
    CORE_BIN=$SELF_DIR/xray
    XRAY_BIN=$CORE_BIN
    LEGACY_CORE_OWNED=0
    XRAY_ASSET_DIR=$ROOT/usr/local/share/xray
    SS_BIN=$SELF_DIR/ssserver
    SS_CONFIG=$DATA_DIR/ssserver.json
    SS_ACL=$DATA_DIR/ssserver.acl
    NGINX_DIR=$DATA_DIR/nginx
    NGINX_RUN=$ROOT/run/zxray-nginx
    WEB_DIR=$DATA_DIR/web
    NODES_JSON=$DATA_DIR/nodes.json
    INFO_FILE=$DATA_DIR/node-info.txt
    SUB_FILE=$DATA_DIR/subscription.txt
    SUB_B64=$DATA_DIR/subscription.b64
    SNI_POOL_FILE=$DATA_DIR/sni-pool.txt
    TX=$ROOT/usr/local/share/zxray-transaction
    STAGE_BASE=$ROOT/usr/local/share/zxray-stage
    # Kept outside DATA_DIR: an undone install must not lose a certificate that was already issued.
    CERT_DIR=$ROOT/usr/local/share/zxray-cert
    LOCK_FILE=$ROOT/run/zxray.lock
    SYSCTL_FILE=$ROOT/etc/sysctl.d/99-zxray-bbr.conf
    SYSTEMD_DIR=$ROOT/etc/systemd/system
    OLD_DATA_DIR=$ROOT/usr/local/share/doudou-xray
    OLD_SELF_SCRIPT=$ROOT/usr/local/lib/doudou/xray_manager.sh
    # Snapshot slots follow this order. tx_load_paths also recognizes the 0.2.x layout.
    # CORE_BIN is already included through SELF_DIR.
    MANAGED_PATHS=(
        "$DATA_DIR" "$SELF_DIR" "$CONFIG_DIR" "$PUBLIC_XRAY" "$XRAY_ASSET_DIR"
        "$SYSTEMD_DIR/xray.service" "$SYSTEMD_DIR/zxray-ss.service" "$SYSTEMD_DIR/zxray-nginx.service"
        "$ROOT/etc/logrotate.d/zxray" "$QUICK_BIN" "$SYSCTL_FILE"
    )
    MANAGED_SERVICES=(xray zxray-ss zxray-nginx)
}
init_paths ''

STAGE='' TX_ACTIVE=0 IN_ROLLBACK=0 KEEP_TX=0 ACTION_PID='' CHILD_RUNNING=0
LOCK_OWNER='' DRAFT_GENERATION='' SOURCE_DIGEST=''
INPUT_FD=0 INPUT_TTY_STATE='' SOURCE_PATH='' DRAFT=''
INPUT_SUPERVISORS=()
SOURCE_RECORD='' SOURCE_CLEANUP_LEFT=0
STEP_NO=0 STEP_TOTAL=0 STEP_OPEN=0 STEP_LOG='' STEP_LABEL='' DIE_SHOWN=0
CHILD_RC=0 SUB_RC=0 TOP_RC=0 TOP_QUIET=0 STATE_READY=0
MODE=new PREVIEW_RESULT=1 PORT_NOTE='' DRAFT_WATCH=0 DRAFT_BASE=''
PREVIEW_NOTES=() CREATED_DIRS=()
SNI_POOL_STAGED=0
UPDATE_BG_PID='' UPDATE_BG_TMP=''
NET_V4='' NET_V6=''
SNI_BEST_MS=0
SITE_NOTE='' SITE_WHY='' SITE_BRIEF='' SCAN_DIR='' REALITY_GAP=''
SCAN_POOL=()
declare -A SITE_CHAIN=() SITE_REPLY=()
PARSE_ERR=''
SERVICE_USER_CREATED=0
NGINX_MODULE_LINE='' NGINX_SUPPORTS_E=0 NGINX_SUPPORTS_KEEPALIVE=0 NGINX_PROBE_ERR=''
USE_XRAY='' USE_XRAY_ASSET='' USE_SS=''
NEW_XRAY=0 NEW_SS=0 GEO_REFRESH=0 FULL_GEO_DIR=''
UI_W=60 UI_H=24 LABEL_W=12 KEY_W=1 UI_UTF8=1
TUI=0 TUI_REVIEW_FIRST=0 TUI_KEY='' TUI_CUR=0 TUI_TOP=0 TUI_HEAD=0 TUI_PREV_OK=0 INPUT_DIRTY=0 STEP_PW=0 TUI_MSG='' TUI_RESIZED=0 TUI_HELP_H=0 TUI_FOOT='' TUI_FOOT_PLAIN=''
UI_BUF_ON=0 SPIN_PID=''
UI_BUF=() TUI_ITEMS=() TUI_IKEYS=() TUI_HELPS=() TUI_PREV=()
C_KEY='' C_GROUP='' C_RULE='' C_DIM='' C_BOLD='' C_GREEN='' C_YELLOW='' C_RED='' C_RESET='' C_TITLE='' C_TITLE_OK='' C_BRAND=''

NGINX_LEGACY_COLLATE=${LC_COLLATE:-}
