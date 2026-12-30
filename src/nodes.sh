# Share links and the node pages.

node_name() {
    local name
    name=$(st .name) || return 1
    if [[ -n $name ]]; then printf '%s' "$name"; else default_node_name; fi
}

default_node_name() {
    local h
    h=$(hostname -s 2>/dev/null || cat /proc/sys/kernel/hostname 2>/dev/null || true)
    h=${h%%.*}
    [[ $h =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ && ${h,,} != localhost* ]] || h=xray
    printf '%s' "${h:0:24}"
}

set_node_name() {
    st_filter --arg name "$1" '.name = $name | .name_initialized = 1'
}

normalize_node_name() {
    # Older records do not distinguish the built-in names from a manual choice.
    [[ $(st .name_initialized) != 1 ]] || return 0
    local name
    name=$(st .name) || return 1
    case ${name,,} in
        ''|zdd|zdd-xray|doudou|doudou-xray|zxray) name=$(default_node_name) || return 1 ;;
    esac
    set_node_name "$name"
}

valid_node_name() {
    local w
    valid_text_value "$1" || return 1
    [[ -n $1 && $1 != *[[:space:]#?\&/\\%\"\']* ]] || return 1
    # Ignore invisible joiners when checking that a name has a visible base.
    str_width "${1//$'\u200d'/}" w
    (( w > 0 )) || return 1
    if [[ $1 == *$'\u200d'* ]]; then str_width "$1" w; fi
    (( w >= 1 && w <= 24 ))
}

scheme_tag() {
    case $1 in
        reality-raw|triple|reality-hy2) printf 'REALITY' ;;
        hy2) printf 'HY2' ;;
        reality-xhttp) printf 'XHTTP' ;;
        reality-split) printf 'XHTTP分离' ;;
        ss|dual) printf 'SS' ;;
        enc) printf 'VLESS-ENC' ;;
        enc-split) printf 'ENC分离' ;;
    esac
}

name_example() {
    local e
    e="链接里显示为 $(node_name)-$(scheme_tag "$(scheme)")"
    case $(scheme) in dual|triple|reality-hy2) e+=' 等' ;; esac
    printf '%s' "$e"
}

reality_query() {
    printf 'security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&spx=%%2F' \
        "$(url_encode "$(st .reality.sni)")" "$(st .reality.public_key)" "$(reality_short_id)"
    if mldsa_on; then printf '&pqv=%s' "$(st .reality.mldsa65_verify)"; fi
}

split_hosts() {
    if [[ $(st .xhttp.split) == v6_up_v4_down ]]; then printf '%s %s' "$(st .net.v6)" "$(st .net.v4)"
    else printf '%s %s' "$(st .net.v4)" "$(st .net.v6)"; fi
}

# The certificate is checked against the SNI, so an address works for Hysteria 2 as well.
# The domain stands in only where no address was ever found.
node_host() {
    local h
    h=$(st .net.host) || return 1
    if [[ -z $h && $(scheme) == hy2 ]]; then h=$(st .hy2.domain); fi
    printf '%s' "$h"
}

node_label() {
    local l identity=${3:-direct}
    l="$4-$1"
    [[ ${2:-direct} == direct ]] || l+="-$(landing_label "$2")"
    if [[ $identity =~ ^uuid([0-9]+)$ ]]; then l+="-UUID${BASH_REMATCH[1]}"; fi
    printf '%s' "$l"
}

node_add() { printf '%s' "$2" | jq -Rsc --arg l "$1" '{label:$l, link:.}' >> "$NODES_TMP"; }

node_add_with_v6() {
    local label=$1 link=$2 host=$3 port=$4 v6=$5
    node_add "$label" "$link" || return 1
    if [[ -n $v6 ]]; then
        local l6=${link/"@$(uri_host "$host"):$port"/"@[$v6]:$port"}
        l6="${l6%%#*}#$(url_encode "$label-IPv6")"
        node_add "$label-IPv6" "$l6"
    fi
}

