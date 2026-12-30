# Lock, snapshot, rollback and the runner behind every action.

draft_hash() {
    {
        jq -S -c . "$DRAFT" || return 1
        if (( SNI_POOL_STAGED )); then
            if [[ -f $STAGE/sni-pool.txt ]]; then
                printf '%s\n' 'CUSTOM_SNI_POOL_PRESENT'
                cat -- "$STAGE/sni-pool.txt"
            else
                printf '%s\n' 'DEFAULT_SNI_POOL'
            fi
        fi
    } | sha256sum | cut -c1-16
}

draft_watch_start() { DRAFT_BASE=$(draft_hash); DRAFT_WATCH=1; }

draft_watch_stop() { DRAFT_WATCH=0; DRAFT_BASE=''; }

draft_changed() { [[ -n $DRAFT_BASE && $(draft_hash) != "$DRAFT_BASE" ]]; }

show_lock_holders() {
    local fd pid info tty state count=0
    for fd in /proc/[0-9]*/fd/9; do
        [[ $fd -ef $LOCK_FILE ]] || continue
        pid=${fd#/proc/}; pid=${pid%%/*}
        [[ $pid != "$BASHPID" ]] || continue
        # Another opener (including a waiter) need not own the flock.
        { grep -Eq '^lock:[[:space:]]+[0-9]+:[[:space:]]+FLOCK[[:space:]]+ADVISORY[[:space:]]+WRITE[[:space:]]' "/proc/$pid/fdinfo/9"; } 2>/dev/null || continue
        info=$(LC_ALL=C ps -p "$pid" -o tty= -o stat= 2>/dev/null) || continue
        read -r tty state <<< "$info"
        [[ $tty =~ ^[a-zA-Z0-9_./?-]+$ && -n $state ]] || continue
        case $state in T*) state='已暂停' ;; *) state='持锁' ;; esac
        ui_note "PID $pid  终端 $tty  $state"
        count=$((count + 1))
        (( count < 3 )) || break
    done
    if (( ! count )); then
        if have fuser; then ui_note "运行 fuser -v $LOCK_FILE 可查看打开锁文件的进程。"
        else ui_note '暂未查到持锁进程的详情。'; fi
    fi
}

acquire_lock() {
    local rc=0
    [[ $LOCK_OWNER != "$BASHPID" ]] || return 0
    if [[ -L $LOCK_FILE || ( -e $LOCK_FILE && ! -f $LOCK_FILE ) ]]; then
        fatal "锁文件路径异常：$LOCK_FILE"
    fi
    exec 9>> "$LOCK_FILE" || fatal "无法打开锁文件：$LOCK_FILE"
    # Wait briefly for a previous instance to finish its exit or rollback.
    flock -w 2 -E 42 9 || rc=$?
    case $rc in
        0)
            [[ ! -L $LOCK_FILE && /proc/$BASHPID/fd/9 -ef $LOCK_FILE ]] || fatal '管理锁路径已变化，请重新打开。'
            LOCK_OWNER=$BASHPID ;;
        42)
            exec 9>&-
            [[ ${1:-} != draft ]] || return 42
            ui_err '管理锁仍被占用。'
            {
                show_lock_holders
                ui_note '若旧菜单已暂停，请回原终端运行 jobs -l，用 fg %作业号 恢复后退出菜单。'
                ui_note '若安装、更新或回滚仍在进行，请等它结束后重试。'
            } 4>&5
            exit 42 ;;
        *) fatal "无法取得管理锁（flock 退出码 $rc）：$LOCK_FILE" ;;
    esac
}

release_lock() {
    [[ $LOCK_OWNER == "$BASHPID" ]] || return 0
    (( ! TX_ACTIVE )) || { die '事务尚未结束，无法释放管理锁。'; return 1; }
    flock -u 9 || { die '释放管理锁失败。'; return 1; }
    exec 9>&-
    LOCK_OWNER=''
}

