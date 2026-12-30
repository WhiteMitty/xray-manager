# Home page and entry point.

home_build() {
    local installed=0 status='' retry=''
    ui_banner
    if (( ! TUI || UI_H > 14 )); then ui_blank; fi
    if [[ -e $TX || -L $TX ]]; then
        status='有操作进行中或待恢复' retry='检查事务'
    elif state_ok; then
        installed=1 DRAFT=$STATE
    elif [[ -e $STATE || -L $STATE ]]; then
        status='安装记录待核查' retry='检查安装记录'
    fi
    if [[ -n $retry ]]; then
        ui_kv '状态' "$status"
        ui_rule
        tui_item r "$retry" '' '加锁后重新检查'
        tui_item 0 '退出'
        TUI_FOOT='上下键 移动   回车 确认   q 退出'
        TUI_FOOT_PLAIN="r $retry   0 退出"
        return 0
    fi
    select_core_path
    home_status "$installed" || ui_note '状态正在变化，请重新打开查看。'
    ui_rule
    if (( installed )); then
        tui_item 1 '修改配置' '' '查看或调整设置'
        tui_item 2 '分享链接' '' '查看或复制链接'
        tui_item 3 '更新与维护' '' '更新、重启与回滚'
    else
        tui_item 1 '安装' '' '选择部署方案'
        tui_item 2 '分享链接' '' '安装后可用'
        tui_item 3 '更新与维护' '' '安装后可用'
    fi
    tui_item 4 '卸载' '' '移除托管组件'
    if (( installed )); then
        tui_item 5 '迁移' '' '导出全部参数，重装后恢复'
        tui_item 6 '反向代理' '' '内网机器的配置和连接检测'
    else tui_item 5 '迁移' '' '用迁移文本恢复原来的节点'; fi
    tui_item 0 '退出'
    TUI_FOOT='上下键 移动   回车 确认   q 退出'
    TUI_FOOT_PLAIN='1-6 选择   0 退出'
}

on_main_int() {
    (( CHILD_RUNNING )) && return 0
    printf '\n'
    exit 130
}

on_main_exit() {
    stop_update_check
    tui_cursor on
    tty_paste_marks off
    tty_echo "${INPUT_TTY_STATE:-echo}"
}

run_top() {
    stop_update_check
    run_child "$@"
    TOP_RC=$CHILD_RC
    if [[ $ACTION != menu ]] && (( TOP_RC == 42 )); then TOP_RC=1; fi
    TOP_QUIET=0
    if (( TOP_RC == RC_QUIET )); then TOP_RC=0 TOP_QUIET=1; fi
}

after_action() {
    if (( $1 == 20 )); then exit 0; fi
    if (( $1 == RC_RELOAD )); then on_main_exit; exec bash "$SELF_SCRIPT_PATH"; fi
    return 0
}