render_nodes() {
    local out=$1 s host hu
    s=$(scheme)
    NODES_TMP=$out
    : > "$NODES_TMP"
    host=$(node_host)
    hu=$(uri_host "$host")
    local id outtag port name label link user_port rows node_prefix v6=''
    node_prefix=$(node_name) || return 1
    if v6_links_on; then v6=$(st .net.v6); fi
    # Local user and route names are fixed identifiers. An unset draft ID is last.
    # Encode VLESS userinfo before TSV so reserved URI characters and backslashes survive export.
    rows=$(jq -r '.scheme as $scheme | [(.homes // [])[] | select(.access == "map") | .tag] as $hidden | .users[] | select(.out as $o | $hidden | index($o) | not) |
        [(.port // 0), .name, .out, (if $scheme == "ss" then .id else ((.id // "") | @uri) end)] | @tsv' "$DRAFT") || return 1

    if scheme_has_reality "$s"; then
        local rq family query endpoint=$hu alternate=$v6
        rq=$(reality_query)
        port=$(st .reality.port)
        case $s in
            reality-xhttp)
                family=XHTTP
                local enc=none flowq='' extra=''
                if [[ $(st .xhttp.enc) == 1 ]]; then enc=$(enc_string client); flowq='&flow=xtls-rprx-vision'; fi
                if [[ $(stj .xhttp.xmux) != null ]]; then extra="&extra=$(url_encode "$(jq -c '{xmux: .xhttp.xmux}' "$DRAFT")")"; fi
                query="encryption=$(url_encode "$enc")$flowq&$rq&type=xhttp&path=$(url_encode "$(st .xhttp.path)")&mode=stream-one$extra" ;;
            reality-split)
                local up down ex
                read -r up down <<< "$(split_hosts)"
                family=XHTTP分离
                endpoint=$(uri_host "$up"); alternate=''
                ex=$(jq -cn --arg a "$down" --argjson p "$port" --arg sni "$(st .reality.sni)" --arg fp chrome \
                    --arg pbk "$(st .reality.public_key)" --arg sid "$(reality_short_id)" --arg path "$(st .xhttp.path)" \
                    --arg pqv "$(if mldsa_on; then st .reality.mldsa65_verify; fi)" \
                    '{downloadSettings:{address:$a, port:$p, network:"xhttp", security:"reality",
                      realitySettings:({serverName:$sni, fingerprint:$fp, publicKey:$pbk, shortId:$sid, spiderX:"/"}
                        + (if $pqv == "" then {} else {mldsa65Verify:$pqv} end)),
                      xhttpSettings:{path:$path}}}')
                query="encryption=none&$rq&type=xhttp&path=$(url_encode "$(st .xhttp.path)")&mode=auto&extra=$(url_encode "$ex")" ;;
            *)
                family=REALITY
                query="encryption=none&flow=xtls-rprx-vision&$rq&type=tcp&headerType=none" ;;
        esac
        while IFS=$'\t' read -r user_port name outtag id; do
            [[ $user_port == 0 && ( $s != triple || $outtag == direct ) ]] || continue
            label=$(node_label "$family" "$outtag" "$name" "$node_prefix")
            link="vless://$id@$endpoint:$port?$query#$(url_encode "$label")"
            node_add_with_v6 "$label" "$link" "$host" "$port" "$alternate" || return 1
        done <<< "$rows"
    fi

    if scheme_has_hy2 "$s"; then
        local query hy_rows
        port=$(st .hy2.port)
        query=$(hy2_link_query)
        # Entries of a map-only home stay without a link, as above.
        hy_rows=$(jq -r '[(.homes // [])[] | select(.access == "map") | .tag] as $hidden | '"$JQ_HY2_AUTH"'select(.out as $o | $hidden | index($o) | not) | [.name, .out, (.auth | @uri)] | @tsv' "$DRAFT") || return 1
        while IFS=$'\t' read -r name outtag id; do
            label=$(node_label HY2 "$outtag" "$name" "$node_prefix")
            link="hysteria2://$id@$hu:$port/?$query#$(url_encode "$label")"
            node_add_with_v6 "$label" "$link" "$host" "$port" "$v6" || return 1
        done <<< "$hy_rows"
    fi

    if scheme_has_enc_inbound "$s"; then
        local enc family query endpoint=$hu alternate=$v6
        enc=$(url_encode "$(enc_string client)")
        port=$(st .enc.port)
        if [[ $s == enc-split ]]; then
            local up down ex
            read -r up down <<< "$(split_hosts)"
            family=ENC分离
            endpoint=$(uri_host "$up"); alternate=''
            ex=$(jq -cn --arg a "$down" --argjson p "$port" --arg path "$(st .xhttp.path)" \
                '{downloadSettings:{address:$a, port:$p, network:"xhttp", xhttpSettings:{path:$path}}}')
            query="encryption=$enc&security=none&type=xhttp&path=$(url_encode "$(st .xhttp.path)")&mode=auto&extra=$(url_encode "$ex")"
        else
            family=VLESS-ENC
            query="encryption=$enc&flow=xtls-rprx-vision&security=none&type=tcp&headerType=none"
        fi
        while IFS=$'\t' read -r user_port name outtag id; do
            [[ $user_port == 0 && ( $s == enc || $outtag == direct ) ]] || continue
            label=$(node_label "$family" "$outtag" "$name" "$node_prefix")
            link="vless://$id@$endpoint:$port?$query#$(url_encode "$label")"
            node_add_with_v6 "$label" "$link" "$host" "$port" "$alternate" || return 1
        done <<< "$rows"
    fi

    if scheme_has_ss "$s"; then
        local m pw ui
        m=$(st .ss.method)
        pw=$(st .ss.password)
        ui=$(ss_link_userinfo "$m" "$pw")
        port=$(st .ss.port)
        label=$(node_label SS direct direct "$node_prefix")
        link="ss://$ui@$hu:$port#$(url_encode "$label")"
        node_add_with_v6 "$label" "$link" "$host" "$port" "$v6" || return 1
        if [[ $s == ss ]]; then
            while IFS=$'\t' read -r port name outtag id; do
                [[ -n $port && $port != 0 ]] || continue
                ui=$(ss_link_userinfo "$m" "$id")
                label=$(node_label SS "$outtag" direct "$node_prefix")
                node_add_with_v6 "$label" "ss://$ui@$hu:$port#$(url_encode "$label")" "$host" "$port" "$v6" || return 1
            done <<< "$rows"
        fi
    fi
}

