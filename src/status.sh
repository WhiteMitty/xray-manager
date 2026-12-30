# Status and logs.

action_restart() {
    check_service_ownership || return 1
    require_state
    (( STATE_READY )) || return 0
    ui_blank
    STEP_NO=0 STEP_TOTAL=2
    ui_step '重启服务'
    : > "$STEP_LOG"
    verify_service_user || return 1
    stop_owned_services runtime-only || return 1
    start_services runtime-only || return 1
    ui_step_done
    ui_step '检查运行状态'
    : > "$STEP_LOG"
    health_check
    ui_step_done
    ui_ok '服务已重启，运行正常。'
    warn_mldsa_site
}

# Read display-only socket state once per screen; ownership checks use listeners() separately.
status_listeners() {
    LC_ALL=C timeout -k 2 5 ss -H -nltu 2>/dev/null | LC_ALL=C awk '
        NF {
            if (($1 != "tcp" && $1 != "udp") || NF < 6 || $5 !~ /:[0-9]+$/) exit 1
            port=$5; sub(/^.*:/, "", port)
            if (port + 0 > 65535) exit 1
            key=$1 "/" (port + 0)
            if (!seen[key]++) print key
        }'
}

status_build() {
    local s v proto port label kind rc rows listening='' query_ok=0
    ui_page '运行状态' "$(scheme_label "$(scheme)")"
    ui_group '服务'
    while read -r s; do
        [[ -n $s ]] || continue
        rc=0; svc_active "$s" || rc=$?
        case $rc in
            0) v="${C_GREEN}运行中${C_RESET}" ;;
            1) v="${C_RED}未就绪${C_RESET}" ;;
            *) v="${C_YELLOW}查询失败${C_RESET}" ;;
        esac
        case $s in
            xray) ui_kv "$(svc_label "$s")" "$v" "$(st .installed.xray)" ;;
            zxray-ss) ui_kv "$(svc_label "$s")" "$v" "$(st .installed.ss)" ;;
            *) ui_kv "$(svc_label "$s")" "$v" ;;
        esac
    done <<< "$(wanted_services)"
    ui_blank
    ui_group '端口'
    kind=$(fw_kind)
    rows=$(public_ports) || { rows=''; ui_warn '无法读取对外端口。'; }
    if [[ -n $rows ]] && listening=$(status_listeners); then
        query_ok=1
        listening=$'\n'$listening$'\n'
    fi
    while read -r proto port label; do
        [[ -n $port ]] || continue
        if (( ! query_ok )); then v="${C_YELLOW}无法查询${C_RESET}"
        elif [[ $listening == *$'\n'"$proto/$port"$'\n'* ]]; then v="${C_GREEN}监听中${C_RESET}"
        else v="${C_RED}未监听${C_RESET}"; fi
        if [[ -n $kind ]]; then
            rc=0; fw_has "$kind" "$port/$proto" || rc=$?
            case $rc in
                0) v+="，$kind 已放行" ;;
                1) v+="，${C_YELLOW}$kind 未放行${C_RESET}" ;;
                3) v+="，${C_YELLOW}$kind 规则冲突${C_RESET}" ;;
                *) v+="，${C_YELLOW}$kind 状态未知${C_RESET}" ;;
            esac
        fi
        ui_kv "${proto^^} $port" "$v" "$label"
    done <<< "$rows"
    if cert_on; then cert_status; fi
    if mldsa_on; then
        ui_blank
        ui_group 'ML-DSA-65'
        s=$(st .reality.sni) rc=0
        site_fits_mldsa "$s" || rc=$?
        case $rc in
            0) ui_kv '伪装站点' "${C_GREEN}证书链 ${SITE_CHAIN[$s]%% *} 字节$C_RESET" "$s" ;;
            1) ui_kv '伪装站点' "$C_RED$s 不符合要求$C_RESET" "$SITE_NOTE。REALITY 节点会连不上。" ;;
            *) ui_kv '伪装站点' "${C_YELLOW}没有测出证书长度$C_RESET" "$s" ;;
        esac
    fi
    ui_blank
    tui_item 1 '最近日志' '' '每项服务最多 50 条'
    tui_item 2 '检查问题' '' '连不上时先看这里，只检查不修改'
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
    TUI_FOOT_PLAIN='1 查看日志   2 检查问题   回车 返回'
}