check_private_dirs() {
    local dir mode
    for dir in "$DATA_DIR" "$SELF_DIR" "$TX" "$CERT_DIR" "$@"; do
        if [[ -L $dir || ( -e $dir && ! -d $dir ) ]]; then
            die "托管目录路径异常：$dir"; return 1
        fi
        [[ -d $dir ]] || continue
        # The manager runs as root; a sourced test can use its own private tree.
        if ! mode=$(stat -c %a -- "$dir" 2>/dev/null); then
            [[ ! -e $dir && ! -L $dir ]] && continue
            die "无法读取托管目录权限：$dir"; return 1
        fi
        if [[ ! -O $dir || ! $mode =~ ^[0-7]{1,4}$ ]] || (( (8#$mode & 0022) != 0 )); then
            die "托管目录的属主或权限异常：$dir" '请确认目录属于运行管理脚本的账号，且组和其他用户不可写。'
            return 1
        fi
    done
    return 0
}

verify_running_script() {
    local file=${1:-$SOURCE_PATH} digest
    [[ -z $SOURCE_DIGEST ]] && return 0
    if [[ -L $file || ! -f $file ]] || ! digest=$(sha256sum < "$file") || [[ $digest != "$SOURCE_DIGEST" ]]; then
        die '正在运行的脚本文件已变化，请退出后重新打开。'
        return 1
    fi
}

prepare_runtime() {
    # A minimal install can need util-linux before its first lock. Validate
    # the management paths before installing any dependencies in either case.
    if have flock; then acquire_lock; fi
    check_private_dirs || exit 1
    verify_running_script || exit 1
    local d resolved
    local -a prefixes=("${ROOT:-/}" "$ROOT/usr")
    for d in "$ROOT/usr/local" "$ROOT/usr/local/"{bin,lib,share,etc}; do
        if [[ -d $d ]]; then
            prefixes+=("$d")
            if [[ -L $d ]]; then
                resolved=$(readlink -f -- "$d") || exit 1
                [[ -z $ROOT || $resolved == "$ROOT"/* ]] || { die "管理目录超出根路径：$d"; exit 1; }
                while [[ $resolved != / && $resolved != "$ROOT" ]]; do
                    prefixes+=("$resolved"); resolved=${resolved%/*}; resolved=${resolved:-/}
                done
            fi
        elif [[ -e $d || -L $d ]]; then
            die "管理路径应为目录：$d"; exit 1
        fi
    done
    trusted_path_entries managed "${prefixes[@]}" || {
        die '无法确认 /usr/local 管理路径的写权限。' \
            '请核查目录属主、ACL 和 staff 组成员。共享写入者无法核实时，请由管理员收回相应目录的组写权限。'
        exit 1
    }
    ensure_deps || exit 1
    if [[ $LOCK_OWNER != "$BASHPID" ]]; then
        acquire_lock
        check_private_dirs || exit 1
        verify_running_script || exit 1
    fi
    SOURCE_RECORD=$(source_script_record "${BASH_SOURCE[0]}" "${SOURCE_DIGEST%% *}" 2>/dev/null) || SOURCE_RECORD=''
    select_core_path
    tx_recover_if_needed
    migrate_state
    select_core_path
    check_state_file
    clean_stale_stages
}

main() {
    local sel=0 key dir
    parse_args "$@" || return 1
    (( EUID == 0 )) || fatal '请用 root 运行（例如 sudo sh xray-manager.sh）。'
    # A non-login su may retain a PATH without administrative utilities.
    for dir in /usr/local/sbin /usr/sbin /sbin; do
        [[ :${PATH-}: == *:"$dir":* ]] || PATH=${PATH:+$PATH:}$dir
    done
    export PATH
    detect_system || exit 1
    input_setup
    ui_setup
    trap 'on_main_int' INT
    trap 'exit 143' TERM HUP
    trap 'on_main_exit' EXIT
    if [[ $ACTION == uninstall ]] && ! uninstall_preflight; then return "$TOP_RC"; fi
    SOURCE_PATH=$(readlink -f -- "${BASH_SOURCE[0]}") || fatal '无法定位当前脚本文件。'
    SOURCE_DIGEST=$(sha256sum < "$SOURCE_PATH") || fatal '无法核对当前脚本内容。'
    case $ACTION in
        install)
            if (( ASSUME_YES )); then run_top action_install_cli; else run_top action_install; fi
            after_action "$TOP_RC"; exit "$TOP_RC" ;;
        update)
            run_top action_update
            after_action "$TOP_RC"; exit "$TOP_RC" ;;
        uninstall) run_top action_uninstall; after_action "$TOP_RC"; exit "$TOP_RC" ;;
        nodes) run_top action_nodes; exit "$TOP_RC" ;;
        export) run_top action_migrate_export; exit "$TOP_RC" ;;
        import) run_top action_migrate_import "$CLI_IMPORT"; exit "$TOP_RC" ;;
        renew-cert) run_top action_renew_cert; exit "$TOP_RC" ;;
    esac

    trap 'TUI_RESIZED=1' WINCH
    check_private_dirs || exit 1
    select_core_path
    if [[ -e $TX || -L $TX ]] || { [[ -e $STATE || -L $STATE ]] && ! state_ok; }; then
        run_top :
        if (( TOP_RC == 42 )); then TUI_MSG='管理锁仍被占用，请稍后重试。'
        elif (( TOP_RC != 0 )); then exit "$TOP_RC"; fi
    fi
    if [[ ! -e $TX && ! -L $TX ]]; then update_check_bg; fi
    ui_flush
    while :; do
        tui_menu home_build "$sel" q
        sel=$TUI_CUR
        case $TUI_KEY in
            q) ui_clear; exit 0 ;;
            ENTER) ;;
            *) continue ;;
        esac
        key=${TUI_IKEYS[$TUI_CUR]}
        if [[ $key == 0 ]]; then ui_clear; exit 0; fi
        if [[ ( $key == 2 || $key == 3 ) && ! -e $STATE && ! -L $STATE && ! -e $TX && ! -L $TX ]]; then
            TUI_MSG='请先完成安装。'
            continue
        fi
        if [[ $key == 4 ]] && ! uninstall_preflight; then continue; fi
        case $key in
            r) run_top : ;;
            1) run_top action_install ;;
            2) run_top action_nodes ;;
            3) run_top action_maintain ;;
            4) run_top action_uninstall ;;
            5) run_top action_migrate ;;
            6) run_top action_reverse ;;
        esac
        after_action "$TOP_RC"
        # Returning from a view needs no prompt. Leave failures visible before redrawing.
        if (( TOP_RC == 0 )) && [[ $key == [2356r] ]]; then continue; fi
        if (( TOP_RC != 130 && ! TOP_QUIET )); then ui_pause; fi
    done
}

if [[ ${BASH_SOURCE[0]:-} == "$0" ]]; then main "$@"; fi
