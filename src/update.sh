# Updating the cores and Nginx.

action_update() {
    ui_blank
    ui_note '更新当前方案使用的组件，保留现有节点和配置。'
    update_cores
}

require_update_core() {
    local bin=$1 name=$2
    if [[ $bin == "$XRAY_BIN" ]]; then check_xray_asset_dir || return 1; fi
    if is_regular_executable "$bin"; then
        trusted_executable_path "$bin" >/dev/null && return 0
        die "$name 核心或父目录的属主、写权限异常：$bin" '请确认路径由 root 管理，组和其他用户不可写，再重新应用配置。'
        return 1
    fi
    if [[ ! -L $bin && -d $bin ]]; then
        die "$name 核心路径是目录：$bin。请先移走该目录，再重新应用配置。"
    else
        die "$name 核心须为可执行的普通文件，请先重新应用配置以修复核心。"
    fi
    return 1
}

update_cores() {
    local -a todo=() notes=()
    local cur new tag t dir want core_bin core_name
    STATE_READY=0
    if ! state_ok; then ui_warn '还没有安装，请先在主页选择「安装」。'; return 0; fi
    check_launcher_slot || return 1
    load_update_draft || return 1
    STATE_READY=1
    if needs_ss_rust; then core_bin=$SS_BIN core_name=SS-Rust
    else core_bin=$XRAY_BIN core_name=Xray; fi
    require_update_core "$core_bin" "$core_name" || return 1
    MODE=modify
    STEP_NO=0; STEP_TOTAL=1
    : > "$STEP_LOG"
    if needs_nginx; then STEP_TOTAL=2; update_nginx || return 1; fi
    ui_step '检查核心版本'
    : > "$STEP_LOG"
    dir=$STAGE/core
    mkdir -p "$dir"
    if [[ $core_name == Xray ]]; then
        cur=$(xray_version_of "$core_bin") || {
            die '无法读取当前 Xray 版本，请重新应用配置以修复核心。'; return 1;
        }
        want=$(st .core.xray)
        case $want in
            compat|latest) latest_tag XTLS/Xray-core tag || return 1 ;;
            *)
                [[ ${cur#v} == "${want#v}" ]] || { die "当前 Xray 与固定版本 $want 不符，请重新应用配置。"; return 1; }
                tag=''; notes+=("Xray 已固定为 $want") ;;
        esac
        if [[ -n $tag && ${tag#v} != "${cur#v}" ]] && ver_ge "${tag#v}" "${cur#v}"; then
            download_xray "$tag" "$dir/xray-pkg"
            new=$(cat "$dir/xray-pkg/xray.version")
            todo+=("Xray ${cur:-未知} -> $new")
            USE_XRAY=$dir/xray-pkg/xray USE_XRAY_ASSET=$dir/xray-pkg
        fi
    else
        cur=$(ss_version_of "$core_bin") || {
            die '无法读取当前 SS-Rust 版本，请重新应用配置以修复核心。'; return 1;
        }
        want=$(st .core.ss)
        if [[ $want == latest ]]; then latest_tag shadowsocks/shadowsocks-rust new || return 1
        else
            [[ ${cur#v} == "${want#v}" ]] || { die "当前 SS-Rust 与固定版本 $want 不符，请重新应用配置。"; return 1; }
            new=''; notes+=("SS-Rust 已固定为 $want")
        fi
        if [[ -n $new ]] && ! ver_ge "$cur" "$new"; then
            download_ss "$new" "$dir/ss-pkg"
            todo+=("SS-Rust ${cur:-未知} -> $new")
            USE_SS=$dir/ss-pkg/ssserver
        fi
    fi
    if needs_full_geo; then
        if ! full_geo_fresh; then
            download_full_geodata
            todo+=("GeoIP Full / GeoSite Expanded 更新")
            [[ -n $USE_XRAY ]] || USE_XRAY=$XRAY_BIN
        elif (( ! GEO_REFRESH )); then USE_XRAY_ASSET=$XRAY_ASSET_DIR; fi
    elif [[ $core_name == Xray && -z $USE_XRAY ]] && ! installed_geodata_usable; then
        # Restore bundled assets from the same release without replacing the running binary.
        download_xray "v${cur#v}" "$dir/xray-pkg" || return 1
        USE_XRAY=$XRAY_BIN USE_XRAY_ASSET=$dir/xray-pkg
        todo+=("修复 GeoIP / GeoSite 规则文件")
    fi
    # Compat preference is only a version-selection alias and does not change live nodes.
    [[ $(st .core.xray) != compat ]] || st_sets .core.xray latest
    if (( ${#todo[@]} == 0 )); then
        record_installed_versions || return 1
        if (( ${#notes[@]} )); then ui_step_skip "${notes[0]}"; else ui_step_skip '已是最新'; fi
        : > "$STEP_LOG"
        tx_begin
        install_self
        atomic_install "$DRAFT" "$STATE" 600
        tx_commit
    else
        ui_step_done
        for t in "${todo[@]}"; do ui_line "  $t"; done
        replace_cores
    fi
    return 0
}

replace_cores() {
    local result=${1:-核心已更新，连接参数不变。} geo_only=0 deprecated=0 candidate_tag
    check_launcher_slot || return 1
    verify_service_user || return 1
    if [[ $USE_XRAY == "$XRAY_BIN" && -z $USE_SS && $USE_XRAY_ASSET != "$XRAY_ASSET_DIR" ]]; then geo_only=1; fi
    STEP_NO=0 STEP_TOTAL=1
    ui_blank
    if [[ -n $USE_XRAY || -n $USE_SS ]]; then
        STEP_TOTAL=2
        if (( geo_only )); then ui_step '校验配置'; else ui_step '用新核心校验配置'; fi
        : > "$STEP_LOG"
        if [[ -n $USE_XRAY ]]; then
            if ! validate_xray_config "$CONFIG_FILE"; then
                if [[ $USE_XRAY != "$XRAY_BIN" ]]; then
                    candidate_tag=$(<"$USE_XRAY.version")
                    ui_warn "Xray $candidate_tag 校验现有配置失败，原核心和配置已保留。"
                    ui_note "脚本生成的配置：在「修改配置 → 高级设置 → 核心版本」指定 $candidate_tag，再应用修改。"
                    ui_note '手工配置请先备份，按日志调整副本。确认旧版和目标版都能使用后，替换配置并重试；仅目标版可用时，需将核心与配置一起切换。'
                fi
                return 1
            fi
            if [[ $USE_XRAY != "$XRAY_BIN" ]] && grep -Eq '((finalRules|firewall)([.]blockDelay)?|"blackhole" outbound) is deprecated' "$STEP_LOG"; then
                deprecated=1
            fi
        fi
        if [[ -n $USE_SS ]]; then validate_ss_rust "$SS_CONFIG" "$SS_ACL" || return 1; fi
        ui_step_done
    fi
    if (( geo_only )); then ui_step '替换规则并重启'; else ui_step '替换核心并重启'; fi
    : > "$STEP_LOG"
    tx_begin
    stop_owned_services || return 1
    if [[ -n $USE_XRAY ]]; then
        if [[ $USE_XRAY != "$XRAY_BIN" ]]; then install_bin "$USE_XRAY" "$XRAY_BIN"; fi
        install_xray_geodata || return 1
        check_service_access "$XRAY_BIN" "$CONFIG_FILE" "$XRAY_ASSET_DIR/geoip.dat" "$XRAY_ASSET_DIR/geosite.dat" || return 1
    fi
    if [[ -n $USE_SS ]]; then
        install_bin "$USE_SS" "$SS_BIN" || return 1
        check_service_access "$SS_BIN" "$SS_CONFIG" "$SS_ACL" || return 1
    fi
    start_services
    health_check
    record_installed_versions
    install_self
    atomic_install "$DRAFT" "$STATE" 600
    tx_commit
    ui_step_done
    ui_ok "$result"
    if (( deprecated )); then
        ui_warn '当前配置含有新核心即将移除的旧写法，目前仍可使用。'
        ui_note '请在「修改配置」中重新应用一次，脚本会换成新写法，节点链接不变。'
        ui_note '手工改过的配置请先备份，再按核心日志的提示调整。'
    fi
    warn_mldsa_site
}

stop_update_check() {
    local j owned=0 i
    [[ -n $UPDATE_BG_PID ]] || return 0
    # Only signal a job created by this shell, in its own process group.
    for j in $(jobs -p); do [[ $j != "$UPDATE_BG_PID" ]] || owned=1; done
    if (( owned )) && kill -0 "$UPDATE_BG_PID" 2>/dev/null; then
        kill -TERM -- "-$UPDATE_BG_PID" 2>/dev/null || kill -TERM "$UPDATE_BG_PID" 2>/dev/null || true
        for (( i=0; i<20; i++ )); do
            kill -0 "$UPDATE_BG_PID" 2>/dev/null || break
            sleep 0.05
        done
        if kill -0 "$UPDATE_BG_PID" 2>/dev/null; then
            kill -KILL -- "-$UPDATE_BG_PID" 2>/dev/null || true
        fi
    fi
    wait "$UPDATE_BG_PID" 2>/dev/null || true
    [[ -z $UPDATE_BG_TMP ]] || rm -f -- "$UPDATE_BG_TMP" "$UPDATE_BG_TMP.tag"
    UPDATE_BG_PID='' UPDATE_BG_TMP=''
}

update_cache_due() {
    local file=$DATA_DIR/update-check.json mtime now
    [[ ! -e $TX && ! -L $TX && ! -L $file ]] || return 1
    [[ -e $file ]] || return 0
    [[ -f $file ]] && mtime=$(stat -c %Y -- "$file") && now=$(date +%s) || return 1
    (( now < mtime || now - mtime >= 86400 ))
}

update_check_bg() {
    local DRAFT=$STATE stamp monitor=0 x pending=''
    update_cache_due || return 0
    stamp=$(stat -c '%d:%i:%z' -- "$STATE" 2>/dev/null) || return 0
    state_ok && needs_xray || return 0
    [[ $(jq -r '.core.xray // empty' "$STATE" 2>/dev/null) == latest ]] || return 0
    # Network I/O must neither hold the manager lock nor write into an installation
    # that another terminal can snapshot, replace or uninstall in the meantime.
    UPDATE_BG_TMP=$(mktemp "$ROOT/run/.zxray-update.XXXXXXXX") || return 0
    [[ $- != *m* ]] || monitor=1
    set -m
    (
        trap - ERR INT TERM HUP EXIT
        set +m
        trap '' TSTP
        trap 'exit 143' TERM HUP
        trap 'trap "" TERM HUP; [[ -z $pending ]] || rm -f -- "$pending"; exec 9>&-; kill_jobs; rm -f -- "$UPDATE_BG_TMP" "$UPDATE_BG_TMP.tag"' EXIT
        set +e
        STEP_LOG=/dev/null
        latest_tag_try XTLS/Xray-core x "$UPDATE_BG_TMP" || exit 0
        # Use an independent open description for this brief, optional write.
        # /run starts empty after boot; concurrent first openers must use one inode.
        [[ ! -L $LOCK_FILE && ( ! -e $LOCK_FILE || -f $LOCK_FILE ) ]] || exit 0
        exec 9>> "$LOCK_FILE" || exit 0
        flock -n 9 || exit 0
        [[ ! -L $LOCK_FILE && /proc/$BASHPID/fd/9 -ef $LOCK_FILE ]] || exit 0
        update_cache_due && check_private_dirs && [[ -f $STATE && ! -L $STATE ]] || exit 0
        [[ $(stat -c '%d:%i:%z' -- "$STATE") == "$stamp" ]] || exit 0
        cd -- "$DATA_DIR" || exit 0
        pending=$(mktemp .update-check.XXXXXXXX) || exit 0
        if jq -n --arg x "$x" '{xray: $x}' > "$pending" &&
            mv -fT -- "$pending" update-check.json; then pending=''; fi
    ) </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 8>&- 9>&- &
    UPDATE_BG_PID=$!
    (( monitor )) || set +m
}

# Replace the installed manager with the current one on GitHub. Nodes and services stay untouched.
action_self_update() {
    local new=$STAGE/manager-new.sh cur_v new_v
    require_state
    (( STATE_READY )) || return 0
    ui_blank
    ui_line '正在从 GitHub 下载…'
    fetch "$WEB_REPO/main/xray-manager.sh" "$new" || return 1
    cur_v=$(script_version_of "$SELF_SCRIPT_PATH") || { die "无法确认已安装的脚本：$SELF_SCRIPT_PATH"; return 1; }
    # The last line starts the program. Without it the download is not complete.
    new_v=$(script_version_of "$new") && bash -n "$new" 2>>"$STEP_LOG" && [[ $(tail -n 1 -- "$new") == *'main "$@"; fi' ]] ||
        { die '下载的脚本不完整，现有脚本没有变化。'; return 1; }
    if [[ $(sha256sum < "$new") == "$(sha256sum < "$SELF_SCRIPT_PATH")" ]]; then ui_ok '脚本已是最新。'; return 0; fi
    ver_ge "$new_v" "$cur_v" || { die "GitHub 上的版本更旧（v$new_v），没有更新。"; return 1; }
    atomic_install "$new" "$SELF_SCRIPT_PATH" 700 || return 1
    ui_ok "脚本已更新${new_v:+（v$new_v）}，节点和服务没有变化。"
    ui_note '新增的设置在「修改配置」中应用后才会生效。'
    exit "$RC_RELOAD"
}
