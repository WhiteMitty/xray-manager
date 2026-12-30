# Downloads and the public addresses of this machine.

fetch() {
    local url=$1 dest=$2 child
    [[ $url == https://* ]] || { die '下载地址必须是 HTTPS。'; return 1; }
    # wait is interruptible: action cancellation can reap the download through
    # kill_jobs instead of waiting for curl's full transfer deadline.
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fLsS --retry 2 --retry-delay 2 \
        --connect-timeout 10 --max-time 600 --speed-limit 1024 --speed-time 30 -o "$dest.part" "$url" >> "$STEP_LOG" 2>&1 3>&- 4>&- 5>&- 8>&- 9>&- &
    child=$!
    if ! wait "$child"; then
        rm -f -- "$dest.part"
        die "下载失败：$url"
        return 1
    fi
    [[ -s $dest.part ]] || { rm -f -- "$dest.part"; die "下载结果为空：$url"; return 1; }
    mv -f -- "$dest.part" "$dest"
}

valid_release_tag() {
    local LC_ALL=C
    case $1 in
        XTLS/Xray-core) [[ $2 == v* ]] && valid_xray_version "${2#v}" ;;
        shadowsocks/shadowsocks-rust) [[ $2 == v* ]] && valid_ss_version "${2#v}" ;;
        XTLS/Xray-rules-dat) [[ $2 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && $2 != *..* ]] ;;
        *) return 1 ;;
    esac
}

release_query_to() {
    local output=$1 child
    shift
    # Keep the job in the action's shell: its signal trap can interrupt wait and reap it.
    "$@" </dev/null > "$output" 2>>"${STEP_LOG:-/dev/null}" 3>&- 4>&- 5>&- 8>&- 9>&- &
    child=$!
    wait "$child"
}

