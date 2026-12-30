# BBR.

edit_bbr() {
    local c cur=1
    [[ $(st .bbr) == 1 ]] || cur=2
    option_page c "$cur" 'BBR' '控制本机 TCP 拥塞算法和默认队列。' \
        '开|内核支持时启用 BBR + fq' '关|撤销脚本的 BBR 设置'
    [[ -n $c && $c != "$cur" ]] || return 0
    if [[ $c == 1 ]]; then st_set .bbr 1; else st_set .bbr 0; fi
}

# Both values form one baseline; partial or concatenated JSON cannot restore it.
load_bbr_original() {
    local record=$DATA_DIR/bbr-original.json pair
    if [[ -L $record || ! -f $record ]] || ! pair=$(jq -ers '
        select(length == 1) | .[0] | select(type == "object") | [.cc, .qdisc]
        | select(all(.[]; type == "string" and length > 0 and (test("[^A-Za-z0-9_-]") | not)))
        | join(" ")' "$record"); then
        die "BBR 原始参数记录缺失或损坏：$record" '请核实原来的拥塞控制和队列算法，从备份恢复记录后重试。'
        return 1
    fi
    if (( $# )); then
        local -n bbr_values=$1
        IFS=' ' read -r -a bbr_values <<< "$pair"
    fi
    return 0
}

configure_bbr() {
    if [[ $(st .bbr) != 1 ]]; then
        restore_bbr_original || return 1
        if is_managed_file "$SYSCTL_FILE"; then
            rm -f -- "$SYSCTL_FILE" || return 1
        fi
        return 0
    fi
    local cc q
    timeout -k 2 10 modprobe tcp_bbr >/dev/null 2>&1 || true
    grep -qw bbr <<< "$(timeout -k 2 5 sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)" || return 0
    if [[ -e $SYSCTL_FILE || -L $SYSCTL_FILE ]] && ! is_managed_file "$SYSCTL_FILE"; then return 0; fi
    if ! cc=$(timeout -k 2 5 sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) \
        || ! q=$(timeout -k 2 5 sysctl -n net.core.default_qdisc 2>/dev/null) || [[ -z $cc || -z $q ]]; then
        ui_warn '无法读取原始网络参数，已跳过 BBR 设置。'
        return 0
    fi
    if [[ -e $DATA_DIR/bbr-original.json || -L $DATA_DIR/bbr-original.json ]] || is_managed_file "$SYSCTL_FILE"; then
        load_bbr_original || return 1
    fi
    if ! tx_snapshot_sysctl net.ipv4.tcp_congestion_control "$cc" \
        || ! tx_snapshot_sysctl net.core.default_qdisc "$q"; then
        ui_warn '无法保存网络参数恢复记录，已跳过 BBR 设置。'
        return 0
    fi
    if [[ ! -f $DATA_DIR/bbr-original.json ]]; then
        jq -n --arg cc "$cc" --arg q "$q" '{cc: $cc, qdisc: $q}' > "$STAGE/bbr-original.json" || return 1
        atomic_install "$STAGE/bbr-original.json" "$DATA_DIR/bbr-original.json" 600 || return 1
    fi
    atomic_write "$SYSCTL_FILE" 644 <<EOF || return 1
$MANAGED_TAG
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    if ! timeout -k 2 5 sysctl -p "$SYSCTL_FILE" >/dev/null 2>>"${STEP_LOG:-/dev/null}"; then
        ui_warn 'BBR 设置未能完全应用，已保留原始值供关闭或卸载时恢复。'
    fi
}

restore_sysctl_value() {
    local key=$1 value=$2 current
    [[ -n $value ]] || return 1
    current=$(timeout -k 2 5 sysctl -n "$key" 2>/dev/null) || return 1
    [[ $current != "$value" ]] || return 0
    [[ -z ${3:-} || $current == "$3" ]] || return 0
    timeout -k 2 5 sysctl -q -w "$key=$value" >/dev/null 2>>"${STEP_LOG:-/dev/null}" || return 1
    current=$(timeout -k 2 5 sysctl -n "$key" 2>/dev/null) || return 1
    [[ $current == "$value" ]]
}

restore_bbr_original() {
    if [[ ! -e $DATA_DIR/bbr-original.json && ! -L $DATA_DIR/bbr-original.json ]] && ! is_managed_file "$SYSCTL_FILE"; then return 0; fi
    if [[ -e $SYSCTL_FILE || -L $SYSCTL_FILE ]] && ! is_managed_file "$SYSCTL_FILE"; then
        ui_note 'BBR 配置已被替换，保留当前内核参数。'
        return 0
    fi
    local i current failed=0
    local -a keys=(net.ipv4.tcp_congestion_control net.core.default_qdisc) managed=(bbr fq) original=()
    load_bbr_original original || return 1
    # Capture both baselines before the first write. Leave later administrator changes alone.
    for i in "${!keys[@]}"; do
        current=$(timeout -k 2 5 sysctl -n "${keys[$i]}" 2>/dev/null) || { failed=1; continue; }
        if [[ $current != "${managed[$i]}" || $current == "${original[$i]}" ]]; then
            original[$i]=''
        else
            tx_snapshot_sysctl "${keys[$i]}" "$current" || failed=1
        fi
    done
    (( ! failed )) || { die '无法核实网络参数或保存恢复记录，已停止恢复 BBR。'; return 1; }
    for i in "${!keys[@]}"; do
        [[ -z ${original[$i]} ]] || restore_sysctl_value "${keys[$i]}" "${original[$i]}" "${managed[$i]}" || failed=1
    done
    (( ! failed )) || { die 'BBR 设置未能完全恢复，已保留原始记录。'; return 1; }
    rm -f -- "$DATA_DIR/bbr-original.json"
}
