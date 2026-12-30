# Pages for changing the configuration and its preview.

core_label() {
    local v iv=''
    v=$(st ".core.$1")
    if [[ $MODE == modify ]]; then iv=$(installed_version "$1"); fi
    case $v in
        compat) printf '旧版配置（更新时自动升级）' ;;
        latest)
            [[ $(jq -r ".core.$1 // empty" "$STATE" 2>/dev/null) == latest ]] || iv=''
            if [[ -n $iv ]]; then printf '最新正式版 %s' "$iv"; else printf '最新正式版'; fi ;;
        *) printf '%s 固定' "$v" ;;
    esac
}

note_add() { PREVIEW_NOTES+=("$1"); }

CS_DEF=1 CS_MARK=0
PV_KEYS=()
declare -A PV_ORIG=() PV_FP=()

cs_build() {
    local i
    local -a name=('RAW + Vision' 'XHTTP 单路' 'XHTTP 上下行分离' 'Hysteria 2' 'REALITY + Hysteria 2' 'SS2022' 'VLESS-ENC'
        'SS2022 + VLESS-ENC' 'REALITY + SS + ENC' 'XHTTP + ENC 分离')
    local -a note=('常规安装' '可选 XMUX' '需要双栈'
        '需要域名，自动申请证书' '共用 443，REALITY 偷自己'
        '支持 TCP 和 UDP' '独立加密入口' '两个独立端口' '三个独立端口'
        '需要双栈')
    local -a group=([0]='REALITY' [3]='Hysteria 2（UDP）' [5]='落地或专线' [7]='多协议混合' [9]='实验性方案')
    ui_page '选择方案'
    i=${#SCHEMES[@]}
    KEY_W=${#i}
    for i in "${!SCHEMES[@]}"; do
        if [[ -n ${group[$i]:-} ]]; then
            (( i == 0 )) || ui_blank
            ui_group "${group[$i]}"
        fi
        tui_opt $(( i + 1 )) "${name[$i]}" "${note[$i]}" $(( i + 1 == CS_MARK )) 22
    done
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
    TUI_FOOT_PLAIN="1-${#SCHEMES[@]} 选择   0 返回"
}

preview_items() {
    local s=${1:-$(scheme)}
    printf '%s\n' port
    if [[ $s == reality-hy2 ]]; then printf '%s\n' domain site
    elif scheme_has_reality "$s"; then
        printf '%s\n' sni
        if self_site_on; then printf '%s\n' domain site; fi
    fi
    if [[ $s == hy2 ]]; then printf '%s\n' domain; fi
    printf '%s\n' addr name
    case $s in dual|triple|enc-split) ;; *) printf '%s\n' landings ;; esac
    if reverse_supported "$s"; then printf '%s\n' reverse; fi
    case $s in
        reality-xhttp) printf '%s\n' xhttp ;;
        reality-split|enc-split) printf '%s\n' split ;;
    esac
    if scheme_has_hy2 "$s"; then printf '%s\n' hy2; fi
    if scheme_has_ss "$s"; then printf '%s\n' ssm; fi
    if scheme_has_enc_inbound "$s"; then printf '%s\n' encp; fi
    if self_site_on; then printf '%s\n' conn
    elif scheme_has_reality "$s"; then
        printf '%s\n' guard
        if [[ $(st .reality.guard) == nginx ]]; then printf '%s\n' conn; fi
        printf '%s\n' limit mldsa
    fi
    printf '%s\n' egress system
}

item_label() {
    case $1 in
        port) printf '端口' ;;
        sni) printf '伪装站点' ;;
        addr) printf '节点地址' ;;
        name) printf '节点名称' ;;
        landings) printf '出口' ;;
        reverse) printf '反向代理' ;;
        xhttp) printf 'XHTTP' ;;
        split) printf '上下行分离' ;;
        domain) printf '域名证书' ;;
        site) printf '伪装网页' ;;
        hy2) printf 'Hysteria 2' ;;
        ssm) printf 'SS2022' ;;
        encp) printf 'VLESS-ENC' ;;
        guard) printf '过滤方式' ;;
        conn) printf '连接上限' ;;
        limit) printf '回落限速' ;;
        mldsa) printf 'ML-DSA-65' ;;
        egress) printf '出口限制' ;;
        system) printf '高级设置' ;;
    esac
}

item_help() {
    case $1 in
        port) printf '%s' '修改端口后，请同步更新客户端。' ;;
        sni)
            if self_site_on; then printf '%s\n%s' '没有通过认证的连接会看到你自己的网站。' '也可以改为借用其他站点。'
            elif site_flagged "$(st .reality.sni)"; then
                printf '%s' 'Xray 提示：含 apple、icloud、microsoft，或以 .cn、.ru、.ir 结尾的站点，更容易让服务器 IP 被封。'
            else printf '%s' '未通过认证且 SNI 匹配的连接会转给此站。应用后请更新客户端 SNI。'; fi ;;
        addr) printf '%s' '分享链接使用的公网 IP 或域名。' ;;
        name) printf '%s' '客户端节点列表中的名称。' ;;
        reverse) printf '%s' '访问家里、公司或朋友那边没有公网 IP 的机器。' ;;
        landings) printf '%s' '默认从本机直出。每个远端落地有独立的节点链接。' ;;
        xhttp) printf '%s' 'XHTTP 的路径、连接复用（XMUX），以及可叠加的 VLESS 加密。' ;;
        split) printf '%s。客户端需同时支持 IPv4 和 IPv6。' "$(split_label)" ;;
        domain) printf '%s\n%s' '域名须在 Cloudflare 解析到本机，代理状态为「仅 DNS」。' '安装时自动申请真证书，之后自动续期。' ;;
        site) printf '%s\n%s' '共用 443 时 REALITY 须偷自己：直接访问域名会看到这个网页。' '可选模板，也可以用自己的 HTML。' ;;
        hy2) printf '%s' '密码、混淆、伪装响应、拥塞控制和 ECH。' ;;
        ssm) printf '%s' '选择加密方式，填写固定密码或生成随机密码。' ;;
        encp) printf '%s' 'VLESS 加密的握手方式、认证方式、外观和填充。' ;;
        guard) printf '%s\n%s' '只允许指定伪装站点的 SNI。' '可用 Nginx 前置或 Xray 内置过滤。' ;;
        conn) printf '%s' 'Nginx 在验证之前限制并发连接，超出的直接断开。' ;;
        limit) printf '%s\n%s' '按连接限制转发到伪装站点的速度。' '关闭限速后仍可回落。' ;;
        mldsa) printf '%s\n%s' '可选的抗量子证书签名，由客户端核验。' "伪装站点的证书链须超过 $MLDSA_MIN_CHAIN 字节。" ;;
        egress) printf '%s' '设置本机直出的域名名单、大陆域名/IP 和 BT 限制。' ;;
        system) printf '%s' '设置出站 IP、BBR、协议凭据和核心版本。' ;;
    esac
}

