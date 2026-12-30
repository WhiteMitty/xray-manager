# Shadowsocks 2022 and SS-Rust.

# Upstream static SS-Rust builds also run on Debian and Ubuntu without a glibc version dependency.
ss_triple() {
    case $(arch_of) in
        amd64) printf 'x86_64-unknown-linux-musl' ;;
        arm64) printf 'aarch64-unknown-linux-musl' ;;
        arm) printf 'armv7-unknown-linux-musleabihf' ;;
        armv6) printf 'arm-unknown-linux-musleabihf' ;;
        386) printf 'i686-unknown-linux-musl' ;;
        riscv64) printf 'riscv64gc-unknown-linux-musl' ;;
        *) return 1 ;;
    esac
}

ss_arch_supported() { ss_triple >/dev/null 2>&1; }

valid_ss_version() {
    local LC_ALL=C identifiers='[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*'
    [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+(-$identifiers)?([+]$identifiers)?$ ]]
}

ss_version_of() {
    local out v bin
    [[ ! -L $1 ]] && bin=$(trusted_executable_path "$1") || return 1
    out=$(timeout -k 2 5 "$bin" --version 2>>"${STEP_LOG:-/dev/null}") || return 1
    v=$(awk 'NR==1 && $1 ~ /^(shadowsocks(-rust)?|ssserver(-rust)?)$/ {print $2; exit}' <<< "$out")
    valid_ss_version "$v" || return 1
    printf '%s' "$v"
}

download_ss() {
    local tag=$1 out=$2 triple asset base digest member v
    triple=$(ss_triple) || { die "此脚本不支持在 $(uname -m) 上安装 SS-Rust。"; return 1; }
    if [[ $tag == latest ]]; then latest_tag shadowsocks/shadowsocks-rust tag || return 1; fi
    valid_ss_version "${tag#v}" || { die 'SS-Rust 版本号格式不正确。'; return 1; }
    tag=$(normalize_tag "$tag")
    asset="shadowsocks-${tag}.${triple}.tar.xz"
    base=https://github.com/shadowsocks/shadowsocks-rust/releases/download/$tag
    mkdir -p "$out" || return 1
    fetch "$base/$asset" "$out/$asset" || return 1
    fetch "$base/$asset.sha256" "$out/$asset.sha256" || return 1
    digest=$(awk '{print $1; exit}' "$out/$asset.sha256")
    [[ $digest =~ ^[0-9a-fA-F]{64}$ ]] || { die 'SS-Rust 校验文件格式异常。'; return 1; }
    [[ $(sha256_of "$out/$asset") == "${digest,,}" ]] || { die 'SS-Rust 安装包 SHA-256 校验失败。'; return 1; }

    # Do not stop reading tar's listing early: tar | awk '... exit' can trigger SIGPIPE (141) with pipefail.
    if ! tar -tJf "$out/$asset" > "$out/.ss-members" 2>>"${STEP_LOG:-/dev/null}"; then
        rm -f -- "$out/.ss-members"
        die '无法读取 SS-Rust 安装包的文件清单。'
        return 1
    fi
    member=$(awk '$0 == "ssserver" || $0 == "./ssserver" {if (found == "") found = $0} END {print found}' "$out/.ss-members")
    rm -f -- "$out/.ss-members"
    [[ -n $member ]] || { die '安装包中缺少 ssserver。'; return 1; }
    if ! tar -xOJf "$out/$asset" "$member" > "$out/ssserver" 2>>"${STEP_LOG:-/dev/null}"; then
        rm -f -- "$out/ssserver"
        die '无法从 SS-Rust 安装包提取 ssserver。'
        return 1
    fi
    [[ -s $out/ssserver ]] || { die '提取的 ssserver 为空。'; return 1; }
    chmod 755 "$out/ssserver"
    v=$(ss_version_of "$out/ssserver") || {
        die '无法读取安装包中的 SS-Rust 版本，请检查日志。'
        return 1
    }
    [[ $v == "${tag#v}" ]] || { die "SS-Rust 安装包版本与目标 $tag 不符，已停止安装。"; return 1; }
    rm -f -- "$out/$asset" "$out/$asset.sha256"
    printf 'v%s' "$v" > "$out/ss.version"
}

ss_key_bytes() {
    case $1 in
        2022-blake3-aes-128-gcm) printf '16' ;;
        2022-blake3-aes-256-gcm) printf '32' ;;
        *) die 'SS2022 加密方式无效。'; return 1 ;;
    esac
}

valid_ss_password() {
    local LC_ALL=C key=$1 bytes=$2 canonical
    [[ $key =~ ^[A-Za-z0-9+/]+={0,2}$ ]] && (( ${#key} == (bytes + 2) / 3 * 4 )) || return 1
    case $bytes in
        16) [[ $key == *== ]] || return 1 ;;
        32) [[ $key == *= && $key != *== ]] || return 1 ;;
        *) return 1 ;;
    esac
    # Preserve older Xray spellings that map to the same bytes. SS-Rust uses canonical input.
    [[ ${3:-} != saved ]] || return 0
    canonical=$(printf '%s' "$key" | base64 -d 2>/dev/null | base64 -w 0) || return 1
    [[ $key == "$canonical" ]]
}

