# Checks and small helpers for text, addresses, ports and files.

have() { command -v "$1" >/dev/null 2>&1; }

ver_ge() {
    local a=${1#v} b=${2#v} LC_ALL=C
    local numeric='^[0-9]+([.][0-9]+)*$'
    local section left right i x y
    local -a av bv
    a=${a%%+*} b=${b%%+*}
    left=${a%%-*} right=${b%%-*}
    [[ $left =~ $numeric && $right =~ $numeric ]] || return 1
    for section in core prerelease; do
        if [[ $section == prerelease ]]; then
            # At equal core versions a release outranks every prerelease.
            [[ $a == *-* ]] || return 0
            [[ $b == *-* ]] || return 1
            left=${a#*-} right=${b#*-}
        fi
        IFS=. read -r -a av <<< "$left"
        IFS=. read -r -a bv <<< "$right"
        for ((i=0; i<${#av[@]} && i<${#bv[@]}; i++)); do
            x=${av[i]} y=${bv[i]}
            [[ $x != "$y" ]] || continue
            if [[ $x != *[!0-9]* ]]; then
                [[ $y != *[!0-9]* ]] || return 1
                x=${x#"${x%%[!0]*}"} y=${y#"${y%%[!0]*}"}
                if (( ${#x} != ${#y} )); then (( ${#x} > ${#y} )); return; fi
            elif [[ $y != *[!0-9]* ]]; then
                return 0
            fi
            if [[ $x != "$y" ]]; then [[ $x > $y ]]; return; fi
        done
        if (( ${#av[@]} != ${#bv[@]} )); then (( ${#av[@]} > ${#bv[@]} )); return; fi
    done
    return 0
}

rand_hex() { openssl rand -hex "$1"; }

rand_b64() { openssl rand -base64 "$1" | tr -d '\n'; }

new_uuid() {
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    else
        local h
        h=$(rand_hex 16)
        printf '%s-%s-4%s-%x%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:13:3}" $(( (16#${h:16:1} & 3) | 8 )) "${h:17:3}" "${h:20:12}"
    fi
}

# 32 letters and digits, about 190 bits.
new_password() {
    local v
    v=$(openssl rand -base64 72 | tr -d '+/=\n') || return 1
    [[ ${#v} -ge 32 ]] || return 1
    printf '%s' "${v:0:32}"
}

random_path() {
    local h
    h=$(rand_hex 6) || return 1
    printf '/%s/' "$h"
}

url_encode() { printf '%s' "$1" | jq -sRr @uri; }

b64url_nopad() { printf '%s' "$1" | base64 | tr -d '\r\n=' | tr '+/' '-_'; }

b64_oneline() { base64 | tr -d '\r\n'; }

sha256_of() { sha256sum "$1" | awk '{print $1}'; }

valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }

valid_domain() {
    local d=$1 label
    [[ ${#d} -le 253 && $d == *.* && $d != *[!a-zA-Z0-9.-]* ]] || return 1
    [[ $d != *. && $d != .* && $d != *..* ]] || return 1
    local -a labels=()
    IFS=. read -r -a labels <<< "$d"
    for label in "${labels[@]}"; do
        [[ ${#label} -ge 1 && ${#label} -le 63 && $label != -* && $label != *- ]] || return 1
    done
    [[ ${labels[-1]} != *[0-9]* || ${labels[-1]} == *[a-zA-Z]* ]]
}

valid_ipv4() {
    [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    local o
    local -a octets=()
    IFS=. read -r -a octets <<< "$1"
    for o in "${octets[@]}"; do
        [[ ${#o} == 1 || $o != 0* ]] || return 1
        (( 10#$o <= 255 )) || return 1
    done
}

valid_ipv6_hextets() {
    local a=$1 part count=0
    [[ $a == *:* && $a != *[!0-9a-fA-F:]* && ${#a} -le 39 && $a != *:::* ]] || return 1
    if [[ $a == *::* ]]; then
        # Exactly one :: and no single stray colon at either boundary.
        [[ $a != :* || $a == ::* ]] || return 1
        [[ $a != *: || $a == *:: ]] || return 1
        local rest=${a#*::}
        [[ $rest != *::* ]] || return 1
    else
        [[ $a != :* && $a != *: ]] || return 1
    fi
    local -a parts=()
    IFS=: read -r -a parts <<< "$a"
    for part in "${parts[@]}"; do
        [[ -n $part ]] || continue
        (( ${#part} <= 4 )) || return 1
        count=$(( count + 1 ))
    done
    if [[ $a == *::* ]]; then (( count < 8 )); else (( count == 8 )); fi
}

valid_short_id() {
    local LC_ALL=C
    [[ $1 =~ ^([0-9A-Fa-f]{2}){1,8}$ ]]
}

# Compare addresses numerically, including compressed and IPv4-mapped IPv6.
ip_key() {
    local a=${1,,} part left right missing i
    local -a words=() lhs=() rhs=() octets=()
    if valid_ipv4 "$a"; then
        IFS=. read -r -a octets <<< "$a"
        printf 'v4:%d.%d.%d.%d' "$((10#${octets[0]}))" "$((10#${octets[1]}))" "$((10#${octets[2]}))" "$((10#${octets[3]}))"
        return 0
    fi
    if [[ $a == *.* ]]; then
        part=${a##*:}
        valid_ipv4 "$part" || return 1
        IFS=. read -r -a octets <<< "$part"
        printf -v part '%x:%x' "$((10#${octets[0]} * 256 + 10#${octets[1]}))" "$((10#${octets[2]} * 256 + 10#${octets[3]}))"
        a=${a%:*}:$part
    fi
    valid_ipv6_hextets "$a" || return 1
    if [[ $a == *::* ]]; then
        left=${a%%::*} right=${a#*::}
        [[ -z $left ]] || IFS=: read -r -a lhs <<< "$left"
        [[ -z $right ]] || IFS=: read -r -a rhs <<< "$right"
        words=("${lhs[@]}")
        missing=$((8 - ${#lhs[@]} - ${#rhs[@]}))
        for ((i=0; i<missing; i++)); do words+=(0); done
        words+=("${rhs[@]}")
    else
        IFS=: read -r -a words <<< "$a"
    fi
    if [[ $((16#${words[0]} + 16#${words[1]} + 16#${words[2]} + 16#${words[3]} + 16#${words[4]})) == 0 && $((16#${words[5]})) == 65535 ]]; then
        printf 'v4:%d.%d.%d.%d' "$((16#${words[6]} / 256))" "$((16#${words[6]} % 256))" "$((16#${words[7]} / 256))" "$((16#${words[7]} % 256))"
    else
        printf 'v6'
        for part in "${words[@]}"; do printf ':%x' "$((16#$part))"; done
    fi
}

# A mapped IPv4 address is a valid host, but cannot supply an IPv6-only link.
valid_ipv6() {
    local key
    [[ $1 == *:* ]] && key=$(ip_key "$1") && [[ $key == v6:* ]]
}

valid_host() { valid_domain "$1" || ip_key "$1" >/dev/null; }

unusable_endpoint_ip() {
    local key
    key=$(ip_key "$1") || return 1
    case $key in
        v4:0.*|v4:127.*|v4:169.254.*|v4:255.255.255.255|v6:0:0:0:0:0:0:0:0|v6:0:0:0:0:0:0:0:1|v6:fe[89ab]?:*|v6:ff[0-9a-f][0-9a-f]:*) return 0 ;;
    esac
    if [[ $key == v4:* ]]; then
        local first=${key#v4:}; first=${first%%.*}
        (( first >= 224 )) && return 0
    fi
    return 1
}

local_ip_keys() {
    local a interfaces saved=''
    have ip || return 1
    interfaces=$(timeout -k 1 3 ip -o addr show 2>/dev/null) || return 1
    if [[ -n $DRAFT && -f $DRAFT ]]; then
        saved=$(jq -r '[.net.v4, .net.v6, .net.host][] | strings | select(length > 0)' "$DRAFT") || return 1
    fi
    # Do not emit a partial inventory when the interface query fails.
    while IFS= read -r a; do
        [[ -n $a ]] || continue
        if ip_key "$a"; then printf '\n'; fi
    done < <(
        printf '%s\n' "$NET_V4" "$NET_V6"
        awk '$3 == "inet" || $3 == "inet6" {sub(/\/.*/, "", $4); print $4}' <<< "$interfaces"
        printf '%s\n' "$saved"
    )
    return 0
}

# These ranges can be legitimate remote landings but not public REALITY decoys.
nonpublic_decoy_ip() {
    case $1 in
        v4:10.*|v4:172.1[6-9].*|v4:172.2[0-9].*|v4:172.3[01].*|v4:192.168.*) return 0 ;;
        v4:100.6[4-9].*|v4:100.[7-9][0-9].*|v4:100.1[01][0-9].*|v4:100.12[0-7].*) return 0 ;;
        v4:192.0.0.9|v4:192.0.0.10) return 1 ;; # Globally reachable anycast.
        v4:192.0.0.*|v4:192.0.2.*|v4:198.1[89].*|v4:198.51.100.*|v4:203.0.113.*) return 0 ;;
        v6:f[cd]??:*|v6:fe[c-f]?:*|v6:2001:db8:*|v6:2001:2:0:*) return 0 ;;
        v6:100:0:0:[01]:*|v6:64:ff9b:1:*) return 0 ;;
        # 3fff::/20 has a second hextet below 0x1000; ip_key strips leading zeroes.
        v6:3fff:?:*|v6:3fff:??:*|v6:3fff:???:*) return 0 ;;
        *) return 1 ;;
    esac
}

# All addresses of a host. The core may dial any of them, also a family this machine has no
# address for: 127.0.0.1 always works.
resolve_host_ips() {
    local h=$1 strict=${2:-0} rows extra=''
    if ip_key "$h" >/dev/null; then printf '%s\n' "$h"; return 0; fi
    valid_domain "$h" || return 1
    # Query NSS without AI_ADDRCONFIG, even on single-stack hosts and older glibc.
    if [[ $(LC_ALL=C getent --help 2>/dev/null) == *--no-addrconfig* ]]; then
        rows=$(timeout -k 1 4 getent --no-addrconfig ahosts "$h" 2>/dev/null) || rows=''
    else
        rows=$(timeout -k 1 4 perl -MSocket=AF_UNSPEC,SOCK_STREAM,NI_NUMERICHOST,NI_NUMERICSERV,getaddrinfo,getnameinfo -e '
            my ($error, @results) = getaddrinfo($ARGV[0], undef, {family => AF_UNSPEC, socktype => SOCK_STREAM, flags => 0});
            exit 1 if $error || !@results;
            for my $result (@results) {
                my ($err, $addr) = getnameinfo($result->{addr}, NI_NUMERICHOST | NI_NUMERICSERV);
                exit 1 if $err;
                print "$addr\n";
            }' "$h" 2>/dev/null) || rows=''
    fi
    if [[ -z $rows ]]; then
        [[ $strict != 1 ]] || return 1
        # A landing need not answer for both families. Take what the system resolver has.
        rows=$(timeout -k 1 4 getent ahosts "$h" 2>/dev/null) || rows=''
        extra=$(timeout -k 1 4 getent hosts "$h" 2>/dev/null) || extra=''
        [[ -n $rows || -n $extra ]] || return 1
    fi
    printf '%s\n%s\n' "$rows" "$extra" | awk 'NF {print $1}' | sort -u
}

# Reject self-connections before replacing a working configuration. DNS is
# checked again at apply time; later DNS changes still require operator care.
safe_remote_target() {
    local h=$1 port=$2 strict=${3:-0} family=${4:-} rows a key original_key local_keys checked=0 family_found=0
    rows=$(resolve_host_ips "$h" "$strict") || { PARSE_ERR="无法解析 $h，请检查 DNS"; return 1; }
    [[ -n $rows ]] || { PARSE_ERR="无法解析 $h，请检查 DNS"; return 1; }
    local_keys=$(local_ip_keys) || { PARSE_ERR='无法读取本机地址，已停止目标检查'; return 1; }
    while IFS= read -r a; do
        if ! key=$(ip_key "$a"); then
            [[ $strict != 1 ]] || { PARSE_ERR="无法核实 $h 的全部解析结果"; return 1; }
            continue
        fi
        checked=1
        original_key=$key
        if [[ -n $family && $original_key == v"$family":* ]]; then family_found=1; fi
        if [[ $key == v6:64:ff9b:0:0:0:0:* ]]; then
            # RFC 6052 embeds the IPv4 destination in the final two hextets.
            a=::ffff:${key#v6:64:ff9b:0:0:0:0:}
            key=$(ip_key "$a") || { PARSE_ERR="无法核实 $h 的 NAT64 地址"; return 1; }
        fi
        if [[ $strict == 1 ]] && nonpublic_decoy_ip "$key"; then
            PARSE_ERR='伪装站点解析到了私有、共享、测试或文档地址，请选择公网 TLS 站点'
            return 1
        fi
        if unusable_endpoint_ip "$a"; then PARSE_ERR='不能使用环回、未指定、链路本地或组播地址'; return 1; fi
        if grep -Fxq -e "$original_key" -e "$key" <<< "$local_keys"; then
            if [[ $strict == 1 ]] || port_in_draft "$port"; then
                PARSE_ERR='目标指向本机，会造成连接回环'; return 1
            elif (( $? != 1 )); then
                PARSE_ERR='无法核实目标端口是否指向本机入口'; return 1
            fi
        fi
    done <<< "$rows"
    (( checked )) || { PARSE_ERR="无法解析 $h，请检查 DNS"; return 1; }
    if [[ -n $family ]] && (( ! family_found )); then
        PARSE_ERR="当前出站仅用 IPv$family，$h 没有可用的 IPv$family 地址"
        return 1
    fi
    return 0
}

valid_text_value() {
    local value=$1 roundtrip
    [[ $value != *[[:cntrl:]]* ]] || return 1
    # jq replaces malformed UTF-8; compare the roundtrip to detect corruption.
    roundtrip=$(printf '%s' "$value" | jq -Rrs '.') || return 1
    [[ $roundtrip == "$value" ]]
}

uri_host() {
    if [[ $1 == *:* && $1 != \[*\] ]]; then printf '[%s]' "$1"; else printf '%s' "$1"; fi
}

is_managed_path() {
    local m
    for m in "${MANAGED_PATHS[@]}" "$NGINX_RUN"; do
        [[ $1 == "$m" || $1 == "$m"/* ]] && return 0
    done
    return 1
}

make_dir() {
    local d p
    local -a missing=()
    for d in "$@"; do
        missing=()
        p=$d
        while [[ -n $p && $p != / && ! -d $p ]]; do
            missing=("$p" "${missing[@]}")
            p=$(dirname -- "$p")
        done
        (( ${#missing[@]} )) || continue
        (umask 022 && mkdir -p -- "$d") || return 1
        for p in "${missing[@]}"; do
            is_managed_path "$p" && continue
            CREATED_DIRS+=("$p")
            if [[ -d $TX ]]; then printf '%s\n' "$p" >> "$TX/created-dirs" || return 1; fi
        done
    done
}

remove_created_dirs() {
    local d p
    while IFS= read -r d; do
        [[ -n $d && $d != / && $d != "$ROOT" && ! -L $d ]] || continue
        for p in "${MANAGED_PATHS[@]}" "$NGINX_RUN"; do
            [[ $p == "$d"/* ]] || continue
            rmdir -- "$d" 2>/dev/null || true
            break
        done
    done < <(sort -ru)
}

repair_std_dirs() {
    local d m recorded
    recorded=$(jq -r '.meta.created_dirs // [] | .[]' "$DRAFT") || return 1
    while IFS= read -r d; do
        case $d in
            "$ROOT/usr/local"|"$ROOT/usr/local/bin"|"$ROOT/usr/local/etc"|"$ROOT/usr/local/lib"|"$ROOT/usr/local/share") ;;
            *) continue ;;
        esac
        [[ -d $d && ! -L $d ]] || continue
        m=$(stat -c %a -- "$d" 2>/dev/null) || continue
        (( (8#$m & 5) == 5 )) || chmod go+rx -- "$d" || return 1
    done <<< "$recorded"
}

# The optional owner is set while the copy is still private to root. A setgid parent directory
# would otherwise lend its group to the file until a later chown.
atomic_install() {
    local src=$1 dest=$2 mode=${3:-600} owner=${5:-} tmp
    if [[ ${4:-} != replace-link || ! -L $dest ]] && [[ -d $dest ]]; then
        die "写入目标是目录：$dest"; return 1
    fi
    make_dir "$(dirname -- "$dest")" || return 1
    tmp=$(mktemp "$dest.new.XXXXXX") || { die "无法创建临时文件：$dest"; return 1; }
    if ! cp -- "$src" "$tmp" || { [[ -n $owner ]] && ! chown "$owner" "$tmp"; } ||
        ! chmod "$mode" "$tmp" || ! mv -fT -- "$tmp" "$dest"; then
        rm -f -- "$tmp"
        die "无法写入 $dest"
    fi
}

atomic_write() {
    local dest=$1 mode=${2:-600} tmp
    [[ ! -d $dest ]] || { die "写入目标是目录：$dest"; return 1; }
    make_dir "$(dirname -- "$dest")" || return 1
    tmp=$(mktemp "$dest.new.XXXXXX") || { die "无法创建临时文件：$dest"; return 1; }
    if ! cat > "$tmp" || ! chmod "$mode" "$tmp" || ! mv -fT -- "$tmp" "$dest"; then
        rm -f -- "$tmp"
        die "无法写入 $dest"
    fi
}

is_regular_executable() { [[ ! -L $1 && -f $1 && -x $1 ]]; }

is_managed_file() { [[ ! -L $1 && -f $1 ]] && grep -Fxq -- "$MANAGED_TAG" "$1" 2>/dev/null; }

human_bytes() {
    awk -v b="$1" 'BEGIN {
        if (b >= 1048576) { v = b / 1048576; u = "M" } else if (b >= 1024) { v = b / 1024; u = "K" } else { printf "%d", b; exit }
        s = sprintf("%.1f", v); sub(/\.0$/, "", s); printf "%s%s", s, u }'
}

listeners() {
    local flag
    local -a family=()
    case $1 in tcp) flag=-ltnp ;; udp) flag=-lunp ;; *) return 2 ;; esac
    case ${3:-} in '') ;; 4|6) family=("-$3") ;; *) return 2 ;; esac
    valid_port "$2" || return 2
    timeout -k 2 5 ss -H "$flag" "${family[@]}" "sport = :$((10#$2))" 2>>"${STEP_LOG:-/dev/null}" || return 2
}

# Parse complete ss -H -l{t,u}np users tuples; never search inside a process name.
listener_pids() {
    local row=$1
    local -n result=$2
    local header='^[[:space:]]*([^[:space:]]+[[:space:]]+){5}users:[[:space:]]*\([[:space:]]*'
    local tuple='^\([[:space:]]*"([^"\\]|\\.)*"[[:space:]]*,[[:space:]]*pid[[:space:]]*=[[:space:]]*([1-9][0-9]*)[[:space:]]*,[[:space:]]*fd[[:space:]]*=[[:space:]]*[0-9]+[[:space:]]*\)[[:space:]]*'
    local next='^,[[:space:]]*' end='^\)[[:space:]]*$'
    local -a parsed=()
    result=()
    [[ $row =~ $header ]] || return 1
    row=${row:${#BASH_REMATCH[0]}}
    while [[ $row =~ $tuple ]]; do
        parsed+=("${BASH_REMATCH[2]}")
        row=${row:${#BASH_REMATCH[0]}}
        if [[ $row =~ $end ]]; then result=("${parsed[@]}"); return 0; fi
        [[ $row =~ $next ]] || return 1
        row=${row:${#BASH_REMATCH[0]}}
    done
    return 1
}

listeners_only_pid() {
    local row pid expected=$2
    local -a owners
    [[ -n $1 && $expected =~ ^[1-9][0-9]*$ ]] || return 1
    while IFS= read -r row; do
        listener_pids "$row" owners || return 1
        for pid in "${owners[@]}"; do [[ $pid == "$expected" ]] || return 1; done
    done <<< "$1"
}

nginx_unit_cgroup() {
    local group
    group=$(timeout -k 2 5 systemctl show zxray-nginx -p ControlGroup --value 2>/dev/null) || return 1
    [[ $group == /* && $group == */zxray-nginx.service && $group != *$'\n'* ]] || return 1
    printf '%s' "$group"
}

nginx_worker_owned() {
    local pid=$1 fd target hierarchy controllers path group=${stopping_nginx_group:-} in_service=0
    if [[ -r /proc/$pid/cgroup ]]; then
        while IFS=: read -r hierarchy controllers path; do
            [[ ( $hierarchy == 0 && -z $controllers ) || ,$controllers, == *,name=systemd,* ]] || continue
            [[ $path == /* ]] || continue
            [[ $path != *.service && $path != *.service/* ]] || in_service=1
            [[ $path == */zxray-nginx.service || $path == */zxray-nginx.service/* ]] || continue
            if [[ -z $group && ! ${stopping_nginx_group+x} ]]; then group=$(nginx_unit_cgroup) || group=''; fi
            [[ -n $group && ( $path == "$group" || $path == "$group/"* ) ]] && return 0
        done 2>/dev/null < "/proc/$pid/cgroup"
    fi
    # Workers in another service may share the same error log.
    (( ! in_service )) || return 1
    for fd in /proc/$pid/fd/*; do
        [[ -L $fd ]] || continue
        [[ $fd -ef $NGINX_DIR/error.log ]] && return 0
        target=$(readlink -- "$fd" 2>/dev/null) || continue
        [[ $target == "$NGINX_DIR/error.log (deleted)" && /proc/$pid/root$NGINX_DIR -ef $NGINX_DIR ]] && return 0
    done
    return 1
}

# The same installed executable can also be started with an independent configuration.
managed_core_argv() {
    local core=$1
    shift
    case $core in
        xray) [[ $# == 4 && $2 == run && $3 == -config && $4 == "$CONFIG_FILE" ]] ;;
        ss) [[ $# == 5 && $2 == -c && $3 == "$SS_CONFIG" && $4 == --acl && $5 == "$SS_ACL" ]] ;;
        *) return 1 ;;
    esac
}

pid_is_owned() {
    local pid=$1 exe cmd bin resolved
    [[ -r /proc/$pid/cmdline ]] || return 1
    exe=$(readlink "/proc/$pid/exe" 2>/dev/null || true)
    local -a bins=("$CORE_BIN" "$SS_BIN") argv=()
    if (( LEGACY_CORE_OWNED )); then bins+=("$PUBLIC_XRAY"); fi
    # /proc resolves symlinked parent directories; retain exact-path matching.
    for bin in "${bins[@]}"; do
        if [[ $exe != "$bin" && $exe != "$bin (deleted)" ]]; then
            resolved=$(readlink -f -- "${bin%/*}" 2>/dev/null) || continue
            resolved=${resolved%/}/${bin##*/}
            [[ $exe == "$resolved" || $exe == "$resolved (deleted)" ]] || continue
        fi
        mapfile -d '' -t argv 2>/dev/null < "/proc/$pid/cmdline" || return 1
        if [[ $bin == "$SS_BIN" ]]; then managed_core_argv ss "${argv[@]}"
        else managed_core_argv xray "${argv[@]}"; fi
        return $?
    done
    # Process titles are mutable: a path mentioned in argv is not evidence
    # that an unrelated executable belongs to this installation.
    case ${exe##*/} in
        nginx|nginx\ \(deleted\)|nginx-light|nginx-light\ \(deleted\)|nginx-extras|nginx-extras\ \(deleted\)|\
        nginx-core|nginx-core\ \(deleted\)|nginx-full|nginx-full\ \(deleted\)|nginx.dpkg-new|nginx.dpkg-new\ \(deleted\)) ;;
        *) return 1 ;;
    esac
    cmd=$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline") || return 1
    [[ " $cmd " == *" -c $NGINX_DIR/nginx.conf "* ]] && return 0
    if [[ $cmd == 'nginx: worker process'* || $cmd == 'nginx: cache '* ]]; then
        local ppid
        # Workers also need independent ownership evidence (cgroup/log fd/parent).
        if nginx_worker_owned "$pid"; then return 0; fi
        ppid=$(awk '/^PPid:/ {print $2}' "/proc/$pid/status" 2>/dev/null || true)
        if [[ $ppid =~ ^[0-9]+$ ]] && (( ppid > 1 && ppid != pid )) && pid_is_owned "$ppid"; then return 0; fi
    fi
    return 1
}

port_foreign() {
    local rows row pid
    local -a owners
    rows=$(listeners "$1" "$2") || return 2
    [[ -n $rows ]] || return 1
    while IFS= read -r row; do
        listener_pids "$row" owners || return 0
        for pid in "${owners[@]}"; do pid_is_owned "$pid" || return 0; done
    done <<< "$rows"
    return 1
}

port_owner_name() {
    local rows row pid name
    local -a owners
    rows=$(listeners "$1" "$2") || return 2
    while IFS= read -r row; do
        listener_pids "$row" owners || continue
        for pid in "${owners[@]}"; do
            pid_is_owned "$pid" && continue
            if IFS= read -r name 2>/dev/null < "/proc/$pid/comm" && [[ $name =~ ^[a-zA-Z0-9_.+-]+$ ]]; then
                printf '%s' "$name"
            else printf 'PID %s' "$pid"; fi
            return 0
        done
    done <<< "$rows"
    return 1
}

port_owner_label() {
    local n
    n=$(port_owner_name "$1" "$2") || n=''
    printf '%s' "${n:0:16}"
    [[ -n $n ]] || printf '其他程序'
}

port_listening() {
    local rows
    rows=$(listeners "$1" "$2") || return 2
    [[ -n $rows ]]
}

port_query_failed() {
    die '无法查询本机监听端口，已停止操作。' '请检查 ss 命令及权限。'
}

random_free_port() {
    local low high extra min max span left right count drawn slot p proto rc
    if ! IFS=$' \t' read -r low high extra 2>/dev/null < "$ROOT/proc/sys/net/ipv4/ip_local_port_range" ||
        [[ -n $extra ]] || ! valid_port "$low" || ! valid_port "$high" || (( 10#$low > 10#$high )); then
        low=32768 high=60999
    else low=$((10#$low)); high=$((10#$high)); fi
    # If the kernel uses all unprivileged ports, explicit binding is still valid.
    if (( low <= 1024 && high == 65535 )); then low=65536 high=65536; fi
    for span in 20000-60000 1024-65535; do
        min=${span%-*}; max=${span#*-}
        left=0 right=0
        if (( low > max || high < min )); then left=$((max - min + 1))
        else
            if (( low > min )); then left=$((low - min)); fi
            if (( high < max )); then right=$((max - high)); fi
        fi
        count=$((left + right)); (( count > 0 )) || continue
        drawn=$(shuf -i "1-$count" -n 200) || { die '生成随机端口失败，请检查 shuf。'; return 1; }
        while IFS= read -r slot; do
            if (( slot <= left )); then p=$((min + slot - 1))
            else p=$((max - right + slot - left)); fi
            for proto in tcp udp; do
                rc=0; port_listening "$proto" "$p" || rc=$?
                (( rc <= 1 )) || { port_query_failed; return 1; }
                (( rc == 1 )) || continue 2
            done
            rc=0; port_in_draft "$p" || rc=$?
            if (( rc == 1 )); then rc=0; udp_in_draft "$p" both || rc=$?; fi
            case $rc in
                1) printf '%s' "$p"; return 0 ;;
                2) die '无法读取草稿中的端口。'; return 1 ;;
            esac
        done <<< "$drawn"
    done
    die '找不到可用的随机端口。'
}

now_ms() {
    # Return an eight-digit millisecond wall-clock tick, safe for 32-bit Bash.
    # Both the TUI and SNI probes handle the modulo-100000000 wrap.
    local seconds fraction raw
    if [[ ${EPOCHREALTIME:-} =~ ^([0-9]+)\.([0-9]+)$ ]]; then
        seconds=${BASH_REMATCH[1]}
        fraction=${BASH_REMATCH[2]}000
        seconds=${seconds: -5}
        printf '%d' $(( 10#$seconds * 1000 + 10#${fraction:0:3} ))
    else
        raw=$(date +%s%3N) || return 1
        [[ $raw =~ ^[0-9]+$ ]] || return 1
        # Bash printf interprets leading zeros as octal; force decimal first.
        printf '%d' "$(( 10#${raw: -8} ))"
    fi
}

uri_decode() {
    local data=$1 out='' ch hex i=0
    if [[ $data != *%* ]]; then valid_text_value "$data" || return 1; printf '%s' "$data"; return 0; fi
    while (( i < ${#data} )); do
        ch=${data:i:1}
        if [[ $ch == % ]]; then
            hex=${data:i+1:2}
            [[ $hex =~ ^[0-9A-Fa-f]{2}$ ]] || return 1
            (( 16#$hex >= 32 && 16#$hex != 127 )) || return 1
            printf -v ch '%b' "\\x$hex"
            out+=$ch
            i=$(( i + 3 ))
            continue
        fi
        out+=$ch
        i=$(( i + 1 ))
    done
    valid_text_value "$out" || return 1
    printf '%s' "$out"
}

b64_decode_relaxed() {
    local s=${1//-/+}
    s=${s//_//}
    case $(( ${#s} % 4 )) in
        2) s+='==' ;;
        3) s+='=' ;;
        1) return 1 ;;
    esac
    [[ $s =~ ^[A-Za-z0-9+/]*={0,2}$ ]] || return 1
    # Reject text controls before command substitution can silently remove
    # NUL bytes or trailing newlines from credentials. Binary keys opt out.
    if [[ ${2:-0} != 1 ]]; then
        local encoded
        encoded=$(printf '%s' "$s" | base64 -d 2>/dev/null | od -An -v -tx1) || return 1
        [[ ! $encoded =~ (^|[[:space:]])(0[0-9a-f]|1[0-9a-f]|7f)([[:space:]]|$) ]] || return 1
    fi
    printf '%s' "$s" | base64 -d 2>/dev/null
}