item_value() {
    local s=${2:-$(scheme)} v n note
    case $1 in
        port)
            local -a parts=()
            if scheme_has_reality "$s"; then parts+=("REALITY $(st .reality.port)"); fi
            if scheme_has_hy2 "$s"; then parts+=("HY2 $(st .hy2.port)"); fi
            if scheme_has_ss "$s"; then parts+=("SS $(st .ss.port)"); fi
            if scheme_has_enc_inbound "$s"; then parts+=("ENC $(st .enc.port)"); fi
            n=$(jq '[.users[] | select((.port // 0) > 0)] | length' "$DRAFT")
            if (( ${#parts[@]} == 1 )); then
                v=${parts[0]##* }
                if [[ -n $PORT_NOTE ]]; then v+=$'\t'$PORT_NOTE
                elif (( n > 0 )); then v+=$'\t'"落地另开 $n 个端口"; fi
            else
                v=$(join_by '，' "${parts[@]}")
            fi
            printf '%s' "$v" ;;
        sni)
            v=$(st .reality.sni)
            if [[ -z $v ]]; then printf '%s' "未选择"$'\t''安装前需要先选好'; return 0; fi
            if [[ $(st .reality.sni_auto) != 1 ]]; then v+=$'\t手动指定'
            elif (( SNI_BEST_MS > 0 )); then v+=$'\t'"自动测速 $SNI_BEST_MS ms"
            else v+=$'\t自动挑选'; fi
            if site_flagged "${v%%$'\t'*}"; then v+='，Xray 不推荐'; fi
            if self_site_on; then v="偷自己"$'\t'"用自己的域名和网页"; fi
            printf '%s' "$v" ;;
        addr)
            if scheme_is_split "$s"; then
                printf 'IPv4 %s\nIPv6 %s' "$(st .net.v4 | grep . || printf '未填写')" "$(st .net.v6 | grep . || printf '未填写')"
            else
                v=$(node_host)
                if [[ -z $v ]]; then printf '%s' "未填写"$'\t''安装前需要先填好'; return 0; fi
                if [[ $v == "$(st .net.v4)" ]] && v6_links_on; then v+=$'\t另附 IPv6 链接'; fi
                printf '%s' "$v"
            fi ;;
        name) printf '%s\t%s' "$(node_name)" "$(name_example)" ;;
        landings)
            n=$(jq '.landings | length' "$DRAFT")
            if (( n == 0 )); then printf '本机直出'
            else
                printf '本机直出 + %d 个落地' "$n"
                while IFS=$'\t' read -r v note; do printf '\n\t%s  %s' "${v/landing/落地}" "$note"; done < <(jq -r '.landings[:3][]
                    | [.tag, "\(.kind | ascii_upcase) \(if (.host | test(":")) then "[\(.host)]" else .host end):\(.port)"] | @tsv' "$DRAFT")
                (( n <= 3 )) || printf '\n\t还有 %d 个' $(( n - 3 ))
            fi ;;
        reverse) reverse_value ;;
        xhttp)
            v="XMUX $(xmux_label)，VLESS 加密"
            if [[ $(st .xhttp.enc) == 1 ]]; then v+=' 开'; else v+=' 关'; fi
            printf '%s\n路径 %s' "$v" "$(st .xhttp.path)" ;;
        split) printf '%s\t路径 %s' "$(split_label)" "$(st .xhttp.path)" ;;
        domain)
            v=$(st .hy2.domain)
            if [[ -z $v ]]; then printf '%s' "未填写"$'\t''安装前需要先填好'; return 0; fi
            if [[ $DOMAIN_CHECKED == "$v" && $DOMAIN_STATE != ok ]]; then v+=$'\t'$DOMAIN_NOTE
            elif [[ $(cert_verify_mode) == dns ]]; then v+=$'\tCloudflare API 验证'
            else v+=$'\tHTTP 验证，使用 TCP 80'; fi
            printf '%s' "$v" ;;
        site)
            v=$(web_page_label "$(web_page)")
            if [[ $(web_page) == own ]]; then v+=$'\t'$(st .site.source); else v+=$'\t'REALITY\ 偷自己用的网站; fi
            printf '%s' "$v" ;;
        hy2) hy2_summary ;;
        ssm) st .ss.method ;;
        encp) printf '%s\t%s' "$(enc_summary)" "$(enc_detail)" ;;
        guard)
            if [[ $(st .reality.guard) == nginx ]]; then printf 'Nginx 前置\t只放行伪装站点的 SNI'
            else printf 'Xray 内置\t按 SNI 放行，无连接上限'; fi ;;
        conn) printf '每个 IP %s，总计 %s' "$(st .reality.conn_ip)" "$(st .reality.conn_total)" ;;
        limit) printf '%s\n' "$(limit_label)"; limit_text | sed $'s/^/\t/' ;;
        mldsa)
            v=$(st .reality.sni)
            n=0; site_fits_mldsa "$v" || n=$?
            if [[ $(st '.reality.mldsa65 // 0') == 1 ]]; then
                printf '开'
                case $n in
                    0) printf '\t证书链 %s 字节，符合要求' "${SITE_CHAIN[$v]%% *}" ;;
                    1) printf '\t当前站点不可用，请更换' ;;
                esac
            else
                printf '关'
                case $n in
                    0) printf '\t可选，当前站点符合要求' ;;
                    1) printf '\t可选，当前站点%s' "$SITE_WHY" ;;
                    *) printf '\t可选，抗量子证书签名' ;;
                esac
            fi ;;
        egress) egress_label ;;
        system) outbound_label "$(st .outbound)" ;;
    esac
}

same_item() {
    local a=$2 b=$3
    if [[ $1 == sni ]]; then
        # The selected domain and mode are saved. Probe timing lasts for this session.
        a=${a/，Xray 不推荐/} b=${b/，Xray 不推荐/}
        a=${a/$'\t自动测速 '*/$'\t自动挑选'}
        b=${b/$'\t自动测速 '*/$'\t自动挑选'}
    elif [[ $1 == mldsa || $1 == domain ]]; then
        # What the note says about the site depends on whether it was measured yet.
        a=${a%%$'\t'*} b=${b%%$'\t'*}
    fi
    [[ $a == "$b" ]]
}

split_vn() {
    local __sv_l=$1
    printf -v "$2" '%s' "${__sv_l%%$'\t'*}"
    if [[ $__sv_l == *$'\t'* ]]; then printf -v "$3" '%s' "${__sv_l#*$'\t'}"; else printf -v "$3" '%s' ''; fi
}