edit_ss_method() {
    local c cur want
    local -a baseline=(--argjson base '[]')
    index_of cur "$(st .ss.method)" 2022-blake3-aes-128-gcm 2022-blake3-aes-256-gcm
    option_page c "$cur" 'SS2022 加密方式' '算法决定密钥长度。切换算法会更换各 SS 入口的密码。' 'AES-128-GCM|16 字节' 'AES-256-GCM|32 字节'
    [[ -n $c && $c != "$cur" ]] || return 0
    if [[ $c == 1 ]]; then want=2022-blake3-aes-128-gcm; else want=2022-blake3-aes-256-gcm; fi
    if [[ $MODE == modify ]]; then
        ask_no '更换算法和所有 SS 入站密码？应用后请更新 SS 链接。' || return 0
        if [[ -f $STAGE/pv-base.json ]]; then baseline=(--slurpfile base "$STAGE/pv-base.json"); fi
    fi
    # Switching back to the installed method restores that set of passwords.
    st_filter --arg method "$want" "${baseline[@]}" '
        (if $base[0].ss.method == $method then $base[0] else {} end) as $old
        | .ss.method = $method | .ss.password = ($old.ss.password // "")
        | if .scheme == "ss" then .users |= map(. as $u |
            if (.port // 0) > 0 then .id = ([$old.users[]? | select(.name == $u.name and .out == $u.out) | .id][0] // "")
            else . end) else . end'
}

edit_ss_password() {
    local action=$1 method bytes choice rows index port value current field=.ss.password label='主入口'
    local -a fields=(.ss.password) entries=("主入口|端口 $(st .ss.port)")
    if [[ $(scheme) == ss ]]; then
        rows=$(jq -r '.users | to_entries[] | select((.value.port // 0) > 0) | [.key, .value.port] | @tsv' "$DRAFT") || return 1
        while IFS=$'\t' read -r index port; do
            [[ -n $index ]] || continue
            fields+=(".users[$index].id")
            entries+=("独立入口|端口 $port")
        done <<< "$rows"
    fi
    if (( ${#fields[@]} > 1 )); then
        option_page choice 0 'SS2022 密码' '按端口选择入口，只修改所选入口的密码。' "${entries[@]}"
        [[ -n $choice ]] || return 0
        field=${fields[choice - 1]}
        label=${entries[choice - 1]#*|}
    fi
    method=$(st .ss.method) && bytes=$(ss_key_bytes "$method") || return 1
    if [[ $action == manual ]]; then
        input_page '填写 SS2022 密码' "$label" "输入 $bytes 字节密钥的标准 Base64（含末尾等号）。留空保留原值。"
        while :; do
            read_secret_line '密码：' value || return 0
            [[ -n $value ]] || return 0
            valid_ss_password "$value" "$bytes" && break
            ui_warn "格式有误。请填写 $bytes 字节密钥的完整标准 Base64，含末尾等号。"
        done
        current=$(st "$field") || return 1
        [[ $value != "$current" ]] || return 0
    else
        value=$(rand_b64 "$bytes") && valid_ss_password "$value" "$bytes" || { die '生成 SS2022 密码失败。'; return 1; }
    fi
    if [[ $MODE == modify ]]; then
        ask_no "更换 SS2022 $label 的密码？应用后请更新该入口的 SS 链接。" || return 0
    fi
    st_filter --rawfile pw <(printf '%s' "$value") "$field = \$pw" || return 1
    TUI_MSG='密码已写入草稿。'
}

edit_ssm() {
    local c
    while :; do
        option_page c 0 'SS2022' '' "加密方式|$(st .ss.method)" '填写密码|复用固定密钥' '随机密码|生成新密钥'
        case $c in
            1) edit_ss_method || return 1 ;;
            2) edit_ss_password manual || return 1 ;;
            3) edit_ss_password random || return 1 ;;
            *) return 0 ;;
        esac
    done
}

render_ss_rust() {
    local cfg=$1 acl=$2 v6first=false domains
    domains=$(blocked_domains_json) || { die '屏蔽域名列表无效。'; return 1; }
    [[ $(st .outbound) == v6first ]] && v6first=true
    jq --arg l "$(listen_any)" --argjson v6 "$v6first" '
        {server:$l, server_port:.ss.port, method:.ss.method, password:.ss.password, mode:"tcp_and_udp", timeout:300,
         ipv6_first:$v6, ipv6_only:false, no_delay:true}' "$DRAFT" > "$cfg"
    cat > "$acl" <<'ACL'
# Managed by Xray Manager
[accept_all]

[outbound_block_list]
0.0.0.0/8
10.0.0.0/8
100.64.0.0/10
127.0.0.0/8
169.254.0.0/16
172.16.0.0/12
192.0.0.0/24
192.0.2.0/24
192.168.0.0/16
198.18.0.0/15
198.51.100.0/24
203.0.113.0/24
224.0.0.0/4
240.0.0.0/4
::/128
::1/128
100::/64
fc00::/7
fe80::/10
ff00::/8
2001:db8::/32
(^|\.)localhost$
ACL
    # Match only the blocked IPv4 ranges in both encodings. A blanket
    # ::ffff:0:0/96 also blocks ALL IPv4 traffic in SS-Rust's dual-family ACL.
    local net bits
    while IFS=/ read -r net bits; do
        [[ $net =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && $bits =~ ^[0-9]+$ ]] || continue
        printf '::ffff:%s/%s\n64:ff9b::%s/%s\n' "$net" "$((96 + bits))" "$net" "$((96 + bits))"
    done < "$acl" > "$acl.mapped"
    cat "$acl.mapped" >> "$acl"
    rm -f -- "$acl.mapped"
    # ssserver matches the destination carried by the Shadowsocks request.
    jq -r '.[] | "(?i)(^|[.])" + (split(".") | join("[.]")) + "[.]?$"' <<< "$domains" >> "$acl"
}

ss_link_userinfo() {
    # SIP002 requires percent-encoded userinfo for AEAD-2022.
    case $1 in
        2022-*) printf '%s:%s' "$(url_encode "$1")" "$(url_encode "$2")" ;;
        *) b64url_nopad "$1:$2" ;;
    esac
}