ck_row() {
    local color=$C_GREEN
    case $1 in warn) color=$C_YELLOW ;; bad) color=$C_RED ;; esac
    ui_kv "$2" "$color$3$C_RESET" "${4:-}"
}

# Seconds this clock is off, by the time a large site sends along.
clock_offset() {
    local host date now
    for host in www.cloudflare.com www.microsoft.com; do
        date=$(curl -q -sI --proto '=https' --connect-timeout 4 --max-time 8 "https://$host/" 2>/dev/null | tr -d '\r' | awk 'tolower($1) == "date:" {sub(/^[^ ]* /, ""); print; exit}')
        [[ -n $date ]] && date=$(date -d "$date" +%s 2>/dev/null) && now=$(date +%s) || continue
        printf '%d' $(( now > date ? now - date : date - now ))
        return 0
    done
    return 1
}

# Look for the usual reasons why a client cannot connect. Changes nothing.
show_checks() {
    local v host tag free
    ui_page '检查问题' "$(scheme_label "$(scheme)")"
    ui_line '正在检查，约需几秒…'
    ui_blank
    detect_public_ips
    for tag in 4 6; do
        v=NET_V$tag; v=${!v}; host=$(st ".net.v$tag")
        if [[ -z $host ]]; then continue
        elif [[ -z $v ]]; then ck_row warn "IPv$tag" '没有查到' "链接里是 $host"
        elif [[ $(ip_key "$v") == "$(ip_key "$host")" ]]; then ck_row ok "IPv$tag" '与链接一致' "$v"
        else ck_row bad "IPv$tag" '已经变了' "现在是 $v，请在「修改配置」重新应用"; fi
    done
    if v=$(clock_offset); then
        if (( v <= 20 )); then ck_row ok '系统时间' '准确'
        else ck_row bad '系统时间' "相差 $v 秒" '会导致 SS2022 和证书验证失败，请开启时间同步'; fi
    else ck_row warn '系统时间' '无法核对'; fi
    if cert_on; then
        domain_check "$(st .hy2.domain)"
        case $DOMAIN_STATE in
            ok) ck_row ok '域名解析' '正确' "$(st .hy2.domain)" ;;
            unknown) ck_row warn '域名解析' '无法查询' "$(st .hy2.domain)" ;;
            *) ck_row bad '域名解析' "$DOMAIN_NOTE" "$(st .hy2.domain)" ;;
        esac
        ui_kv '域名证书' "$(cert_summary)"
    fi
    if free=$(df -Pk -- "$DATA_DIR" 2>/dev/null | awk 'NR == 2 {print int($4 / 1024)}') && [[ -n $free ]]; then
        if (( free >= 200 )); then ck_row ok '磁盘空间' '够用' "剩余 $free MB"
        else ck_row bad '磁盘空间' '快满了' "剩余 $free MB"; fi
    fi
    for tag in $(jq -r '(.homes // [])[].tag' "$DRAFT"); do
        if home_probe "$tag"; then ck_row ok "$(home_label "$tag")" '已连接' "$(home_get "$tag" .name)"
        else ck_row bad "$(home_label "$tag")" '没有连上' "$(home_get "$tag" .name)"; fi
    done
    ui_blank
    ui_group '都正常还是连不上'
    ui_note "云安全组须放行：$(fw_wanted | awk '{printf "%s%s", (NR > 1 ? "、" : ""), $0}')"
    if scheme_has_reality "$(scheme)"; then ui_note 'REALITY：客户端核心太旧会被拒绝，请先更新客户端。'; fi
    if scheme_has_hy2 "$(scheme)"; then ui_note 'hy2：有的机房或运营商会丢弃 UDP 443，可换一个端口再试。'; fi
    ui_pause
}

LOG_SOURCES=() LOG_SERVICE='' LOG_RAW='' LOG_AUTO=1 LOG_FOLLOW=1

