# systemd services, the service user and health checks.

svc_exists() {
    local load rc=0
    load=$(timeout -k 2 5 systemctl show "$1" -p LoadState --value 2>>"${STEP_LOG:-/dev/null}") || rc=$?
    case $rc:$load in
        0:not-found|4:not-found) return 1 ;;
        0:loaded|0:masked|0:bad-setting|0:error|0:stub|0:merged) return 0 ;;
        *) return 2 ;;
    esac
}

svc_active() {
    local active rc=0
    active=$(timeout -k 2 5 systemctl show "$1" -p ActiveState --value 2>>"${STEP_LOG:-/dev/null}") || rc=$?
    case $rc:$active in
        0:active|0:reloading|0:refreshing) return 0 ;;
        0:inactive|4:inactive|0:failed|0:activating|0:deactivating|0:maintenance) return 1 ;;
        *) return 2 ;;
    esac
}

svc_command() (
    umask 022
    timeout -k 5 45 systemctl "$@" >/dev/null 3>&- 4>&- 5>&- 8>&- 9>&-
)

svc_do() { svc_command "$@" 2>>"${STEP_LOG:-/dev/null}"; }

# Confirm the same managed unit is idle immediately before bypassing a failed stop
# or accepting a damaged unit for a repair snapshot. Missing/duplicate fields fail.
svc_broken_idle() {
    local -n detail_out=$5
    local s=$1 load=$2 active=$3 enabled=$4 data line key value reason='' rc=0
    detail_out=''
    local -A required=([Id]="$s.service" [FragmentPath]="$SYSTEMD_DIR/$s.service"
        [LoadState]="$load" [ActiveState]="$active" [UnitFileState]="$enabled"
        [Job]='' [MainPID]=0 [ControlPID]=0 [ControlGroup]='')
    in_list "$s" "${MANAGED_SERVICES[@]}" || return 1
    if [[ ( $load != bad-setting && $load != error ) || ( $active != inactive && $active != failed ) ]]; then
        reason='首次查询无法同时确认单元加载异常且已停止。'
    else
        data=$(timeout -k 2 5 systemctl show "$s" --all -p Id -p FragmentPath -p LoadState -p ActiveState \
            -p UnitFileState -p Job -p MainPID -p ControlPID -p ControlGroup 2>>"${STEP_LOG:-/dev/null}") || rc=$?
        if (( rc )); then
            reason="systemctl show 查询失败（退出码 $rc）。"
        else
            while IFS= read -r line; do
                [[ $line == *=* ]] || { reason='属性行格式异常。'; break; }
                key=${line%%=*} value=${line#*=}
                case $key in
                    Id|FragmentPath|LoadState|ActiveState|UnitFileState|Job|MainPID|ControlPID|ControlGroup) ;;
                    *) reason='查询返回了未请求的属性。'; break ;;
                esac
                [[ ${required[$key]+set} ]] || { reason="属性 $key 重复。"; break; }
                if [[ $value != "${required[$key]}" ]]; then
                    case $key in
                        Id|FragmentPath) reason="属性 $key 与托管单元不符，无法确认归属。" ;;
                        Job) reason='Job 非空，systemd 仍报告有作业。' ;;
                        MainPID|ControlPID) reason="$key 非零，无法确认进程已退出。" ;;
                        ControlGroup) reason='ControlGroup 非空，无法确认控制组已释放。' ;;
                        *) reason="两次查询的 $key 不一致。" ;;
                    esac
                    break
                fi
                unset 'required[$key]'
            done <<< "$data"
            if [[ -z $reason ]]; then
                for key in "${!required[@]}"; do reason="缺少属性 $key。"; break; done
            fi
        fi
    fi
    [[ -n $reason ]] || return 0
    # The forward error handler displays the step log. Recovery and logless calls
    # pass the reason back so the caller can finish its step before printing it.
    if (( ! IN_ROLLBACK )) && [[ -n $STEP_LOG && $STEP_LOG != /dev/null ]]; then
        if printf '%s\n' "$s：$reason" >> "$STEP_LOG"; then return 1; fi
    fi
    detail_out="$s：$reason"
    return 1
}