render_info() {
    local nodes=$1 out=$2 s
    s=$(scheme)
    {
        printf 'Xray Manager v%s\n' "$SCRIPT_VERSION"
        printf '方案    %s\n' "$(scheme_label "$s")"
        printf '时间    %s\n\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        jq -r '.[] | "\(.label)\n\(.link)\n"' "$nodes"
        reality_short_id_note
        if (( $(jq '.landings | length' "$DRAFT") > 0 )); then
            printf '落地原始链接\n'
            jq -r '.landings[] | "\(.tag | sub("landing"; "落地 ")): \(.link)"' "$DRAFT"
            printf '\n'
        fi
        printf '对外端口\n'
        public_ports | awk '{printf "%s/%s %s\n", $2, toupper($1), $3}'
        printf '\n出站    %s\n' "$(outbound_label "$(st .outbound)")"
        printf '直出限制  %s\n' "$(egress_label)"
        if scheme_has_reality "$s"; then
            if self_site_on; then printf '网站    %s（%s），REALITY 偷自己\n' "$(web_url)" "$(web_page_label "$(web_page)")"; fi
            if [[ $(st .reality.guard) == nginx ]]; then printf '防护    Nginx SNI 过滤\n'
            else printf '防护    Xray 内置 SNI 过滤\n'; fi
            limit_text | sed '1s/^/限速    /; 2,$s/^/        /'
            printf '\n'
            if mldsa_on; then printf '签名    ML-DSA-65，由链接中的 pqv 参数核验\n'; fi
        fi
        if scheme_has_hy2 "$s"; then
            printf 'HY2     %s，证书自动续期\n' "$(st .hy2.domain)"
            hy2_summary | sed '1s/^/        /; 2,$s/^/        /'
            printf '\n'
        fi
        if [[ $(scheme_transport "$s") == xhttp ]]; then
            printf 'XHTTP   请使用 Xray 内核客户端，关闭通用 Mux.cool\n'
        fi
        if [[ $s == ss && $(ss_core) == ss-rust ]]; then
            printf 'SS-Rust 拦截私网等特殊地址，SMTP 端口不单独拦截\n'
        fi
    } > "$out"
}