latest_tag_try() {
    local repo=$1 output=$2 file=$3 prefix="https://github.com/$1/releases/tag/" url candidate
    local -a curl_args=(--proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --connect-timeout 10 --max-time 30)
    if release_query_to "$file" curl "${curl_args[@]}" -I -o /dev/null -w '%{url_effective}\n' \
        "https://github.com/$repo/releases/latest" && IFS= read -r url < "$file" && [[ $url == "$prefix"?* ]]; then
        candidate=${url#"$prefix"}
        candidate=${candidate//%2[Bb]/+}
        if valid_release_tag "$repo" "$candidate"; then printf -v "$output" '%s' "$candidate"; return 0; fi
    fi
    release_query_to "$file" curl "${curl_args[@]}" "https://api.github.com/repos/$repo/releases/latest" || return 1
    release_query_to "$file.tag" jq -er '.tag_name | strings | select(test("[[:cntrl:]]") | not)' "$file" || return 1
    candidate=$(<"$file.tag")
    valid_release_tag "$repo" "$candidate" || return 1
    printf -v "$output" '%s' "$candidate"
}

latest_tag() {
    [[ -n $STAGE && -d $STAGE ]] || { die '获取发行版本前需要准备临时目录。'; return 1; }
    latest_tag_try "$1" "$2" "$STAGE/release-response" || {
        die "无法获取 $1 的最新正式版，请检查本机能否访问 GitHub。"; return 1;
    }
}

normalize_tag() {
    local t=$1
    [[ $t =~ ^[0-9] ]] && t=v$t
    printf '%s' "$t"
}

probe_public_ip() {
    local family=$1 url addr
    shift
    for url in "$@"; do
        # A proxy from the environment or ~/.curlrc would answer with its own address.
        addr=$(curl -q --noproxy '*' "-$family" --proto '=https' --proto-redir '=https' --tlsv1.2 -fsS \
            --connect-timeout 3 --max-time 6 --max-filesize 128 "$url" 2>/dev/null) || continue
        addr=$(normalize_link "$addr")
        if "valid_ipv$family" "$addr" && ! unusable_endpoint_ip "$addr"; then
            printf '%s\n' "${addr,,}"
            return 0
        fi
    done
    return 1
}

# Ubuntu prefers temporary IPv6 addresses for outgoing connections. They expire within days and
# a link with one would die. Print the lasting address of the same interface and network instead.
lasting_ipv6() {
    local addr=$1 want key dev='' row a rest rows
    if want=$(ip_key "$addr") && rows=$(timeout -k 1 3 ip -o -6 addr show scope global 2>/dev/null); then
        while read -r _ row _ a rest; do
            [[ " $rest " == *' temporary '* ]] && key=$(ip_key "${a%/*}") && [[ $key == "$want" ]] || continue
            dev=$row; break
        done <<< "$rows"
        while [[ -n $dev ]] && read -r _ row _ a rest; do
            [[ $row == "$dev" && ! " $rest " =~ \ (temporary|deprecated|tentative|dadfailed)\  ]] || continue
            key=$(ip_key "${a%/*}") && [[ ${key%:*:*:*:*} == "${want%:*:*:*:*}" ]] || continue
            addr=${a%/*}; break
        done <<< "$rows"
    fi
    printf '%s' "$addr"
}

detect_public_ips() {
    local ipv6_job=''
    NET_V4='' NET_V6=''
    if has_ipv6_stack; then
        (probe_public_ip 6 https://api64.ipify.org https://ipv6.icanhazip.com https://v6.ident.me || :) \
            > "$STAGE/public-ip-v6" 3>&- 4>&- 5>&- 8>&- 9>&- &
        ipv6_job=$!
    fi
    NET_V4=$(probe_public_ip 4 https://api.ipify.org https://ipv4.icanhazip.com https://v4.ident.me) || NET_V4=''
    if [[ -n $ipv6_job ]] && wait "$ipv6_job"; then IFS= read -r NET_V6 < "$STAGE/public-ip-v6" || NET_V6=''; fi
    [[ -z $NET_V6 ]] || NET_V6=$(lasting_ipv6 "$NET_V6")
    return 0
}

has_ipv6_stack() {
    local table=$ROOT/proc/net/if_inet6 flag value
    [[ -r $table ]] || return 1
    if IFS= read -r value 2>/dev/null < "$table" && [[ -n $value ]]; then return 0; fi
    # A live interface may be enabled before it receives its first address.
    for flag in "$ROOT"/proc/sys/net/ipv6/conf/*/disable_ipv6; do
        case $flag in */all/disable_ipv6|*/default/disable_ipv6) continue ;; esac
        [[ -r $flag ]] && IFS= read -r value 2>/dev/null < "$flag" && [[ $value == 0 ]] && return 0
    done
    return 1
}

refresh_net_in_draft() {
    local old4 old6 old6_key new6_key host host_key
    old4=$(st .net.v4)
    old6=$(st .net.v6)
    host=$(st .net.host)
    [[ $(st .net.manual) != 1 ]] || return 0
    if [[ -n $NET_V4 && $NET_V4 != "$old4" ]]; then
        st_sets .net.v4 "$NET_V4"
        if [[ -n $old4 && $host == "$old4" ]]; then
            st_sets .net.host "$NET_V4"
            note_add "公网 IPv4 已变化，节点地址改为 $NET_V4。"
        fi
    fi
    [[ -n $NET_V6 && $NET_V6 != "$old6" ]] || return 0
    old6_key=$(ip_key "$old6") || old6_key=''
    new6_key=$(ip_key "$NET_V6") || return 1
    if [[ $new6_key != "$old6_key" ]]; then
        st_sets .net.v6 "$NET_V6"
        host_key=$(ip_key "$host") || host_key=''
        if [[ -n $old6_key && $host_key == "$old6_key" ]]; then
            st_sets .net.host "$NET_V6"
            note_add '公网 IPv6 已变化，节点地址已更新。'
        fi
    fi
    return 0
}
