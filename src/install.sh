# Installing and changing: from the draft to running services.

script_version_of() {
    local version LC_ALL=C ids='[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*'
    has_manager_script "$1" || return 1
    version=$(awk -F'"' '
        $1 == "readonly SCRIPT_VERSION=" {
            if (++seen != 1 || !((NF == 3 && $3 ~ /^[[:blank:]]*$/) || $3 ~ /^[[:blank:]]+#/)) exit 1
            version=$2
        }
        END {if (seen != 1) exit 1; print version}
    ' "$1") || return 1
    [[ $version =~ ^v?[0-9]+(\.[0-9]+)*(-$ids)?(\+$ids)?$ ]] || return 1
    printf '%s' "$version"
}

installed_version() { jq -r ".installed.$1 // empty" "$STATE" 2>/dev/null || true; }

manager_launcher_text() {
    printf '#!/bin/sh\n%s\nexec bash "%s" "$@"\n' "$MANAGED_TAG" "$SELF_SCRIPT_PATH"
}

is_manager_launcher() {
    local LC_ALL=C expected actual='' rc=0
    [[ ! -L $1 && -f $1 && -r $1 ]] || return 1
    expected=$(manager_launcher_text)$'\n'
    # Preflight runs before cmp is installed. A NUL or an extra byte disqualifies the file.
    IFS= read -r -d '' -n "$(( ${#expected} + 1 ))" actual < "$1" || rc=$?
    [[ $rc == 1 && $actual == "$expected" ]]
}

install_logrotate() {
    local file=$ROOT/etc/logrotate.d/zxray
    [[ -d $ROOT/etc/logrotate.d ]] || return 0
    if [[ -e $file || -L $file ]] && ! is_managed_file "$file"; then
        ui_note "保留已有的日志轮转配置：$file"
        return 0
    fi
    if ! needs_nginx; then
        if is_managed_file "$file"; then rm -f -- "$file" || return 1; fi
        return 0
    fi
    atomic_write "$file" 644 <<EOF
$MANAGED_TAG
$NGINX_DIR/error.log {
    su root root
    size 1M
    rotate 2
    missingok
    notifempty
    copytruncate
    compress
}
EOF
}

remove_old_files() {
    remove_xray_files "$CONFIG_DIR" config.json || return 1
    rm -f -- "$SS_CONFIG" "$SS_ACL" || return 1
    if needs_nginx; then
        # Configuration is installed atomically. Keep the active error log and its history.
        if [[ -L $NGINX_DIR ]]; then rm -f -- "$NGINX_DIR" || return 1; fi
        remove_nginx_runtime 1 || return 1
    else
        remove_private_files "$NGINX_DIR" && remove_nginx_runtime 0 || return 1
    fi
    remove_managed_units || return 1
    if ! needs_xray; then
        rm -f -- "$XRAY_BIN" || return 1
        remove_xray_files "$XRAY_ASSET_DIR" geoip.dat geosite.dat .zxray-full-geo || return 1
    fi
    needs_ss_rust || rm -f -- "$SS_BIN" || return 1
    return 0
}

install_files_and_services() {
    local low
    if needs_ss_rust; then core_bind_cap SS-Rust low || return 1
    else core_bind_cap Xray low || return 1; fi
    repair_std_dirs
    ensure_service_user || return 1
    if (( SERVICE_USER_CREATED )); then
        local uid gid
        uid=$(id -u "$SERVICE_USER") && gid=$(id -g "$SERVICE_USER") || return 1
        st_filter --arg ids "$uid:$gid" '.meta.created_user = 1 | .meta.created_user_ids = $ids' || return 1
    fi
    make_dir "$DATA_DIR" "$SELF_DIR" "$(dirname -- "$QUICK_BIN")"
    # Numeric modes keep a setgid bit that a directory took over from /usr/local. Clear it by name.
    chown root:root "$DATA_DIR" "$SELF_DIR"
    chmod u=rwx,go=rx,a-s "$DATA_DIR" "$SELF_DIR"
    if needs_xray; then
        if [[ $USE_XRAY != "$XRAY_BIN" ]]; then install_bin "$USE_XRAY" "$XRAY_BIN"; fi
        install_xray_geodata || return 1
        make_dir "$CONFIG_DIR"
        chown "root:$SERVICE_USER" "$CONFIG_DIR"
        chmod u=rwx,g=rx,o=,a-s "$CONFIG_DIR"
        atomic_install "$STAGE/config.json" "$CONFIG_FILE" 640 '' "root:$SERVICE_USER"
        local pre='' after=''
        web_publish_current || return 1
        if cert_on; then
            local live
            live=$(cert_live_dir "$(st .hy2.domain)")
            cert_grant_access "$(st .hy2.domain)" || return 1
            check_service_access "$XRAY_BIN" "$live/fullchain.pem" "$live/key.pem" || return 1
            if scheme_has_hy2 "$(scheme)"; then pre=$HY2_BUFFER_CMD; fi
            if self_site_on; then
                pre+=${pre:+$'\nExecStartPre='}${WEB_WAIT_CMD/__SOCK__/$NGINX_RUN/site.sock}
                after=zxray-nginx.service
            fi
        fi
        write_service xray "$XRAY_BIN" "run -config $CONFIG_FILE" 'Xray' "$SERVICE_USER" "$low" "XRAY_LOCATION_ASSET=$XRAY_ASSET_DIR" '' '' "$pre" "$after"
        check_service_access "$XRAY_BIN" "$CONFIG_FILE" "$XRAY_ASSET_DIR/geoip.dat" "$XRAY_ASSET_DIR/geosite.dat"
    fi
    if needs_ss_rust; then
        [[ $USE_SS == "$SS_BIN" ]] || install_bin "$USE_SS" "$SS_BIN"
        atomic_install "$STAGE/ssserver.json" "$SS_CONFIG" 640 '' "root:$SERVICE_USER"
        atomic_install "$STAGE/ssserver.acl" "$SS_ACL" 640 '' "root:$SERVICE_USER"
        write_service zxray-ss "$SS_BIN" "-c $SS_CONFIG --acl $SS_ACL" 'Shadowsocks Rust' "$SERVICE_USER" "$low"
        check_service_access "$SS_BIN" "$SS_CONFIG" "$SS_ACL"
    fi
    if needs_nginx; then
        check_private_dirs "$NGINX_DIR" "$NGINX_RUN" || return 1
        make_dir "$NGINX_DIR" "$NGINX_RUN"
        chmod 755 "$NGINX_RUN"
        atomic_install "$STAGE/nginx.conf" "$NGINX_DIR/nginx.conf" 644
        local nginx_service_opts=''
        if (( NGINX_SUPPORTS_E )); then
            nginx_service_opts="-e $NGINX_DIR/error.log "
        fi
        test_nginx_config || return 1
        local nginx_cmd nginx_args
        nginx_cmd=$(command -v nginx)
        nginx_args="${nginx_service_opts}-c $NGINX_DIR/nginx.conf -p $NGINX_DIR/ -g 'daemon off;'"
        write_service zxray-nginx "$nginx_cmd" "$nginx_args" \
            'Xray Manager Nginx' root 0 '' "$NGINX_DIR" zxray-nginx
    fi
}

record_installed_versions() {
    local v
    if needs_xray; then
        v=$(xray_version_of "$XRAY_BIN") || { die '读取已安装的 Xray 版本失败或超时。'; return 1; }
        st_sets .installed.xray "v$v"
    else st_sets .installed.xray ''; fi
    if needs_ss_rust; then
        v=$(ss_version_of "$SS_BIN") || { die '读取已安装的 SS-Rust 版本失败或超时。'; return 1; }
        st_sets .installed.ss "v$v"
    else st_sets .installed.ss ''; fi
}

apply_draft() {
    resume_draft_lock || return 1
    check_foreign_install || return 1
    check_launcher_slot || return 1
    check_service_ownership || return 1
    if [[ -n $CLI_CORE_TAG ]] && needs_ss_rust; then
        ui_note "当前使用 SS-Rust。--core-version 只指定 Xray 版本。"
    fi
    if self_site_on && selinux_enforcing; then
        die 'SELinux 处于强制模式，用不了 Nginx，也就不能偷自己。' '请换成单独的 hy2，或让 REALITY 借用其他站点。'; return 1
    fi
    plan_cores
    STEP_NO=0
    STEP_TOTAL=4
    local dl=0
    if (( NEW_XRAY || NEW_SS || GEO_REFRESH )); then dl=1; STEP_TOTAL=$(( STEP_TOTAL + 1 )); fi
    local ng=0
    if needs_nginx; then ng=1; STEP_TOTAL=$(( STEP_TOTAL + 1 )); fi
    local cert=0
    if cert_needed; then cert=1; STEP_TOTAL=$(( STEP_TOTAL + 1 )); fi

    ui_blank
    if (( dl )); then
        ui_step '下载所需组件'
        : > "$STEP_LOG"
        download_cores
        ui_step_done
    fi

    if (( cert )); then
        ui_step '申请域名证书'
        : > "$STEP_LOG"
        ports_preflight public || return 1
        cert_obtain || return 1
        ui_step_done
    fi

    ui_step '生成并校验配置'
    : > "$STEP_LOG"
    sync_self_site
    finalize_identity "$USE_XRAY"
    web_prepare || return 1
    validate_network_targets
    check_reality_handshake "$USE_XRAY" || return 1
    if needs_xray; then
        render_xray_config "$STAGE/config.json"
        validate_xray_config "$STAGE/config.json"
    fi
    if needs_ss_rust; then
        render_ss_rust "$STAGE/ssserver.json" "$STAGE/ssserver.acl"
        validate_ss_rust "$STAGE/ssserver.json" "$STAGE/ssserver.acl"
    fi
    render_nodes "$STAGE/nodes.ndjson"
    jq -s . "$STAGE/nodes.ndjson" > "$STAGE/nodes.json"
    ports_preflight || return 1
    ui_step_done

    : > "$STEP_LOG"
    (( TX_ACTIVE )) || tx_begin repair
    if (( ng )); then
        ui_step '准备 Nginx'
        : > "$STEP_LOG"
        prepare_nginx
        if self_site_on; then nginx_http_ready || return 1; fi
        render_nginx "$STAGE/nginx.conf"
        ui_step_done
    fi

    ui_step '写入配置并启动服务'
    : > "$STEP_LOG"
    stop_owned_services
    remove_old_files
    install_files_and_services
    configure_bbr
    install_logrotate
    install_self
    [[ -n $(st .installed_at) ]] || st_sets .installed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    st_sets .updated_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    write_node_files
    fw_sync
    start_services
    ui_step_done

    ui_step '检查运行状态'
    : > "$STEP_LOG"
    health_check
    record_installed_versions
    record_created_dirs
    save_prev_state
    atomic_install "$DRAFT" "$STATE" 600
    ui_step_done

    ui_step '提交更改'
    tx_commit
    post_commit_cleanup
    ui_step_done
}

record_created_dirs() {
    (( ${#CREATED_DIRS[@]} )) || return 0
    st_filter --argjson d "$(printf '%s\n' "${CREATED_DIRS[@]}" | jq -R . | jq -cs .)" \
        '.meta.created_dirs = ((.meta.created_dirs // []) + $d | unique)'
}

post_commit_cleanup() {
    if ! needs_nginx; then release_nginx_packages || true; fi
    cert_timer_sync || true
    return 0
}

untracked_private_dir() {
    local dir entry
    for dir in "$DATA_DIR" "$SELF_DIR"; do
        if [[ -L $dir || ( -e $dir && ! -d $dir ) ]]; then printf '%s' "$dir"; return 0; fi
        [[ -d $dir ]] || continue
        [[ -r $dir && -x $dir ]] || { printf '%s' "$dir"; return 0; }
        for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
            [[ -e $entry || -L $entry ]] || continue
            if [[ $entry == "$SELF_SCRIPT_PATH" ]] && has_manager_script; then continue; fi
            printf '%s' "$dir"
            return 0
        done
    done
    return 1
}

collect_untracked_files() {
    local -n result=$1
    local p service
    local -a candidates=("$STATE" "$CONFIG_FILE" "$CORE_BIN" "$SS_BIN" "$SS_CONFIG" "$SS_ACL"
        "$DATA_DIR/state.prev.json" "$OLD_DATA_DIR/state.json" "$NGINX_DIR")
    for service in "${MANAGED_SERVICES[@]}"; do candidates+=("$SYSTEMD_DIR/$service.service"); done
    result=()
    for p in "${candidates[@]}"; do
        if [[ -e $p || -L $p ]]; then result+=("$p"); fi
    done
}

check_foreign_install() {
    local p private script
    local -a present=() unknown=() paths=()
    state_ok && return 0
    if [[ -f $OLD_DATA_DIR/state.json ]]; then
        DIE_SHOWN=1
        ui_err '检测到旧版 Xray Manager。'
        ui_code "  $OLD_DATA_DIR/state.json"
        ui_line '请先用旧版脚本卸载，再运行本脚本：'
        if [[ -f $OLD_SELF_SCRIPT ]]; then ui_code "  bash $OLD_SELF_SCRIPT --uninstall"
        else ui_note '请运行原版本的管理脚本，并选择完整卸载。'; fi
        return 1
    fi
    collect_untracked_files paths
    if private=$(untracked_private_dir); then paths+=("$private"); fi
    for p in "$CONFIG_DIR" "$XRAY_ASSET_DIR"; do
        if [[ -e $p || -L $p ]]; then paths+=("$p"); fi
    done
    for p in "${MANAGED_SERVICES[@]}"; do
        # A Debian SysV script can predate systemd's generated unit.
        script=$ROOT/etc/init.d/$p
        if [[ -e $script || -L $script ]]; then paths+=("$script"); fi
        if svc_exists "$p"; then present+=("$p")
        elif (( $? != 1 )); then unknown+=("$p"); fi
    done
    if (( ${#paths[@]} || ${#present[@]} )); then
        ui_err '发现已有的 Xray 文件、目录或同名服务，已停止安装。'
    elif (( ${#unknown[@]} )); then
        ui_err '无法确认同名服务状态，已停止安装。'
    else
        return 0
    fi
    DIE_SHOWN=1
    for p in "${paths[@]}"; do ui_code "  $p"; done
    for p in "${present[@]}"; do
        in_list "$SYSTEMD_DIR/$p.service" "${paths[@]}" || ui_line "同名服务：$p"
    done
    for p in "${unknown[@]}"; do ui_line "无法查询服务状态：$p"; done
    if (( ${#unknown[@]} )); then ui_note '请检查服务管理器，核实服务状态后重试。'
    else ui_note '请核对上方路径和服务的归属，再处理冲突。'; fi
    return 1
}

source_script_record() {
    local p=$1 d info owner mode identity digest
    [[ $p == /* ]] || p=$PWD/$p
    [[ ! $p =~ [[:cntrl:]] && -f $p && ! -L $p ]] || return 1
    # Reject writable or linked ancestors before resolving the supplied path.
    # A root-owned file in an untrusted directory is not safe to delete later.
    d=$p
    while :; do
        [[ ! -L $d ]] || return 1
        info=$(stat -c '%u:%a' -- "$d" 2>/dev/null) || return 1
        [[ $info =~ ^([0-9]+):([0-7]{3,4})$ ]] || return 1
        owner=${BASH_REMATCH[1]} mode=${BASH_REMATCH[2]}
        (( (owner == 0 || owner == EUID) && (8#$mode & 0022) == 0 )) || return 1
        [[ $d != / ]] || break
        d=$(dirname -- "$d")
    done
    p=$(readlink -f -- "$p") || return 1
    is_managed_path "$p" && return 1
    [[ $p != "$TX" && $p != "$TX"/* && $p != "$STAGE_BASE".* ]] || return 1
    grep -Fxq 'readonly SCRIPT_MARKER="ZXRAY_MANAGER"' "$p" || return 1
    identity=$(stat -c '%d:%i' -- "$p") || return 1
    digest=$(timeout -k 2 5 sha256sum < "$p") || return 1
    digest=${digest%% *}
    [[ $identity =~ ^[0-9]+:[0-9]+$ && $digest =~ ^[0-9a-f]{64}$ ]] || return 1
    [[ -z ${2:-} || $digest == "$2" ]] || return 1
    jq -cn --arg path "$p" --arg sha256 "$digest" --arg identity "$identity" \
        '{path:$path,sha256:$sha256,identity:$identity}'
}

record_source_script() {
    [[ -n $SOURCE_RECORD ]] || return 0
    local p current
    p=$(jq -r '.path' <<< "$SOURCE_RECORD") || return 1
    current=$(source_script_record "$p") || return 0
    [[ $current == "$SOURCE_RECORD" ]] || return 0
    st_filter --argjson source "$current" \
        '.meta.source_files = ([.meta.source_files[]? | select(.path != $source.path)] + [$source])'
}

source_records_json() {
    jq -ec '
        if type == "array" and all(.[]; type == "object"
            and (.path | type == "string" and startswith("/") and (test("[\\x00-\\x1f\\x7f]") | not))
            and (.sha256 | type == "string" and test("^[0-9a-f]{64}$"))
            and (.identity | type == "string" and test("^[0-9]+:[0-9]+$")))
        then map({path,sha256,identity}) else error("invalid source records") end'
}

prepare_source_cleanup() {
    local state=${1:-} records='[]'
    SOURCE_CLEANUP_LEFT=0
    if [[ -n $state ]]; then
        records=$(jq -ce '.meta.source_files // []' "$state") || return 1
    fi
    if ! jq -n --argjson records "$records" --argjson current "${SOURCE_RECORD:-null}" \
        '$records + (if $current == null then [] else [$current] end)' \
        | source_records_json \
        | jq -c 'reduce .[] as $r ([]; [.[] | select(.path != $r.path)] + [$r])' > "$STAGE/source-cleanup.json"; then
        die '原始脚本记录异常，已停止卸载。'
        return 1
    fi
}

cleanup_source_scripts() {
    local record p current records
    SOURCE_CLEANUP_LEFT=0
    if ! records=$(source_records_json < "$STAGE/source-cleanup.json" | jq -c '.[]'); then
        SOURCE_CLEANUP_LEFT=1
        ui_warn '无法读取原始脚本清单，已跳过清理。'
        return 0
    fi
    while IFS= read -r record; do
        [[ -n $record ]] || continue
        p=$(jq -r '.path' <<< "$record") || return 1
        [[ -e $p || -L $p ]] || continue
        current=$(source_script_record "$p") || current=''
        if [[ $current != "$record" ]]; then
            SOURCE_CLEANUP_LEFT=$((SOURCE_CLEANUP_LEFT + 1))
            ui_warn "原始脚本已变化或路径不安全，已保留：$p"
        elif ! rm -f -- "$p"; then
            SOURCE_CLEANUP_LEFT=$((SOURCE_CLEANUP_LEFT + 1))
            ui_warn "原始脚本无法删除，请手动清理：$p"
        fi
    done <<< "$records"
    return 0
}

install_self() {
    local src=$SOURCE_PATH installed_v cur_v='' src_v
    check_launcher_slot || return 1
    make_dir "$SELF_DIR" "$(dirname -- "$QUICK_BIN")" || return 1
    if [[ -e $SELF_SCRIPT_PATH || -L $SELF_SCRIPT_PATH ]]; then
        cur_v=$(script_version_of "$SELF_SCRIPT_PATH") || {
            die "现有管理脚本的归属或版本无法确认，已保留：$SELF_SCRIPT_PATH"; return 1;
        }
    fi
    if [[ -n $src && $src == "$SELF_SCRIPT_PATH" ]]; then
        verify_running_script "$src" || return 1
    elif [[ -n $src ]]; then
        # Validate and publish the same private copy even if the download path changes.
        [[ -n $STAGE && -n $SOURCE_DIGEST && ! -L $src && -f $src ]] &&
            cp -- "$src" "$STAGE/manager-source.sh" || { die '无法取得当前脚本副本，请重新打开。'; return 1; }
        src=$STAGE/manager-source.sh
        verify_running_script "$src" || return 1
        src_v=$(script_version_of "$src") || { die "无法确认来源脚本的归属或版本：$src"; return 1; }
        if [[ -z $cur_v ]] || ver_ge "$src_v" "$cur_v"; then
            atomic_install "$src" "$SELF_SCRIPT_PATH" 700 || return 1
            record_source_script || return 1
        fi
    fi
    installed_v=$(script_version_of "$SELF_SCRIPT_PATH") || { die "无法核实已安装管理脚本的版本：$SELF_SCRIPT_PATH"; return 1; }
    manager_launcher_text | atomic_write "$QUICK_BIN" 755 || return 1
    sync_native_command || return 1
    st_sets .script "$installed_v"
}

action_install() {
    local had_old=0 installed=''
    check_launcher_slot || return 1
    check_foreign_install || return 1
    DRAFT=$STAGE/draft.json
    if state_ok; then
        had_old=1
        cp -- "$STATE" "$STAGE/editor-state.json" || return 1
        installed=$(jq -r .scheme "$STAGE/editor-state.json") || return 1
        snapshot_node_links || return 1
        homes_snapshot_before
    fi
    snapshot_sni_pool "$SNI_POOL_FILE" "$STAGE/editor-pool.txt" || return 1
    pause_draft_lock || return 1
    ui_line '正在检测本机公网地址…'
    detect_public_ips
    edit_install_draft "$had_old" "$installed"
    apply_draft
    if [[ $MODE == modify ]]; then show_modify_result; else show_install_result; fi
}

edit_install_draft() {
    local had_old=$1 installed=$2 def=1 curidx=0 cli_first=1 s
    local STATE=$STAGE/editor-state.json SNI_POOL_FILE=$STAGE/editor-pool.txt
    if (( had_old )); then curidx=$(scheme_index "$installed"); fi
    sni_stage_begin
    if (( had_old )) && [[ -z $CLI_SCHEME || $CLI_SCHEME == "$installed" ]]; then
        cli_first=0
        MODE=modify
        load_state_draft
        hy2_adopt_passwords
        PREVIEW_NOTES=()
        refresh_net_in_draft
        def=$(scheme_index "$(scheme)")
        [[ -z $CLI_CORE_TAG ]] || st_sets .core.xray "$CLI_CORE_TAG"
        preview_loop
        case $PREVIEW_RESULT in
            0) return 0 ;;
            1) exit "$RC_QUIET" ;;
        esac
    fi
    [[ -z $CLI_SCHEME ]] || def=$(scheme_index "$CLI_SCHEME")
    while :; do
        MODE=new
        if (( cli_first )) && [[ -n $CLI_SCHEME ]]; then s=$CLI_SCHEME
        else choose_scheme s "$def" "$curidx"; fi
        cli_first=0
        if [[ -z $s ]]; then
            if (( had_old )); then
                # Escape from scheme selection returns to the installed scheme's preview.
                MODE=modify
                PORT_NOTE='' SNI_BEST_MS=0
                sni_stage_begin
                load_state_draft
                hy2_adopt_passwords
                PREVIEW_NOTES=()
                refresh_net_in_draft
                [[ -z $CLI_CORE_TAG ]] || st_sets .core.xray "$CLI_CORE_TAG"
                preview_loop
                case $PREVIEW_RESULT in
                    0) return 0 ;;
                    1) exit "$RC_QUIET" ;;
                    2) continue ;;
                esac
            fi
            exit "$RC_QUIET"
        fi
        sni_stage_begin
        draft_new "$s"
        if (( had_old )); then note_add '确认安装后，将替换现有方案并生成新节点。'; fi
        if scheme_is_split "$s" && [[ -z $NET_V4 || -z $NET_V6 ]]; then
            note_add "公网地址未检测完整：IPv4 ${NET_V4:-未知}，IPv6 ${NET_V6:-未知}。请在「节点地址」中补全。"
        fi
        carry_meta_from_state
        carry_users_from_state
        [[ -z $CLI_CORE_TAG ]] || st_sets .core.xray "$CLI_CORE_TAG"
        prepare_new_draft
        if scheme_has_hy2 "$s" && [[ -z $(st .hy2.domain) ]]; then
            edit_domain
            if self_site_on; then edit_site; fi
        fi
        preview_loop
        if [[ $PREVIEW_RESULT == 0 ]]; then
            # The confirmation is performed inside preview_loop. No edits are lost.
            return 0
        fi
        def=$(scheme_index "$s")
    done
}

show_install_result() {
    ui_blank
    ui_title '安装完成' "$(scheme_label "$(scheme)")" ok
    print_nodes
    ui_rule
    firewall_hints
    homes_report
    ui_rule
    ui_line "输入 ${C_KEY}zxray${C_RESET} 可打开主页。"
    ui_line '在「分享链接」中查看或复制链接。'
    ! self_site_on || ui_line "用浏览器打开 $(web_url) 可查看伪装网页。"
}

show_modify_result() {
    local changed removed l
    local -a changed_labels=()
    ui_blank
    ui_title "${1:-修改已生效}" "$(scheme_label "$(scheme)")" ok
    if [[ ! -f $STAGE/nodes-before.json ]]; then
        ui_warn '旧清单缺失或损坏。以下是重新生成的全部链接。'
        print_nodes || return 1
        ui_rule
        firewall_hints
        return
    fi
    changed=$(jq -rn --slurpfile a "$STAGE/nodes-before.json" --slurpfile b "$NODES_JSON" '
        ($a[0] | map({(.label): .link}) | add // {}) as $old
        | $b[0][] | select($old[.label] != .link) | .label')
    removed=$(jq -rn --slurpfile a "$STAGE/nodes-before.json" --slurpfile b "$NODES_JSON" '
        ([$b[0][].label]) as $now | $a[0][] | select(.label as $l | $now | index($l) | not) | .label')
    if [[ -n $removed ]]; then
        ui_warn '以下节点已移除，可从客户端删除：'
        while IFS= read -r l; do ui_line "  $l"; done <<< "$removed"
    fi
    if [[ -z $changed && -z $removed ]]; then
        ui_ok '节点链接未变。'
    elif [[ -z $changed ]]; then
        ui_ok '其余节点链接未变。'
    else
        ui_warn '请在客户端导入以下新增或变更的链接：'
        mapfile -t changed_labels <<< "$changed"
        print_nodes "${changed_labels[@]}" || return 1
    fi
    ui_rule
    firewall_hints
    homes_report
}

mt_build() {
    local rollback_time
    ui_page '更新与维护'
    tui_item 1 '更新组件' '' '更新当前方案使用的组件，保留配置'
    tui_item 2 '更新规则' '' '更新 Xray 大陆拦截所用规则'
    tui_item 3 '重启服务' '' '重启后检查运行状态'
    tui_item 4 '运行状态' '' '查看服务、端口、防火墙和日志'
    tui_item 5 '候选站点' '' '管理 REALITY 伪装站点测速列表'
    if prev_state_ok && rollback_time=$(date -r "$DATA_DIR/state.prev.json" '+%m-%d %H:%M' 2>/dev/null); then
        tui_item 6 '回滚配置' '' "恢复 $rollback_time 保存的配置"
    fi
    if jq -e '(.scheme | endswith("hy2")) or .reality.self == 1' "$STATE" >/dev/null 2>&1; then
        tui_item 7 '域名证书' '' '查看有效期，必要时重新申请'
    fi
    if jq -e '.scheme == "reality-hy2" or .reality.self == 1 or (.scheme == "hy2" and .hy2.masq == "site")' "$STATE" >/dev/null 2>&1; then
        tui_item 8 '更新网页' '' '重新获取伪装网页，不重启服务'
    fi
    tui_item 9 '更新脚本' '' '从 GitHub 获取最新版，不影响节点'
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
}

action_maintain() {
    local sel=0
    release_lock || return 1
    while :; do
        tui_menu mt_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        case ${TUI_IKEYS[$TUI_CUR]} in
            1)
                run_sub action_update
                ;;
            2) run_sub action_geo_update ;;
            3) run_sub action_restart ;;
            4) run_sub action_status ;;
            5) run_sub action_sni_pool ;;
            6) run_sub action_rollback ;;
            7) run_sub action_renew_cert ;;
            8) run_sub action_web_update ;;
            9) run_sub action_self_update; (( SUB_RC != RC_RELOAD )) || exit "$RC_RELOAD" ;;
        esac
    done
}

action_rollback() {
    local prev=$DATA_DIR/state.prev.json
    require_state
    (( STATE_READY )) || return 0
    prev_state_ok || { ui_warn '没有可以回滚的配置。'; return 0; }
    MODE=modify
    DRAFT=$STAGE/draft.json
    jq --slurpfile cur "$STATE" '.meta = $cur[0].meta | .installed = $cur[0].installed
        | .installed_at = $cur[0].installed_at | .schema = $cur[0].schema
        | if (.name // "") != "" then .name_initialized = 1 else . end' "$prev" > "$DRAFT" || return 1
    normalize_draft_for_apply installed
    pv_snapshot "$STATE"
    mapfile -t PV_KEYS < <(preview_items)
    snapshot_node_links || return 1
    homes_snapshot_before
    pause_draft_lock || return 1
    pv_confirm '回滚配置' || exit "$RC_QUIET"
    apply_draft
    show_modify_result '已回滚'
}

action_install_cli() {
    check_launcher_slot || return 1
    check_foreign_install || return 1
    if state_ok && (( ! FORCE )); then
        die '本机已经安装过，重新安装会让现有节点失效。' '确定要重新安装，请改用 --force。'
        return 1
    fi
    detect_public_ips
    DRAFT=$STAGE/draft.json
    MODE=new
    local s=${CLI_SCHEME:-reality-raw}
    if scheme_is_split "$s" && [[ -z $NET_V4 || -z $NET_V6 ]]; then die '上下行分离需要本机同时有公网 IPv4 和 IPv6。'; return 1; fi
    draft_new "$s"
    carry_meta_from_state
    [[ -z $CLI_CORE_TAG ]] || st_sets .core.xray "$CLI_CORE_TAG"
    # Set before a site is chosen, so that only sites which can carry the signature count.
    (( ! CLI_MLDSA )) || st_set .reality.mldsa65 1
    if [[ -n $CLI_DOMAIN ]] || scheme_has_hy2 "$s"; then
        hy2_defaults || return 1
        valid_domain "$CLI_DOMAIN" || { die "域名格式不正确：$CLI_DOMAIN"; return 1; }
        set_hy2_domain "${CLI_DOMAIN,,}" || return 1
        case $CLI_PAGE in
            '') ;;
            /*|https://*) st_filter --arg s "$CLI_PAGE" '.site += {page: "own", source: $s, stamp: ""}' ;;
            *) st_sets .site.page "$CLI_PAGE" ;;
        esac
        if [[ -n $CLI_PAGE && $s == hy2 ]]; then st_sets .hy2.masq site; fi
        if self_site_allowed "$s"; then st_set .reality.self 1; fi
        sync_self_site
        if [[ -n ${CF_Token:-} ]]; then
            valid_cf_token "$CF_Token" || { die '环境变量 CF_Token 的格式不正确。'; return 1; }
            st_sets .hy2.verify dns; st_secret .hy2.cf_token "$CF_Token"
        fi
    fi
    prepare_new_draft
    if scheme_has_reality "$s" && [[ -z $(st .reality.sni) ]]; then
        if (( CLI_MLDSA )); then die '候选列表里没有能用于 ML-DSA-65 的伪装站点。请编辑候选列表，或去掉 --mldsa65。'; else die '候选列表里没有可用的伪装站点。'; fi
        return 1
    fi
    [[ -n $(node_host) ]] || { die '检测不到本机公网地址。'; return 1; }
    apply_draft
    show_install_result
}