# Compare only deployment inputs. Updating the homepage cache must not stale an editor.
draft_generation() {
    local f presence='' LC_ALL=C TZ=UTC
    local -a files=()
    export LC_ALL TZ
    for f in "$STATE" "$DATA_DIR/state.prev.json" "$SNI_POOL_FILE" "$CONFIG_FILE" "$SS_CONFIG" "$SS_ACL" \
        "$NGINX_DIR/nginx.conf" "$CORE_BIN" "$SS_BIN" "$PUBLIC_XRAY" "$SELF_SCRIPT_PATH" "$QUICK_BIN" \
        "$SYSTEMD_DIR/xray.service" "$SYSTEMD_DIR/zxray-ss.service" "$SYSTEMD_DIR/zxray-nginx.service" \
        "$ROOT/etc/logrotate.d/zxray" "$SYSCTL_FILE" "$DATA_DIR/bbr-original.json" "$XRAY_ASSET_DIR/"{geoip.dat,geosite.dat,.zxray-full-geo} \
        "$NODES_JSON" "$INFO_FILE" "$SUB_FILE" "$SUB_B64"; do
        if [[ -e $f || -L $f ]]; then
            if [[ ! -f $f && ! -L $f ]]; then
                printf '部署文件类型异常：%s\n' "$f" >&2
                return 1
            fi
            presence+=1
            files+=("$f")
        else
            presence+=0
        fi
    done
    printf '%s\n' "$presence"
    (( ${#files[@]} == 0 )) || stat -c '%d:%i:%s:%z' -- "${files[@]}"
}

pause_draft_lock() {
    [[ -z $DRAFT_GENERATION ]] || return 0
    [[ $LOCK_OWNER == "$BASHPID" ]] || return 1
    DRAFT_GENERATION=$(draft_generation) || { die '无法核对当前配置文件。'; return 1; }
    release_lock
}

resume_draft_lock() {
    local generation rc
    if [[ -z $DRAFT_GENERATION ]]; then [[ $LOCK_OWNER == "$BASHPID" ]]; return; fi
    if (( ! ASSUME_YES )) && input_is_tty; then
        while :; do
            rc=0; acquire_lock draft || rc=$?
            (( rc == 42 )) || break
            ask_yes '另一项操作正在进行。保留当前选择并重试？' || exit "$RC_QUIET"
        done
        (( rc == 0 )) || return "$rc"
    else
        acquire_lock
    fi
    check_private_dirs || return 1
    if [[ -e $TX || -L $TX ]] || ! generation=$(draft_generation) || [[ $generation != "$DRAFT_GENERATION" ]]; then
        die '部署已变化或无法核实。请回到主页，重新打开此操作。'
        return 1
    fi
    verify_running_script || return 1
    select_core_path
    DRAFT_GENERATION=''
}

# Standard Xray directories may contain another instance's configs and assets.
tx_shared_xray_dir() (
    local action=$1 dir=$2 backup=$3 manifest=$4 file src dest mask='' expected mode owner left item=0
    local -a files=()
    case $dir in
        "$CONFIG_DIR") files=(config.json) ;;
        "$XRAY_ASSET_DIR") files=(geoip.dat geosite.dat .zxray-full-geo) ;;
        *) return 1 ;;
    esac
    [[ ! -L $dir && ( ! -e $dir || -d $dir ) ]] || { ui_err "共享目录路径冲突：$dir"; return 1; }
    if [[ $action == save ]]; then
        mkdir -m 700 -- "$backup" || return 1
        for file in "${files[@]}"; do
            src=$dir/$file
            if [[ -L $src || -f $src ]]; then cp -a -- "$src" "$backup/$file" || return 1; mask+=1
            elif [[ ! -e $src ]]; then mask+=0
            else ui_err "托管文件位置出现目录或特殊文件：$src"; return 1; fi
        done
        owner=$(stat -c '%u:%g' -- "$dir") && mode=$(stat -c %a -- "$dir") || return 1
        printf '%s %s %s\n' "$mask" "$owner" "$mode" > "$manifest"
        return
    fi
    if [[ -e $backup || -L $backup ]]; then
        [[ ! -L $backup && -d $backup && ! -L $manifest && -f $manifest ]] || return 1
        read -r expected owner mode < "$manifest" || return 1
        [[ $owner =~ ^[0-9]+:[0-9]+$ && $mode =~ ^[0-7]{1,4}$ ]] || return 1
    else
        [[ ! -e $manifest && ! -L $manifest ]] || return 1
        expected=$(printf '%0*d' "${#files[@]}" 0)
    fi
    for file in "${files[@]}"; do
        src=$backup/$file dest=$dir/$file
        if [[ -L $src || -f $src ]]; then mask+=1
        elif [[ ! -e $src ]]; then mask+=0
        else return 1; fi
        if [[ -L $dest ]]; then
            [[ -L $src ]] && cmp -s <(readlink -- "$src") <(readlink -- "$dest") || {
                ui_err "托管文件位置出现其他符号链接：$dest"; return 1;
            }
        elif [[ -e $dest && ! -f $dest ]]; then
            ui_err "托管文件位置出现目录或特殊文件：$dest"; return 1
        fi
    done
    [[ $mask == "$expected" ]] || { ui_err "共享目录的快照文件不完整：$dir"; return 1; }
    [[ $action == restore ]] || return 0
    if [[ -d $backup ]]; then
        (umask 077 && mkdir -p -- "$dir") || return 1
    elif [[ ! -d $dir ]]; then return 0; fi
    for file in "${files[@]}"; do
        src=$backup/$file dest=$dir/$file
        tx_restore_file "$src" "$dest" "${backup##*/}-$item" || return 1
        item=$(( item + 1 ))
    done
    if [[ -d $backup ]]; then
        chown -- "$owner" "$dir" && chmod -- "$mode" "$dir" || return 1
    elif ! rmdir -- "$dir" 2>/dev/null; then
        for left in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do [[ -e $left || -L $left ]] && return 0; done
        return 1
    fi
)