line_text() {
    local __lt_v __lt_n
    split_vn "$1" __lt_v __lt_n
    __lt_v=${__lt_v:-$__lt_n}
    printf -v "$2" '%s' "${__lt_v#"${__lt_v%%[! ]*}"}"
}

first_value() {
    local __fv_l=${1%%$'\n'*}
    printf -v "$2" '%s' "${__fv_l%%$'\t'*}"
}

pv_snapshot() {
    local src=${1:-$DRAFT} key s
    local -a keys=(port sni domain site addr name landings reverse xhttp split hy2 ssm encp guard conn limit mldsa egress system)
    local DRAFT=$STAGE/pv-base.json
    cp -f -- "$src" "$DRAFT" || return 1
    # Compare equivalent state layouts. Keep the installed fingerprint and IPs
    # in this baseline so actual changes to client links remain visible.
    if [[ $src == "$STATE" ]]; then normalize_draft_layout installed || return 1
    else normalize_draft_layout || return 1; fi
    PV_ORIG=() PV_FP=()
    # Hidden fields can become visible after a guard/scheme change.
    s=$(scheme) || return 1
    read_item_fingerprints PV_FP "${keys[@]}" || return 1
    for key in "${keys[@]}"; do
        PV_ORIG[$key]=$(item_value "$key" "$s")
    done
}

# Return 0 when published links change, 1 when they stay the same, 3 when only their pqv
# parameter differs, and 2 when this cannot be told.
links_will_change() {
    local old=$STAGE/nodes-before.json preview=$STAGE/pv-nodes.ndjson err=$STAGE/pv-nodes.err how NODES_TMP
    [[ -f $old && ! -L $old ]] || return 2
    render_nodes "$preview" 2>"$err" || return 2
    [[ ! -s $err ]] || return 2
    # Compare the subscriptions actually published and rendered, including legacy fingerprints.
    how=$(jq -nre --slurpfile before "$old" --slurpfile after "$preview" '
        def links:
            select(type == "array" and length > 0 and all(.[];
                (.label | type == "string") and (.link | type == "string" and length > 0)))
            | map([.label, .link]) | sort;
        # The name after # stays, wherever pqv stands in the query.
        def without_pqv: map(.[1] |= (split("#") | .[0] |= (split("&") | map(select(startswith("pqv=") | not)) | join("&")) | join("#"))) | sort;
        select(($before | length) == 1) | [($before[0] | links), ($after | links)]
        | if .[0] == .[1] then 1 elif (.[0] | without_pqv) == (.[1] | without_pqv) then 3 else 0 end
    ' 2>>"$err") || return 2
    case $how in 0|1|3) return "$how" ;; *) return 2 ;; esac
}