logs_build() {
    local s note
    LOG_SOURCES=()
    ui_page '最近日志'
    if (( TUI )); then ui_hint '最多显示 50 条。每 2 秒刷新，翻阅时暂停。'
    else ui_hint '最多显示 50 条。重新打开可刷新。'; fi
    ui_blank
    while read -r s; do
        [[ -n $s ]] || continue
        LOG_SOURCES+=("$s")
        note='服务日志'
        [[ $s != zxray-nginx ]] || note='优先查看 Nginx error.log'
        tui_item "${#LOG_SOURCES[@]}" "$(svc_label "$s")" '' "$note"
    done <<< "$(wanted_services)"
    TUI_FOOT='上下键 移动   回车 查看   Esc 返回'
}

log_fetch() {
    local s=$1
    {
        if [[ $s == zxray-nginx && -s $NGINX_DIR/error.log ]]; then
            tail -n 50 -- "$NGINX_DIR/error.log" 2>/dev/null
        else
            timeout -k 2 5 journalctl -q -u "$s" -n 50 --no-pager -o short-iso 2>/dev/null
        fi
    } | terminal_text 1024
}

log_view_read() {
    local fresh
    LOG_READ_CHANGED=0
    if fresh=$(log_fetch "$LOG_SERVICE"); then
        if (( LOG_READ_FAILED )) || [[ $fresh != "$LOG_RAW" ]]; then LOG_READ_CHANGED=1; fi
        LOG_RAW=$fresh LOG_READ_FAILED=0
    else
        (( LOG_READ_FAILED )) || LOG_READ_CHANGED=1
        LOG_READ_FAILED=1
    fi
}

log_view_measure() {
    local sz=''
    if input_is_tty; then sz=$(stty size <&"$INPUT_FD" 2>/dev/null || true); fi
    if [[ ! $sz =~ ^[0-9]+\ [0-9]+$ && -t 1 ]]; then sz="$(tput lines 2>/dev/null || true) $(tput cols 2>/dev/null || true)"; fi
    if [[ $sz =~ ^([0-9]+)\ ([0-9]+)$ ]] && (( BASH_REMATCH[1] > 0 && BASH_REMATCH[2] > 0 )); then
        UI_H=${BASH_REMATCH[1]} UI_W=${BASH_REMATCH[2]}
    fi
    (( UI_H >= 3 )) || UI_H=3
    (( UI_W >= 4 )) || UI_W=4
}

