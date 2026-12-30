# UFW and firewalld rules.

fw_kind() {
    if have ufw && [[ $(fw_cmd ufw status 2>/dev/null || true) == *'Status: active'* ]]; then printf 'ufw'
    elif have firewall-cmd && [[ $(fw_cmd firewall-cmd --state 2>/dev/null || true) == running ]]; then printf 'firewalld'; fi
    return 0
}

fw_cmd() { LC_ALL=C LANGUAGE=C timeout -k 2 15 "$@" 8>&-; }

fw_ufw_v6() {
    # UFW leaves IPv6 out by itself when the kernel has none.
    [[ -d $ROOT/proc/sys/net/ipv6 ]] || return 1
    [[ -r $ROOT/etc/default/ufw ]] || return 2
    awk -F= '/^[ \t]*IPV6[ \t]*=/ {
        v=$2; sub(/[ \t]*#.*/, "", v); gsub(/[ \t"\047]/, "", v); v=tolower(v)
      } END {if (v == "yes") exit 0; if (v == "no") exit 1; exit 2}' "$ROOT/etc/default/ufw"
}

# UFW accepts comma-separated ports and inclusive ranges, e.g. 80,443,8080:8090.
readonly UFW_PORT_MATCH_AWK='
    function covers(spec, port,    fields, limits, i, n) {
        if (spec == "any" || spec == "Anywhere") return 1
        n = split(spec, fields, ",")
        for (i = 1; i <= n; i++) {
            if (fields[i] ~ /^[0-9]+$/ && fields[i] + 0 == port + 0) return 1
            if (fields[i] ~ /^[0-9]+:[0-9]+$/) {
                split(fields[i], limits, ":")
                if (limits[1] + 0 <= port + 0 && port + 0 <= limits[2] + 0) return 1
            }
        }
        return 0
    }'

fw_ufw_saved_has() {
    local kind=$1 rule=$2 exact=${3:-0} file net
    case $kind in
        ufw-v4) file=$ROOT/etc/ufw/user.rules; net=0.0.0.0/0 ;;
        ufw-v6) file=$ROOT/etc/ufw/user6.rules; net=::/0 ;;
        *) return 2 ;;
    esac
    [[ -f $file && -r $file && ! -L $file ]] || return 2
    # 0 accepts covering rules; 1 finds only the original rule; 2 checks an exact restore.
    # UFW reads these tuple records too. Read only; all changes still use ufw.
    awk -v proto="${rule#*/}" -v port="${rule%/*}" -v net="$net" -v exact="$exact" "$UFW_PORT_MATCH_AWK"'
      /^### tuple ###[ \t]+/ {
        commented=($0 ~ /[ \t]+comment=./)
        sub(/^### tuple ###[ \t]+/, ""); sub(/[ \t]+comment=.*/, "")
        if ((NF != 6 && NF != 7) || $4 != net || $5 != "any" || $6 != net) next
        if (!covers($3, port) || ($2 != proto && $2 != "any") || (NF == 7 && $7 != "in")) next
        same=($3 == port && $2 == proto)
        if ($1 == "allow" || $1 ~ /^allow_log(-all)?$/) {
            if (!exact) found=1
            else if (same && !commented && $1 == "allow") found=1
            else if (exact == 2 && same) conflict=1
        } else if (exact != 1 && $1 ~ /^(deny|reject|limit)(_log(-all)?)?$/) conflict=1
      } END {if (exact == 2 && found) exit 0; if (conflict) exit 3; exit !found}' "$file"
}