tx_begin() {
    check_service_ownership || return 1
    if [[ -e $TX || -L $TX ]]; then
        die '上次操作未完成。请重新运行脚本并恢复快照。' "快照目录：$TX"
        return 1
    fi
    check_transaction_mounts "$DATA_DIR" "$SELF_DIR" "$NGINX_RUN" || return 1
    local i p s c purpose=${1:-snapshot}
    local -a service_records=() backed_up=()
    # Collect state before creating a recoverable transaction. Query failures
    # must not silently turn a running/enabled service into an absent one.
    for s in "${MANAGED_SERVICES[@]}"; do
        svc_state_line c "$s" "$purpose" || return 1
        [[ -z $c ]] || service_records+=("$c")
    done
    # Publish a complete ownership marker with a single rename. Both
    # paths share the staging filesystem. A crash before the rename leaves TX empty.
    printf '%s\n' "$MANAGED_TAG" > "$STAGE/tx-owner" || return 1
    mkdir -m 700 -- "$TX" || return 1
    mv -fT -- "$STAGE/tx-owner" "$TX/owner" || return 1
    mkdir -m 700 -- "$TX/backup" || return 1
    : > "$TX/created-dirs" || return 1
    printf '%s\n' "${MANAGED_PATHS[@]}" > "$TX/paths" || return 1
    for i in "${!MANAGED_PATHS[@]}"; do
        p=${MANAGED_PATHS[$i]}
        backed_up[$i]=0
        # A separate installer may also populate an empty command slot mid-update.
        if [[ $p == "$QUICK_BIN" || ( $p == "$PUBLIC_XRAY" && $LEGACY_CORE_OWNED == 0 ) ]]; then
            : > "$TX/check-command-$i" || return 1
            foreign_command_at "$p" && continue
        fi
        if [[ -e $p || -L $p ]]; then
            if [[ $p == "$CONFIG_DIR" || $p == "$XRAY_ASSET_DIR" ]]; then
                tx_shared_xray_dir save "$p" "$TX/backup/$i" "$TX/shared-$i" || return 1
            else
                if [[ $p != "$DATA_DIR" && $p != "$SELF_DIR" && ! -L $p && ! -f $p ]]; then
                    die "托管路径应为普通文件或符号链接：$p"; return 1
                fi
                cp -a -- "$p" "$TX/backup/$i" || return 1
            fi
            backed_up[$i]=1
        fi
    done
    : > "$TX/services" || return 1
    for c in "${service_records[@]}"; do printf '%s\n' "$c" >> "$TX/services" || return 1; done
    # tx_snapshot_sysctl records these lazily before configure/restore changes them.
    : > "$TX/cc" || return 1
    : > "$TX/qdisc" || return 1
    : > "$TX/new-packages" || return 1
    printf 'systemd\n' > "$TX/init" || return 1
    printf '%s\n' "${backed_up[@]}" > "$TX/backup-map" || return 1
    printf '%s\n' 'backup-map-v2' | atomic_write "$TX/ready" 600 || return 1
    TX_ACTIVE=1
}

tx_systemd_snapshot() {
    [[ ! -L $TX/init && -f $TX/init ]] && cmp -s -- "$TX/init" <(printf 'systemd\n')
}

tx_load_paths() {
    local -n result=$1
    [[ ! -L $TX/paths && -f $TX/paths ]] || return 1
    result=("${MANAGED_PATHS[@]}")
    if cmp -s -- "$TX/paths" <(printf '%s\n' "${result[@]}"); then return 0; fi
    # The last three backup indices were 11–13 in 0.2.x.
    result=("${MANAGED_PATHS[@]:0:8}" "$ROOT/etc/init.d/xray" "$ROOT/etc/init.d/zxray-ss"
        "$ROOT/etc/init.d/zxray-nginx" "${MANAGED_PATHS[@]:8}")
    cmp -s -- "$TX/paths" <(printf '%s\n' "${result[@]}")
}

tx_retired_file_matches() {
    local file=$1 backup=$2 saved current
    [[ ! -L $ROOT/etc && ! -L $ROOT/etc/init.d ]] || return 1
    saved=$(stat -c '%u:%g:%a' -- "$backup") && current=$(stat -c '%u:%g:%a' -- "$file" 2>/dev/null) &&
        [[ $saved == "$current" ]] || return 1
    if [[ -L $backup && -L $file ]]; then
        saved=$(readlink -- "$backup" && printf x) && current=$(readlink -- "$file" && printf x) &&
            [[ $saved == "$current" ]]
    else
        [[ ! -L $backup && -f $backup && ! -L $file && -f $file ]] && cmp -s -- "$backup" "$file"
    fi
}

tx_check_retired_backups() {
    local file i=8
    [[ -e $TX/backup || -L $TX/backup ]] || return 0
    [[ -d $TX/backup && ! -L $TX/backup ]] || return 1
    for file in "$@"; do
        if [[ -e $TX/backup/$i || -L $TX/backup/$i ]] && ! tx_retired_file_matches "$file" "$TX/backup/$i"; then
            ui_err "旧快照与当前文件不一致：$file"
            ui_note "备份位于 $TX/backup/$i。请核实原文件，恢复后再重试。"; return 1
        fi
        i=$((i + 1))
    done
}

