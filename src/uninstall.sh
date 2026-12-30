# Uninstalling.

# Remove named leaves only. Administrators may have placed other files alongside them.
remove_xray_files() {
    local dir=$1 file
    shift
    if [[ -L $dir ]]; then rm -f -- "$dir"; return; fi
    [[ -d $dir ]] || return 0
    for file in "$@"; do
        if [[ -L $dir/$file || -f $dir/$file ]]; then rm -f -- "$dir/$file" || return 1; fi
    done
    if ! rmdir -- "$dir" 2>/dev/null; then
        for file in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
            if [[ -e $file || -L $file ]]; then ui_note "保留目录及其中的其他文件：$dir"; return 0; fi
        done
        die "无法移除空目录：$dir"; return 1
    fi
}

remove_private_files() {
    local dir=$1 file log s
    shift
    local -a files=() logs=()
    case $dir in
        "$SELF_DIR")
            for file in "$CORE_BIN" "$SS_BIN"; do
                if ! in_list "$file" "$@"; then files+=("${file##*/}"); fi
            done
            if has_manager_script; then files+=(zxray.sh); fi ;;
        "$DATA_DIR")
            if [[ -d $WEB_DIR && ! -L $WEB_DIR ]]; then rm -rf -- "$WEB_DIR" || return 1; fi
            files=(state.json state.prev.json bbr-original.json ssserver.json ssserver.acl sni-pool.txt
                   nodes.json node-info.txt subscription.txt subscription.b64 update-check.json)
            # A SIGKILL can leave the home screen update check's mktemp and its tag.
            for file in "$dir"/.update-check.*; do
                [[ -f $file && ! -L $file && -O $file && ${file##*/} =~ ^\.update-check\.[a-zA-Z0-9]{8}(\.tag)?$ ]] &&
                    files+=("${file##*/}")
            done ;;
        "$DATA_DIR/log")
            # Older Debian/Ubuntu releases precreated these files even under systemd.
            for s in "${MANAGED_SERVICES[@]}"; do logs+=("$s.log"); done ;;
        "$NGINX_DIR")
            # Nginx makes its own folders below temp when it has to buffer a request.
            if [[ -d $NGINX_DIR/temp && ! -L $NGINX_DIR && ! -L $NGINX_DIR/temp ]]; then rm -rf -- "$NGINX_DIR/temp" || return 1; fi
            files=(nginx.conf)
            logs=(error.log) ;;
        *) return 1 ;;
    esac
    if [[ -d $dir && ! -L $dir ]]; then
        for log in "${logs[@]}"; do
            files+=("$log" "$log.1" "$log.1.gz" "$log.2" "$log.2.gz")
            # Some distributions enable logrotate's default dateext globally.
            for file in "$dir/$log"-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]{,.gz}; do
                [[ -f $file || -L $file ]] && files+=("${file##*/}")
            done
        done
    fi
    remove_xray_files "$dir" "${files[@]}"
}

release_uninstall_packages() {
    local old=$1 pk hash
    local -a pkgs=()
    pk=$(jq -c '.meta.nginx_packages // []' "$old" 2>/dev/null || printf '[]')
    if [[ $pk != '[]' ]]; then
        hash=$(jq -r '.meta.nginx_hash // empty' "$old" 2>/dev/null || true)
        mapfile -t pkgs < <(jq -r '.[]' <<< "$pk")
        if [[ -z $hash ]] || nginx_packages_in_use \
            || ! nginx_hash_matches "$hash" "${pkgs[@]}"; then
            ui_note '保留 Nginx 软件包：仍在使用、状态不明或配置已改动。'
        else
            pkg_remove_safe "${pkgs[@]}" >/dev/null 2>&1 || ui_warn 'Nginx 软件包未能移除，可手动检查。'
        fi
    fi
    release_extra_packages "$old" || true
    return 0
}