fw_ufw() {
    local action=$1 kind=$2 rule=$3 net rows family rc=0 exact=0
    [[ $rule =~ ^[0-9]+/(tcp|udp)$ ]] && valid_port "${rule%/*}" || return 2
    case $kind in
        ufw-v4) net=0.0.0.0/0; family=4 ;;
        ufw-v6) net=::/0; family=6 ;;
        *) return 2 ;;
    esac
    if [[ $action == query || $action == query-exact || $action == query-restore ]]; then
        case $action in query-exact) exact=1 ;; query-restore) exact=2 ;; esac
        rows=$(fw_cmd ufw status 2>/dev/null) || return 2
        case ${rows%%$'\n'*} in
            'Status: inactive') fw_ufw_saved_has "$kind" "$rule" "$exact"; return $? ;;
            'Status: active') ;;
            *) return 2 ;;
        esac
        # Accept only unrestricted inbound rules in the requested family.
        awk -v r="$rule" -v p="${rule%/*}" -v family="$family" -v exact="$exact" -v proto="${rule#*/}" "$UFW_PORT_MATCH_AWK"'
          {
            if ($1 != r) {
                if (exact == 1) next
                n = split($1, dest, "/")
                if (n > 2 || (n == 2 && dest[2] != proto) || !covers(dest[1], p)) next
            }
            commented=($0 ~ /[ \t]+#/)
            sub(/[ \t]+#.*/, "")
            logged=($0 ~ /\(log(-all)?\)/)
            v6=($2 == "(v6)"); i=(v6 ? 3 : 2)
            if ((v6 ? 6 : 4) != family) next
            action=$i
            i++; if ($i == "IN") i++
            # A source port or address stands in place of Anywhere. A rule for all ports adds the protocol.
            if ($i != "Anywhere" && $i != "Anywhere/" proto) next
            if (action == "ALLOW") {
                if (!exact) found=1
                else if ($1 == r && !commented && !logged) found=1
                else if (exact == 2 && $1 == r) conflict=1
            } else if (exact != 1 && (action == "DENY" || action == "REJECT" || action == "LIMIT")) conflict=1
          } END {if (exact == 2 && found) exit 0; if (conflict) exit 3; exit !found}' <<< "$rows"
        return $?
    fi
    local -a ufw_args=(allow proto "${rule#*/}" from "$net" to "$net" port "${rule%/*}")
    case $action in
        add) ;;
        remove)
            if [[ $kind == ufw-v6 ]]; then
                fw_ufw_v6 || rc=$?
                if (( rc == 1 )); then
                    die 'UFW 已禁用 IPv6，旧规则仍在。' '请在 /etc/default/ufw 中设置 IPV6=yes，再重试清理。'; return 1
                elif (( rc != 0 )); then die '无法读取 UFW 的 IPv6 设置。'; return 1; fi
            fi
            ufw_args=(--force delete "${ufw_args[@]}") ;;
        *) return 2 ;;
    esac
    fw_cmd ufw "${ufw_args[@]}" >/dev/null 2>>"${STEP_LOG:-/dev/null}"
}

fw_firewalld() {
    local action=$1 kind=$2 rule=$3 scope=${2%%@*} zone='' status rc=0
    local -a cmd=(firewall-cmd -q) opts=()
    [[ $rule =~ ^[0-9]+/(tcp|udp)$ ]] && valid_port "${rule%/*}" || return 2
    if [[ $kind == *@* ]]; then
        zone=${kind#*@}
        [[ $zone =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || return 2
        opts+=(--zone="$zone")
    fi
    case $scope in
        firewalld-runtime) ;;
        firewalld-permanent) opts+=(--permanent) ;;
        *) return 2 ;;
    esac
    case $action in query|query-remove|add|remove) ;; *) return 2 ;; esac
    status=$(fw_cmd firewall-cmd --state 2>/dev/null) || rc=$?
    if [[ $status != running || $rc != 0 ]]; then
        # Only a definite stopped daemon permits offline configuration.
        (( rc == 252 )) || return 2
        if [[ $scope == firewalld-runtime ]]; then
            case $action in query|query-remove) return 1 ;; remove) return 0 ;; *) return 2 ;; esac
        fi
        have firewall-offline-cmd || return 2
        cmd=(firewall-offline-cmd -q)
        opts=(); [[ -z $zone ]] || opts+=(--zone="$zone")
    fi
    if [[ $action == query-remove || $action == remove ]]; then
        rc=0
        fw_cmd "${cmd[@]}" "${opts[@]}" --query-port="$rule" >/dev/null 2>&1 || rc=$?
        # INVALID_ZONE means an explicitly recorded zone has already gone.
        if [[ -n $zone && $rc == 112 ]]; then rc=1; fi
        [[ $action != query-remove ]] || return "$rc"
        (( rc != 1 )) || return 0
        (( rc == 0 )) || return "$rc"
    fi
    rc=0
    fw_cmd "${cmd[@]}" "${opts[@]}" "--$action-port=$rule" 2>>"${STEP_LOG:-/dev/null}" || rc=$?
    if [[ $action == remove && -n $zone && $rc == 112 ]]; then return 0; fi
    return "$rc"
}