# Each filter emits one compact JSON value. Tabs and newlines in fields stay escaped.
read_item_fingerprints() {
    local -n result=$1
    shift
    local key f filter='' rows i base=$STAGE/pv-base.json
    local -a keys=("$@") values=()
    result=()
    [[ -f $base ]] || base=/dev/null
    (( $# )) || return 0
    for key in "$@"; do
        case $key in
            port) f='[.reality.port, (if .scheme | endswith("hy2") then .hy2.port else null end), .ss.port, .enc.port, [.users[] | .port // 0 | select(. > 0)]]' ;;
            sni) f='[.reality.sni, (.reality.sni_auto // 0), (.reality.self // 0)]' ;;
            addr) f='[.net.host, .net.v4, .net.v6, (.net.v6_link // 1)]' ;;
            name) f='[.name]' ;;
            landings) f='[.landings, [.users[] | select(.out | startswith("landing")) | {name, out}]]' ;;
            reverse) f='[.homes // []]' ;;
            xhttp) f='[.xhttp, (if .xhttp.enc == 1 then (.enc | del(.port, .server_key)) else null end)]' ;;
            split) f='[.xhttp]' ;;
            domain) f='[.hy2.domain, .hy2.verify, (if .hy2.verify == "dns" then .hy2.cf_token else null end)]' ;;
            site) f='[.site.page // "cat", .site.source // "", .site.stamp // ""]' ;;
            # What a switched off part has left behind does not count.
            hy2) f='[.hy2.auth, .hy2.cc, (.hy2.obfs // 0),
                        (if (.hy2.obfs // 0) != 0 then .hy2.obfs_password
                         else [(if .hy2.ech == 1 then [.hy2.ech_name, .hy2.ech_key] else null end),
                               (if .scheme == "hy2" then [.hy2.masq, (if .hy2.masq == "proxy" then .hy2.masq_url else null end)] else null end)] end),
                        [.users[] | select((.pass // "") != "") as $u
                        | $base[0].users[]? | select(.name == $u.name and (.pass // "") != "" and .pass != $u.pass) | .name]]' ;;
            ssm) f='[.ss.method, .ss.password, [.users[] | select((.port // 0) > 0) | .id]]' ;;
            encp) f='[.enc | del(.port, .server_key)]' ;;
            guard) f='[.reality.guard]' ;;
            conn) f='[.reality.conn_ip, .reality.conn_total]' ;;
            limit) f='[.reality.limit, .reality.limit_custom, .reality.limit_jitter]' ;;
            mldsa) f='[(.reality | (.mldsa65 // 0) == 1, (if .mldsa65 == 1 then .mldsa65_verify // "" else "" end))]' ;;
            egress) f='[.egress.cn // 0, .egress.bt // 0, .egress.block_domains]' ;;
            system) f='[.outbound, .bbr, .firewall, .core, (.reality.fp | if . == null or . == "" then "chrome" else . end),
                        .reality.public_key, (.reality | .short_ids // [.short_id | select(type == "string" and length > 0)]), .enc.client_key,
                        [.users[] | select((.port // 0) == 0 and .out == "direct") | [.name, .id]],
                        # Adding or removing a landing shows under its own item. Here only a replaced UUID counts.
                        [.users[] | select((.port // 0) == 0 and .out != "direct" and .id != "") as $u
                         | $base[0].users[]? | select(.name == $u.name and .out == $u.out and .id != $u.id) | .name]]' ;;
            *) f='null' ;;
        esac
        filter+="${filter:+,}($f)"
    done
    rows=$(jq -c --slurpfile base "$base" "$filter" "$DRAFT") && [[ -n $rows ]] || { die '无法读取配置预览的比较数据。'; return 1; }
    mapfile -t values <<< "$rows"
    (( ${#values[@]} == ${#keys[@]} )) || { die '配置草稿内容不完整，无法比较变更。'; return 1; }
    for i in "${!keys[@]}"; do result[${keys[i]}]=${values[i]}; done
}

item_changed() {
    [[ -n ${PV_ORIG[$1]+x} ]] || return 1
    ! same_item "$1" "$2" "${PV_ORIG[$1]}" || [[ $3 != "${PV_FP[$1]:-}" ]]
}

pv_build() {
    local key v note n=0 i full orig changed=0 s
    local -a rows=() vals=() olds=() marks=()
    local -A page_fp=()
    s=$(scheme) || return 1
    mapfile -t rows < <(preview_items "$s")
    n=${#rows[@]}
    if [[ $MODE == modify ]]; then
        read_item_fingerprints page_fp "${rows[@]}" || return 1
        ui_page '当前配置' "$(scheme_label "$s")"
    else ui_page '预览' "$(scheme_label "$s")"; fi
    KEY_W=${#n}
    PV_KEYS=()
    for key in "${rows[@]}"; do
        PV_KEYS+=("$key")
        full=$(item_value "$key" "$s") || return 1
        mapfile -t vals <<< "$full"
        olds=() marks=()
        if [[ $MODE == modify ]] && item_changed "$key" "$full" "${page_fp[$key]}"; then
            changed=$(( changed + 1 ))
            mapfile -t olds <<< "${PV_ORIG[$key]}"
            for i in "${!vals[@]}"; do same_item "$key" "${vals[$i]}" "${olds[$i]:-}" || marks[i]=1; done
            (( ${#marks[@]} )) || marks[0]=2
        fi
        for i in "${!vals[@]}"; do
            split_vn "${vals[$i]}" v note
            if [[ -n ${marks[$i]:-} ]]; then
                first_value "${olds[$i]:-}" orig
                note=${note#"${note%%[! ]*}"}
                [[ -z $note ]] || v+=${v:+  }$note
                v="$C_YELLOW* $v$C_RESET"
                note=''
                if [[ $key == system ]]; then note=''
                elif [[ ${marks[$i]} == 2 ]]; then note='参数已修改'
                elif (( i == 0 )) && [[ -n $orig && $orig != "${vals[$i]%%$'\t'*}" ]]; then note="原 $orig"; fi
            fi
            if (( i == 0 )); then tui_item "${#PV_KEYS[@]}" "$(item_label "$key")" "$v" "$note" "$(item_help "$key")"
            else ui_cont "$v" "$note"; fi
        done
    done
    if (( ${#PREVIEW_NOTES[@]} )); then
        ui_blank
        for i in "${!PREVIEW_NOTES[@]}"; do ui_warn "${PREVIEW_NOTES[$i]}"; done
    fi
    ui_rule
    if [[ $MODE == modify ]]; then
        if sni_pool_changed; then changed=$(( changed + 1 )); fi
        if (( changed > 0 )); then v="已改 $changed 项"; else v='还没有修改'; fi
        tui_item a '应用修改' '' "$v" '核对变更后写入配置并重启服务。'
        tui_item c '换方案' '' '重新生成节点' '应用新方案后，旧节点通常需要更新。'
        TUI_FOOT_PLAIN="1-$n 修改   a 应用修改   c 换方案   0 返回"
    else
        tui_item y '开始安装' '' '部署当前方案' '下载核心、校验配置并启动服务。'
        TUI_FOOT_PLAIN="1-$n 修改   y 开始安装   0 返回"
    fi
    TUI_HELP_H=2
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
}

preview_ready() {
    local s
    s=$(scheme)
    if scheme_has_reality "$s" && ! self_site_on && [[ -z $(st .reality.sni) ]]; then
        ui_warn '还没有选择伪装站点。'
        ui_pause
        edit_sni
        return 1
    fi
    if scheme_is_split "$s" && { ! valid_ipv4 "$(st .net.v4)" || ! valid_ipv6 "$(st .net.v6)"; }; then
        ui_warn '上下行分离需要填写有效的 IPv4 和 IPv6 地址。'
        ui_pause
        edit_addr
        return 1
    fi
    if cert_on; then
        if [[ -z $(st .hy2.domain) ]]; then
            ui_warn '还没有填写域名。'
            ui_pause
            edit_domain
            return 1
        fi
        if [[ $(cert_verify_mode) == dns && -z $(st .hy2.cf_token) ]]; then
            ui_warn '还没有填写 Cloudflare API Token。'
            ui_pause
            edit_domain
            return 1
        fi
    fi
    if [[ $s != hy2 ]] && ! scheme_is_split "$s" && [[ -z $(st .net.host) ]]; then
        ui_warn '还没有填写节点地址。'
        ui_pause
        edit_addr
        return 1
    fi
    return 0
}

PC_TITLE='应用修改'

pc_build() {
    local key cur o v n=0 lab m i shown detail s old_s
    local -a ol=() nl=()
    local -A page_fp=()
    s=$(scheme) && old_s=$(jq -r .scheme "$STAGE/pv-base.json") || return 1
    ui_page "$PC_TITLE" "$(scheme_label "$s")"
    if [[ $old_s != "$s" ]]; then
        ui_kv '方案' "$(scheme_label "$old_s") -> $(scheme_label "$s")"
        n=1
    else
        read_item_fingerprints page_fp "${PV_KEYS[@]}" || return 1
        for key in "${PV_KEYS[@]}"; do
            cur=$(item_value "$key" "$s") || return 1
            item_changed "$key" "$cur" "${page_fp[$key]}" || continue
            n=$(( n + 1 ))
            mapfile -t ol <<< "${PV_ORIG[$key]}"
            mapfile -t nl <<< "$cur"
            [[ $key != reverse ]] || homes_align ol nl
            lab=$(item_label "$key")
            m=${#ol[@]}
            (( ${#nl[@]} <= m )) || m=${#nl[@]}
            shown=0
            for (( i = 0; i < m; i++ )); do
                if same_item "$key" "${ol[$i]:-}" "${nl[$i]:-}"; then continue; fi
                line_text "${ol[$i]:-}" o
                line_text "${nl[$i]:-}" v
                if [[ $o == "$v" ]]; then o=${ol[$i]//$'\t'/ } v=${nl[$i]//$'\t'/ }; fi
                pc_row "$lab" "${o:-无}" "${v:-无}"
                lab=''
                shown=1
            done
            if (( ! shown )); then
                detail='参数已修改'
                if [[ $key == hy2 ]]; then
                    detail=$(jq -r --slurpfile base "$STAGE/pv-base.json" '$base[0].hy2 as $old
                        | if (.hy2.obfs // 0) == 0 and .hy2.ech == 1 and .hy2.ech_key != $old.ech_key then "ECH 密钥会更换" else "密码已修改" end' "$DRAFT") || return 1
                fi
                if [[ $key == ssm ]]; then
                    detail=$(jq -r --slurpfile base "$STAGE/pv-base.json" '
                        $base[0] as $old | [
                            (select(.ss.password != $old.ss.password) | .ss.port),
                            (.users[] | select((.port // 0) > 0) as $u
                             | $old.users[] | select(.name == $u.name and .out == $u.out and .id != $u.id) | $u.port)
                        ] | if length > 0 then "密码已改，端口 " + (map(tostring) | join("、")) else "独立入口已调整" end
                    ' "$DRAFT") || return 1
                fi
                ui_kv "$lab" "$C_YELLOW$detail$C_RESET"
            fi
        done
    fi
    if sni_pool_changed; then
        ui_kv '候选站点' "${C_YELLOW}已修改${C_RESET}" '应用时才写入正式文件'
        n=$(( n + 1 ))
    fi
    if (( n == 0 )); then ui_line '参数未变。继续应用会重新生成配置并重启服务。'; fi
    ui_blank
    if [[ $old_s == "$s" ]] && in_list mldsa "${PV_KEYS[@]}"; then
        o=$(jq -r '.reality.mldsa65 // 0' "$STAGE/pv-base.json") && v=$(st '.reality.mldsa65 // 0') || return 1
        case $o:$v in
            0:1)
                if (( links_rc == 3 )); then ui_note '开启 ML-DSA-65：旧链接照常可用，换成新链接后才会核验签名。'
                else ui_note '开启 ML-DSA-65：客户端换成新链接后才会核验签名。'; fi ;;
            1:0) ui_warn '关闭 ML-DSA-65：带 pqv 参数的旧链接会连不上，请重新导入。' ;;
            1:1)
                o=$(jq -r '.reality.mldsa65_verify // ""' "$STAGE/pv-base.json") && v=$(st '.reality.mldsa65_verify // ""') || return 1
                [[ $o == "$v" ]] || ui_warn '更换 ML-DSA-65 密钥对：带 pqv 参数的旧链接会连不上，请重新导入。' ;;
        esac
    fi
    case $links_rc in
        0|3) ui_warn '节点链接有变。应用后请到「分享链接」核对。' ;;
        1) ui_ok '订阅中的节点链接没有变化。' ;;
        *) ui_warn '无法确认节点链接是否变化，应用后请核对节点列表。' ;;
    esac
    ui_rule
    tui_item 1 "$PC_TITLE" '' '写入配置并重启服务'
    tui_item 2 '再看看' '' '回到上一页'
    TUI_FOOT='上下键 移动   回车 确认   Esc 返回'
    TUI_FOOT_PLAIN="1 $PC_TITLE   2 再看看"
}

pc_row() {
    local w
    str_width "$2 -> $3" w
    if (( w <= UI_W - 2 - LABEL_W )); then
        ui_kv "$1" "$C_DIM$2$C_RESET -> $C_YELLOW$3$C_RESET"
    else
        ui_kv "$1" "${C_DIM}原 $2$C_RESET"
        ui_kv '' "${C_YELLOW}改为 $3$C_RESET"
    fi
}

pv_confirm() {
    # Start long reviews at the first change, even when buttons are on a later page.
    local TUI_REVIEW_FIRST=1 links_rc=0
    links_will_change || links_rc=$?
    PC_TITLE=${1:-应用修改}
    tui_menu pc_build 0 '' || return 1
    [[ $TUI_KEY == ENTER && ${TUI_IKEYS[$TUI_CUR]} == 1 ]]
}

preview_loop() {
    local key cur=0
    draft_watch_start
    if [[ $MODE == modify && -f $STATE ]]; then pv_snapshot "$STATE"
    elif [[ $MODE == modify ]]; then pv_snapshot
    else PV_ORIG=() PV_FP=(); fi
    while :; do
        tui_menu pv_build "$cur" ''
        cur=$TUI_CUR
        case $TUI_KEY in
            ESC)
                confirm_discard '放弃未应用的修改？' || continue
                draft_watch_stop
                PREVIEW_RESULT=1
                return 0 ;;
            ENTER)
                key=${TUI_IKEYS[$TUI_CUR]}
                case $key in
                    y|a)
                        preview_ready || continue
                        if [[ $MODE == modify ]]; then pv_confirm || continue
                        elif state_ok; then
                            ui_warn '继续将替换当前方案。使用新凭据或端口时，旧客户端需要更新。'
                            ask_no '确定重新安装？' || continue
                        fi
                        draft_watch_stop
                        PREVIEW_RESULT=0
                        return 0 ;;
                    c)
                        confirm_discard '放弃未应用的修改并更换方案？' || continue
                        draft_watch_stop
                        PREVIEW_RESULT=2
                        return 0 ;;
                    *)
                        PREVIEW_NOTES=()
                        "edit_${PV_KEYS[$((key - 1))]}" ;;
                esac ;;
        esac
    done
}

confirm_identity_change() {
    [[ $MODE == modify ]] || return 0
    ask_no "确认$1？应用后请更新对应的客户端节点。"
}

ask_port() {
    local __ap_cur=$1 __ap_proto=$2 __ap_p __ap_x __ap_busy __ap_rc
    while :; do
        if ! read_line "新端口（回车保留 $__ap_cur）：" __ap_p '' numeric; then
            printf -v "$3" '%s' "$__ap_cur"
            return 0
        fi
        [[ -n $__ap_p && $__ap_p != "$__ap_cur" ]] || { printf -v "$3" '%s' "$__ap_cur"; return 0; }
        if [[ $__ap_p == r || $__ap_p == R ]]; then
            __ap_p=$(random_free_port) || return 1
            ui_note "随机选到 $__ap_p"
        fi
        if ! valid_port "$__ap_p"; then ui_warn '端口需在 1-65535 之间。'; continue; fi
        __ap_p=$(( 10#$__ap_p ))
        [[ $__ap_p != "$__ap_cur" ]] || { printf -v "$3" '%s' "$__ap_cur"; return 0; }
        if [[ $__ap_p == 80 && $__ap_proto != udp ]] && cert_needs_port80; then ui_warn 'TCP 80 要留给证书验证。'; continue; fi
        # Only Hysteria 2 listens on UDP alone. It may share a number with a TCP inbound.
        __ap_rc=1; [[ $__ap_proto == udp ]] || { __ap_rc=0; port_in_draft "$__ap_p" || __ap_rc=$?; }
        if (( __ap_rc == 1 )) && [[ $__ap_proto != tcp ]]; then __ap_rc=0; udp_in_draft "$__ap_p" "$__ap_proto" || __ap_rc=$?; fi
        case $__ap_rc in
            0) ui_warn "本方案已保留端口 $__ap_p。"; continue ;;
            2) die '无法读取草稿中的端口。'; return 1 ;;
        esac
        __ap_busy=''
        for __ap_x in tcp udp; do
            [[ $__ap_proto == both || $__ap_proto == "$__ap_x" ]] || continue
            __ap_rc=0; port_foreign "$__ap_x" "$__ap_p" || __ap_rc=$?
            (( __ap_rc <= 1 )) || { port_query_failed; return 1; }
            if (( __ap_rc == 0 )); then __ap_busy=$__ap_x; break; fi
        done
        if [[ -n $__ap_busy ]]; then
            ui_warn "${__ap_busy^^} $__ap_p 已被 $(port_owner_label "$__ap_busy" "$__ap_p") 占用。"
            continue
        fi
        printf -v "$3" '%s' "$__ap_p"
        return 0
    done
}

edit_port() {
    local s k p i n idx=0 proto=tcp cur hint
    local -a keys=() labels=() opts=()
    s=$(scheme)
    if scheme_has_reality "$s"; then keys+=(.reality.port); labels+=('REALITY'); fi
    if scheme_has_hy2 "$s"; then keys+=(.hy2.port); labels+=('Hysteria 2'); fi
    if scheme_has_ss "$s"; then keys+=(.ss.port); labels+=('SS2022'); fi
    if scheme_has_enc_inbound "$s"; then keys+=(.enc.port); labels+=('VLESS-ENC'); fi
    n=$(jq '.users | length' "$DRAFT")
    for (( i = 0; i < n; i++ )); do
        [[ $(jq -r ".users[$i].port // 0" "$DRAFT") != 0 ]] || continue
        keys+=(".users[$i].port")
        labels+=("$(landing_label "$(jq -r ".users[$i].out" "$DRAFT")")")
    done
    if (( ${#keys[@]} > 1 )); then
        for i in "${!keys[@]}"; do opts+=("${labels[$i]}|$(st "${keys[$i]}")"); done
        option_page k 0 '端口' '选择要修改的入口。' "${opts[@]}"
        [[ -n $k ]] || return 0
        idx=$(( k - 1 ))
    fi
    [[ ${keys[$idx]} != .ss.port && ${keys[$idx]} != .users* ]] || proto=both
    [[ ${keys[$idx]} != .hy2.port ]] || proto=udp
    cur=$(st "${keys[$idx]}")
    if [[ $proto == both ]]; then hint='同时监听 TCP 和 UDP。'
    elif [[ $proto == udp ]]; then hint=$'监听 UDP，建议用 443，与网站的 HTTP/3 一致。\n可以与 TCP 入口使用同一个端口号。'
    else hint='监听 TCP。'; fi
    [[ ${keys[$idx]} != .reality.port ]] || hint+=$'\nREALITY 建议用 443，其他端口更容易让 IP 被封。'
    [[ $MODE != modify ]] || hint+=$'\n应用后请更新客户端端口。'
    input_page '端口' "${labels[$idx]}" "$hint" '当前' "$cur" '可以填' '1–65535，输入 r 随机选择'
    ask_port "$cur" "$proto" p || return 1
    [[ $p != "$cur" ]] || return 0
    st_set "${keys[$idx]}" "$p"
    [[ ${keys[$idx]} != .reality.port ]] || PORT_NOTE=''
}

edit_addr() {
    local c v cur=0 host i v4 v6 next_v6=''
    local -a opts=() vals=()
    if scheme_is_split "$(scheme)"; then
        v4=$(st .net.v4)
        v6=$(st .net.v6)
        input_page '节点地址' '上下行分离' "当前方向：$(split_label)。" \
            'IPv4' "${v4:-未填写}" 'IPv6' "${v6:-未填写}"
        while :; do
            read_line 'IPv4：' v "$v4" numeric || return 0
            [[ -n $v && $v != "$v4" ]] || break
            if valid_ipv4 "$v" && ! unusable_endpoint_ip "$v"; then v4=$v; break; fi
            ui_warn '请填写可访问的 IPv4，不能使用环回或未指定地址。'
        done
        while :; do
            read_line 'IPv6：' v "$v6" numeric || return 0
            [[ -n $v && $v != "$v6" ]] || break
            if valid_ipv6 "$v" && ! unusable_endpoint_ip "$v"; then
                if [[ -z $v6 ]] || [[ $(ip_key "$v") != "$(ip_key "$v6")" ]]; then v6=${v,,}; fi
                break
            fi
            ui_warn '请填写可访问的 IPv6，不能使用环回或未指定地址。'
        done
        if [[ $v4 != "$(st .net.v4)" || $v6 != "$(st .net.v6)" ]]; then
            st_filter --arg v4 "$v4" --arg v6 "$v6" '.net |= (.v4 = $v4 | .v6 = $v6 | .manual = 1)'
        fi
        return 0
    fi
    host=$(node_host)
    v4=$NET_V4; v6=$NET_V6
    if [[ -z $v4 ]]; then v4=$(st .net.v4) || return 1; fi
    if [[ -z $v6 ]]; then v6=$(st .net.v6) || return 1; fi
    if valid_ipv4 "$v4" && ! unusable_endpoint_ip "$v4"; then opts+=("IPv4|$v4"); vals+=("$v4"); fi
    if valid_ipv6 "$v6" && ! unusable_endpoint_ip "$v6"; then opts+=("IPv6|$v6"); vals+=("$v6"); fi
    if cert_on && v=$(st .hy2.domain) && [[ -n $v ]]; then opts+=("域名|$v"); vals+=("$v"); fi
    for i in "${!vals[@]}"; do [[ ${vals[$i]} != "$host" ]] || cur=$(( i + 1 )); done
    if (( cur == 0 )) && [[ -n $host ]]; then opts+=("自定义|$host"); vals+=("$host"); cur=${#vals[@]}; fi
    opts+=('输入新地址|域名或 IP')
    if can_attach_v6_link; then
        if [[ $(st '.net.v6_link // 1') == 1 ]]; then
            opts+=('另附 IPv6 链接|已开启，选择关闭'); next_v6=0
        else
            opts+=('另附 IPv6 链接|已关闭，选择开启'); next_v6=1
        fi
    fi
    option_page c "$cur" '节点地址' '分享链接使用的公网 IP 或域名。' "${opts[@]}"
    [[ -n $c && $c != "$cur" ]] || return 0
    if [[ -n $next_v6 && $c == "${#opts[@]}" ]]; then st_set .net.v6_link "$next_v6"; return; fi
    if (( c <= ${#vals[@]} )); then st_sets .net.host "${vals[$((c - 1))]}"; return 0; fi
    input_page '节点地址' '输入新地址' '填写客户端可访问的域名、IPv4 或 IPv6。' '当前' "${host:-未填写}"
    while :; do
        read_line '域名或 IP：' v "$host" || return 0
        [[ -n $v && $v != "$host" ]] || return 0
        if valid_host "$v" && ! unusable_endpoint_ip "$v"; then st_sets .net.host "${v,,}"; return 0; fi
        ui_warn '格式不正确，请填写域名、IPv4 或 IPv6 地址。'
    done
}

edit_name() {
    local v cur
    cur=$(node_name)
    input_page --literal '节点名称' '' $'用于区分客户端中的节点。回车保留当前名称。\n需有可见字符，最多 24 列，汉字占 2 列。' \
        '当前' "$cur" '链接名称' "$(name_example | sed 's/^链接里显示为 //')"
    while :; do
        read_line '新名称：' v '' literal || return 0
        [[ -n $v && $v != "$cur" ]] || return 0
        if valid_node_name "$v"; then set_node_name "$v"; return; fi
        ui_warn '需有可见字符，最多 24 列。不能含空格、引号或 # ? & / \ %。'
    done
}

edit_path() {
    local p cur hint='客户端请求的路径，须与服务端一致。'
    cur=$(st .xhttp.path)
    [[ $MODE != modify ]] || hint+=$'\n改了以后，客户端需要重新导入节点。'
    input_page 'XHTTP 路径' '' "$hint" '当前' "$cur" '可以填' '以 / 开头，最多 64 个字符'
    while :; do
        read_line '新路径：' p "$cur" || return 0
        [[ -n $p && $p != "$cur" ]] || return 0
        if [[ $p =~ ^/[A-Za-z0-9._/-]{0,63}$ ]]; then st_sets .xhttp.path "$p"; return 0; fi
        ui_warn '路径须以 / 开头，最多 64 个字符，只能用英文字母、数字和 . _ - /。'
    done
}

sp2_build() {
    ui_page '上下行分离'
    ui_hint '客户端需要同时能连接服务器的 IPv4 和 IPv6 地址。'
    ui_blank
    tui_item 1 '方向' "$(split_label)"
    tui_item 2 '路径' "$(st .xhttp.path)"
    TUI_FOOT='上下键 移动   回车 修改   Esc 返回'
}

edit_split() {
    local c cur sel=0
    while :; do
        tui_menu sp2_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        case ${TUI_IKEYS[$TUI_CUR]} in
            1)
                cur=1; [[ $(st .xhttp.split) == v6_up_v4_down ]] || cur=2
                option_page c "$cur" '方向' '' 'IPv6 上行|IPv4 下行' 'IPv4 上行|IPv6 下行'
                [[ -n $c && $c != "$cur" ]] || continue
                confirm_identity_change '更换方向' || continue
                if [[ $c == 1 ]]; then st_sets .xhttp.split v6_up_v4_down; else st_sets .xhttp.split v4_up_v6_down; fi ;;
            2) edit_path ;;
        esac
    done
}

SYS_KEYS=()

sy_build() {
    local v fw s count reality=0 enc=0
    s=$(scheme)
    if scheme_has_reality "$s"; then reality=1; fi
    if needs_enc_keys; then enc=1; fi
    ui_page '高级设置'
    SYS_KEYS=(outbound bbr)
    tui_item 1 '出站 IP' "$(outbound_label "$(st .outbound)")" '地址族与域名屏蔽' '选择 IPv4/IPv6 策略，或编辑本机直出的屏蔽域名。'
    if [[ $(st .bbr) == 1 ]]; then v='开'; else v='关'; fi
    tui_item 2 'BBR' "$v" '系统 TCP 拥塞控制' '内核支持时启用 BBR 和 fq。'
    if [[ $s != ss ]]; then
        SYS_KEYS+=(uuid)
        count=$(jq '[.users[] | select(.out == "direct")] | length' "$DRAFT")
        if [[ $s == hy2 ]]; then tui_item "${#SYS_KEYS[@]}" '附加身份' "$(( count - 1 )) 个" '' '多几个直出节点，各有自己的密码。'
        else tui_item "${#SYS_KEYS[@]}" 'UUID' "$count 个直出身份" '' '管理直出 UUID，或为已有落地入口指定 UUID。'; fi
    fi
    if (( reality )); then
        SYS_KEYS+=(reality_pair)
        v='X25519'
        if (( enc )); then v="REALITY / $v"; fi
        tui_item "${#SYS_KEYS[@]}" '密钥对' "$v" '' '导入 REALITY 的私钥和公钥。'
    fi
    if (( enc )); then
        SYS_KEYS+=(enc_pair)
        v=$(auth_label "$(st .enc.auth)")
        if (( reality )); then v="VLESS-ENC / $v"; fi
        tui_item "${#SYS_KEYS[@]}" '密钥对' "$v" '' '导入已有密钥，或恢复 VLESS-ENC 的成对配置值。'
    fi
    if (( reality )); then
        SYS_KEYS+=(short_id)
        v=$(reality_short_ids | jq -r 'join("、")')
        tui_item "${#SYS_KEYS[@]}" 'shortId' "${v:-自动生成}" '' '支持多个；订阅默认使用第一个。'
    fi
    fw=$(fw_kind)
    if [[ -n $fw ]]; then
        SYS_KEYS+=(firewall)
        if [[ $(st '.firewall // "auto"') == auto ]]; then v='自动放行'; else v='手动放行'; fi
        tui_item "${#SYS_KEYS[@]}" '防火墙' "$v" "本机 $fw 已启用" '自动放行用到的端口，改端口时同步，卸载时撤销。'
    fi
    SYS_KEYS+=(core)
    local -a cl=()
    if needs_xray; then cl+=("Xray $(core_label xray)"); fi
    if needs_ss_rust; then cl+=("SS-Rust $(core_label ss)"); fi
    tui_item "${#SYS_KEYS[@]}" '核心版本' "${cl[0]:-}" '' '默认使用 GitHub 最新正式版。'
    for v in "${cl[@]:1}"; do ui_cont "$v"; done
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 修改   Esc 返回'
}

edit_system() {
    local sel=0
    while :; do
        tui_menu sy_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        case ${SYS_KEYS[$TUI_CUR]} in
            reality_pair) edit_keypair reality ;;
            enc_pair) edit_keypair enc ;;
            *) "edit_${SYS_KEYS[$TUI_CUR]}" ;;
        esac
    done
}

validate_network_targets() {
    local host port s landings hosts field split=0 tag shown_host shown_port first actual_key shown_key family
    # Xray's config test accepts routing rules that reference a missing outbound.
    if ! jq -e '
        ([.landings[].tag] + [(.homes // [])[].tag]) as $tags
        | (["direct", "blocked", "reality-fallback"] + $tags) as $all
        | [.users[].name] as $names
        | all($names[]; type == "string" and length > 0 and (test("[[:cntrl:]]") | not))
          and (($names | length) == ($names | unique | length))
          and all($tags[]; type == "string" and length > 0)
          and (($all | length) == ($all | unique | length))
          and all(.users[].out; . as $out | type == "string" and ($out == "direct" or ($tags | index($out)) != null))
    ' "$DRAFT" >/dev/null; then
        die '请检查用户名和落地标识是否有效且各自唯一。每个用户的出口须为直出或已有落地。'
        return 1
    fi
    validate_homes || return 1
    s=$(scheme) || return 1
    if [[ $s != ss ]]; then
        local rc=0
        check_local_uuids '' '' || rc=$?
        case $rc in
            0) ;;
            1) die '两个 VLESS 入口使用了同一 UUID，请在「高级设置 → UUID」修改。'; return 1 ;;
            *) die 'VLESS 入口身份无效，请核对 UUID 或短字符串。'; return 1 ;;
        esac
    fi
    # The site on this machine is reached over a socket, not by name.
    if scheme_has_reality "$s" && ! self_site_on; then
        host=$(st .reality.sni) || return 1
        valid_domain "$host" || { die '伪装站点的域名格式不正确。'; return 1; }
        family=$(sni_probe_family) || return 1
        safe_remote_target "$host" 443 1 "$family" || { die "伪装站点不可用：$PARSE_ERR"; return 1; }
    fi
    # Inspect the outbound Xray will dial, including old vnext/servers arrays.
    # The first endpoint is also the one shown in the editor.
    landings=$(jq -r '
        def host_ok: type == "string" and length > 0 and (test("[[:cntrl:]]") | not);
        def port_ok: type == "number" and floor == . and . >= 1 and . <= 65535;
        def endpoint: type == "object" and (.address | host_ok) and (.port | port_ok);
        .landings[] as $l | $l.outbound as $o | $o.settings as $cfg
        | (if $o.protocol == "vless" then $cfg.vnext
           elif $o.protocol == "shadowsocks" then $cfg.servers
           else error("unknown landing protocol") end) as $legacy
        | (if $legacy == null then [$cfg]
           elif ($cfg.address != null or $cfg.port != null) then error("ambiguous landing endpoints")
           else $legacy end) as $ends
        | if (($l.tag | host_ok) and ($l.host | host_ok) and ($l.port | port_ok)
              and ($ends | type == "array" and length > 0 and all(.[]; endpoint)))
          then $ends | to_entries[] | [$l.tag, $l.host, $l.port, .key, .value.address, .value.port] | @tsv
          else error("invalid landing endpoint") end' "$DRAFT") || {
        die '落地配置缺少有效的服务器地址或端口，请核对落地链接。'; return 1;
    }
    if [[ -n $landings ]]; then
        while IFS=$'\t' read -r tag shown_host shown_port first host port; do
            if [[ $first == 0 ]]; then
                actual_key=${host,,}; shown_key=${shown_host,,}
                if [[ $actual_key != "$shown_key" ]]; then
                    actual_key=$(ip_key "$host") || actual_key=${host,,}
                    shown_key=$(ip_key "$shown_host") || shown_key=${shown_host,,}
                fi
                if [[ $shown_key != "$actual_key" || $shown_port != "$port" ]]; then
                    die "$tag 显示的地址或端口与实际出站不一致，请核对落地链接。"; return 1
                fi
            fi
            safe_remote_target "$host" "$port" || { die "$tag 的目标不可用：$PARSE_ERR"; return 1; }
        done <<< "$landings"
    fi
    # Only clients resolve the advertised name. Check literal IPs here without consulting server DNS.
    if scheme_is_split "$s"; then split=1; fi
    hosts=$(jq -er '.net | {host, v4, v6} | to_entries[]
        | if (.value == null or (.value | type == "string" and (test("[[:cntrl:]]") | not)))
          then [.key, .value // ""] | @tsv else error("invalid endpoint address") end' "$DRAFT") || {
        die '节点地址格式有误。'; return 1;
    }
    while IFS=$'\t' read -r field host; do
        if [[ -z $host ]]; then
            if [[ $field == host && $s == hy2 ]]; then continue; fi
            if [[ $field == host && $split == 0 ]] || [[ $field != host && $split == 1 ]]; then
                die '请补全节点地址。'; return 1
            fi
            continue
        fi
        case $field in
            host) valid_domain "$host" || ip_key "$host" >/dev/null ;;
            v4) valid_ipv4 "$host" ;;
            v6) valid_ipv6 "$host" ;;
        esac || { die "节点地址格式有误：$host"; return 1; }
        if unusable_endpoint_ip "$host"; then die "节点地址不可用：$host"; return 1; fi
    done <<< "$hosts"
}

ports_preflight() {
    local proto port label internal rc rows key
    local -A seen=()
    rows=$(public_ports) && [[ -n $rows ]] || { die '无法读取配置中的对外端口。'; return 1; }
    while read -r proto port label; do
        [[ -n $port ]] || continue
        key=$proto/$port
        if [[ -n ${seen[$key]+x} ]]; then
            die "${proto^^} $port 同时分配给了 ${seen[$key]} 和 $label，请修改其中一个端口。"; return 1
        fi
        seen[$key]=$label
        rc=0; port_foreign "$proto" "$port" || rc=$?
        (( rc <= 1 )) || { port_query_failed; return 1; }
        if (( rc == 0 )) && [[ $label == 网页 ]]; then
            die "TCP 80 被 $(port_owner_label tcp 80) 占用。伪装网页和 HTTP 验证都要用它。" '请停掉该程序，或在「域名证书」改用 Cloudflare API。'
            return 1
        fi
        if (( rc == 0 )); then
            die "${proto^^} $port（$label）已被 $(port_owner_label "$proto" "$port") 占用。" '请在「修改配置」里换一个端口，或先停掉占用它的程序。'
            return 1
        fi
    done <<< "$rows"
    # The internal port is chosen later, together with the keys.
    if scheme_has_reality "$(scheme)" && [[ ${1:-} != public ]]; then
        if [[ $(st .reality.guard) == nginx ]]; then internal=$(st .reality.internal)
        else internal=$(st .reality.gate); fi
        valid_port "$internal" || { die "REALITY 本地转发端口 $internal 无效。"; return 1; }
        internal=$((10#$internal))
        if [[ -n ${seen[tcp/$internal]+x} ]]; then
            die "REALITY 本地端口 $internal 与 ${seen[tcp/$internal]} 的 TCP 端口重复。"; return 1
        fi
        rc=0; port_foreign tcp "$internal" || rc=$?
        (( rc <= 1 )) || { port_query_failed; return 1; }
        if (( rc == 0 )); then
            die "REALITY 本地转发端口 $internal 无法使用，请重新运行以自动分配空闲端口。"
            return 1
        fi
    fi
    return 0
}