log_view_build() {
    local line wrapped piece
    UI_BUF=() TUI_HEAD=0
    if [[ -z $LOG_RAW ]]; then
        if (( LOG_READ_FAILED )); then UI_BUF=('未取得日志。'); else UI_BUF=('暂无日志。'); fi
    else
        while IFS= read -r line; do
            line=${line//$'\r'/}
            line=${line//$'\t'/    }
            strip_ansi "$line" line
            wrap_text "$line" "$UI_W" wrapped
            while IFS= read -r piece; do UI_BUF+=("$piece"); done <<< "$wrapped"
        done <<< "$LOG_RAW"
    fi
}

log_view_bottom() {
    local top=$(( ${#UI_BUF[@]} - LOG_VIEW_ROWS ))
    (( top >= 0 )) || top=0
    printf -v "$1" '%d' "$top"
}

log_view_rebuild() {
    local bottom toggle='继续'
    if (( LOG_AUTO )); then toggle='暂停'; fi
    footer_lines "Esc 返回   上下键 翻阅   a $toggle   r 刷新   PgUp/PgDn 翻页   End 最新" LOG_VIEW_FOOTER
    LOG_VIEW_ROWS=$(( UI_H - 1 - ${#LOG_VIEW_FOOTER[@]} ))
    # A window this short cannot show controls and a log row. The caller's menu can use plain mode.
    (( LOG_VIEW_ROWS > 0 )) || exit 0
    log_view_build
    log_view_bottom bottom
    if (( LOG_FOLLOW )); then TUI_TOP=$bottom
    else
        (( TUI_TOP >= TUI_HEAD )) || TUI_TOP=$TUI_HEAD
        (( TUI_TOP <= bottom )) || TUI_TOP=$bottom
    fi
}

log_view_draw() {
    local row line pos out='' status='已暂停'
    local -a frame=()
    if (( LOG_READ_FAILED )); then status='读取失败'
    elif (( LOG_AUTO )); then status='每 2 秒刷新'; fi
    fit_width " $(svc_label "$LOG_SERVICE") | 最近 50 条 | $status" "$UI_W" line end
    frame+=("$C_TITLE$line$C_RESET")
    for (( row = 0; row < LOG_VIEW_ROWS; row++ )); do
        frame+=("${UI_BUF[$(( TUI_TOP + row ))]-}")
    done
    frame+=("${LOG_VIEW_FOOTER[@]}")
    for row in "${!frame[@]}"; do
        (( ! TUI_PREV_OK )) || [[ ${frame[$row]} != "${TUI_PREV[$row]-}" ]] || continue
        printf -v pos '\e[%d;1H\e[2K' $(( row + 1 ))
        out+=$pos${frame[$row]}
    done
    TUI_PREV=("${frame[@]}") TUI_PREV_OK=1
    printf '%s' "$out" >&4
}

log_view() (
    # Isolate full-screen dimensions, buffers and signal cleanup from all menus.
    local k bottom ticks=0 step tty_state='' LOG_VIEW_ACTIVE=0 LOG_VIEW_ROWS=0
    local LOG_READ_FAILED=0 LOG_READ_CHANGED=0 empty='暂无日志。'
    local -a LOG_VIEW_FOOTER=()
    LOG_SERVICE=$1 LOG_RAW='' LOG_AUTO=1 LOG_FOLLOW=1
    log_view_read
    if (( ! TUI )); then
        if (( LOG_READ_FAILED )); then empty='无法读取日志。'; fi
        printf '\n%s - 最近 50 条日志\n%s\n' "$(svc_label "$LOG_SERVICE")" "${LOG_RAW:-$empty}" >&4
        ui_pause
        return 0
    fi
    tty_state=$(stty -g <&"$INPUT_FD" 2>/dev/null || true)
    trap 'printf "\e[0m\e[?1049l\e[?25h" >&4; [[ -z $tty_state ]] || stty "$tty_state" <&"$INPUT_FD" 2>/dev/null || true' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    trap 'TUI_RESIZED=1' WINCH
    LOG_VIEW_ACTIVE=1
    [[ -z $tty_state ]] || stty susp undef <&"$INPUT_FD" 2>/dev/null || true
    printf '\e[?1049h\e[H\e[2J' >&4
    log_view_measure
    TUI_TOP=0 TUI_PREV_OK=0 TUI_RESIZED=0
    log_view_rebuild
    ui_flush
    tty_echo -echo
    tui_cursor off
    while :; do
        log_view_draw
        tui_read_key k timed
        case $k in
            ESC|q|Q|LEFT) break ;;
            RESIZE) log_view_measure; TUI_PREV_OK=0; log_view_rebuild ;;
            TICK)
                ticks=$(( ticks + 1 ))
                if (( LOG_AUTO && ticks >= 2 )); then
                    ticks=0
                    log_view_read
                    if (( LOG_READ_CHANGED )); then log_view_rebuild; fi
                fi ;;
            r|R)
                log_view_read
                log_view_rebuild ;;
            a|A)
                LOG_AUTO=$(( 1 - LOG_AUTO ))
                if (( LOG_AUTO )); then
                    LOG_FOLLOW=1
                    log_view_read
                fi
                ticks=0
                log_view_rebuild ;;
            END)
                LOG_AUTO=1 LOG_FOLLOW=1 ticks=0
                log_view_read
                log_view_rebuild ;;
            UP|DOWN|PGUP|PGDN|HOME)
                if (( LOG_AUTO )); then
                    LOG_AUTO=0 LOG_FOLLOW=0
                    log_view_rebuild
                fi
                LOG_FOLLOW=0
                step=1
                [[ $k != PGUP && $k != PGDN ]] || step=$LOG_VIEW_ROWS
                (( step >= 1 )) || step=1
                log_view_bottom bottom
                case $k in
                    UP|PGUP) TUI_TOP=$(( TUI_TOP - step )) ;;
                    DOWN|PGDN) TUI_TOP=$(( TUI_TOP + step )) ;;
                    HOME) TUI_TOP=$TUI_HEAD ;;
                esac
                (( TUI_TOP >= TUI_HEAD )) || TUI_TOP=$TUI_HEAD
                (( TUI_TOP <= bottom )) || TUI_TOP=$bottom ;;
            b|B) go_home_if_b b || true ;;
        esac
    done
)