fw_has() {
    local first=0 second=0 v6=0
    case $1 in
        ufw)
            fw_ufw query ufw-v4 "$2" || first=$?
            fw_ufw_v6 || v6=$?
            case $v6 in
                0) fw_ufw query ufw-v6 "$2" || second=$? ;;
                1) ;;
                *) second=2 ;;
            esac ;;
        firewalld)
            fw_firewalld query firewalld-runtime "$2" || first=$?
            fw_firewalld query firewalld-permanent "$2" || second=$? ;;
        ufw-v4|ufw-v6) fw_ufw query "$1" "$2"; return $? ;;
        firewalld-runtime@*|firewalld-permanent@*) fw_firewalld query "$1" "$2"; return $? ;;
        *) return 2 ;;
    esac
    if [[ $1 == ufw ]] && (( first == 3 || second == 3 )); then return 3; fi
    if (( first > 1 || second > 1 )); then return 2; fi
    (( first == 0 && second == 0 ))
}

fw_add() {
    [[ $2 =~ ^[0-9]+/(tcp|udp)$ ]] && valid_port "${2%/*}" || return 1
    case $1 in
        ufw) fw_cmd ufw allow "$2" >/dev/null 2>>"${STEP_LOG:-/dev/null}" ;;
        ufw-v4|ufw-v6) fw_ufw add "$1" "$2" ;;
        firewalld)
            # Legacy metadata owned both scopes in the then-default zone.
            fw_firewalld add firewalld-permanent "$2" && fw_firewalld add firewalld-runtime "$2" ;;
        firewalld-runtime@*|firewalld-permanent@*) fw_firewalld add "$1" "$2" ;;
        *) return 1 ;;
    esac
}

fw_del() {
    [[ $2 =~ ^[0-9]+/(tcp|udp)$ ]] && valid_port "${2%/*}" || return 1
    case $1 in
        ufw)
            have ufw || { die '找不到 ufw 命令，无法核查旧规则。' '请恢复 UFW 管理工具后重试。'; return 1; }
            fw_cmd ufw --force delete allow "$2" >/dev/null 2>>"${STEP_LOG:-/dev/null}" || return 1 ;;
        ufw-v4|ufw-v6)
            have ufw || { die '找不到 ufw 命令，无法核查旧规则。' '请恢复 UFW 管理工具后重试。'; return 1; }
            fw_ufw remove "$1" "$2" || return 1 ;;
        firewalld)
            fw_firewalld remove firewalld-permanent "$2" && fw_firewalld remove firewalld-runtime "$2" || return 1 ;;
        firewalld-runtime@*|firewalld-permanent@*) fw_firewalld remove "$1" "$2" || return 1 ;;
        *) return 1 ;;
    esac
    return 0
}

fw_wanted() {
    local rows
    rows=$(public_ports) || return 1
    if cert_needs_port80; then rows+=$'\ntcp 80 cert'; fi
    awk 'NF {print $2 "/" $1}' <<< "$rows" | sort -t/ -k1,1n -k2,2 -u
}