write_node_files() {
    make_dir "$DATA_DIR"
    atomic_install "$STAGE/nodes.json" "$NODES_JSON" 600
    render_info "$STAGE/nodes.json" "$STAGE/info.txt"
    atomic_install "$STAGE/info.txt" "$INFO_FILE" 600
    jq -r '.[].link' "$STAGE/nodes.json" > "$STAGE/sub.txt"
    atomic_install "$STAGE/sub.txt" "$SUB_FILE" 600
    b64_oneline < "$SUB_FILE" | atomic_write "$SUB_B64" 600
    if (( SNI_POOL_STAGED )); then
        if [[ -f $STAGE/sni-pool.txt ]]; then atomic_install "$STAGE/sni-pool.txt" "$SNI_POOL_FILE" 600
        else rm -f -- "$SNI_POOL_FILE"; fi
    fi
}

node_list_json() {
    [[ ! -L $NODES_JSON && -f $NODES_JSON ]] || return 1
    jq -ces '
        def field: type == "string" and length > 0 and (test("[[:cntrl:]]") | not);
        if length == 1 and (.[0] | type == "array" and all(.[]; (.label | field) and (.link | field)))
        then .[0] else error("invalid node list") end' "$NODES_JSON" 2>/dev/null
}

snapshot_node_links() {
    local list
    if list=$(node_list_json); then
        printf '%s\n' "$list" > "$STAGE/nodes-before.json"
    else
        # This generated list is optional for repairs; no valid baseline means no diff.
        rm -f -- "$STAGE/nodes-before.json"
    fi
}

load_node_links() {
    local rows label link
    NODE_LABELS=() NODE_LINKS=()
    if ! rows=$(node_list_json | jq -r '.[] | .label, .link'); then
        if [[ -L $NODES_JSON || ( -e $NODES_JSON && ! -f $NODES_JSON ) ]]; then
            die "节点清单须为普通文件，请核查：$NODES_JSON"
        else
            die '链接清单缺失或损坏。请在「修改配置」中重新应用。'
        fi
        return 1
    fi
    [[ -n $rows ]] || return 0
    while IFS= read -r label && IFS= read -r link; do
        NODE_LABELS+=("$label"); NODE_LINKS+=("$link")
    done <<< "$rows"
}