logs_menu() {
    local sel=0
    while :; do
        tui_menu logs_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        log_view "${LOG_SOURCES[$TUI_CUR]}"
    done
}

action_status() {
    local sel=0
    require_state
    release_lock || return 1
    (( STATE_READY )) || return 0
    if mldsa_on; then
        ui_note '正在检测伪装站点的证书…'
        site_measure "$(st .reality.sni)" "$(sni_probe_family)" || true
    fi
    while :; do
        tui_menu status_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || exit "$RC_QUIET"
        if [[ ${TUI_IKEYS[$TUI_CUR]} == 2 ]]; then show_checks; else logs_menu; fi
    done
}

system_running() {
    local s services=$1
    [[ -n $services ]] || return 2
    while read -r s; do
        [[ -n $s ]] || continue
        svc_active "$s" || return $?
    done <<< "$services"
    return 0
}

home_alerts() {
    local running=$1 port_rows=$2 cur=$3 proto port rest f kind='' xv rc listeners missing=0 first=''
    local -a a=()
    if [[ -z $port_rows ]]; then
        a+=('无法读取方案端口')
    elif (( running == 2 )); then
        a+=('请检查 systemd 是否可用')
    elif (( ! running )); then
        a+=('请到「更新与维护 → 运行状态」查看日志')
    elif listeners=$(status_listeners); then
        listeners=$'\n'$listeners$'\n'
        while read -r proto port rest; do
            [[ $proto == tcp || $proto == udp ]] && valid_port "$port" || continue
            if [[ $listeners != *$'\n'"$proto/$port"$'\n'* ]]; then
                (( missing += 1 ))
                [[ -n $first ]] || first="${proto^^} $port"
            fi
        done <<< "$port_rows"
        case $missing in
            0) ;;
            1) a+=("$first 未监听") ;;
            *) a+=("$missing 项监听缺失，见「运行状态」") ;;
        esac
    else
        a+=('无法查询监听端口，请检查 ss 命令')
    fi
    if [[ -n $port_rows && $(st '.firewall // "auto"') == auto ]]; then kind=$(fw_kind); fi
    if [[ -n $kind ]]; then
        local -A checked=()
        while read -r proto port rest; do
            [[ $proto == tcp || $proto == udp ]] && valid_port "$port" || continue
            f=$port/$proto
            [[ -z ${checked[$f]:-} ]] || continue
            checked[$f]=1
            rc=0; fw_has "$kind" "$f" || rc=$?
            case $rc in
                0) ;;
                1) a+=("$kind 未放行 $f"); break ;;
                3) a+=("$kind 对 $f 有冲突规则"); break ;;
                *) a+=("无法查询 $kind 规则"); break ;;
            esac
        done <<< "$port_rows"
    fi
    if [[ -n $cur ]] && ver_ge "$cur" 26.12.22 && grep -Eq '"(finalRules|blackhole)"' "$CONFIG_FILE" 2>/dev/null; then
        a+=('配置含旧写法，请在「修改配置」重新应用')
    fi
    f=$DATA_DIR/update-check.json
    if [[ -n $cur && -f $f && ! -L $f && $(st .core.xray) == latest ]] \
        && xv=$(jq -er '.xray | strings | select(test("[[:cntrl:]]") | not)' "$f" 2>/dev/null) && (( ${#xv} <= 32 )) && valid_xray_version "${xv#v}" \
        && ! ver_ge "$cur" "$xv"; then
        a+=("Xray $xv 可更新")
    fi
    for f in "${a[@]}"; do ui_kv '' "$C_YELLOW! $f$C_RESET"; done
}

core_process_metrics() {
    local unit=$1 bin=$2 pid fd proc up='' mem=''
    [[ -e $bin ]] || return 1
    pid=$(timeout -k 2 5 systemctl show "$unit" -p MainPID --value 2>/dev/null) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] && { exec {fd}<"/proc/$pid"; } 2>/dev/null || return 1
    proc=/proc/$BASHPID/fd/$fd
    # Pin the process directory: a recycled numeric PID must not supply another process's metrics.
    if [[ $proc/exe -ef $bin ]] && pid_is_owned "$pid" && [[ $proc -ef /proc/$pid ]]; then
        up=$(proc_uptime "$proc") || up=''
        mem=$(proc_rss_mb "$proc") || mem=''
        exec {fd}<&-
        printf '%s:%s' "$up" "$mem"
    else
        exec {fd}<&-
        return 1
    fi
}

proc_uptime() {
    local st up hz
    local -a fs=()
    read -r st 2>/dev/null < "$1/stat" || return 1
    st=${st##*) }
    read -r -a fs <<< "$st"
    [[ ${fs[19]:-} =~ ^[0-9]+$ ]] || return 1
    hz=$(getconf CLK_TCK 2>/dev/null || true)
    [[ $hz =~ ^[0-9]+$ ]] && (( hz > 0 )) || hz=100
    read -r up _ 2>/dev/null < /proc/uptime || return 1
    up=${up%%.*}
    printf '%d' $(( up - fs[19] / hz < 0 ? 0 : up - fs[19] / hz ))
}

human_uptime() {
    local t=$1 d h m
    d=$(( t / 86400 )) h=$(( t % 86400 / 3600 )) m=$(( t % 3600 / 60 ))
    if (( d > 0 )); then printf '%d 天 %d 小时' "$d" "$h"
    elif (( h > 0 )); then printf '%d 小时 %d 分钟' "$h" "$m"
    elif (( m > 0 )); then printf '%d 分钟' "$m"
    else printf '不到 1 分钟'; fi
}

proc_rss_mb() {
    local k v u
    while read -r k v u; do
        if [[ $k == VmRSS: && $v =~ ^[0-9]+$ ]]; then printf '%d' $(( (v + 512) / 1024 )); return 0; fi
    done 2>/dev/null < "$1/status"
    return 1
}

tcp_conn_count() {
    local ports
    [[ -n $1 ]] || return 1
    ports=$(awk '$1 == "tcp" {printf " %s", $2}' <<< "$1") || return 1
    [[ -n $ports ]] || { printf '0'; return 0; }
    timeout -k 1 3 ss -Htn state established 2>/dev/null | awk -v ps="$ports " '{n = split($3, a, ":"); if (index(ps, " " a[n] " ")) c++} END {print c + 0}'
}

# A version probe executes the file. Check both the search path and the final
# executable, including their ancestors, before probing a system installation.
private_staff_gid() {
    local PATH=/usr/sbin:/usr/bin:/sbin:/bin record name pass gid members accounts groups
    # An explicit group grant or a primary GID can make a local prefix replaceable.
    # Remote NSS may answer individual lookups without enumerating all members.
    # compat is locally enumerable only when neither local database delegates to NIS.
    LC_ALL=C awk '
        {sub(/#.*/, "")}
        $1 ~ /^(passwd|group|initgroups):$/ {
            seen[$1]=1
            for (i=2; i<=NF; i++) if ($i !~ /^(files|systemd|compat)$/) bad=1
        }
        END {exit (bad || !seen["passwd:"] || !seen["group:"])}
    ' "$ROOT/etc/nsswitch.conf" || return 1
    LC_ALL=C awk '/^[+-]/ {found=1} END {exit found}' "$ROOT/etc/passwd" "$ROOT/etc/group" || return 1
    record=$(timeout -k 1 4 getent group staff) || return 1
    [[ $record != *$'\n'* ]] || return 1
    IFS=: read -r name pass gid members <<< "$record"
    [[ $name == staff && $gid =~ ^[1-9][0-9]*$ && ( -z $members || $members == root ) ]] || return 1
    accounts=$(timeout -k 1 4 getent passwd) && [[ -n $accounts ]] || return 1
    groups=$(timeout -k 1 4 getent group) && [[ -n $groups ]] || return 1
    LC_ALL=C awk -F: -v gid="$gid" '$4 == gid && $3 != 0 {bad=1} END {exit bad}' <<< "$accounts" || return 1
    LC_ALL=C awk -F: -v gid="$gid" '$3 == gid && $4 != "" && $4 != "root" {bad=1} END {exit bad}' <<< "$groups" || return 1
    printf '%s' "$gid"
}

trusted_path_entries() {
    local purpose=$1 PATH=/usr/sbin:/usr/bin:/sbin:/bin item meta owner gid mode perms index=0 staff_gid=''
    shift
    local -a paths=("$@")
    meta=$(stat -Lc '%u:%g:%a' -- "${paths[@]}" 2>/dev/null) || return 1
    while IFS=: read -r owner gid mode; do
        item=${paths[index++]}
        [[ $owner == 0 || $owner == "$EUID" ]] && [[ $mode =~ ^[0-7]{1,4}$ ]] || return 1
        (( (8#$mode & 0022) != 0 )) || continue
        case $item in
            "$ROOT/usr/local"|"$ROOT/usr/local/bin"|"$ROOT/usr/local/lib"|"$ROOT/usr/local/share") ;;
            "$ROOT/usr/local/etc") [[ $purpose == managed ]] || return 1 ;;
            *) return 1 ;;
        esac
        [[ $owner == 0 && $mode == 2775 && -d $item && ! -L $item ]] || return 1
        [[ $(readlink -f -- "$item") == "$item" ]] || return 1
        if [[ -z $staff_gid ]]; then staff_gid=$(private_staff_gid) || return 1; fi
        [[ $gid == "$staff_gid" ]] || return 1
        # GNU ls marks an extended ACL with '+', an unknown access method with '?'.
        perms=$(LC_ALL=C ls -ldn --color=never -- "$item" 2>/dev/null) || return 1
        case ${perms%% *} in drwxrwsr-x|drwxrwsr-x.) ;; *) return 1 ;; esac
    done <<< "$meta"
    (( index == ${#paths[@]} ))
}

trusted_executable_path() {
    local path=$1 real item PATH=/usr/sbin:/usr/bin:/sbin:/bin
    local -a entries=()
    [[ $path == /* && $path != *[[:cntrl:]]* && -f $path && -x $path ]] || return 1
    real=$(readlink -f -- "$path") || return 1
    [[ $real == /* && $real != *[[:cntrl:]]* ]] || return 1
    [[ -z $ROOT || ( $path == "$ROOT"/* && $real == "$ROOT"/* ) ]] || return 1
    for item in "$path" "$real"; do
        while [[ $item != / && $item != "$ROOT" ]]; do
            entries+=("$item")
            item=${item%/*}; item=${item:-/}
        done
        [[ $real != "$path" ]] || break
    done
    entries+=("${ROOT:-/}")
    trusted_path_entries executable "${entries[@]}" || return 1
    printf '%s' "$real"
}

home_component_version() {
    local cmd=$1 managed=$2 slot='' bin real magic ver out search
    local -a paths=()
    local -A tried=()
    case $cmd in xray) slot=$XRAY_BIN ;; ssserver) slot=$SS_BIN ;; esac
    if [[ -n $slot && ( -e $slot || -L $slot ) ]]; then
        [[ ! -L $slot ]] || return 1
        paths=("$slot")
    else
        # A system copy must not stand in for the active, missing managed core.
        [[ $cmd != "$managed" ]] || return 1
        search="$ROOT/usr/local/sbin:$ROOT/usr/local/bin:$ROOT/usr/sbin:$ROOT/usr/bin:$ROOT/sbin:$ROOT/bin"
        [[ $cmd != nginx ]] || search+=":$ROOT/usr/local/nginx/sbin"
        [[ -n $ROOT ]] || search+="${PATH:+:$PATH}"
        mapfile -t paths < <(PATH="$search" type -aP "$cmd" 2>/dev/null)
    fi
    for bin in "${paths[@]}"; do
        real=$(trusted_executable_path "$bin") || continue
        [[ -z ${tried[$real]:-} ]] || continue
        tried[$real]=1
        # Linux cores and Nginx are native binaries. Skip script aliases (including manager launchers).
        LC_ALL=C IFS= read -r -d '' -n 4 magic 2>/dev/null < "$real" || continue
        [[ $magic == $'\177ELF' ]] || continue
        case $cmd in
            xray) ver=$(xray_version_of "$real") || continue ;;
            ssserver) ver=$(ss_version_of "$real") || continue ;;
            nginx)
                out=$(LC_ALL=C timeout -k 1 3 "$real" -v 2>&1) || continue
                ver=$(nginx_banner_version "$out") || continue ;;
        esac
        printf '%s' "$ver"
        return 0
    done
    return 1
}

home_read_versions() {
    local managed=$1 cmd ver
    local -n versions_out=$2
    for cmd in xray nginx ssserver; do
        if ver=$(home_component_version "$cmd" "$managed"); then versions_out[$cmd]=$ver; fi
    done
    return 0
}

home_core_versions() {
    local -n versions_in=$1
    local cmd name ver label='核心' entry stacked=0 room=$(( UI_W - 2 - LABEL_W - 8 ))
    if (( UI_W < 30 || ! UI_UTF8 )); then stacked=1; room=$(( UI_W - 10 )); fi
    for cmd in xray nginx ssserver; do
        ver=${versions_in[$cmd]:-}
        [[ -n $ver ]] || continue
        case $cmd in xray) name=Xray ;; nginx) name=Nginx ;; ssserver) name=SS-Rust ;; esac
        if (( stacked )) && [[ -n $label ]]; then ui_group "$label"; fi
        # Version strings contain ASCII only. Keep every suffix in the same column.
        ver=v$ver
        while [[ -n $ver ]]; do
            printf -v entry '%-8s%s' "$name" "${ver:0:room}"
            if (( stacked )); then ui_emit "  $entry"; else ui_kv "$label" "$entry"; fi
            name='' label='' ver=${ver:room}
        done
    done
    return 0
}

home_status() {
    local installed=$1 running=0 compact=0 managed='' bin='' services unit stats='' up='' rows='' mem='' conn LABEL_W=8
    local -a metrics=()
    local -A versions=()
    (( UI_W >= 30 )) || LABEL_W=6
    if (( TUI && UI_H <= 18 )); then compact=1; fi
    if (( installed )); then
        ui_kv '方案' "$(scheme_label "$(scheme)")"
        services=$(wanted_services) || services=''
        # wanted_services lists the managed core before its optional Nginx frontend.
        unit=${services%%$'\n'*}
        case $unit in xray) managed=xray bin=$XRAY_BIN ;; zxray-ss) managed=ssserver bin=$SS_BIN ;; esac
        rows=$(public_ports) || rows=''
        local rc=0
        system_running "$services" || rc=$?
        if (( ! compact && rc != 2 )) && [[ -n $bin ]] && stats=$(core_process_metrics "$unit" "$bin"); then
            up=${stats%:*} mem=${stats#*:}
        fi
        if (( rc == 0 )); then
            running=1
            if [[ -n $up ]]; then ui_kv '状态' "${C_GREEN}运行中${C_RESET}" "$(human_uptime "$up")"
            else ui_kv '状态' "${C_GREEN}运行中${C_RESET}"; fi
        elif (( rc == 2 )); then
            running=2
            ui_kv '状态' "${C_YELLOW}查询失败${C_RESET}"
        else
            ui_kv '状态' "${C_YELLOW}服务未就绪${C_RESET}"
        fi
    else
        ui_kv '状态' '尚未部署'
    fi
    home_read_versions "$managed" versions
    if (( ! compact )); then home_core_versions versions; fi
    if [[ -n $stats ]]; then
        [[ -z $mem ]] || metrics+=("内存 $mem MB")
        if conn=$(tcp_conn_count "$rows"); then metrics+=("TCP 连接 $conn"); else conn=''; fi
        if (( ${#metrics[@]} )); then
            if (( UI_W >= 32 )); then ui_kv_words '用量' "${metrics[@]}"
            else
                [[ -z $mem ]] || ui_kv '内存' "$mem MB"
                [[ -z $conn ]] || ui_kv 'TCP 连接' "$conn"
            fi
        fi
    fi
    if (( installed )); then
        local cur=''
        [[ $managed != xray ]] || cur=${versions[xray]:-}
        home_alerts "$running" "$rows" "$cur"
    fi
    # Keep installed versions next to the first menu item in a short viewport.
    if (( compact )); then home_core_versions versions; fi
}