tx_discard_incomplete() {
    local old_layout=0 p mode
    local -a paths=()
    [[ -e $TX || -L $TX ]] || return 0
    [[ -d $TX && ! -L $TX && ! -e $TX/ready && ! -L $TX/ready ]] || return 1
    check_transaction_mounts "$TX" || return 1
    if [[ -e $TX/init || -L $TX/init ]]; then
        [[ ! -L $TX/init && -f $TX/init ]] && { [[ ! -s $TX/init ]] || tx_systemd_snapshot; } || return 1
    fi
    if tx_load_paths paths && (( ${#paths[@]} != ${#MANAGED_PATHS[@]} )); then
        old_layout=1
        tx_check_retired_backups "${paths[@]:8:3}" || return 1
    fi
    if [[ ! -f $TX/owner || -L $TX/owner || $(cat -- "$TX/owner") != "$MANAGED_TAG" ]]; then
        # Before 0.2.9 an unfinished backup had no owner marker. Its path list identifies it.
        if (( old_layout )) && [[ -d $TX/backup && ! -L $TX/backup ]]; then
            printf '%s\n' "$MANAGED_TAG" | atomic_write "$TX/owner" 600 || return 1
        elif [[ -O $TX && -f $TX/owner && ! -L $TX/owner && ! -s $TX/owner ]] &&
            [[ $(stat -c '%u:%a:%h' -- "$TX/owner") == "$EUID:600:1" ]]; then
            # Old versions could die after opening owner but before writing its tag.
            # Only the exact layout before backup starts qualifies for this repair.
            mode=$(stat -c %a -- "$TX") && [[ $mode == 700 || $mode == 2700 ]] || return 1
            for p in "$TX"/* "$TX"/.[!.]* "$TX"/..?*; do
                [[ $p == "$TX/owner" || ( ! -e $p && ! -L $p ) ]] || return 1
            done
            rm -f -- "$TX/owner" && rmdir -- "$TX"; return
        else
            rmdir -- "$TX" 2>/dev/null; return
        fi
    fi
    # Keep owner until the last child is gone, including after an interrupted cleanup.
    for p in "$TX"/* "$TX"/.[!.]* "$TX"/..?*; do
        [[ $p != "$TX/owner" && ( -e $p || -L $p ) ]] || continue
        rm -rf -- "$p" || return 1
    done
    rm -f -- "$TX/owner" && rmdir -- "$TX"
}

check_transaction_mounts() {
    local dir encoded mount seen=0
    local -a dirs=()
    for dir in "$@"; do
        [[ ! -L $dir && -d $dir ]] || continue
        dir=$(cd -P -- "$dir" && pwd -P) || return 1
        dirs+=("$dir")
    done
    (( ${#dirs[@]} )) || return 0
    while read -r _ _ _ _ encoded _; do
        seen=1
        # mountinfo uses exactly three octal digits. Decode the backslash last.
        mount=${encoded//\\040/$' '}
        mount=${mount//\\011/$'\t'}
        mount=${mount//\\012/$'\n'}
        mount=${mount//\\134/$'\\'}
        for dir in "${dirs[@]}"; do
            if [[ $mount == "$dir" || $mount == "$dir/"* ]]; then
                die "托管目录中存在挂载点：$mount" '确认该挂载点可以卸载后，请卸载并重试。'; return 1
            fi
        done
    done < /proc/self/mountinfo || return 1
    (( seen )) || { die '无法确认托管目录的挂载状态。'; return 1; }
}

# Publish a complete file in one rename. A partial unit or launcher could
# otherwise be classified as foreign on the next recovery attempt.
tx_restore_file() (
    local backup=$1 dest=$2 parent=${2%/*} slot=${3:-${1##*/}} tmp reservation name saved='' identity
    local -a entries=()
    [[ $slot =~ ^[0-9]+(-[0-9]+)?$ ]] || return 1
    if [[ ! -e $backup && ! -L $backup ]]; then rm -f -- "$dest"; return; fi
    (umask 022 && mkdir -p -- "$parent") || return 1
    # Reserve this exact sibling before creating it. A retry can remove a
    # partial copy even when /etc or /usr/local is on a separate filesystem.
    reservation=$TX/restore-file-$slot
    if [[ -e $reservation || -L $reservation ]]; then
        [[ -f $reservation && ! -L $reservation ]] && read -r name saved < "$reservation" || return 1
        [[ $name =~ ^[.]zxray-restore[.][A-Za-z0-9]{12}$ && ( -z $saved || $saved =~ ^[0-9]+:[0-9]+$ ) ]] || return 1
    else
        name=$(mktemp -- "$TX/.zxray-restore.XXXXXXXXXXXX") || return 1
        name=${name##*/}
        [[ ! -e $parent/$name && ! -L $parent/$name ]] || return 1
        printf '%s\n' "$name" | atomic_write "$reservation" 600 || return 1
    fi
    tmp=$parent/$name
    if [[ ! -e $tmp && ! -L $tmp ]]; then
        if [[ -n $saved ]]; then
            printf '%s\n' "$name" | atomic_write "$reservation" 600 || return 1
            saved=''
        fi
        mkdir -m 700 -- "$tmp" || return 1
    fi
    [[ ! -L $tmp && -d $tmp && -O $tmp && $(stat -c %a -- "$tmp") =~ ^2?700$ ]] || return 1
    identity=$(stat -c '%d:%i' -- "$tmp") || return 1
    if [[ -z $saved ]]; then
        shopt -s nullglob dotglob
        entries=("$tmp"/*)
        (( ${#entries[@]} == 0 )) || return 1
        printf '%s %s\n' "$name" "$identity" | atomic_write "$reservation" 600 || return 1
    else
        [[ $saved == "$identity" ]] || return 1
    fi
    rm -f -- "$tmp/file" && cp -a -- "$backup" "$tmp/file" &&
        mv -fT -- "$tmp/file" "$dest" && rmdir -- "$tmp"
)

tx_rollback() {
    local IN_ROLLBACK=1
    if [[ ! -f $TX/ready || -L $TX/ready ]]; then
        tx_discard_incomplete || { KEEP_TX=1; ui_err "无法识别事务目录，已保留：$TX"; return 1; }
        TX_ACTIVE=0
        return 0
    fi
    ui_warn '正在恢复到操作前的状态…'
    local i p s active enabled current_state format=backup-map-v2 failed=0 shared_layout=0
    local -a paths=() backed_up=()
    [[ ! -L $TX/ready && -f $TX/paths && -s $TX/paths && ! -L $TX/paths && -f $TX/services &&
        ! -L $TX/services && -d $TX/backup && ! -L $TX/backup ]] || { KEEP_TX=1; ui_err '快照记录不完整，已停止恢复。'; return 1; }
    tx_systemd_snapshot || { KEEP_TX=1; ui_err '无法确认快照使用 systemd，恢复已停止。'; return 1; }
    tx_load_paths paths || { KEEP_TX=1; ui_err '快照路径或顺序不符，已停止恢复。'; return 1; }
    if (( ${#paths[@]} != ${#MANAGED_PATHS[@]} )); then
        format=backup-map-v1
        # Keep the original slot numbers without restoring retired files.
        tx_check_retired_backups "${paths[@]:8:3}" || { KEEP_TX=1; return 1; }
        paths[8]=''; paths[9]=''; paths[10]=''
        [[ ! -L $TX/caps && -f $TX/caps && ! -s $TX/caps ]] || {
            KEEP_TX=1; ui_err '旧快照的核心权限记录异常，已停止恢复。'; return 1
        }
    elif [[ -e $TX/caps || -L $TX/caps ]]; then
        KEEP_TX=1; ui_err '快照含有非预期的核心权限记录，已停止恢复。'; return 1
    fi
    # Old snapshots used an empty ready file. New ones distinguish missing backups from originally absent paths.
    if [[ $format == backup-map-v2 || -s $TX/ready || -e $TX/backup-map || -L $TX/backup-map ]]; then
        shared_layout=1
        for p in cc qdisc new-packages created-dirs; do
            [[ ! -L $TX/$p && -f $TX/$p ]] || { KEEP_TX=1; ui_err "快照缺少有效记录：$p"; return 1; }
        done
        if ! cmp -s -- "$TX/ready" <(printf '%s\n' "$format") || [[ ! -f $TX/backup-map || -L $TX/backup-map ]] ||
            ! mapfile -t backed_up < "$TX/backup-map" || (( ${#backed_up[@]} != ${#paths[@]} )); then
            KEEP_TX=1; ui_err '无法核实快照文件清单，已停止恢复。'; return 1
        fi
        for i in "${!paths[@]}"; do
            if [[ -e $TX/backup/$i || -L $TX/backup/$i ]]; then p=1; else p=0; fi
            [[ ${backed_up[$i]} == "$p" ]] || { KEEP_TX=1; ui_err "快照与清单不符（第 $i 项），已停止恢复。"; return 1; }
            if [[ ${paths[$i]} == "$CONFIG_DIR" || ${paths[$i]} == "$XRAY_ASSET_DIR" ]]; then
                tx_shared_xray_dir check "${paths[$i]}" "$TX/backup/$i" "$TX/shared-$i" || {
                    KEEP_TX=1; ui_err "无法核实共享目录快照：${paths[$i]}。"; return 1;
                }
            fi
        done
    elif [[ -e $TX/shared-2 || -L $TX/shared-2 || -e $TX/shared-4 || -L $TX/shared-4 ]]; then
        KEEP_TX=1; ui_err '共享目录快照缺少文件清单，已停止恢复。'; return 1
    fi
    local -a recursive=("$DATA_DIR" "$SELF_DIR" "$TX" "$NGINX_RUN")
    if (( ! shared_layout )); then recursive+=("$CONFIG_DIR" "$XRAY_ASSET_DIR"); fi
    check_transaction_mounts "${recursive[@]}" || { KEEP_TX=1; return 1; }
    for i in "${!paths[@]}"; do
        p=${paths[$i]}
        [[ -n $p ]] || continue
        if [[ -f $TX/check-command-$i ]] && foreign_command_at "$p"; then continue; fi
        case $p in "$DATA_DIR"|"$SELF_DIR"|"$CONFIG_DIR"|"$XRAY_ASSET_DIR") continue ;; esac
        if [[ ! -L $p && -e $p && ! -f $p ]]; then
            KEEP_TX=1; ui_err "托管路径应为普通文件或符号链接：$p"; return 1
        fi
        if [[ ! -L $TX/backup/$i && -e $TX/backup/$i && ! -f $TX/backup/$i ]]; then
            KEEP_TX=1; ui_err "快照文件类型异常（第 $i 项）：$p"; return 1
        fi
    done
    while read -r s active enabled; do
        [[ -n $s ]] || continue
        if ! in_list "$s" "${MANAGED_SERVICES[@]}" || [[ $active != [01] || $enabled != [01] ]]; then
            KEEP_TX=1; ui_err '快照服务记录异常，已停止恢复。'; return 1
        fi
    done < "$TX/services"
    stop_owned_services || { KEEP_TX=1; return 1; }
    for i in "${!paths[@]}"; do
        p=${paths[$i]}
        [[ -n $p ]] || continue
        if (( shared_layout )) && [[ $p == "$CONFIG_DIR" || $p == "$XRAY_ASSET_DIR" ]]; then
            tx_shared_xray_dir restore "$p" "$TX/backup/$i" "$TX/shared-$i" || failed=1
            continue
        fi
        if [[ -f $TX/check-command-$i ]] && foreign_command_at "$p"; then
            if [[ -e $TX/backup/$i || -L $TX/backup/$i ]]; then
                ui_warn "$p 已被其他程序占用。请移走冲突文件后重试恢复。"
                failed=1
            fi
            continue
        fi
        case $p in
            "$DATA_DIR"|"$SELF_DIR"|"$CONFIG_DIR"|"$XRAY_ASSET_DIR") ;;
            *) tx_restore_file "$TX/backup/$i" "$p" || failed=1; continue ;;
        esac
        rm -rf -- "$p" || { failed=1; continue; }
        if [[ -e $TX/backup/$i || -L $TX/backup/$i ]]; then
            (umask 022 && mkdir -p -- "$(dirname -- "$p")") || { failed=1; continue; }
            cp -a -- "$TX/backup/$i" "$p" || failed=1
        fi
    done
    select_core_path
    if [[ -f $TX/nginx-masked ]]; then
        if timeout -k 2 15 systemctl unmask nginx >/dev/null 2>&1; then rm -f -- "$TX/nginx-masked"
        else failed=1; fi
    fi
    local receipt=''
    if [[ -f $TX/pkgs-before ]]; then
        # Older snapshots have no dpkg receipt. A database difference alone is unsafe.
        record_nginx_install receipt || { receipt=''; ui_warn '安装记录不完整，仅回收已确认由本次操作新增的软件包。'; }
    fi
    if [[ -s $TX/new-packages ]]; then
        local -a pkgs=() removable=()
        mapfile -t pkgs < "$TX/new-packages"
        for p in "${pkgs[@]}"; do
            if [[ -f $TX/shared-nginx && $p == *nginx* ]]; then
                ui_note "保留系统 Nginx 模块：$p"
            else
                removable+=("$p")
            fi
        done
        # Shared dependencies may legitimately remain; restoring service files
        # must not be retried forever solely because their packages were kept.
        if ! pkg_remove_safe --rollback "${removable[@]}" >/dev/null 2>&1; then
            if pkg_rollback_partial "$receipt" "${removable[@]}" >/dev/null 2>&1; then
                pkg_remove_safe --rollback "${removable[@]}" >/dev/null 2>&1 || true
            fi
            pkg_report_retained "${removable[@]}"
        fi
    fi
    if [[ ! -s $TX/services && ( -f $TX/created-user || -f $TX/created-group ) ]]; then
        remove_service_user || failed=1
    fi
    if ! svc_reload_units || ! check_service_ownership; then failed=1; fi
    if [[ -s $TX/cc ]]; then restore_sysctl_value net.ipv4.tcp_congestion_control "$(cat "$TX/cc")" || failed=1; fi
    if [[ -s $TX/qdisc ]]; then restore_sysctl_value net.core.default_qdisc "$(cat "$TX/qdisc")" || failed=1; fi
    fw_undo_tx || failed=1
    while read -r s active enabled; do
        # Keep services stopped if the binaries, configuration or rules are still incomplete.
        (( ! failed )) || break
        [[ -n $s ]] || continue
        if ! in_list "$s" "${MANAGED_SERVICES[@]}" || [[ $active != [01] || $enabled != [01] ]]; then failed=1; continue; fi
        # Reload can change which unit a name resolves to, including on a legacy snapshot.
        svc_state_line current_state "$s" verify "$active" || { failed=1; break; }
        if [[ -z $current_state ]]; then
            ui_err "恢复后的服务 $s 不存在。"; failed=1; break
        fi
        if [[ $enabled == 0 && $current_state != "$s "[01]' 0' ]]; then
            ui_err "服务 $s 的启用状态与快照不符。"; failed=1; break
        fi
        if [[ $enabled == 1 && $current_state != "$s "[01]' 1' ]]; then
            svc_do enable "$s" >/dev/null 2>&1 || {
                svc_fail "$s" "恢复服务 $s 的开机自启失败。" || failed=1; break
            }
            svc_state_line current_state "$s" verify "$active" || { failed=1; break; }
            if [[ $current_state != "$s "[01]' 1' ]]; then
                ui_err "恢复后未能确认服务 $s 已启用开机自启。"; failed=1; break
            fi
        fi
        if [[ $active == 1 ]]; then
            svc_do start "$s" >/dev/null 2>&1 || {
                svc_fail "$s" "恢复服务 $s 的运行状态失败。" || failed=1; break
            }
            svc_state_line current_state "$s" verify || { failed=1; break; }
        fi
        if [[ $current_state != "$s $active $enabled" ]]; then
            ui_err "服务 $s 的运行或自启状态与快照不符。"; failed=1; break
        fi
    done < "$TX/services"
    if [[ -s $TX/created-dirs ]]; then remove_created_dirs < "$TX/created-dirs"; fi
    if (( failed )); then
        KEEP_TX=1
        ui_err '恢复未完成。请保留快照，重新运行脚本重试。'
        ui_note "快照目录：$TX"
        return 1
    fi
    tx_finish || return 1
    ui_line '已恢复到操作前的状态。'
}

tx_finish() {
    # Removing ready is the commit point. After this point cleanup must not undo the restored/committed state.
    rm -f -- "$TX/ready" || { KEEP_TX=1; ui_err "无法移除事务标记，恢复快照已保留：$TX"; return 1; }
    TX_ACTIVE=0
    tx_discard_incomplete || { ui_err "文件处理已完成。重新运行脚本可重试清理事务目录：$TX"; return 1; }
}

tx_commit() { tx_finish; }

tx_recover_if_needed() {
    local running_digest='' marker
    [[ -e $TX || -L $TX ]] || return 0
    [[ ! -L $TX && -d $TX ]] || fatal "事务路径不是普通目录，无法安全恢复：$TX"
    if [[ ! -f $TX/ready || -L $TX/ready ]]; then
        tx_discard_incomplete || fatal "无法清理事务目录。请保留并检查 $TX。"
        return 0
    fi
    tx_systemd_snapshot || fatal "无法确认快照使用 systemd，请检查 $TX。"
    # Keep a reference to this exact ready marker while another session may recover.
    local marker_fd
    exec {marker_fd}<"$TX/ready" || fatal '无法打开事务标记。'
    marker=/proc/$BASHPID/fd/$marker_fd
    release_lock || exit 1
    ui_warn '发现上次操作留下的快照。'
    if ! ask_yes '现在恢复到上次操作之前的状态？'; then
        fatal '需要先完成恢复，才能进行其他操作。'
    fi
    acquire_lock
    check_private_dirs || exit 1
    verify_running_script || exit 1
    if [[ ! -e $TX && ! -L $TX ]]; then exec {marker_fd}<&-; return 0; fi
    [[ -f $TX/ready && ! -L $TX/ready && $TX/ready -ef $marker ]] || fatal '等待期间快照已变化，请重新运行脚本。'
    exec {marker_fd}<&-
    tx_systemd_snapshot || fatal '无法核实当前快照的服务管理方式。'
    if [[ $SOURCE_PATH == "$SELF_SCRIPT_PATH" ]]; then
        running_digest=$(sha256sum < "$SOURCE_PATH") || fatal '无法核对当前管理脚本。'
    fi
    TX_ACTIVE=1
    tx_rollback || fatal '恢复失败。'
    if [[ -n $running_digest ]] && { [[ ! -f $SELF_SCRIPT_PATH ]] || [[ $(sha256sum < "$SELF_SCRIPT_PATH") != "$running_digest" ]]; }; then
        ui_warn '恢复已完成，托管脚本已变化。请重新运行下载的脚本。'
        exit 1
    fi
}

is_stale_stage() {
    local dir=$1 suffix=${1#"$STAGE_BASE".}
    [[ $dir != "$STAGE" && $suffix =~ ^(live[.])?[a-zA-Z0-9]{8}$ && ! -L $dir && -d $dir && -O $dir ]]
}

remove_stage() {
    check_transaction_mounts "$1" && rm -rf -- "$1"
}

clean_stale_stages() {
    local d
    for d in "$STAGE_BASE".*; do
        is_stale_stage "$d" || continue
        # Other editors can be idle without holding the management lock.
        # FD 8 pins their private stage until its final user is finished.
        (
            local rc=0
            exec 8<"$d" || { [[ ! -e $d && ! -L $d ]]; exit; }
            flock -n -E 42 8 || rc=$?
            (( rc != 42 )) || exit 0
            (( rc == 0 )) || exit 1
            [[ ! -L $d && $d -ef /proc/$BASHPID/fd/8 ]] || exit 0
            if [[ -f $d/step.log && ! -L $d/step.log ]]; then remove_stage "$d"
            else rmdir -- "$d" 2>/dev/null || true; fi
        ) || { ui_warn "无法清理临时目录：$d"; return 1; }
    done
    return 0
}

finish_action_lock() {
    local rc=0
    [[ $LOCK_OWNER == "$BASHPID" ]] || return 0
    if [[ -n $STAGE && ( -e $TX || -L $TX ) ]]; then
        ui_err "事务未完成，重新打开后可恢复：$TX"
        rc=1
    fi
    if (( ! TX_ACTIVE )); then release_lock || rc=1; fi
    return "$rc"
}

on_action_error() {
    local code=$1 line=$2 func=${3:-} failed_command=${4:-}
    [[ $BASHPID == "${ACTION_PID:-$BASHPID}" ]] || exit "$code"
    # Ctrl+C can reach both the action and its supervisor. The supervisor's
    # forwarded TERM (or another keypress) must not interrupt this rollback.
    trap '' INT TERM HUP PIPE
    trap - EXIT ERR
    set +e
    UI_BUF_ON=0
    case $code in
        130) step_end '已取消' ;;
        143) ui_step_fail; ui_err '操作被中止。' ;;
        *)
            ui_step_fail
            if (( ! DIE_SHOWN )) && [[ ! -e ${STAGE:-/nonexistent}/.died ]]; then
                if [[ $failed_command == return* || -z $failed_command ]]; then ui_err '操作没有完成。'
                else ui_err "执行出错：$failed_command"; fi
                ui_note "位置：${func:-main} 第 $line 行，退出码 $code"
            fi
            show_step_log ;;
    esac
    kill_jobs
    if (( TX_ACTIVE && ! KEEP_TX )); then tx_rollback || code=1; fi
    if [[ -n $STAGE ]] && ! remove_stage "$STAGE"; then
        ui_warn "临时目录未清理，可能留有日志和配置：$STAGE"
    fi
    finish_action_lock || code=1
    exit "$code"
}

on_action_exit() {
    local rc=$?
    [[ $BASHPID == "${ACTION_PID:-$BASHPID}" ]] || exit "$rc"
    trap '' INT TERM HUP PIPE
    trap - EXIT ERR
    set +e
    UI_BUF_ON=0
    if (( rc != 0 )); then ui_step_fail; fi
    kill_jobs
    if (( TX_ACTIVE && ! KEEP_TX )); then tx_rollback || rc=1; fi
    if [[ -n $STAGE ]] && ! remove_stage "$STAGE"; then
        ui_warn "临时目录未清理，可能留有日志和配置：$STAGE"
        if (( rc == 0 || rc == 20 || rc == RC_QUIET )); then rc=1; fi
    fi
    finish_action_lock || rc=1
    exit "$rc"
}

kill_jobs() {
    local j live i
    local -a pending=()
    mapfile -t pending < <(jobs -p)
    for j in "${pending[@]}"; do kill -TERM "$j" 2>/dev/null || true; done
    # Reap writers before deleting their stage. Probe traps forward cancellation
    # to timeout/OpenSSL; allow the bounded DNS lookup to finish as well.
    for (( i=0; i<120; i++ )); do
        live=0
        for j in "${pending[@]}"; do kill -0 "$j" 2>/dev/null && live=1 || true; done
        (( live )) || break
        sleep 0.1
    done
    for j in "${pending[@]}"; do
        kill -KILL "$j" 2>/dev/null || true
        wait "$j" 2>/dev/null || true
    done
    return 0
}

show_step_log() {
    [[ -n $STEP_LOG && -s $STEP_LOG ]] || return 0
    local l
    printf '  %s相关日志：%s\n' "$C_DIM" "$C_RESET" >&5
    while IFS= read -r l; do
        [[ -n ${l//[[:space:]]/} ]] || continue
        printf '  %s|%s %s\n' "$C_DIM" "$C_RESET" "$l" >&5
    done < <(tail -n 15 "$STEP_LOG" | terminal_text)
}

run_action() {
    # run_child provides the only subprocess boundary, so its $! is ACTION_PID.
    # Undo Bash's asynchronous INT default before installing our traps,
    # so foreground commands inherit normal keyboard-interrupt handling.
    trap - INT
    set -Eeuo pipefail
    ACTION_PID=$BASHPID
    # A nested action must never clean its parent's stage or unlock its description.
    STAGE='' STEP_LOG='' LOCK_OWNER='' DRAFT_GENERATION='' TX_ACTIVE=0 KEEP_TX=0
    trap 'on_action_error $? $LINENO "${FUNCNAME[0]:-}" "$BASH_COMMAND"' ERR
    trap 'on_action_error 130 $LINENO' INT
    trap 'on_action_error 143 $LINENO' TERM HUP
    trap 'TUI_RESIZED=1' WINCH
    trap on_action_exit EXIT
    prepare_runtime
    [[ $1 != : ]] || return 0
    make_dir "$(dirname -- "$STAGE_BASE")"
    STAGE=$(mktemp -d "$STAGE_BASE.live.XXXXXXXX")
    exec 8<"$STAGE"
    flock -x 8
    STEP_LOG=$STAGE/step.log
    : > "$STEP_LOG"
    check_private_dirs || return 1
    "$@" 2>> "$STEP_LOG"
}

run_child() {
    local -a INPUT_SUPERVISORS=("${INPUT_SUPERVISORS[@]}" "$BASHPID")
    local __rc_pid='' __rc_cancel=0 __rc_sent=0 __rc_status=0 __rc_retry __rc_saved
    local __rc_int __rc_term __rc_hup __rc_err
    __rc_int=$(trap -p INT); __rc_term=$(trap -p TERM)
    __rc_hup=$(trap -p HUP); __rc_err=$(trap -p ERR)
    trap - ERR
    set +e
    CHILD_RUNNING=1
    # Waiting on an asynchronous child lets the supervising shell forward a
    # signal addressed only to its PID. Explicit stdin keeps interactive reads.
    # Send once: a second request must not interrupt the child's rollback.
    trap 'if (( __rc_cancel == 0 )); then __rc_cancel=130; if [[ -n $__rc_pid ]]; then __rc_sent=1; kill -INT "$__rc_pid" 2>/dev/null || :; fi; fi' INT
    trap 'if (( __rc_cancel == 0 )); then __rc_cancel=143; if [[ -n $__rc_pid ]]; then __rc_sent=1; kill -TERM "$__rc_pid" 2>/dev/null || :; fi; fi' TERM HUP
    run_action "$@" <&0 &
    __rc_pid=$!
    case $__rc_cancel:$__rc_sent in
        130:0) kill -INT "$__rc_pid" 2>/dev/null || true ;;
        143:0) kill -TERM "$__rc_pid" 2>/dev/null || true ;;
    esac
    while :; do
        wait "$__rc_pid"
        __rc_status=$?
        (( __rc_status > 128 )) || break
        if ! kill -0 "$__rc_pid" 2>/dev/null; then
            # A trapped signal and child exit can coincide. Keep the first status if already collected.
            __rc_retry=0
            wait "$__rc_pid" 2>/dev/null || __rc_retry=$?
            (( __rc_retry == 127 )) || __rc_status=$__rc_retry
            break
        fi
    done
    __rc_pid=''
    CHILD_RC=$__rc_status
    if (( __rc_cancel )); then
        # A failed cleanup and a completed uninstall both have meaningful results.
        case $CHILD_RC in 0|130|143|"$RC_QUIET") CHILD_RC=$__rc_cancel ;; esac
    fi
    tty_echo "${INPUT_TTY_STATE:-echo}"
    tty_paste_marks off
    CHILD_RUNNING=0
    trap - INT TERM HUP ERR
    for __rc_saved in "$__rc_int" "$__rc_term" "$__rc_hup" "$__rc_err"; do
        [[ -z $__rc_saved ]] || eval "$__rc_saved"
    done
    set -e
    select_core_path
    if (( __rc_cancel )) && [[ -n $ACTION_PID ]]; then exit "$CHILD_RC"; fi
    if (( __rc_cancel == 143 )); then
        (( CHILD_RC != 20 )) || exit 0
        exit "$CHILD_RC"
    fi
    return 0
}

tx_snapshot_sysctl() {
    local key=$1 current=$2 file saved
    (( TX_ACTIVE )) || return 0
    [[ -f $TX/ready && $current =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
    case $key in
        net.ipv4.tcp_congestion_control) file=$TX/cc ;;
        net.core.default_qdisc) file=$TX/qdisc ;;
        *) return 1 ;;
    esac
    if [[ -s $file ]]; then
        saved=$(cat -- "$file") || return 1
        [[ $saved =~ ^[a-zA-Z0-9_-]+$ ]]
    else
        printf '%s\n' "$current" | atomic_write "$file" 600
    fi
}

run_sub() {
    run_child "$@"
    SUB_RC=$CHILD_RC
    if (( SUB_RC == RC_QUIET )); then return 0; fi
    if (( SUB_RC == 130 || SUB_RC == 143 )); then exit "$SUB_RC"; fi
    ui_pause
    return 0
}