fw_recorded() {
    jq -rs '
        if length != 1 then error("invalid state") else .[0].meta.fw_rules end
        | if . == null then [] else . end
        | if type == "array" and all(.[];
              type == "string" and (test("[[:cntrl:]]") | not)
              and test("^(ufw(-v[46])?|firewalld(-(runtime|permanent)@[A-Za-z0-9][A-Za-z0-9_.-]{0,63})?):[0-9]{1,5}/(tcp|udp)$")
              and (split(":")[1] | split("/")[0] | tonumber | . >= 1 and . <= 65535))
          then .[] else error("invalid firewall records") end' "$1"
}

fw_rule_scopes() {
    local kind=$1 zone status rc=0
    case $kind in
        ufw) printf '%s\n' ufw-v4 ufw-v6 ;;
        firewalld)
            status=$(fw_cmd firewall-cmd --state 2>/dev/null) || rc=$?
            if [[ $status == running && $rc == 0 ]]; then
                zone=$(fw_cmd firewall-cmd --get-default-zone) || return 1
            elif (( rc == 252 )) && have firewall-offline-cmd; then
                zone=$(fw_cmd firewall-offline-cmd --get-default-zone) || return 1
            else return 1; fi
            [[ $zone =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || return 1
            printf '%s\n' "firewalld-permanent@$zone" "firewalld-runtime@$zone" ;;
        ufw-v4|ufw-v6|firewalld-runtime@*|firewalld-permanent@*) printf '%s\n' "$kind" ;;
        *) return 1 ;;
    esac
}