validate_ss_rust() {
    local cfg=$1 acl=$2 p child ok=0 k rc=0 mode proto rows addr addr_key probe=127.0.0.1
    local -a protocols
    # A secondary server must never retain its production bind address in a test run.
    addr=$(jq -er 'select(.servers == null or .servers == []) | .server | strings | select(length > 0)' "$cfg") || {
        die 'SS-Rust 试运行需要单入口配置，请检查 server 和 servers。'; return 1;
    }
    if [[ $addr == *:* ]]; then
        addr_key=$(ip_key "$addr") || { die 'SS-Rust 的 IPv6 监听地址无效。'; return 1; }
        rows=$(timeout -k 2 5 ip -o -6 addr show dev lo up to ::1/128) || {
            die '无法查询 lo 的 IPv6 地址。'; return 1;
        }
        if [[ -n $rows && ! $rows =~ [[:space:]](tentative|dadfailed)[[:space:]] ]]; then
            probe=::1
        elif [[ $addr_key == v6:0:0:0:0:0:0:0:0 ]] && jq -e '.ipv6_only == null or .ipv6_only == false' "$cfg" >/dev/null; then
            # A dual-stack wildcard can work with IPv6 on an external interface only.
            # Preflight stays on loopback; health_check verifies the real IPv6 listener.
            rows=$(timeout -k 2 5 ip -o -4 addr show dev lo up to 127.0.0.0/8) || {
                die '无法查询 lo 的 IPv4 地址。'; return 1;
            }
            probe=$(awk '$3 == "inet" {split($4, a, "/"); if (a[1] ~ /^127[.]/) {print a[1]; exit}}' <<< "$rows")
            [[ $probe == 127.* ]] && valid_ipv4 "$probe" || { die 'lo 上缺少可用于 SS-Rust 试运行的回环地址。'; return 1; }
        else
            die '此 IPv6 配置需使用 ::1 试运行，请先在 lo 上启用 IPv6 回环地址。'; return 1
        fi
    fi
    p=$(random_free_port) || return 1
    jq -e --arg probe "$probe" --argjson p "$p" '.server = $probe | .server_port = $p' "$cfg" > "$STAGE/ss-check.json" || return 1
    mode=$(jq -r '.mode // "tcp_only"' "$STAGE/ss-check.json") || return 1
    case $mode in
        tcp_and_udp) protocols=(tcp udp) ;;
        tcp_only) protocols=(tcp) ;;
        udp_only) protocols=(udp) ;;
        *) die 'SS-Rust 配置中的监听模式无效。'; return 1 ;;
    esac
    "$USE_SS" -c "$STAGE/ss-check.json" --acl "$acl" >> "$STEP_LOG" 2>&1 3>&- 4>&- 5>&- 8>&- 9>&- &
    child=$!
    for k in 1 2 3 4 5 6 7 8 9 10; do
        sleep 0.3
        if ! kill -0 "$child" 2>/dev/null; then break; fi
        for proto in "${protocols[@]}"; do
            rows=$(listeners "$proto" "$p") || { rc=2; break 2; }
            listeners_only_pid "$rows" "$child" || continue 2
        done
        ok=1
        break
    done
    kill "$child" 2>/dev/null || true
    for k in {1..20}; do
        kill -0 "$child" 2>/dev/null || break
        sleep 0.1
    done
    kill -KILL "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    (( rc <= 1 )) || { port_query_failed; return 1; }
    (( ok )) || { die 'SS-Rust 试运行失败，详见下方日志。'; return 1; }
}
