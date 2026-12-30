# Reaching machines without a public address: they dial in and keep a VLESS tunnel open,
# and this machine sends chosen traffic back through it. Uses "reverse" of VLESS users.

readonly HOME_MAX=5 HOME_MAP_MAX=20
# A name that never leaves the tunnel. The machine at home answers it, which proves the line is up.
readonly HOME_PROBE=zxray.internal

# The tunnel is a VLESS connection, so the scheme needs a VLESS inbound with shared users.
reverse_supported() { in_list "$1" reality-raw reality-hy2 reality-xhttp enc; }

home_label() { printf '内网%s' "${1#home}"; }

home_access_label() {
    case $1 in
        lan) printf '访问内网' ;;
        exit) printf '从它上网' ;;
        both) printf '访问内网，也从它上网' ;;
        *) printf '只用端口映射' ;;
    esac
}

home_get() { jq -r --arg t "$1" "(.homes // [])[] | select(.tag == \$t) | $2" "$DRAFT"; }

home_set() { st_filter --arg t "$1" --argjson v "$3" "(.homes[] | select(.tag == \$t) | $2) = \$v"; }

homes_json() { jq -c '.homes // []' "$DRAFT"; }

valid_home_net() {
    local ip bits max=32
    [[ $1 == */* ]] || return 1
    ip=${1%/*} bits=${1##*/}
    if valid_ipv6 "$ip"; then max=128; elif ! valid_ipv4 "$ip"; then return 1; fi
    [[ $bits =~ ^[0-9]{1,3}$ ]] && (( 10#$bits >= 8 && 10#$bits <= max ))
}

# Split "address:port". Only addresses: the rules at home compare addresses, not names.
split_home_target() {
    local __st_h=${1%:*} __st_p=${1##*:}
    [[ $1 == *:* ]] || return 1
    __st_h=${__st_h#\[}; __st_h=${__st_h%\]}
    { valid_ipv4 "$__st_h" || valid_ipv6 "$__st_h"; } && valid_port "$__st_p" || return 1
    printf -v "$2" '%s' "$__st_h"; printf -v "$3" '%d' "$(( 10#$__st_p ))"
}

# --- this machine ---

# These users may only open tunnels. They get no link and reach nothing themselves.
home_tunnel_users_json() {
    jq -c --arg flow "$1" '[(.homes // [])[] | {id:.key, email:("tunnel-" + .tag), reverse:{tag:.tag}}
        + (if $flow == "" then {} else {flow:$flow} end)]' "$DRAFT"
}

home_inbounds() {
    jq -c --arg l "$1" '(.homes // [])[] | .tag as $t | .maps[] | {tag:("map-" + $t + "-" + (.port | tostring) + "-" + (.net | sub(","; ""))),
        listen:$l, port:.port, protocol:"tunnel", settings:{address:.host, port:.to, network:.net}}' "$DRAFT"
}

home_rules() {
    jq -c '(.homes // [])[] | select(.maps | length > 0) | .tag as $t | {type:"field", outboundTag:$t,
        inboundTag:[.maps[] | "map-" + $t + "-" + (.port | tostring) + "-" + (.net | sub(","; ""))]}' "$DRAFT"
}

validate_homes() {
    local rows tag key nets target port host to
    # Without a network a node for the LAN would reach nothing.
    tag=$(jq -r '[(.homes // [])[] | select((.access == "lan" or .access == "both") and (.nets | length) == 0) | .tag][0] // ""' "$DRAFT") || return 1
    [[ -z $tag ]] || { die "$(home_label "$tag") 还没有填写内网范围。"; return 1; }
    rows=$(jq -r '(.homes // [])[] | [.tag, .key, (.nets | join(","))] | @tsv' "$DRAFT") || { die '反向代理的设置无法读取。'; return 1; }
    [[ -n $rows ]] || return 0
    reverse_supported "$(scheme)" || { die '当前方案不支持反向代理。'; return 1; }
    while IFS=$'\t' read -r tag key nets; do
        [[ $tag =~ ^home[1-9][0-9]*$ && $key =~ $VLESS_UUID_RE ]] || { die "$(home_label "$tag") 的隧道凭据无效。"; return 1; }
        for target in ${nets//,/ }; do valid_home_net "$target" || { die "$(home_label "$tag") 的内网范围无效：$target"; return 1; }; done
        while IFS=$'\t' read -r port host to; do
            [[ -n $port ]] || continue
            valid_port "$port" && valid_port "$to" && { valid_ipv4 "$host" || valid_ipv6 "$host"; } ||
                { die "$(home_label "$tag") 的端口映射无效：$port"; return 1; }
        done < <(home_get "$tag" '.maps[] | [.port, .host, .to] | @tsv')
    done <<< "$rows"
}

# --- the machine at home ---

reverse_core_version() {
    local v
    v=$(st .installed.xray); v=${v#v}
    [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || v=$(xray_version_of "$XRAY_BIN" 2>/dev/null) || v=''
    printf '%s' "${v:-$XRAY_MIN_VERSION}"
}

# An outbound to the VLESS entrance of this machine. With a tag it opens a tunnel.
reverse_link_json() {
    local id=$1 address=$2 port=$3 back=$4 s flow=xtls-rprx-vision enc=none net=raw
    s=$(scheme)
    if [[ $s == reality-xhttp ]]; then
        net=xhttp
        if [[ $(st .xhttp.enc) == 1 ]]; then enc=$(enc_string client); else flow=''; fi
    elif [[ $s == enc ]]; then enc=$(enc_string client); fi
    jq -c --rawfile id <(printf '%s' "$id") --arg a "$address" --argjson p "$port" --arg back "$back" --arg flow "$flow" --arg net "$net" \
        --rawfile enc <(printf '%s' "$enc") --arg sid "$(if scheme_has_reality "$s"; then reality_short_id; fi)" \
        --argjson reality "$(if scheme_has_reality "$s"; then echo true; else echo false; fi)" --argjson pq "$(if mldsa_on; then echo true; else echo false; fi)" '
        {tag:"to-vps", protocol:"vless", settings:({address:$a, port:$p, id:$id, encryption:$enc}
            + (if $flow == "" then {} else {flow:$flow} end) + (if $back == "" then {} else {reverse:{tag:$back}} end)),
         streamSettings:({method:$net, security:(if $reality then "reality" else "none" end)}
            + (if $reality then {realitySettings:({serverName:.reality.sni, fingerprint:"chrome", publicKey:.reality.public_key, shortId:$sid, spiderX:"/"}
                + (if $pq then {mldsa65Verify:.reality.mldsa65_verify} else {} end))} else {} end)
            + (if $net == "xhttp" then {xhttpSettings:{path:.xhttp.path, mode:"auto"}} else {} end))}' "$DRAFT"
}

reverse_entry_port() { if scheme_has_reality "$(scheme)"; then st .reality.port; else st .enc.port; fi; }

# The core refuses everything that arrives through a tunnel unless a rule allows it.
# So the list below is all that this machine, or whoever takes it over, can reach at home.
home_client_json() {
    local tag=$1 version key=finalRules link answer
    version=$(reverse_core_version)
    if ver_ge "$version" 26.12.22; then key=firewall; fi
    link=$(reverse_link_json "$(home_get "$tag" .key)" "$(st .net.host)" "$(reverse_entry_port)" from-vps) &&
        answer=$(block_outbound_json "$version" answer http) || return 1
    jq --arg t "$tag" --arg key "$key" --arg probe "$HOME_PROBE" --slurpfile link <(printf '%s' "$link") --argjson answer "$answer" '
        (.homes[] | select(.tag == $t)) as $h
        | ["0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12","192.0.0.0/24","192.168.0.0/16",
           "198.18.0.0/15","224.0.0.0/3","::/127","fc00::/7","fe80::/10","ff00::/8"] as $private
        | {log:{loglevel:"warning"},
           outbounds:[
             {tag:"home", protocol:"freedom", settings:{($key):(
                [$h.maps[] | {action:"allow", network:.net, ip:[.host], port:(.to | tostring)}]
                + (if ($h.access == "lan" or $h.access == "both") and ($h.nets | length) > 0 then [{action:"allow", network:"tcp,udp", ip:$h.nets}] else [] end)
                + (if $h.access == "exit" or $h.access == "both" then [{action:"block", ip:$private}, {action:"allow", network:"tcp,udp"}] else [] end)
                + [{action:"block"}])}},
             $answer, $link[0]],
           routing:{domainStrategy:"AsIs", rules:[
             {type:"field", inboundTag:["from-vps"], domain:["full:" + $probe], outboundTag:"answer"},
             {type:"field", inboundTag:["from-vps"], outboundTag:"home"}]}}' "$DRAFT"
}

# Everything a machine at home was given. Compared before and after a change.
homes_snapshot() {
    local tag tags
    tags=$(jq -r '(.homes // [])[].tag' "$DRAFT") || return 1
    for tag in $tags; do printf '%s ' "$tag"; home_client_json "$tag" | sha256sum | cut -c1-16; done
}

homes_snapshot_before() {
    local DRAFT=$STATE
    homes_snapshot > "$STAGE/homes-before.txt" 2>/dev/null || rm -f -- "$STAGE/homes-before.txt"
}

homes_report() {
    local tag sum changed='' fresh=''
    [[ $(homes_json) != '[]' ]] || return 0
    while read -r tag sum; do
        [[ -n $tag ]] || continue
        if ! grep -q "^$tag " "$STAGE/homes-before.txt" 2>/dev/null; then fresh+="${fresh:+、}$(home_label "$tag")"
        elif ! grep -Fxq "$tag $sum" "$STAGE/homes-before.txt"; then changed+="${changed:+、}$(home_label "$tag")"; fi
    done < <(homes_snapshot)
    [[ -z $fresh ]] || ui_warn "$fresh 还要在内网机器上安装，见主页「反向代理」。"
    [[ -z $changed ]] || ui_warn "$changed 的内网端配置有变，请到主页「反向代理」重新复制。"
}

# Ask the machine at home for its answer, through the public entrance like any client.
home_probe() {
    local tag=$1 port cfg link child bin probe=1 i code
    local -a core_cmd=()
    loopback_ports port || return 1
    link=$(reverse_link_json "$(jq -r --arg t "$tag" '.users[] | select(.out == $t) | .id' "$DRAFT")" 127.0.0.1 "$(reverse_entry_port)" '') || return 1
    cfg=$(jq -cn --argjson p "$port" --arg probe "$HOME_PROBE" --argjson link "$link" '{log:{loglevel:"none"},
        inbounds:[{listen:"127.0.0.1", port:$p, protocol:"tunnel", settings:{address:$probe, port:80, network:"tcp"}}], outbounds:[$link]}') || return 1
    exec {bin}< "$XRAY_BIN" || return 1
    unprivileged core_cmd "/proc/self/fd/$bin"
    "${core_cmd[@]}" run -format json -config stdin: <<< "$cfg" >/dev/null 2>&1 3>&- 4>&- 5>&- 8>&- 9>&- &
    child=$!
    exec {bin}<&-
    for i in 1 2 3 4; do
        sleep 0.7
        code=$(curl -q --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 6 "http://127.0.0.1:$port/" 2>/dev/null) || true
        if [[ $code == 403 ]]; then probe=0; break; fi
    done
    kill -KILL "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    return "$probe"
}

# --- editing ---

home_summary() {
    local tag=$1 n
    n=$(home_get "$tag" '.maps | length')
    printf '%s' "$(home_access_label "$(home_get "$tag" .access)")"
    (( n == 0 )) || printf '，%s 个映射' "$n"
}

reverse_value() {
    local n tag
    n=$(jq '(.homes // []) | length' "$DRAFT")
    if (( n == 0 )); then printf '关\t从外面访问没有公网 IP 的机器'; return 0; fi
    printf '%s 台内网机器' "$n"
    for tag in $(jq -r '(.homes // [])[].tag' "$DRAFT"); do printf '\n\t%s  %s，%s' "$(home_label "$tag")" "$(home_get "$tag" .name)" "$(home_summary "$tag")"; done
}

# Which other machine covers part of the same addresses? A client could not tell the two apart.
homes_same_net() {
    local tag=$1 other a b
    local -a mine=() theirs=()
    home_uses_nets "$tag" || return 1
    mapfile -t mine < <(home_get "$tag" '.nets[]')
    for other in $(jq -r --arg t "$tag" '(.homes // [])[] | select(.tag != $t) | .tag' "$DRAFT"); do
        home_uses_nets "$other" || continue
        mapfile -t theirs < <(home_get "$other" '.nets[]')
        for a in "${mine[@]}"; do for b in "${theirs[@]}"; do
            if nets_overlap "$a" "$b"; then home_label "$other"; return 0; fi
        done; done
    done
    return 1
}

home_uses_nets() { [[ $(home_get "$1" .access) == @(lan|both) ]]; }

nets_overlap() {
    local bits other
    [[ $1 != "$2" ]] || return 0
    [[ $1 != *:* && $2 != *:* ]] || return 1
    bits=$(( 10#${1##*/} )) other=$(( 10#${2##*/} )); (( bits <= other )) || bits=$other
    (( ($(ipv4_number "${1%/*}") >> (32 - bits)) == ($(ipv4_number "${2%/*}") >> (32 - bits)) ))
}

home_net_warning() {
    local other
    other=$(homes_same_net "$1") || return 0
    printf '%s与%s的网段重叠，无法同时访问，建议改用不同网段。' "$(home_label "$1")" "$other"
}

# What the node link of this machine is good for.
home_usage() {
    local nets node
    nets=$(home_get "$1" '.nets | join("、")'); node="「…-$(home_label "$1")」节点"
    case $(home_get "$1" .access) in
        both) printf '%s能访问 %s，其他网站也从那边的宽带出去。' "$node" "$nets" ;;
        lan) printf '%s只能访问 %s，不能上网。' "$node" "$nets" ;;
        exit) printf '%s只用那边的宽带上网，不能访问内网。' "$node" ;;
        *) printf '没有节点链接，直接访问 VPS 上映射的端口。' ;;
    esac
}

# Put each machine next to its former self, so that deleting one does not shift the rest.
homes_align() {
    local -n __ha_old=$1 __ha_new=$2
    local -A rest=()
    local -a out=("${__ha_new[0]}")
    local i k
    for (( i = 1; i < ${#__ha_new[@]}; i++ )); do rest[${__ha_new[i]%%  *}]=${__ha_new[i]}; done
    for (( i = 1; i < ${#__ha_old[@]}; i++ )); do
        k=${__ha_old[i]%%  *}
        out[i]=${rest[$k]:-}
        unset "rest[$k]"
    done
    for (( i = 1; i < ${#__ha_new[@]}; i++ )); do
        [[ -z ${rest[${__ha_new[i]%%  *}]+x} ]] || out+=("${__ha_new[i]}")
    done
    __ha_new=("${out[@]}")
}

hl_build() {
    local tag
    ui_page '反向代理'
    ui_hint $'内网机器主动连到这台 VPS 并保持连接，之后可从外面访问它。\n两边网络都没有公网 IP 时，靠 VPS 中转就能互通。'
    ui_blank
    HOME_TAGS=()
    for tag in $(jq -r '(.homes // [])[].tag' "$DRAFT"); do
        HOME_TAGS+=("$tag")
        tui_item "${#HOME_TAGS[@]}" "$(home_label "$tag")" "$(home_get "$tag" .name)" "$(home_summary "$tag")" '修改访问方式、内网范围和端口映射。'
    done
    (( ${#HOME_TAGS[@]} == 0 )) || ui_blank
    tui_item a '添加机器' '' '家里、公司或朋友的电脑' '应用后会得到一份配置，放到那台机器上运行。'
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
}
HOME_TAGS=()

edit_reverse() {
    local sel=0 key
    while :; do
        tui_menu hl_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        key=${TUI_IKEYS[$TUI_CUR]}
        if [[ $key == a ]]; then add_home || true; else edit_home "${HOME_TAGS[$((key - 1))]}"; sel=0; fi
    done
}

ask_home_name() {
    local __hn_v
    while :; do
        read_line '名称：' __hn_v "$2" literal || return 1
        [[ -n $__hn_v ]] || return 1
        if valid_node_name "$__hn_v"; then printf -v "$1" '%s' "$__hn_v"; return 0; fi
        ui_warn '最多 24 列，不能含空格、引号或 # ? & / \ %。'
    done
}

# 192.168.9.1 and 192.168.9.1/24 both stand for the network 192.168.9.0/24.
tidy_home_net() {
    local ip=${1%%/*} bits=24 n
    if ! valid_ipv4 "$ip"; then printf '%s' "$1"; return 0; fi
    if [[ $1 == */* ]]; then bits=${1#*/}; fi
    if [[ ! $bits =~ ^[0-9]{1,2}$ ]] || (( 10#$bits < 8 || 10#$bits > 32 )); then printf '%s' "$1"; return 0; fi
    bits=$(( 10#$bits )); n=$(ipv4_number "$ip"); n=$(( n >> (32 - bits) << (32 - bits) ))
    printf '%d.%d.%d.%d/%d' $(( n >> 24 )) $(( n >> 16 & 255 )) $(( n >> 8 & 255 )) $(( n & 255 )) "$bits"
}

# Read networks as people write them. HOME_NETS gets the list, HOME_NET_BAD the first entry that is not one.
read_home_nets() {
    local one list=${1//[，、 ]/,} tidy=''
    local -a parts=()
    HOME_NETS='[]' HOME_NET_BAD=''
    IFS=, read -r -a parts <<< "$list"
    for one in "${parts[@]}"; do
        [[ -n $one ]] || continue
        one=$(tidy_home_net "$one")
        valid_home_net "$one" || { HOME_NET_BAD=$one; return 1; }
        tidy+=${tidy:+,}$one
    done
    HOME_NETS=$(jq -cn --arg v "$tidy" '$v | split(",") | map(select(length > 0)) | unique')
}

ask_home_nets() {
    local __hr_v __hr_text
    while :; do
        read_line '内网范围：' __hr_v "$2" || return 1
        [[ -n $__hr_v ]] || return 1
        if read_home_nets "$__hr_v" && [[ $HOME_NETS != '[]' ]]; then
            __hr_text=$(jq -r 'join(",")' <<< "$HOME_NETS")
            [[ $__hr_text == "$__hr_v" ]] || ui_note "按 $__hr_text 保存。"
            printf -v "$1" '%s' "$HOME_NETS"; return 0
        fi
        ui_warn "格式不正确${HOME_NET_BAD:+：$HOME_NET_BAD}。例如 192.168.1.0/24，多个用逗号分开。"
    done
}

choose_home_access() {
    local __ha_c __ha_cur
    __ha_cur=0
    [[ -z $2 ]] || index_of __ha_cur "$2" both exit lan map
    option_page __ha_c "$__ha_cur" '访问方式' '会多一条节点链接，用它的流量全部送到这台内网机器。' \
        '内网和上网|能进内网，也用它的宽带上网，适合自用' '从它上网|只用它的宽带上网，适合分给别人' \
        '访问内网|只能到设定的网段，不能上网' '只用端口映射|不提供节点链接'
    [[ -n $__ha_c ]] || return 1
    case $__ha_c in 1) printf -v "$1" both ;; 2) printf -v "$1" 'exit' ;; 3) printf -v "$1" lan ;; 4) printf -v "$1" map ;; esac
}

readonly HOME_NET_HINT=$'填写那台机器所在的网段。IP 是 192.168.9.10，就填 192.168.9.0/24。\n有二级路由时，填二级路由的网段，机器也要接在二级路由下面。\n每处住所的网段最好不同，和你平时所在的网络也不要相同。'

add_home() {
    local n name nets access tag
    n=$(jq '(.homes // []) | length' "$DRAFT")
    if (( n >= HOME_MAX )); then TUI_MSG="最多添加 $HOME_MAX 台内网机器。"; return 0; fi
    n=$(jq '[(.homes // [])[].tag | ltrimstr("home") | tonumber] | (max // 0) + 1' "$DRAFT")
    input_page --literal '添加内网机器' '第 1 步' $'起一个好认的名称，例如 home-pc。\n有几处住所就添加几台，每处各有自己的配置和节点。'
    ask_home_name name '' || return 0
    choose_home_access access '' || return 0
    nets='[]'
    if [[ $access == @(lan|both) ]]; then
        input_page '添加内网机器' '第 3 步' "$HOME_NET_HINT"
        ask_home_nets nets 192.168.1.0/24 || return 0
    fi
    tag=home$n
    st_filter --arg t "$tag" --arg n "$name" --argjson nets "$nets" --arg a "$access" --rawfile key <(printf '%s' "$(new_uuid)") --rawfile id <(printf '%s' "$(new_uuid)") '
        .homes = ((.homes // []) + [{tag:$t, name:$n, key:$key, access:$a, nets:$nets, maps:[]}])
        | .users += [{name:$t, id:$id, out:$t}]' || return 1
    TUI_MSG=$(home_net_warning "$tag")
    [[ -n $TUI_MSG ]] || TUI_MSG="$(home_label "$tag")已加入草稿。需要端口映射请进入它继续添加。"
}

hm_build() {
    local maps maps_key=3
    ui_page "$(home_label "$HOME_TAG")" "$(home_get "$HOME_TAG" .name)"
    maps=$(home_get "$HOME_TAG" '.maps | length')
    tui_item 1 '名称' "$(home_get "$HOME_TAG" .name)" '' '只用来辨认。'
    tui_item 2 '访问方式' "$(home_access_label "$(home_get "$HOME_TAG" .access)")" '' '用节点链接访问时，能到达哪些地方。'
    if home_uses_nets "$HOME_TAG"; then maps_key=4; tui_item 3 '内网范围' "$(home_get "$HOME_TAG" '.nets | join("，")')" '' '只有这个范围内的地址能被访问。'; fi
    tui_item "$maps_key" '端口映射' "$(if (( maps )); then printf '%s 条' "$maps"; else printf '无'; fi)" '把 VPS 的端口转到内网服务' '不用客户端，直接访问 VPS 的端口就能到达。'
    ui_blank
    tui_item d '删除' '' '链接、映射和隧道一起删除'
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 修改   Esc 返回'
}
HOME_TAG=''

edit_home_nets() {
    local nets cur
    cur=$(home_get "$HOME_TAG" '.nets | join(",")')
    input_page '内网范围' "$(home_label "$HOME_TAG")" "$HOME_NET_HINT"$'\n多个网段用逗号分开。'
    ask_home_nets nets "${cur:-192.168.1.0/24}" && home_set "$HOME_TAG" .nets "$nets"
}

edit_home() {
    local sel=0 v
    HOME_TAG=$1
    while :; do
        tui_menu hm_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        case ${TUI_IKEYS[$TUI_CUR]} in
            1) input_page --literal '名称' "$(home_label "$HOME_TAG")" ''
                ! ask_home_name v "$(home_get "$HOME_TAG" .name)" || home_set "$HOME_TAG" .name "$(jq -cn --arg v "$v" '$v')" ;;
            2) choose_home_access v "$(home_get "$HOME_TAG" .access)" || continue
                if [[ $v == @(lan|both) && $(home_get "$HOME_TAG" '.nets | length') == 0 ]]; then edit_home_nets || continue; fi
                home_set "$HOME_TAG" .access "\"$v\""
                TUI_MSG=$(home_net_warning "$HOME_TAG") ;;
            3) if ! home_uses_nets "$HOME_TAG"; then edit_home_maps; continue; fi
                edit_home_nets || continue
                TUI_MSG=$(home_net_warning "$HOME_TAG") ;;
            4) edit_home_maps ;;
            d) ask_no "删除$(home_label "$HOME_TAG")？应用后，那台机器将连不上来。" || continue
                st_filter --arg t "$HOME_TAG" '.homes |= map(select(.tag != $t)) | .users |= map(select(.out != $t))'
                return 0 ;;
        esac
    done
}

ha_build() {
    local port net host to n=0
    ui_page '端口映射' "$(home_label "$HOME_TAG")"
    ui_hint $'任何人都能连接映射出来的端口，内网服务须自带密码。\n远程桌面、SSH 等建议改用节点链接访问。'
    ui_blank
    while IFS=$'\t' read -r port net host to; do
        [[ -n $port ]] || continue
        n=$(( n + 1 ))
        tui_item "$n" "$port" "$(uri_host "$host"):$to" "$(tr ',' '/' <<< "${net^^}")" '回车后确认删除。'
    done < <(home_get "$HOME_TAG" '.maps[] | [.port, .net, .host, .to] | @tsv')
    (( n == 0 )) || ui_blank
    tui_item a '添加映射' '' 'VPS 端口 -> 内网地址:端口'
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
}

edit_home_maps() {
    local sel=0 key v host to c port net proto
    while :; do
        tui_menu ha_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        key=${TUI_IKEYS[$TUI_CUR]}
        if [[ $key != a ]]; then
            ask_no '删除这条映射？' || continue
            st_filter --arg t "$HOME_TAG" --argjson i "$(( key - 1 ))" '(.homes[] | select(.tag == $t) | .maps) |= del(.[$i])'
            sel=0; continue
        fi
        if (( $(home_get "$HOME_TAG" '.maps | length') >= HOME_MAP_MAX )); then TUI_MSG="最多 $HOME_MAP_MAX 条。"; continue; fi
        input_page '添加映射' '内网服务' $'填写从那台内网机器能访问到的地址和端口。\n服务就在那台机器上时，填 127.0.0.1:端口。' '例如' '192.168.1.10:80'
        host=''
        while :; do
            read_line '内网地址:端口：' v || break
            [[ -n $v ]] || break
            if split_home_target "$v" host to; then break; fi
            host=''; ui_warn '格式不正确，请填写 IP:端口，例如 192.168.1.10:80。'
        done
        [[ -n $host ]] || continue
        option_page c 0 '协议' '不确定时选 TCP。网页、远程桌面、SSH 都是 TCP。' 'TCP|大多数服务' 'UDP|部分游戏和语音' 'TCP 和 UDP|两种都要'
        case $c in 1) net=tcp proto=tcp ;; 2) net=udp proto=udp ;; 3) net=tcp,udp proto=both ;; *) continue ;; esac
        port=$(random_free_port) || return 1
        input_page '添加映射' 'VPS 端口' '从外面访问时使用的端口。' '转到' "$(uri_host "$host"):$to" '可以填' '1–65535，输入 r 随机选择'
        # ask_port lets an UDP port repeat a TCP one. For mappings every number is used once.
        [[ $proto != udp ]] || proto=both
        ask_port "$port" "$proto" port || return 1
        st_filter --arg t "$HOME_TAG" --argjson p "$port" --arg n "$net" --arg h "$host" --argjson to "$to" \
            '(.homes[] | select(.tag == $t) | .maps) += [{port:$p, net:$n, host:$h, to:$to}]'
    done
}

# --- what to put on the machine at home ---

rv_build() {
    local tag
    ui_page '反向代理'
    HOME_TAGS=()
    ui_hint '选择内网机器，查看要放到它上面的配置，或检测是否连上。'
    ui_blank
    for tag in $(jq -r '.homes[].tag' "$DRAFT"); do
        HOME_TAGS+=("$tag")
        tui_item "${#HOME_TAGS[@]}" "$(home_label "$tag")" "$(home_get "$tag" .name)" "$(home_summary "$tag")"
    done
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
}

action_reverse() {
    local sel=0 c tag
    require_state
    (( STATE_READY )) || return 0
    release_lock || return 1
    if [[ $(homes_json) == '[]' ]]; then
        ui_page '反向代理'
        ui_line '还没有添加内网机器。'
        if reverse_supported "$(scheme)"; then ui_line '请在「修改配置 → 反向代理」中添加，应用后再回到这里。'
        else ui_line '当前方案不支持，请换成含 REALITY 或 VLESS-ENC 的单一方案。'; fi
        ui_pause
        exit "$RC_QUIET"
    fi
    while :; do
        tui_menu rv_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || exit "$RC_QUIET"
        tag=${HOME_TAGS[$TUI_CUR]}
        option_page c 0 "$(home_label "$tag")" "$(home_usage "$tag")"$'\n内网机器只需要能上网，不用公网 IP，也不用改路由器。' \
            'Linux 命令|整段复制到内网机器运行' '配置文件|Windows、macOS、路由器使用' '检测连接|看它有没有连上来' '使用说明|多处住所、互通和分流'
        case $c in
            1) show_home_linux "$tag" ;;
            2) show_home_config "$tag" ;;
            3) ui_page "$(home_label "$tag")" '检测连接'
                ui_line '正在通过隧道访问内网机器…'
                if home_probe "$tag"; then ui_ok '已连接，内网机器正常应答。'
                else
                    ui_warn '没有应答，内网机器还没有连上来。'
                    ui_line '刚应用或重启过的话，请等 10 秒再测。'
                    ui_note '请确认它的 Xray 正在运行，并使用最新的配置。Linux 可查看：'
                    ui_code '  journalctl -u xray@home -n 20'
                fi
                ui_pause ;;
            4) show_home_guide ;;
        esac
    done
}

show_home_guide() {
    ui_page '使用说明' '反向代理'
    ui_group '多处住所'
    ui_line "每处添加一台机器，最多 $HOME_MAX 处，各有自己的配置和节点。"
    ui_line '各处网段要不同，例如 192.168.9.0/24 和 192.168.10.0/24。'
    ui_blank
    ui_group '二级路由'
    ui_line '运行 Xray 的机器要接在二级路由下面，或就是二级路由。'
    ui_line '接在上级路由时，进不了二级路由里面。'
    ui_blank
    ui_group '两处互通'
    ui_line 'A 处的设备用 B 的节点访问 B，B 处用 A 的节点访问 A。'
    ui_line '装在路由器上，那一处的所有设备就都能用。'
    ui_blank
    ui_group '客户端分流'
    ui_line '让各处的网段走各自的内网节点，其余走普通节点。'
    ui_line '并关闭客户端的「绕过局域网」，否则请求不会发到 VPS。'
    ui_blank
    ui_note '速度取决于那边宽带的上行，流量会经过 VPS。'
    ui_pause
}

# Printed without indent, so that it can be selected as it is.
show_home_linux() {
    local tag=$1 version json
    json=$(home_client_json "$tag") || { die '生成内网配置失败。'; return 1; }
    version=$(reverse_core_version)
    ui_clear
    cat >&4 <<EOT
# 在内网机器上用 root 运行（带 systemd 的 Linux）
bash -c "\$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install --without-geodata --version $version
install -m 640 -o root -g xray /dev/null /usr/local/etc/xray/home.json
cat > /usr/local/etc/xray/home.json <<'JSON'
$json
JSON
systemctl enable xray@home && systemctl restart xray@home && sleep 2 && systemctl is-active xray@home
EOT
    ui_rule
    ui_note '从首行选到 is-active 那一行，复制后粘贴到内网机器。最后显示 active 即启动成功。'
    ui_note '内网机器下载不了 GitHub 时，请自行装好 Xray，再改用「配置文件」。'
    ui_warn '内容含隧道凭据，请勿公开。不要在装有本脚本的机器上运行。'
    ui_pause
}

show_home_config() {
    local tag=$1 json
    json=$(home_client_json "$tag") || { die '生成内网配置失败。'; return 1; }
    ui_clear
    printf '%s\n' "$json" >&4
    ui_rule
    ui_note "存成 config.json，用 Xray v$(reverse_core_version) 或更新版本运行："
    ui_code '  xray run -config config.json'
    ui_warn '内容含隧道凭据，请勿公开。'
    ui_pause
}