print_loaded_node_links() {
    local note=$1 n=${#NODE_LINKS[@]} i label printed=0 long=0
    shift
    for (( i = 0; i < n; i++ )); do
        if (( $# )) && ! in_list "${NODE_LABELS[$i]}" "$@"; then continue; fi
        (( ! printed )) || printf '\n' >&4
        printed=1
        printf -v label '  %s%*d%s  ' "$C_KEY" "${#n}" "$(( i + 1 ))" "$C_RESET"
        if [[ -t 4 ]]; then ui_text_row "$label" "${NODE_LABELS[$i]}" "$C_BOLD"
        else printf '%s%s%s%s\n' "$label" "$C_BOLD" "${NODE_LABELS[$i]}" "$C_RESET" >&4; fi
        printf '%s\n' "${NODE_LINKS[$i]}" >&4
        (( ${#NODE_LINKS[$i]} <= 1000 )) || long=1
    done
    # Links with an ML-DSA-65 key fill many rows. Their beginning may have scrolled away.
    if (( long )) && [[ -t 4 ]]; then ui_note "链接较长，请完整复制。订阅文件里也有：$SUB_FILE"; fi
    [[ -z $note ]] || ui_note "$note"
    return 0
}

print_nodes() {
    local note
    load_node_links || return 1
    note=$(reality_short_id_note "$STATE") || return 1
    print_loaded_node_links "$note" "$@"
}

NODE_LABELS=() NODE_LINKS=()

nd_build() {
    local i n LABEL_W=13
    ui_page '分享链接' "$node_scheme_label"
    n=${#NODE_LABELS[@]}
    KEY_W=${#n}
    for i in "${!NODE_LABELS[@]}"; do
        tui_item $(( i + 1 )) "${NODE_LABELS[$i]}"
    done
    ui_blank
    ui_kv '链接文件' "$INFO_FILE"
    ui_kv '订阅 Base64' "$SUB_B64"
    ui_note '重装前可在主页「迁移」导出全部参数，之后能恢复相同节点。'
    [[ -z $node_short_id_note ]] || ui_note "$node_short_id_note"
    if [[ ${NODE_LINKS[*]} == *security=reality* ]]; then ui_note 'REALITY 连不上时请先更新客户端，核心太旧会被拒绝。'; fi
    TUI_FOOT='上下键 移动   回车 查看   c 复制   Esc 返回'
    TUI_FOOT_PLAIN="$(key_range "$n") 显示链接   回车 返回"
}

osc52_copy() {
    local b
    b=$(printf '%s' "$1" | base64 | tr -d '\r\n')
    (( ${#b} <= 100000 )) || return 1
    if [[ -n ${TMUX:-} || ${TERM:-} == tmux* ]]; then printf '\ePtmux;\e\e]52;c;%s\a\e\\' "$b" >&4
    elif [[ -n ${STY:-} ]]; then
        # Stay below even older Screen DCS limits; never emit a truncated link.
        (( ${#b} <= 500 )) || return 1
        printf '\eP\e]52;c;%s\a\e\\' "$b" >&4
    else printf '\e]52;c;%s\a' "$b" >&4; fi
}

action_nodes() {
    local sel=0 direct_output=0 has_file=0 node_scheme_label='' node_short_id_note=''
    if [[ ! -t 1 ]] || (( ASSUME_YES )); then direct_output=1; fi
    NODE_LABELS=() NODE_LINKS=()
    if [[ -f $STATE && ! -L $STATE ]]; then
        has_file=1
        load_node_links || return 1
        node_short_id_note=$(reality_short_id_note "$STATE") || return 1
        if (( ! direct_output )) && state_ok; then
            local DRAFT=$STATE
            node_scheme_label=$(scheme_label "$(scheme)") || return 1
        fi
    elif [[ -e $NODES_JSON || -L $NODES_JSON ]]; then
        die '分享链接缺少对应的安装记录，请先核查部署状态。'; return 1
    fi
    # Keep only display data while the terminal waits or a pipe is backpressured.
    release_lock || return 1
    if (( ! has_file )); then
        if (( direct_output )); then ui_line '还没有节点，请先在主页选择「安装」。'; return 0; fi
        ui_page '分享链接'
        ui_line '还没有节点，请先在主页选择「安装」。'
        ui_rule
        ui_pause
        exit "$RC_QUIET"
    fi
    if (( direct_output )); then print_loaded_node_links "$node_short_id_note"; return; fi
    if (( ${#NODE_LINKS[@]} == 0 )); then ui_note '当前没有可显示的节点链接。'; ui_pause; exit "$RC_QUIET"; fi
    while :; do
        tui_menu nd_build "$sel" c
        sel=$TUI_CUR
        case $TUI_KEY in
            c)
                if (( ! TUI )); then
                    TUI_MSG='输入编号查看完整链接'; continue
                fi
                if osc52_copy "${NODE_LINKS[$TUI_CUR]}"; then
                    TUI_MSG='已发送复制请求，需终端支持剪贴板'
                else
                    TUI_MSG='无法直接复制，请按回车查看完整链接'
                fi ;;
            ENTER) show_node_link "${NODE_LINKS[$TUI_CUR]}" "${NODE_LABELS[$TUI_CUR]}" ;;
            *) exit "$RC_QUIET" ;;
        esac
    done
}

show_node_link() {
    local link=$1 label=$2
    ui_page "$label" '完整节点链接'
    printf '%s\n' "$link" >&4
    if (( ${#link} > 1000 )); then ui_note "共 ${#link} 个字符，请完整复制。订阅文件里也有：$SUB_FILE"; fi
    [[ -z $node_short_id_note ]] || ui_note "$node_short_id_note"
    ui_rule
    ui_pause
}