fw_mutate() {
    local action=$1 kind=$2 rule=$3 expanded scope rc journal record check_only=0 restoring=0
    local -a parts=() changes=()
    case $action in
        add|remove) ;;
        check-remove) action=remove; check_only=1 ;;
        restore-add) action=add; restoring=1 ;;
        restore-remove) action=remove; restoring=1 ;;
        *) return 1 ;;
    esac
    [[ $rule =~ ^[0-9]+/(tcp|udp)$ ]] && valid_port "${rule%/*}" || return 1
    if [[ $action == remove ]]; then
        case $kind in
            ufw|ufw-v4|ufw-v6)
                have ufw || { die '找不到 ufw 命令，无法核查旧规则。' '请恢复 UFW 管理工具后重试。'; return 1; } ;;
            firewalld|firewalld-runtime@*|firewalld-permanent@*)
                if ! have firewall-cmd && ! have firewall-offline-cmd; then
                    die '找不到 firewalld 管理命令，无法核查旧规则。' '请恢复 firewalld 管理工具后重试。'; return 1
                fi ;;
        esac
    fi
    expanded=$(fw_rule_scopes "$kind") || { die '无法确定防火墙规则的作用域。'; return 1; }
    mapfile -t parts <<< "$expanded"
    # Query every part first: legacy records can span two independent scopes.
    for scope in "${parts[@]}"; do
        if [[ $scope == ufw-v6 ]]; then
            rc=0; fw_ufw_v6 || rc=$?
            if (( rc == 1 )); then
                if [[ $action == remove ]] || (( restoring )); then
                    rc=0; fw_ufw_saved_has ufw-v6 "$rule" 1 || rc=$?
                    # A write-ahead journal can describe a change that never ran.
                    if [[ $action == remove && $rc == 1 || $action == add && $rc == 0 ]]; then continue; fi
                    if (( rc > 1 )); then
                        die '无法核实 UFW 的 IPv6 持久规则，已保留恢复记录。' '请检查 /etc/ufw/user6.rules 后重试。'; return 1
                    fi
                fi
                die "UFW 的 IPv6 已禁用，无法调整规则 $rule。" '请在 /etc/default/ufw 中设置 IPV6=yes，再重试。'; return 1
            elif (( rc != 0 )); then die '无法读取 UFW 的 IPv6 设置。'; return 1; fi
        fi
        rc=0
        if [[ $action == remove && $scope == ufw-* ]]; then fw_ufw query-exact "$scope" "$rule" || rc=$?
        elif (( restoring )) && [[ $action == add && $scope == ufw-* ]]; then fw_ufw query-restore "$scope" "$rule" || rc=$?
        elif [[ $action == remove && $scope == firewalld-*@* ]]; then fw_firewalld query-remove "$scope" "$rule" || rc=$?
        else fw_has "$scope" "$rule" || rc=$?; fi
        if (( rc == 3 )) && [[ $scope == ufw* ]]; then
            if (( restoring )); then die "原 UFW 规则 $rule 与当前策略冲突，请核查后重试。"
            else die "端口 $rule 已有 UFW 拒绝或限速规则，请先手动调整。"; fi
            return 1
        fi
        (( rc <= 1 )) || { die "无法查询防火墙规则 $scope:$rule。"; return 1; }
        if [[ $action == add && $rc == 1 || $action == remove && $rc == 0 ]]; then changes+=("$scope"); fi
    done
    (( ! check_only )) || return 0
    (( ${#changes[@]} )) || return 0
    [[ -n $TX && -f $TX/ready ]] || { die '缺少防火墙恢复记录，已停止修改。'; return 1; }
    for scope in "${changes[@]}"; do
        record=$scope:$rule
        # Retain the first state if one transaction touches a rule repeatedly.
        if (( ! restoring )) && ! grep -Fxq -- "$record" "$TX/fw-added" 2>/dev/null && ! grep -Fxq -- "$record" "$TX/fw-removed" 2>/dev/null; then
            if [[ $action == add ]]; then journal=$TX/fw-added; else journal=$TX/fw-removed; fi
            printf '%s\n' "$record" >> "$journal" || { die '无法写入防火墙恢复记录，已停止修改。'; return 1; }
        fi
        if [[ $action == add ]]; then
            fw_add "$scope" "$rule" || { die "防火墙未能放行 $rule。"; return 1; }
        else
            fw_del "$scope" "$rule" || { die "防火墙未能删除 $rule，已保留恢复记录。"; return 1; }
        fi
    done
}

# With "keep", old rules stay: the services that need them are still running.
fw_sync() {
    local keep_old=${1:-}
    local kind r scope zone='' rc records mode auto=0 v6_disabled=0
    local -a old=() keep=() want=() scopes=() split_old=()
    kind=$(fw_kind)
    records=$(fw_recorded "$DRAFT") || { die '无法读取托管的防火墙规则记录。'; return 1; }
    if [[ -n $records ]]; then mapfile -t old <<< "$records"; fi
    mode=$(jq -er '(if .firewall == null then "auto" else .firewall end)
        | select(. == "auto" or . == "off")' "$DRAFT") && [[ -n $mode ]] || { die '防火墙配置无效。'; return 1; }
    [[ $mode != auto ]] || auto=1
    if (( auto )) && [[ -z $kind ]]; then
        (( ${#old[@]} == 0 )) || ui_warn '未检测到可用的防火墙，已保留原规则记录。防火墙可用后请重新应用配置。'
        return 0
    fi
    if (( auto )); then
        records=$(fw_wanted) && [[ -n $records ]] || { die '无法读取对外端口，已停止修改防火墙。'; return 1; }
        mapfile -t want <<< "$records"
    fi
    if [[ $kind == ufw ]] || have ufw; then rc=0; fw_ufw_v6 || rc=$?; (( rc != 1 )) || v6_disabled=1; fi
    if (( v6_disabled )); then
        # Defer only IPv6; legacy records must not pin obsolete IPv4 rules.
        for r in "${old[@]}"; do
            [[ -n $r ]] || continue
            if [[ ${r%%:*} == ufw ]]; then
                for scope in ufw-v4 ufw-v6; do
                    in_list "$scope:${r#*:}" "${split_old[@]}" || split_old+=("$scope:${r#*:}")
                done
            else
                in_list "$r" "${split_old[@]}" || split_old+=("$r")
            fi
        done
        old=("${split_old[@]}")
    fi
    if [[ $kind == firewalld && ${#want[@]} -gt 0 ]]; then
        zone=$(fw_cmd firewall-cmd --get-default-zone) || { die '无法识别防火墙区域。'; return 1; }
        [[ $zone =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || { die '无法识别防火墙区域。'; return 1; }
        scopes=("firewalld-runtime@$zone" "firewalld-permanent@$zone")
    elif [[ $kind == ufw && ${#want[@]} -gt 0 ]]; then
        scopes=(ufw-v4)
        rc=0; fw_ufw_v6 || rc=$?
        case $rc in
            0) scopes+=(ufw-v6) ;;
            1) ;;
            *) die '无法读取 UFW 的 IPv6 设置，请检查 /etc/default/ufw。'; return 1 ;;
        esac
    elif [[ -n $kind ]]; then scopes=("$kind"); fi
    # Reject conflicts or query failures before changing any address family.
    for r in "${want[@]}"; do
        for scope in "${scopes[@]}"; do
            rc=0; fw_has "$scope" "$r" || rc=$?
            (( rc > 1 )) || continue
            if (( rc == 3 )) && [[ $scope == ufw* ]]; then
                die "端口 $r 已有 UFW 拒绝或限速规则，请先手动调整。"
            else die '无法查询防火墙规则，请检查防火墙状态。'; fi
            return 1
        done
    done
    for r in "${old[@]}"; do
        [[ -n $r ]] || continue
        scope=${r%%:*}
        if (( v6_disabled )) && [[ $scope == ufw-v6 ]]; then
            rc=0; fw_ufw_saved_has ufw-v6 "${r#*:}" 1 || rc=$?
            # Drop only ownership that a readable rules file proves absent.
            (( rc != 1 )) || continue
            keep+=("$r")
            if [[ $kind != ufw ]] || ! in_list "${r#*:}" "${want[@]}"; then
                ui_warn "已保留旧端口 ${r#*:} 的 UFW IPv6 规则。恢复 IPv6 后请重新应用配置。"
            fi
            continue
        fi
        if { [[ $scope == "$kind" ]] || in_list "$scope" "${scopes[@]}"; } && in_list "${r#*:}" "${want[@]}"; then
            rc=0; fw_has "$scope" "${r#*:}" || rc=$?
            if (( rc == 1 )); then fw_mutate add "$scope" "${r#*:}" || return 1
            elif (( rc == 3 )) && [[ $scope == ufw* ]]; then
                die "端口 ${r#*:} 已有 UFW 拒绝或限速规则，请先手动调整。"; return 1
            elif (( rc != 0 )); then die '无法查询防火墙规则，请检查防火墙状态。'; return 1; fi
            keep+=("$r")
            continue
        fi
        if [[ $keep_old == keep ]]; then keep+=("$r"); continue; fi
        fw_mutate remove "$scope" "${r#*:}" || return 1
    done
    for r in "${want[@]}"; do
        for scope in "${scopes[@]}"; do
            in_list "$scope:$r" "${keep[@]}" && continue
            # Legacy records already own both firewalld scopes / UFW families.
            in_list "$kind:$r" "${keep[@]}" && continue
            rc=0
            fw_has "$scope" "$r" || rc=$?
            (( rc != 0 )) || continue
            if (( rc == 3 )) && [[ $scope == ufw* ]]; then
                die "端口 $r 已有 UFW 拒绝或限速规则，请先手动调整。"; return 1
            fi
            (( rc == 1 )) || { die '无法查询防火墙规则，请检查防火墙状态。'; return 1; }
            fw_mutate add "$scope" "$r" || return 1
            in_list "$kind:$r" "${keep[@]}" || keep+=("$scope:$r")
        done
    done
    records=$(printf '%s\n' "${keep[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))') || return 1
    st_set .meta.fw_rules "$records"
}

fw_undo_tx() {
    local r failed=0
    if [[ -s $TX/fw-added ]]; then
        while IFS= read -r r; do [[ -z $r ]] || fw_mutate restore-remove "${r%%:*}" "${r#*:}" || failed=1; done < "$TX/fw-added"
    fi
    if [[ -s $TX/fw-removed ]]; then
        # Restoring ALLOW must not overwrite an administrator's DENY/LIMIT.
        while IFS= read -r r; do [[ -z $r ]] || fw_mutate restore-add "${r%%:*}" "${r#*:}" || failed=1; done < "$TX/fw-removed"
    fi
    (( ! failed ))
}

fw_remove_recorded() {
    local r rules failed=0
    rules=$(fw_recorded "$1") || { die '无法读取托管的防火墙规则记录。'; return 1; }
    while IFS= read -r r; do
        [[ -n $r ]] || continue
        fw_mutate check-remove "${r%%:*}" "${r#*:}" || return 1
    done <<< "$rules"
    while IFS= read -r r; do
        [[ -n $r ]] || continue
        if fw_mutate remove "${r%%:*}" "${r#*:}"; then
            :
        else
            failed=1
            ui_warn "未能删除防火墙规则 $r。"
        fi
    done <<< "$rules"
    if (( failed )); then
        die '部分防火墙规则未能删除，卸载已中止。' '请检查防火墙状态后重试卸载。'
        return 1
    fi
    return 0
}

edit_firewall() {
    local c cur=1 fw
    fw=$(fw_kind)
    [[ $(st '.firewall // "auto"') == auto ]] || cur=2
    option_page c "$cur" '防火墙' "本机使用 $fw。自动规则随方案端口更新。改为手动会尝试撤销本工具添加的规则。" \
        '自动放行|跟随方案端口' '手动放行|自行维护规则'
    [[ -n $c && $c != "$cur" ]] || return 0
    if [[ $c == 1 ]]; then st_sets .firewall auto; else st_sets .firewall off; fi
}

firewall_hints() {
    local kind l rc rows
    local -a ports=() missing=()
    rows=$(fw_wanted) && [[ -n $rows ]] || { ui_warn '无法读取对外端口。'; return 0; }
    mapfile -t ports <<< "$rows"
    ui_kv_words '对外端口' "${ports[@]}"
    kind=$(fw_kind)
    if [[ -n $kind ]]; then
        for l in "${ports[@]}"; do
            rc=0; fw_has "$kind" "$l" || rc=$?
            case $rc in
                0) ;;
                1) missing+=("$l") ;;
                3) ui_warn "$kind 对 $l 有拒绝或限速规则，请检查现有规则。"; return 0 ;;
                *) ui_warn "无法查询 $kind 的规则，请检查防火墙状态。"; return 0 ;;
            esac
        done
        if (( ${#missing[@]} )); then
            ui_kv '本机防火墙' "${C_YELLOW}$kind 未放行${C_RESET}" '可执行以下命令'
            for l in "${missing[@]}"; do
                if [[ $kind == ufw ]]; then ui_code "  ufw allow $l"
                else ui_code "  firewall-cmd --permanent --add-port=$l && firewall-cmd --add-port=$l"; fi
            done
        elif [[ $(jq -r '.meta.fw_rules // [] | length' "$DRAFT") != 0 ]]; then
            ui_kv '本机防火墙' "$kind 已自动放行" '卸载时撤销脚本添加的规则'
        else
            ui_kv '本机防火墙' "$kind 已放行"
        fi
    elif have iptables && grep -qE '^-P INPUT DROP|-j (DROP|REJECT)' <<< "$(iptables -S INPUT 2>/dev/null || true)"; then
        ui_kv '本机防火墙' "${C_YELLOW}iptables 有拦截规则${C_RESET}" '连不上时先检查这里'
    fi
    ui_note '如有云安全组，也需放行这些端口。'
}