remove_managed_units() {
    local s file link
    for s in "${MANAGED_SERVICES[@]}"; do
        file=$SYSTEMD_DIR/$s.service
        is_managed_file "$file" || continue
        link=$SYSTEMD_DIR/multi-user.target.wants/$s.service
        if [[ -L $link && $link -ef $file ]]; then rm -f -- "$link" || return 1; fi
        rm -f -- "$file" || return 1
    done
}

uninstall_has_untracked_files() {
    local -a paths=()
    collect_untracked_files paths
    (( ${#paths[@]} ))
}

uninstall_preflight() {
    local d
    [[ ! -e $STATE && ! -L $STATE && ! -e $TX && ! -L $TX ]] || return 0
    if uninstall_has_untracked_files; then
        TUI_MSG='缺少安装记录，请先核查残留文件。'
        TOP_RC=1
    elif has_manager_script || is_manager_launcher "$QUICK_BIN" || is_manager_launcher "$PUBLIC_XRAY" || is_core_link; then
        return 0
    elif [[ -e $DATA_DIR || -L $DATA_DIR || -e $SELF_DIR || -L $SELF_DIR ||
            -e $CONFIG_DIR || -L $CONFIG_DIR || -e $XRAY_ASSET_DIR || -L $XRAY_ASSET_DIR ]]; then
        TUI_MSG='缺少安装记录，请先核查残留文件。'
        TOP_RC=1
    else
        # Enter the normal locked cleanup path for interrupted pre-install work.
        for d in "$STAGE_BASE".*; do is_stale_stage "$d" && return 0; done
        TUI_MSG='尚未安装，无需卸载。下载的脚本可直接删除。'
        TOP_RC=0
    fi
    if [[ $ACTION == uninstall ]]; then
        if (( TOP_RC )); then
            ui_warn "$TUI_MSG"
            ui_note '请用原安装方式卸载，或先恢复状态文件。'
            ui_code "  $STATE"
        else
            ui_line "$TUI_MSG"
        fi
    fi
    return 1
}

action_uninstall() {
    local own_user=0 user_ids='' p source_count node_count
    local -a progs=() retained=()
    local exe pid
    ui_page '卸载'
    clean_stale_stages || return 1
    if ! state_ok; then
        if uninstall_has_untracked_files; then
            ui_warn '发现残留文件，安装记录缺失、损坏或版本不兼容。'
            ui_note '卸载已停止。请用原版本脚本卸载，或先恢复状态文件：'
            ui_code "  $STATE"
            return 1
        fi
        ui_line '没有检测到本脚本部署的服务。'
        prepare_source_cleanup '' || return 1
        source_count=$(jq 'length' "$STAGE/source-cleanup.json")
        if has_manager_script || is_manager_launcher "$QUICK_BIN" || is_manager_launcher "$PUBLIC_XRAY" || is_core_link || (( source_count > 0 )); then
            ui_rule
            pause_draft_lock || return 1
            if ask_no '删除管理脚本、zxray 命令及已确认的原始脚本？'; then
                resume_draft_lock || return 1
                remove_self_files
                cleanup_source_scripts
                if (( SOURCE_CLEANUP_LEFT )); then ui_warn '管理脚本已删除；部分原始文件保留，见上方路径。'
                else ui_ok '管理脚本及已确认的原始文件已删除。'; fi
                exit 20
            fi
            exit "$RC_QUIET"
        fi
        return 0
    fi
    DRAFT=$STATE
    prepare_source_cleanup "$STATE" || return 1
    source_count=$(jq 'length' "$STAGE/source-cleanup.json")
    ui_hint '将删除托管服务和配置，并撤销脚本管理的系统改动。'
    ui_blank
    if node_count=$(node_list_json | jq -r 'length'); then node_count+=' 条'
    else node_count='清单不可用'; fi
    ui_kv '节点' "$node_count" '删除本机保存的链接和配置'
    while read -r p; do [[ -z $p ]] || progs+=("$(svc_label "$p")"); done <<< "$(wanted_services)"
    ui_kv '服务' "$(join_by '、' "${progs[@]}")"
    ui_kv '系统改动' "$(uninstall_changes)"
    ui_kv '托管脚本' 'zxray 命令和托管安装文件'
    if (( source_count > 0 )); then
        ui_kv '原始脚本' "$source_count 个" '校验通过后一并删除'
        ui_note '校验不符或路径不安全的原始文件保留。'
    else
        ui_note '无可确认的原始脚本记录，旧下载文件需手动清理。'
    fi
    ui_note '重装后还想用相同节点，请先返回主页，在「迁移」中导出。'
    ui_rule
    pause_draft_lock || return 1
    ask_no '确定完整卸载？' || exit "$RC_QUIET"
    local drop_cert=0 cert_note=''
    if [[ -d $CERT_DIR && ! -L $CERT_DIR ]]; then
        if (( ASSUME_YES )); then drop_cert=$FORCE
        else
            ui_blank
            ui_line '域名证书可以保留，重装同一域名时直接使用，不用重新申请。'
            ui_note '同一域名每周最多申请 5 次，删掉后反复重装会用完次数。'
            if ask_no '同时删除域名证书和私钥？选「否」保留。'; then drop_cert=1; fi
        fi
    fi
    resume_draft_lock || return 1
    if [[ $(jq -r '.meta.created_user // 0' "$STATE" 2>/dev/null) == 1 ]]; then
        own_user=1
        user_ids=$(jq -r '.meta.created_user_ids // empty' "$STATE") || return 1
    fi
    cp -f -- "$STATE" "$STAGE/state-old.json"
    STEP_NO=0 STEP_TOTAL=3
    ui_blank
    ui_step '保存快照并停止服务'
    : > "$STEP_LOG"
    tx_begin repair
    stop_owned_services
    # Other local services may use these binaries with entirely separate configs.
    for p in "$XRAY_BIN" "$SS_BIN"; do
        [[ -f $p && ! -L $p ]] || continue
        for exe in /proc/[0-9]*/exe; do
            [[ $exe -ef $p ]] || continue
            retained+=("$p")
            pid=${exe#/proc/}
            ui_note "保留进程 ${pid%/exe} 正在使用的核心：$p"
            if [[ $p == "$CORE_BIN" ]] && is_core_link; then retained+=("$PUBLIC_XRAY"); fi
            break
        done
    done
    ui_step_done

    ui_step '撤销规则与清除托管文件'
    : > "$STEP_LOG"
    fw_remove_recorded "$STATE"
    restore_bbr_original
    if is_managed_file "$SYSCTL_FILE"; then rm -f -- "$SYSCTL_FILE"; fi
    remove_managed_units
    for p in "${MANAGED_PATHS[@]}"; do
        in_list "$p" "${retained[@]}" && continue
        case $p in
            "$SYSTEMD_DIR/"*|"$SELF_DIR"|"$QUICK_BIN") continue ;;
            "$DATA_DIR")
                remove_private_files "$NGINX_DIR" || return 1
                remove_private_files "$DATA_DIR/log" || return 1
                remove_private_files "$DATA_DIR" || return 1
                continue ;;
            "$CONFIG_DIR") remove_xray_files "$p" config.json || return 1; continue ;;
            "$XRAY_ASSET_DIR")
                if in_list "$XRAY_BIN" "${retained[@]}"; then
                    if [[ ! -L $p && ( -f $p/.zxray-full-geo || -L $p/.zxray-full-geo ) ]]; then
                        rm -f -- "$p/.zxray-full-geo" || return 1
                    fi
                    if [[ -d $p || -L $p ]]; then ui_note "保留其他 Xray 进程可能使用的地理规则：$p"; fi
                else
                    remove_xray_files "$p" geoip.dat geosite.dat .zxray-full-geo || return 1
                fi
                continue ;;
            "$SYSCTL_FILE"|"$ROOT/etc/logrotate.d/zxray") is_managed_file "$p" || continue ;;
        esac
        if foreign_command_at "$p"; then continue; fi
        rm -f -- "$p" || return 1
    done
    remove_nginx_runtime 0 || return 1
    svc_reload_units
    for p in "${MANAGED_SERVICES[@]}"; do timeout -k 2 5 systemctl reset-failed "$p" >/dev/null 2>&1 || true; done
    ui_step_done

    ui_step '提交卸载并清理依赖'
    : > "$STEP_LOG"
    # Keep zxray usable through firewall, file and systemd cleanup. Remove the
    # managed entry points as the last rollbackable writes before commit.
    remove_private_files "$SELF_DIR" "${retained[@]}" || return 1
    if is_manager_launcher "$QUICK_BIN"; then rm -f -- "$QUICK_BIN" || return 1; fi
    tx_commit || return 1
    cert_timer_remove || ui_warn '证书续期任务未能删除，请检查 zxray-cert.timer。'
    if (( drop_cert )); then
        if rm -rf -- "$CERT_DIR"; then cert_note='域名证书和私钥已删除。'; else ui_warn "证书目录未能删除：$CERT_DIR"; fi
    elif [[ -d $CERT_DIR/live && ! -L $CERT_DIR ]]; then
        chown -R root:root "$CERT_DIR/live"
        cert_note="域名证书保留在 $CERT_DIR，仅 root 可读。"$'\n''不再使用这个域名时，可以手动删除该目录。'
    fi
    release_uninstall_packages "$STAGE/state-old.json"
    if (( own_user )); then
        remove_service_user "$user_ids" || ui_warn "运行账户或用户组 $SERVICE_USER 的归属已变化，或清理失败，请手动核查。"
    fi
    jq -r '.meta.created_dirs // [] | .[]' "$STAGE/state-old.json" 2>/dev/null | remove_created_dirs
    ui_step_done
    [[ -z $cert_note ]] || ui_note "$cert_note"
    cleanup_source_scripts
    if (( SOURCE_CLEANUP_LEFT )); then ui_warn '卸载完成；部分原始脚本保留，见上方路径。'
    elif (( ${#retained[@]} )); then ui_ok '卸载完成，其他进程使用的核心及相关文件已保留。'
    else ui_ok '卸载完成，托管文件及已确认的原始脚本已清理。'; fi
    ui_note 'curl、jq 等通用工具保留。'
    exit 20
}

uninstall_changes() {
    local -a o=()
    if is_managed_file "$SYSCTL_FILE" || [[ -e $DATA_DIR/bbr-original.json || -L $DATA_DIR/bbr-original.json ]]; then o+=('BBR 设置'); fi
    if [[ $(jq -r '.meta.fw_rules // [] | length' "$STATE") != 0 ]]; then o+=('防火墙规则'); fi
    if [[ $(jq -r '(.meta.nginx_packages // []) + (.meta.extra_packages // []) | length' "$STATE") != 0 ]]; then o+=('安装的软件包'); fi
    if [[ $(jq -r '.meta.created_user // 0' "$STATE") == 1 ]]; then o+=("用户 $SERVICE_USER"); fi
    (( ${#o[@]} )) || o=('无')
    join_by '、' "${o[@]}"
}

has_manager_script() {
    local file=${1:-$SELF_SCRIPT_PATH}
    [[ ( $file != "$SELF_SCRIPT_PATH" || ! -L $SELF_DIR ) && ! -L $file && -f $file ]] &&
        grep -Fxq 'readonly SCRIPT_MARKER="ZXRAY_MANAGER"' "$file"
}

remove_self_files() {
    # Without installation state, only the recognized script and launchers are owned.
    if has_manager_script; then rm -f -- "$SELF_SCRIPT_PATH" || return 1; fi
    if is_manager_launcher "$QUICK_BIN"; then rm -f -- "$QUICK_BIN" || return 1; fi
    if is_core_link || is_manager_launcher "$PUBLIC_XRAY"; then rm -f -- "$PUBLIC_XRAY" || return 1; fi
    rmdir -- "$SELF_DIR" "$DATA_DIR" 2>/dev/null || true
    # Keep the /run lock inode until process exit/reboot: unlinking it breaks flock exclusion.
    return 0
}