svc_fail() {
    local dir="$SYSTEMD_DIR/$1.service.d" file
    shift
    for file in "$dir"/*.conf; do
        if [[ -f $file || -L $file ]]; then
            set -- "$@" "请检查本地覆盖配置：$dir/"
            break
        fi
    done
    die "$@"
}

svc_stop_disable() {
    local state enabled load active raw detail='' native='' rc=0 exists_rc=0
    svc_state_line state "$1" stop || return 1
    [[ -n $state ]] || return 0
    read -r _ _ enabled load active raw <<< "$state"
    # Always request stop, including for inactive units with a queued restart.
    if (( IN_ROLLBACK )); then
        # The forward step log has already been shown or is unavailable.
        native=$(svc_command stop "$1" 2>&1) || rc=$?
    else
        svc_do stop "$1" || rc=$?
    fi
    if (( rc != 0 )); then
        # systemd may collect a cached unit between the state query and stop.
        if (( rc == 5 )) && [[ $enabled == removed && ! -e $SYSTEMD_DIR/$1.service && ! -L $SYSTEMD_DIR/$1.service ]]; then
            svc_exists "$1" || exists_rc=$?
            (( exists_rc != 1 )) || return 0
        fi
        # systemctl reports NoSuchUnit (5) for certain inactive, invalid units.
        if (( rc != 5 )) || [[ -z $load ]] || ! svc_broken_idle "$1" "$load" "$active" "$raw" detail; then
            if [[ -n $native ]]; then native=$(printf '%s\n' "$native" | tail -n 3 | terminal_text); fi
            svc_fail "$1" "未能停止服务 $1（退出码 $rc），已中止文件修改。" ${detail:+"$detail"} ${native:+"systemctl：$native"}
            return 1
        fi
    fi
    [[ ${2:-disable} != runtime-only ]] || return 0
    case $enabled in
        1) svc_do disable "$1" || { die "未能取消 $1 的开机自启。"; return 1; } ;;
        runtime) svc_do disable --runtime "$1" || { die "无法取消 $1 的临时自启。"; return 1; } ;;
    esac
    return 0
}

svc_reload_units() {
    timeout -k 5 15 systemctl daemon-reload
}

write_service() {
    local name=$1 cmd=$2 args=$3 desc=$4 user=$5 lowport=$6 env=${7:-} rw=${8:-} run=${9:-} pre=${10:-} after=${11:-}
    local file
    local -a lines
    file=$STAGE/$name.service
    lines=("$MANAGED_TAG" '[Unit]' "Description=$desc" "After=network-online.target${after:+ $after}" "Wants=network-online.target${after:+ $after}" ''
        '[Service]' 'Type=simple')
    if [[ -n $run ]]; then lines+=("RuntimeDirectory=$run" 'RuntimeDirectoryMode=0755' 'RuntimeDirectoryPreserve=no'); fi
    if [[ $user != root ]]; then lines+=("User=$user" "Group=$user"); fi
    if [[ -n $env ]]; then lines+=("Environment=$env"); fi
    if [[ -n $pre ]]; then lines+=("ExecStartPre=$pre"); fi
    lines+=("ExecStart=$cmd $args" 'Restart=on-failure' 'RestartSec=3' 'TimeoutStartSec=30' 'TimeoutStopSec=15' 'LimitNOFILE=1048576')
    if [[ $user != root ]]; then
        if (( lowport )); then lines+=('AmbientCapabilities=CAP_NET_BIND_SERVICE' 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE')
        else lines+=('CapabilityBoundingSet='); fi
        lines+=('NoNewPrivileges=true')
    elif [[ $name == zxray-nginx ]]; then
        # Nginx binds the public port and signals workers after their UID/GID switch.
        lines+=('NoNewPrivileges=true' 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_SETUID CAP_SETGID CAP_KILL CAP_CHOWN')
    fi
    lines+=('ProtectSystem=full' 'ProtectHome=true' 'PrivateTmp=true')
    if [[ -n $rw ]]; then lines+=("ReadWritePaths=$rw"); fi
    lines+=('' '[Install]' 'WantedBy=multi-user.target')
    printf '%s\n' "${lines[@]}" > "$file" || return 1
    atomic_install "$file" "$SYSTEMD_DIR/$name.service" 644
}

verify_service_user() {
    local uid gid record name _group_passwd group_gid members groups
    uid=$(timeout -k 2 5 id -u "$SERVICE_USER" 2>/dev/null) \
        && gid=$(timeout -k 2 5 id -g "$SERVICE_USER" 2>/dev/null) \
        && record=$(timeout -k 2 5 getent group "$SERVICE_USER" 2>/dev/null) || {
        die "无法核实运行账户 $SERVICE_USER 的权限。"; return 1;
    }
    IFS=: read -r name _group_passwd group_gid members <<< "$record"
    [[ $record != *$'\n'* && $uid =~ ^[0-9]+$ && $gid =~ ^[0-9]+$ && ! $uid =~ ^0+$ && ! $gid =~ ^0+$ \
        && $name == "$SERVICE_USER" && $group_gid == "$gid" ]] || {
        die "运行账户 $SERVICE_USER 的权限不安全。" '需要非 root 用户，并使用同名的普通主组。'; return 1;
    }
    # systemd and setpriv --init-groups inherit all supplementary memberships.
    groups=$(timeout -k 2 5 id -G "$SERVICE_USER" 2>/dev/null) && [[ $groups == "$gid" ]] || {
        die "运行账户 $SERVICE_USER 只能属于同名主组。请运行 id -G $SERVICE_USER 检查。"; return 1;
    }
    service_group_private "$gid" "$members" || {
        die "无法确认 $SERVICE_USER 是同名组的唯一用户。" '请检查组成员以及使用该主组的其他账户。'; return 1;
    }
}

ensure_service_user() {
    local nologin=/usr/sbin/nologin rc=0
    timeout -k 2 5 getent passwd "$SERVICE_USER" >/dev/null 2>&1 || rc=$?
    case $rc in
        0) verify_service_user; return $? ;;
        2) ;;
        *) die "无法查询运行账户 $SERVICE_USER，已停止创建。"; return 1 ;;
    esac
    rc=0
    timeout -k 2 5 getent group "$SERVICE_USER" >/dev/null 2>&1 || rc=$?
    case $rc in
        0) die "同名用户组 $SERVICE_USER 已存在，已停止创建运行账户。"; return 1 ;;
        2) ;;
        *) die "无法查询用户组 $SERVICE_USER，已停止创建。"; return 1 ;;
    esac
    [[ -f $TX/ready ]] || { die '缺少账户恢复记录，已停止创建。'; return 1; }
    # Record intent before either tool can partially create an account/group.
    touch "$TX/created-user" "$TX/created-group" || return 1
    [[ -x $nologin ]] || nologin=/sbin/nologin
    [[ -x $nologin ]] || nologin=/bin/false
    timeout -k 2 15 useradd --system --no-create-home --home-dir /nonexistent --shell "$nologin" --user-group "$SERVICE_USER" || return 1
    verify_service_user || return 1
    SERVICE_USER_CREATED=1
}

service_group_private() {
    local gid=$1 members=$2 accounts member
    local -a group_members=()
    IFS=, read -r -a group_members <<< "$members"
    for member in "${group_members[@]}"; do
        [[ -z $member || $member == "$SERVICE_USER" ]] || return 1
    done
    accounts=$(timeout -k 2 5 getent passwd 2>/dev/null) && [[ -n $accounts ]] || return 1
    awk -F: -v g="$gid" -v u="$SERVICE_USER" '$4 == g && $1 != u {found=1} END {exit found ? 1 : 0}' <<< "$accounts"
}

service_group_removable() {
    local expected_gid=${1:-} rc=0 record name _group_passwd gid members
    record=$(timeout -k 2 5 getent group "$SERVICE_USER" 2>/dev/null) || rc=$?
    (( rc != 2 )) || return 2
    (( rc == 0 )) || return 1
    IFS=: read -r name _group_passwd gid members <<< "$record"
    [[ $record != *$'\n'* && $name == "$SERVICE_USER" && $gid =~ ^[0-9]+$ && ! $gid =~ ^0+$ ]] || return 1
    [[ -z $expected_gid || $gid == "$expected_gid" ]] || return 1
    # A once-private group may later be shared. Preserve its other users.
    service_group_private "$gid" "$members" || {
        ui_warn "无法确认用户组 $SERVICE_USER 仅供运行账户使用，保留账户和组。"; return 1;
    }
}

service_user_busy() {
    local uid=$1 status key real effective saved fs
    [[ -r /proc/self/status ]] || return 0
    for status in /proc/[0-9]*/status; do
        while read -r key real effective saved fs; do
            case $key in
                State:) [[ $real != Z ]] || break ;;
                Uid:)
                    [[ $uid == "$real" || $uid == "$effective" || $uid == "$saved" || $uid == "$fs" ]] && return 0
                    break ;;
            esac
        done 2>/dev/null < "$status" || { [[ ! -d ${status%/*} ]] || return 0; }
    done
    return 1
}

remove_service_user() {
    local expected=${1:-} expected_gid='' rc=0 group_rc=0 record name _passwd uid gid _gecos home shell groups group
    if [[ -n $expected ]]; then
        [[ $expected =~ ^[1-9][0-9]*:[1-9][0-9]*$ ]] || return 1
        expected_gid=${expected#*:}
    fi
    record=$(timeout -k 2 5 getent passwd "$SERVICE_USER" 2>/dev/null) || rc=$?
    (( rc == 0 || rc == 2 )) || return 1
    if (( rc == 0 )); then
        IFS=: read -r name _passwd uid gid _gecos home shell <<< "$record"
        [[ $record != *$'\n'* && $name == "$SERVICE_USER" && $uid =~ ^[0-9]+$ && ! $uid =~ ^0+$ \
            && $gid =~ ^[0-9]+$ && ! $gid =~ ^0+$ ]] || return 1
        # Keep accounts that were recreated or converted to another use.
        [[ -z $expected || $uid:$gid == "$expected" ]] || return 1
        [[ $home == /nonexistent ]] || return 1
        case $shell in /usr/sbin/nologin|/sbin/nologin|/bin/false) ;; *) return 1 ;; esac
        groups=$(timeout -k 2 5 id -G "$SERVICE_USER" 2>/dev/null) && [[ $groups =~ ^[0-9]+([[:blank:]]+[0-9]+)*$ ]] || return 1
        for group in $groups; do [[ $group == "$gid" ]] || return 1; done
        service_user_busy "$uid" && return 1
        expected_gid=$gid
    fi
    # userdel may also remove the private group. Check sharing first.
    service_group_removable "$expected_gid" || group_rc=$?
    (( group_rc == 0 || (group_rc == 2 && rc == 2) )) || return 1
    if (( rc == 0 )); then
        timeout -k 2 15 userdel "$SERVICE_USER" 2>/dev/null || return 1
        rc=0
        timeout -k 2 5 getent passwd "$SERVICE_USER" >/dev/null 2>&1 || rc=$?
    fi
    (( rc == 2 )) || return 1
    group_rc=0
    service_group_removable "$expected_gid" || group_rc=$?
    (( group_rc != 2 )) || return 0
    (( group_rc == 0 )) || return 1
    timeout -k 2 15 groupdel "$SERVICE_USER" 2>/dev/null || return 1
    rc=0
    timeout -k 2 5 getent group "$SERVICE_USER" >/dev/null 2>&1 || rc=$?
    (( rc == 2 ))
}

selinux_enforcing() {
    have getenforce && [[ $(getenforce 2>/dev/null || true) == Enforcing ]]
}

install_bin() {
    atomic_install "$1" "$2" 755 replace-link || return 1
    if have getenforce && [[ $(getenforce 2>/dev/null || true) != Disabled ]] && have chcon; then
        chcon -t bin_t -- "$2" 2>/dev/null || true
    fi
}

service_readable_files() {
    local check='
        if [ "$1" = --exec ]; then
            shift
            test -x "$1" || { printf "%s\n" "$1"; exit 1; }
            shift
        fi
        for f do test -r "$f" || { printf "%s\n" "$f"; exit 1; }; done'
    timeout -k 2 10 setpriv --reuid="$SERVICE_USER" --regid="$SERVICE_USER" --init-groups \
        /bin/sh -c "$check" _ "$@" 2>>"${STEP_LOG:-/dev/null}" 3>&- 4>&- 5>&- 8>&- 9>&-
}

check_service_access() {
    local bad rc=0
    bad=$(service_readable_files --exec "$@") || rc=$?
    (( rc != 0 )) || return 0
    if [[ -n $bad && $bad == "$1" ]]; then die "运行用户 $SERVICE_USER 无法执行 $bad。" '请检查核心的执行权限和上级目录的访问权限。'
    elif [[ -n $bad ]]; then die "运行用户 $SERVICE_USER 读不到 $bad。" '请检查文件的读取权限和上级目录的访问权限。'
    elif (( rc == 127 )); then die '无法运行 setpriv，请检查 util-linux 软件包。'
    else die '运行用户权限检查失败或超时。'; fi
    return 1
}

svc_state_line() {
    # Keep failures in the shell that owns the current step and spinner.
    local -n state_out=$1
    state_out=''
    shift
    local detail='' s=$1 purpose=${2:-snapshot} op a=0 e=0 rc=0 data key value id='' load='' active='' enabled='' seen=0
    case $purpose in
        snapshot|repair) op='备份服务状态' ;;
        verify) op='核对恢复结果' ;;
        stop) op='停止服务' ;;
        package) op='检查软件包占用' ;;
        update) op='检查更新前的服务状态' ;;
        *) die "未知的服务状态查询用途：$purpose。"; return 1 ;;
    esac
    data=$(timeout -k 2 5 systemctl show "$s" --all -p Id -p LoadState -p ActiveState -p UnitFileState 2>>"${STEP_LOG:-/dev/null}") || rc=$?
    (( rc == 0 || rc == 4 )) || {
        die "无法$op：查询 $s 失败或超时。"; return 1;
    }
    while IFS='=' read -r key value; do
        case $key in
            Id) (( (seen & 8) == 0 )) || break; id=$value; seen=$((seen | 8)) ;;
            LoadState) (( (seen & 1) == 0 )) || break; load=$value; seen=$((seen | 1)) ;;
            ActiveState) (( (seen & 2) == 0 )) || break; active=$value; seen=$((seen | 2)) ;;
            UnitFileState) (( (seen & 4) == 0 )) || break; enabled=$value; seen=$((seen | 4)) ;;
            *) break ;;
        esac
        key=''
    done <<< "$data"
    [[ $seen == 15 && -z $key && -n $id ]] || { die "无法$op：服务 $s 的状态信息不完整。"; return 1; }
    # A query by alias can report the canonical unit's own enablement.
    [[ $id == "$s.service" ]] || { die "无法$op：$s 实际指向 $id。"; return 1; }
    if [[ $load == not-found && $active == inactive && -z $enabled ]]; then return 0; fi
    (( rc == 0 )) || { die "无法$op：服务 $s 的查询结果与退出状态不一致。"; return 1; }
    case $load in
        loaded|masked) ;;
        bad-setting|error)
            [[ $purpose != package ]] || return 1
            if [[ $purpose != stop ]]; then
                if [[ $purpose != repair && ! ( $purpose == verify && ${3:-1} == 0 ) ]]; then
                    svc_fail "$s" "无法$op：服务 $s 加载异常（$load）。"; return 1
                fi
                case $enabled in
                    enabled|disabled|static) ;;
                    *) svc_fail "$s" "无法$op：损坏单元 $s 的启用方式无法原样恢复（${enabled:-未知}）。"; return 1 ;;
                esac
                svc_broken_idle "$s" "$load" "$active" "$enabled" detail || {
                    svc_fail "$s" "无法$op：未能确认损坏单元 $s 已停止且没有待执行作业。" ${detail:+"$detail"}; return 1;
                }
            fi ;;
        *) die "无法$op：服务 $s 的加载状态为 ${load:-未知}。"; return 1 ;;
    esac
    case $active in
        active|reloading) a=1 ;;
        inactive|failed) a=0 ;;
        activating|deactivating|refreshing|maintenance)
            if [[ $purpose == stop ]]; then a=1
            else die "无法$op：服务 $s 正在切换状态，请稍后重试。"; return 1; fi ;;
        *) die "无法$op：服务 $s 的运行状态为 ${active:-未知}。"; return 1 ;;
    esac
    if [[ $purpose == package || $purpose == update ]]; then
        # Only the caller's explicit list of idle, unconfigured states permits a purge.
        state_out="$s $a $enabled"
        return
    fi
    if [[ ( $purpose == snapshot || $purpose == repair ) && $a == 1 && ( $load == masked || $enabled == masked || $enabled == masked-runtime ) ]]; then
        die "服务 $s 已屏蔽但仍在运行，回滚时无法重启。请按需解除屏蔽或停止服务，再重试。"; return 1
    fi
    case $enabled in
        enabled) e=1 ;;
        enabled-runtime)
            if [[ $purpose == snapshot || $purpose == repair ]]; then
                die "服务 $s 仅临时启用（enabled-runtime），快照无法还原此状态。请按需设置为长期启用或停用，再重试。"; return 1
            fi
            e=runtime ;;
        disabled|static|masked|masked-runtime|indirect|generated|transient|linked|linked-runtime) e=0 ;;
        alias) die "无法$op：$s 是其他单元的别名。"; return 1 ;;
        bad|'')
            if [[ $purpose == stop && ( $load == bad-setting || $load == error ) ]]; then
                e=unknown
            elif [[ $purpose == stop && $IN_ROLLBACK == 1 && $load == loaded && -z $enabled ]] &&
                in_list "$s" "${MANAGED_SERVICES[@]}" && [[ -f $TX/ready && ! -L $TX/ready &&
                ! -e $SYSTEMD_DIR/$s.service && ! -L $SYSTEMD_DIR/$s.service ]]; then
                # The transaction removed this unit on disk, but systemd may still cache it until reload.
                local fragment
                fragment=$(timeout -k 2 5 systemctl show "$s" -p FragmentPath --value 2>>"${STEP_LOG:-/dev/null}") &&
                    [[ $fragment == "$SYSTEMD_DIR/$s.service" ]] || { die "无法核实缓存单元 $s 的归属。"; return 1; }
                e=removed
            else
                die "无法$op：服务 $s 的启动方式为 ${enabled:-未知}。"; return 1
            fi ;;
        *) die "无法$op：服务 $s 的启动方式为 $enabled。"; return 1 ;;
    esac
    if [[ $purpose == stop && $a == 0 && ( $load == bad-setting || $load == error ) ]]; then
        state_out="$s $a $e $load $active $enabled"
    else
        state_out="$s $a $e"
    fi
}

# Preserve command paths already occupied by another installer.
foreign_command_at() {
    [[ -e $1 || -L $1 ]] || return 1
    case $1 in
        "$QUICK_BIN") ! is_manager_launcher "$1" ;;
        "$PUBLIC_XRAY") (( ! LEGACY_CORE_OWNED )) && ! is_core_link && ! is_manager_launcher "$1" ;;
        *) return 1 ;;
    esac
}

svc_label() {
    case $1 in
        xray) printf 'Xray' ;;
        zxray-ss) printf 'SS-Rust' ;;
        zxray-nginx) printf 'Nginx 前置' ;;
        *) printf '%s' "$1" ;;
    esac
}

port_service() {
    if [[ $1 == REALITY || $1 == 网页 ]] && needs_nginx; then printf 'zxray-nginx'
    elif needs_ss_rust; then printf 'zxray-ss'
    else printf 'xray'; fi
}

wanted_services() {
    if needs_xray; then printf 'xray\n'; fi
    if needs_ss_rust; then printf 'zxray-ss\n'; fi
    if needs_nginx; then printf 'zxray-nginx\n'; fi
}

check_service_ownership() {
    local s file fragment rc owned
    local -a services=("${MANAGED_SERVICES[@]}")
    if (( $# )); then services=("$@"); fi
    for s in "${services[@]}"; do
        file=$SYSTEMD_DIR/$s.service
        owned=0
        if [[ -e $file || -L $file ]]; then
            is_managed_file "$file" || { die "同名服务 $s 不由本工具管理。"; return 1; }
            owned=1
        fi
        rc=0; svc_exists "$s" || rc=$?
        case $rc in
            0) ;;
            1) continue ;;
            *) die "无法查询服务 $s 的归属。"; return 1 ;;
        esac
        # A tagged file on disk may be shadowed by a transient or generated unit.
        fragment=$(timeout -k 2 5 systemctl show "$s" -p FragmentPath --value 2>>"${STEP_LOG:-/dev/null}") || {
            die "无法查询服务 $s 的生效单元文件。"; return 1;
        }
        # During recovery systemd may still hold our just-removed unit in memory.
        if [[ $fragment != "$file" || ( $owned == 0 && ( $IN_ROLLBACK != 1 || ! -f $TX/ready || -L $TX/ready ) ) ]]; then
            die "服务 $s 的生效单元不属于本工具。"; return 1
        fi
    done
}

pid_has_exited() {
    local state
    state=$(awk '/^State:/ {print $2; exit}' "/proc/$1/status" 2>/dev/null) || state=''
    # An unreadable status alone does not mean the process exited.
    [[ $state == Z || ! -d /proc/$1 ]]
}

stop_owned_services() {
    local s pid n pids rc=0 stopping_nginx_group=''
    check_service_ownership || return 1
    if [[ -f $SYSTEMD_DIR/zxray-nginx.service ]]; then stopping_nginx_group=$(nginx_unit_cgroup) || stopping_nginx_group=''; fi
    for s in "${MANAGED_SERVICES[@]}"; do svc_stop_disable "$s" "${1:-disable}" || return 1; done
    pids=$(timeout -k 2 5 pgrep -x '^(xray|ssserver|nginx(-light|-extras|-core|-full|[.]dpkg-new)?)$' 2>/dev/null) || rc=$?
    (( rc <= 1 )) || { die '无法检查遗留进程，已停止操作。'; return 1; }
    while read -r pid; do
        [[ -n $pid ]] || continue
        pid_is_owned "$pid" || continue
        kill -TERM "$pid" 2>/dev/null || true
        for n in 1 2 3 4 5 6 7 8 9 10; do
            pid_has_exited "$pid" && break
            pid_is_owned "$pid" || break
            sleep 0.2
        done
        if pid_is_owned "$pid" && ! pid_has_exited "$pid"; then
            kill -KILL "$pid" 2>/dev/null || true
            for n in 1 2 3 4 5; do
                pid_has_exited "$pid" && break
                sleep 0.2
            done
            if pid_is_owned "$pid" && ! pid_has_exited "$pid"; then
                die "托管进程 $pid 未能停止。"; return 1
            fi
        fi
    done <<< "$pids"
}

# Return the capability flag separately from the status of reading the draft.
core_bind_cap() {
    local core=$1 result=$2 first rows proto port label guard inner field needed=0
    if ! IFS= read -r first 2>/dev/null < "$ROOT/proc/sys/net/ipv4/ip_unprivileged_port_start" ||
        [[ ! $first =~ ^[0-9]{1,5}$ ]] || (( 10#$first > 65535 )); then
        first=1024
    fi
    case $core in
        Xray)
            rows=$(public_ports) && [[ -n $rows ]] || { die '无法读取 Xray 监听端口，已停止设置端口权限。'; return 1; } ;;
        SS-Rust)
            port=$(st .ss.port) && valid_port "$port" || { die '无法读取 SS-Rust 监听端口，已停止设置端口权限。'; return 1; }
            rows="tcp $port SS-Rust" ;;
        *) return 1 ;;
    esac
    while read -r proto port label; do
        [[ ( $proto == tcp || $proto == udp ) && -n $label ]] && valid_port "$port" || {
            die "$core 的监听端口无效，已停止设置端口权限。"; return 1;
        }
        [[ $label != 网页 ]] || continue
        if [[ $label == REALITY ]]; then
            guard=$(st .reality.guard) || { die '无法读取 REALITY 防护方式。'; return 1; }
            case $guard in
                nginx) field=.reality.internal ;;
                xray) field=.reality.gate ;;
                *) die 'REALITY 防护方式无效。'; return 1 ;;
            esac
            inner=$(st "$field") && valid_port "$inner" || { die 'REALITY 内部端口无效。'; return 1; }
            if (( 10#$inner < 10#$first )); then needed=1; fi
            # Nginx owns the public port; Xray binds the loopback port.
            [[ $guard != nginx ]] || continue
        fi
        if (( 10#$port < 10#$first )); then needed=1; fi
    done <<< "$rows"
    printf -v "$result" '%d' "$needed"
}

start_services() {
    local s
    svc_reload_units || { die '服务配置重载失败，已停止启动。'; return 1; }
    check_service_ownership || return 1
    while read -r s; do
        [[ -n $s ]] || continue
        if [[ ${1:-enable} != runtime-only ]]; then
            svc_do enable "$s" || { svc_fail "$s" "$(svc_label "$s") 开机自启设置失败。"; return 1; }
        fi
        svc_do start "$s" || {
            service_log_to_step "$s"; svc_fail "$s" "$(svc_label "$s") 启动失败或超时。"; return 1
        }
    done <<< "$(if self_site_on; then wanted_services | tac; else wanted_services; fi)"
}

service_log_to_step() {
    local s=$1 n=15
    # Keep both sources visible in show_step_log's 15-line window.
    if [[ $s == zxray-nginx && -s $NGINX_DIR/error.log ]]; then n=8; fi
    timeout -k 2 5 journalctl -u "$s" -n "$n" --no-pager -o cat >> "$STEP_LOG" 2>&1 || true
    if [[ $s == zxray-nginx && -s $NGINX_DIR/error.log ]]; then
        tail -n 7 "$NGINX_DIR/error.log" >> "$STEP_LOG" 2>&1 || true
    fi
    if [[ $s == zxray-nginx ]] && grep -Fq 'could not open error log file: open() "/var/log/nginx/error.log" failed (13: Permission denied)' "$STEP_LOG"; then
        printf '%s\n' '旧版 Nginx 读取配置前可能先报告默认日志无法打开。请同时查看后续启动和监听错误。' >> "$STEP_LOG"
    fi
}

wait_active() {
    local s=$1 deadline=$(( SECONDS + $2 )) rc
    while (( SECONDS < deadline )); do
        rc=0; svc_active "$s" || rc=$?
        case $rc in 0) return 0 ;; 1) ;; *) return 2 ;; esac
        sleep 0.5
    done
    return 1
}

# Public sockets must belong to the expected systemd main process, or to one
# of that Nginx master's workers. Inspect every owner in a single ss snapshot.
service_owns_listeners() {
    local rows=$1 unit=$2 main=$3 row pid ppid
    local -n detail=$4
    local -a owners
    detail=''
    [[ -n $rows && $main =~ ^[1-9][0-9]*$ ]] || { detail='服务没有有效的主进程'; return 1; }
    while IFS= read -r row; do
        listener_pids "$row" owners || { detail='监听记录缺少有效的 PID'; return 1; }
        for pid in "${owners[@]}"; do
            [[ $pid != "$main" ]] || continue
            if [[ $unit == zxray-nginx && /proc/$pid/exe -ef /proc/$main/exe ]]; then
                ppid=$(awk '/^PPid:/ {print $2; exit}' "/proc/$pid/status" 2>/dev/null) || ppid=''
                [[ $ppid != "$main" ]] || continue
            fi
            detail="监听进程 PID $pid 与服务主进程 PID $main 不符"
            return 1
        done
    done <<< "$rows"
}

# Family-filtered ss output can print a wildcard as *, 0.0.0.0 or [::].
listener_has_bind() {
    local rows=$1 port=$2 family=$3 expected=$4 socket address key
    while read -r _ _ _ socket _; do
        [[ $socket == *:"$port" ]] || continue
        address=${socket%:*}
        address=${address#\[}; address=${address%\]}
        if [[ $address == '*' ]]; then
            if [[ $family == 6 ]]; then address=::; else address=0.0.0.0; fi
        fi
        key=$(ip_key "$address") && [[ $key == "$expected" ]] && return 0
    done <<< "$rows"
    return 1
}

health_check() {
    local s proto port label i owner sockets main reason rows addr ss_addr_key ss_family='' family_rows rc
    if needs_ss_rust; then
        addr=$(jq -er '.server | strings | select(length > 0)' "$SS_CONFIG") || { die '无法读取 SS-Rust 的监听地址。'; return 1; }
        if [[ $addr == *:* ]]; then ss_family=6
        elif valid_ipv4 "$addr"; then ss_family=4; fi
        if [[ -n $ss_family ]]; then
            ss_addr_key=$(ip_key "$addr") || { die 'SS-Rust 的监听地址无效。'; return 1; }
        fi
    fi
    rows=$(public_ports) && [[ -n $rows ]] || { die '无法读取配置中的对外端口。'; return 1; }
    while read -r s; do
        [[ -n $s ]] || continue
        rc=0; wait_active "$s" 10 || rc=$?
        if (( rc )); then
            service_log_to_step "$s"
            if (( rc == 2 )); then svc_fail "$s" "无法查询 $(svc_label "$s") 的运行状态。"
            else svc_fail "$s" "$(svc_label "$s") 没有启动成功。"; fi
            return 1
        fi
    done <<< "$(wanted_services)"
    while read -r proto port label; do
        [[ -n $port ]] || continue
        owner=$(port_service "$label") || return 1
        for (( i = 0; i < 20; i++ )); do
            sockets=$(listeners "$proto" "$port") || { port_query_failed; return 1; }
            if [[ -n $sockets ]]; then
                main=$(timeout -k 2 5 systemctl show "$owner" -p MainPID --value 2>>"$STEP_LOG") || {
                    svc_fail "$owner" "无法查询 $(svc_label "$owner") 的主进程。"; return 1
                }
                if service_owns_listeners "$sockets" "$owner" "$main" reason; then
                    if [[ $owner != zxray-ss || -z $ss_family ]]; then break; fi
                    family_rows=$(listeners "$proto" "$port" "$ss_family") || { port_query_failed; return 1; }
                    if listeners_only_pid "$family_rows" "$main" && listener_has_bind "$family_rows" "$port" "$ss_family" "$ss_addr_key"; then break; fi
                    reason="未检测到 SS-Rust 主进程在 IPv$ss_family 地址 $addr 上监听"
                fi
            fi
            if (( i < 19 )); then sleep 0.5; fi
        done
        if (( i == 20 )); then
            service_log_to_step "$owner"
            if [[ -z $sockets ]]; then
                svc_fail "$owner" "${proto^^} $port（$label）未检测到监听。" "请查看下方 $(svc_label "$owner") 日志。"
            else
                svc_fail "$owner" "${proto^^} $port（$label）监听异常：$reason。"
            fi
            return 1
        fi
    done <<< "$rows"
    if scheme_has_reality "$(scheme)"; then reality_check || return 1; fi
    web_check
}

# Inspect every owner in the same ss snapshot used to check the bind address.
# Return 2 if an owner exited during inspection so startup can be polled again.
check_xray_listener_owners() {
    local port=$1 rows=$2 row pid exe name reason=''
    local -a argv=() owners
    while IFS= read -r row; do
        if ! listener_pids "$row" owners; then
            reason="REALITY 内部端口 TCP $port 的监听记录缺少有效的 PID。"
            break
        fi
        for pid in "${owners[@]}"; do
            if ! exe=$(readlink "/proc/$pid/exe" 2>/dev/null); then
                pid_has_exited "$pid" && return 2
                reason="无法核实 TCP $port（REALITY 内部端口）的监听进程 PID $pid。"
                break 2
            fi
            if [[ /proc/$pid/exe -ef $XRAY_BIN ]]; then
                if ! mapfile -d '' -t argv 2>/dev/null < "/proc/$pid/cmdline"; then
                    pid_has_exited "$pid" && return 2
                    reason="无法读取 TCP $port（REALITY 内部端口）监听进程 PID $pid 的启动参数。"
                    break 2
                fi
                if managed_core_argv xray "${argv[@]}"; then continue; fi
            fi
            pid_has_exited "$pid" && return 2
            name=${exe##*/}
            [[ $name =~ ^[a-zA-Z0-9_.+-]+$ ]] || name='其他程序'
            reason="TCP $port（REALITY 内部端口）被 $name（PID $pid）占用。"
            break 2
        done
    done <<< "$rows"
    [[ -z $reason ]] && return 0
    service_log_to_step xray
    die "$reason"
    return 1
}
