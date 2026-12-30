# Landing nodes: parsing links and editing.

parse_link_query() {
    local protocol=$1 query=$2 pair key raw_value value
    local -n result=$3
    local -a pairs=()
    [[ $query != *[[:cntrl:]]* ]] || { PARSE_ERR='查询参数含控制字符'; return 1; }
    IFS='&' read -r -a pairs <<< "$query"
    for pair in "${pairs[@]}"; do
        [[ -n $pair ]] || continue
        key=$(uri_decode "${pair%%=*}") || { PARSE_ERR='参数名称编码不正确'; return 1; }
        raw_value=''
        [[ $pair != *=* ]] || raw_value=${pair#*=}
        value=$(uri_decode "$raw_value") || { PARSE_ERR='参数值编码不正确'; return 1; }
        if [[ $protocol == ss ]]; then
            # SIP002 exporters may include optional metadata.
            case $key in plugin|type) ;; *) continue ;; esac
        else
            case $key in
                serverName) key=sni ;; publicKey) key=pbk ;; shortId) key=sid ;;
                fingerprint) key=fp ;; spiderX) key=spx ;; mldsa65Verify) key=pqv ;;
                security|encryption|flow|type|sni|pbk|sid|fp|spx|pqv|headerType) ;;
                # These matter only to TLS and to other transports, which are refused by name later.
                alpn|allowInsecure|insecure|ech|pcs|vcn|host|path|mode|extra|serviceName|authority|packetEncoding) continue ;;
                *)
                    # Exporters may write parameters they do not use with an empty value.
                    [[ -n $value ]] || continue
                    PARSE_ERR="暂不支持链接中的参数 ${key:0:24}"; return 1 ;;
            esac
        fi
        [[ -z ${result[$key]+x} ]] || { PARSE_ERR="参数重复：$key"; return 1; }
        result[$key]=$value
    done
    return 0
}

normalize_link() {
    local link=$1
    link=${link#"${link%%[![:space:]]*}"}
    link=${link%"${link##*[![:space:]]}"}
    printf '%s' "$link"
}

parse_hostport() {
    local hp=$1
    if [[ $hp =~ ^\[(.*)\]:([0-9]+)$ ]]; then
        PARSED_HOST=${BASH_REMATCH[1]}
        PARSED_PORT=${BASH_REMATCH[2]}
        [[ $PARSED_HOST == *:* ]] || { PARSE_ERR='方括号仅用于 IPv6 地址'; return 1; }
    elif [[ $hp =~ ^([^:]+):([0-9]+)$ ]]; then
        PARSED_HOST=${BASH_REMATCH[1]}
        PARSED_PORT=${BASH_REMATCH[2]}
    else
        PARSE_ERR='地址或端口格式不正确'
        return 1
    fi
    valid_host "$PARSED_HOST" || { PARSE_ERR='地址格式不正确'; return 1; }
    valid_port "$PARSED_PORT" || { PARSE_ERR='端口需在 1-65535 之间'; return 1; }
    PARSED_PORT=$(( 10#$PARSED_PORT ))
}

parse_ss_link() {
    local link=$1 body main frag query creds hostport left right decoded
    body=${link#ss://}
    main=${body%%#*}
    frag=''
    [[ $body == *#* ]] && frag=${body#*#}
    if [[ $main == *\?* ]]; then
        query=${main#*\?}
        main=${main%%\?*}
        local -A params=()
        parse_link_query ss "$query" params || return 1
        [[ -z ${params[plugin]:-} ]] || { PARSE_ERR='不支持带插件（plugin）的 SS 链接'; return 1; }
        case ${params[type]:-} in ''|tcp|raw) ;; *) PARSE_ERR='SS 落地只支持 TCP 传输'; return 1 ;; esac
    fi
    main=${main%/}
    if [[ $main == *@* ]]; then
        left=${main%@*}
        right=${main##*@}
        left=$(uri_decode "$left") || { PARSE_ERR='百分号编码不正确'; return 1; }
        if [[ $left == *:* ]]; then creds=$left
        else creds=$(b64_decode_relaxed "$left") || { PARSE_ERR='用户信息无法解码'; return 1; }; fi
        hostport=$(uri_decode "$right") || { PARSE_ERR='百分号编码不正确'; return 1; }
    else
        left=$(uri_decode "$main") || { PARSE_ERR='百分号编码不正确'; return 1; }
        decoded=$(b64_decode_relaxed "$left") || { PARSE_ERR='链接无法解码'; return 1; }
        [[ $decoded == *@* ]] || { PARSE_ERR='SS 链接解码后缺少 @ 分隔符'; return 1; }
        creds=${decoded%@*}
        hostport=${decoded##*@}
    fi
    [[ $creds == *:* && -n ${creds%%:*} && -n ${creds#*:} ]] || { PARSE_ERR='缺少加密方式或密码'; return 1; }
    valid_text_value "$creds" || { PARSE_ERR='SS 用户信息含控制字符或无效 UTF-8'; return 1; }
    parse_hostport "$hostport" || return 1
    local method=${creds%%:*} password=${creds#*:} klen=0 key
    case $method in
        2022-blake3-aes-128-gcm) klen=16 ;;
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) klen=32 ;;
        aes-128-gcm|aes-256-gcm|chacha20-poly1305|chacha20-ietf-poly1305|xchacha20-poly1305|xchacha20-ietf-poly1305) ;;
        *) PARSE_ERR='此处不支持该 SS 加密方式'; return 1 ;;
    esac
    if (( klen )); then
        [[ $password != :* && $password != *: && $password != *::* ]] || {
            PARSE_ERR='SS2022 密钥之间用一个冒号分隔，首尾不加冒号'; return 1;
        }
        local -a keys=()
        IFS=: read -r -a keys <<< "$password"
        if [[ $method == 2022-blake3-chacha20-poly1305 ]] && (( ${#keys[@]} != 1 )); then
            PARSE_ERR='Xray 的 SS2022 ChaCha20 落地只接受单密钥。'
            return 1
        fi
        for key in "${keys[@]}"; do
            if [[ $key =~ ^[A-Za-z0-9+/]+={0,2}$ ]] && (( ${#key} % 4 == 0 )) \
                && [[ $(printf '%s' "$key" | base64 -d 2>/dev/null | wc -c) == "$klen" ]]; then continue; fi
            PARSE_ERR="$method 需要 $klen 字节密钥的标准 Base64 编码"
            return 1
        done
    fi
    safe_remote_target "$PARSED_HOST" "$PARSED_PORT" || return 1
    PARSED_KIND=ss
    PARSED_LABEL=$(uri_decode "$frag" 2>/dev/null || true)
    PARSED_LABEL=${PARSED_LABEL//[[:cntrl:]]/}
    [[ -n $PARSED_LABEL ]] || PARSED_LABEL='SS 落地'
    PARSED_OUTBOUND_JSON=$(jq -cn --arg h "$PARSED_HOST" --argjson p "$PARSED_PORT" --arg m "$method" --rawfile pw <(printf '%s' "$password") \
        '{protocol:"shadowsocks",settings:{address:$h,port:$p,method:$m,password:$pw}}')
}

parse_vless_link() {
    local link=$1 body main frag id rest hostport query
    local -A params=()
    local security encryption flow net sni pbk sid fp spx pqv header
    body=${link#vless://}
    main=${body%%#*}
    frag=''
    [[ $body == *#* ]] && frag=${body#*#}
    id=${main%%@*}
    rest=${main#*@}
    [[ -n $id && $rest != "$main" ]] || { PARSE_ERR='缺少用户 ID'; return 1; }
    if [[ $rest == *\?* ]]; then hostport=${rest%%\?*}; query=${rest#*\?}; else hostport=$rest; query=''; fi
    hostport=${hostport%/}
    id=$(uri_decode "$id") || { PARSE_ERR='百分号编码不正确'; return 1; }
    valid_vless_id "$id" || { PARSE_ERR='用户 ID 应为 UUID 或 1-30 字节的有效文本'; return 1; }
    hostport=$(uri_decode "$hostport") || { PARSE_ERR='百分号编码不正确'; return 1; }
    parse_hostport "$hostport" || return 1
    parse_link_query vless "$query" params || return 1
    security=${params[security]:-} encryption=${params[encryption]:-}
    flow=${params[flow]:-} net=${params[type]:-}
    sni=${params[sni]:-} pbk=${params[pbk]:-} sid=${params[sid]:-}
    fp=${params[fp]:-} spx=${params[spx]:-} pqv=${params[pqv]:-} header=${params[headerType]:-}
    [[ -n $net && $net != raw ]] || net=tcp
    [[ $net == tcp ]] || { PARSE_ERR='VLESS 落地只支持 TCP 传输'; return 1; }
    case $security in ''|none|reality) ;; *) PARSE_ERR='VLESS 落地的 security 仅支持 none 或 reality'; return 1 ;; esac
    [[ -z $header || $header == none ]] || { PARSE_ERR='只支持 headerType=none'; return 1; }
    [[ -z $spx || ( $spx == /* && ${#spx} -le 256 && $spx != *[[:cntrl:]]* ) ]] || {
        PARSE_ERR='spiderX 必须以 / 开头、长度不超过 256，且不能包含控制字符'; return 1;
    }
    if [[ $security != reality && -n "$sni$pbk$sid$fp$spx$pqv" ]]; then
        PARSE_ERR='非 REALITY 链接带了 REALITY 参数'
        return 1
    fi
    [[ -n $encryption ]] || encryption=none
    valid_vless_encryption "$encryption" || { PARSE_ERR='VLESS encryption 格式或密钥不正确'; return 1; }
    case $flow in
        '') ;;
        xtls-rprx-vision|xtls-rprx-vision-udp443)
            [[ $security == reality || $encryption != none ]] || { PARSE_ERR='flow 只能配合 REALITY 或 VLESS-ENC 使用'; return 1; } ;;
        *) PARSE_ERR='VLESS 落地的 flow 不受支持'; return 1 ;;
    esac
    local stream
    if [[ $security == reality ]]; then
        [[ -n $sni && -n $pbk ]] || { PARSE_ERR='REALITY 落地缺少 sni 或 pbk'; return 1; }
        valid_domain "$sni" || { PARSE_ERR='REALITY 的 SNI 必须是合法域名'; return 1; }
        [[ $pbk =~ ^[A-Za-z0-9_-]{43}$ ]] || { PARSE_ERR='REALITY 公钥 pbk 须为 43 个 Base64URL 字符'; return 1; }
        [[ -z $sid ]] || valid_short_id "$sid" || { PARSE_ERR='sid 须为 2–16 位十六进制字符，位数须为偶数'; return 1; }
        [[ -n $fp ]] || fp=chrome
        case $fp in
            chrome|firefox|safari|ios|android|edge|360|qq|random|randomized|randomizednoalpn) ;;
            *) PARSE_ERR='REALITY 的指纹不受支持'; return 1 ;;
        esac
        [[ -z $pqv ]] || valid_raw_key "$pqv" 1952 || {
            PARSE_ERR='pqv 须为完整的 ML-DSA-65 公钥（2603 个字符），请重新复制链接'; return 1;
        }
        stream=$(jq -cn --arg sni "$sni" --arg pbk "$pbk" --arg sid "$sid" --arg fp "$fp" --arg spx "${spx:-/}" --arg pqv "$pqv" \
            '{method:"raw", security:"reality",
              realitySettings:({serverName:$sni, publicKey:$pbk, fingerprint:$fp, spiderX:$spx}
                + (if $sid == "" then {} else {shortId:$sid} end)
                + (if $pqv == "" then {} else {mldsa65Verify:$pqv} end))}')
    else
        stream='{"method":"raw"}'
    fi
    safe_remote_target "$PARSED_HOST" "$PARSED_PORT" || return 1
    if [[ $security != reality && $encryption == none ]]; then
        local key
        if key=$(ip_key "$PARSED_HOST"); then
            # Loopback and link-local endpoints have already been excluded by safe_remote_target.
            case $key in
                v4:10.*|v4:172.1[6-9].*|v4:172.2[0-9].*|v4:172.3[01].*|v4:192.168.*|v6:f[cd]??:*) ;;
                *) PARSE_ERR='公网 IP 的 VLESS 落地需要 REALITY 或 VLESS-ENC'; return 1 ;;
            esac
        fi
    fi
    PARSED_KIND=vless
    PARSED_LABEL=$(uri_decode "$frag" 2>/dev/null || true)
    PARSED_LABEL=${PARSED_LABEL//[[:cntrl:]]/}
    [[ -n $PARSED_LABEL ]] || PARSED_LABEL='VLESS 落地'
    PARSED_OUTBOUND_JSON=$(jq -cn --arg h "$PARSED_HOST" --argjson p "$PARSED_PORT" --rawfile id <(printf '%s' "$id") --arg enc "$encryption" \
        --arg flow "$flow" --argjson stream "$stream" \
        '{protocol:"vless",
          settings:({address:$h, port:$p, id:$id, encryption:$enc}
            + (if $flow == "" then {} else {flow:$flow} end)),
          streamSettings:$stream}')
}

parse_landing_link() {
    PARSED_OUTBOUND_JSON='' PARSED_HOST='' PARSED_PORT='' PARSED_KIND='' PARSED_LABEL='' PARSE_ERR=''
    local link
    # Trim pasted whitespace at the edges without altering credentials inside.
    link=$1
    link=${link#"${link%%[![:space:]]*}"}
    link=${link%"${link##*[![:space:]]}"}
    [[ ${#link} -le 16384 && $link != *[[:cntrl:]]* ]] || { PARSE_ERR='链接过长或含控制字符'; return 1; }
    case $link in
        ss://*) parse_ss_link "$link" ;;
        vless://*) parse_vless_link "$link" ;;
        *) PARSE_ERR='只支持 ss:// 或 vless:// 链接'; return 1 ;;
    esac
}

next_landing_index() {
    jq '[.landings[].tag | ltrimstr("landing") | tonumber] | (max // 0) + 1' "$DRAFT"
}

ld_build() {
    local n i tag
    n=$(jq '.landings | length' "$DRAFT")
    ui_page '出口'
    ui_hint $'默认节点从本机直出。\n每个落地另有分享链接，使用该链接的流量从落地服务器出站。'
    ui_blank
    KEY_W=$(jq '[1, (.landings[].tag | ltrimstr("landing") | length)] | max' "$DRAFT")
    ui_item '' '直出' '本机' '默认出口'
    for (( i = 0; i < n; i++ )); do
        tag=$(jq -r ".landings[$i].tag" "$DRAFT")
        tui_item "${tag#landing}" "$(landing_label "$tag")" \
            "$(jq -r ".landings[$i] | \"\(.kind | ascii_upcase) \(if (.host | contains(\":\")) then \"[\(.host)]\" else .host end):\(.port)\"" "$DRAFT")" \
            "$(jq -r ".landings[$i].label // \"\"" "$DRAFT")" '回车后确认删除。'
    done
    ui_blank
    tui_item a '添加落地' '' 'ss:// 或 vless:// 链接' '支持 ss:// 和 vless://（TCP、REALITY、VLESS-ENC）。'
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
    if (( n > 0 )); then TUI_FOOT_PLAIN='a 添加落地   落地编号 删除   回车 返回'
    else TUI_FOOT_PLAIN='a 添加落地   回车 返回'; fi
}

confirm_landing_add() {
    local k answer saved_tty=''
    if input_is_tty; then saved_tty=$(stty -g <&"$INPUT_FD" 2>/dev/null || true); fi
    # Parse has already succeeded. Present details before any draft mutation.
    while :; do
        ui_page '核对落地节点' '尚未保存'
        ui_kv '名称' "$PARSED_LABEL"
        ui_kv '类型' "${PARSED_KIND^^}"
        ui_kv '地址' "$(uri_host "$PARSED_HOST")"
        ui_kv '端口' "$PARSED_PORT"
        if [[ $PARSED_KIND == ss ]]; then
            ui_kv '加密方式' "$(jq -r '.settings.method // "unknown"' <<< "$PARSED_OUTBOUND_JSON")"
        else
            local encryption security
            encryption=$(jq -r '.settings.encryption // "none"' <<< "$PARSED_OUTBOUND_JSON")
            security=$(jq -r '.streamSettings.security // "none"' <<< "$PARSED_OUTBOUND_JSON")
            if [[ $security == reality ]]; then
                if [[ $encryption == none ]]; then ui_kv '安全类型' 'REALITY'
                else ui_kv '安全类型' 'REALITY + VLESS-ENC'; fi
                ui_kv 'SNI' "$(jq -r '.streamSettings.realitySettings.serverName // ""' <<< "$PARSED_OUTBOUND_JSON")"
                if jq -e '.streamSettings.realitySettings.mldsa65Verify' <<< "$PARSED_OUTBOUND_JSON" >/dev/null; then
                    ui_kv '附加验证' 'ML-DSA-65'
                fi
            elif [[ $encryption != none ]]; then
                ui_kv '安全类型' 'VLESS-ENC'
            else
                ui_kv '安全类型' '明文 VLESS'
                ui_note '仅适用于受信专网。使用域名时，须由 Xray 识别为私有域名。'
            fi
        fi
        ui_blank
        ui_hint '确认后加入草稿，返回预览页应用后生效。'
        if (( TUI && UI_W >= 40 && UI_H >= 12 )); then
            ui_footer '回车 确认添加   Esc 取消'
            tty_paste_marks on
            ui_flush
            [[ -z $saved_tty ]] || tty_echo -echo
            tui_cursor off
            while :; do
                tui_read_key k
                case $k in ENTER|ESC|q|Q|n|N|RESIZE|b|B) break ;; esac
            done
            [[ -z $saved_tty ]] || tty_echo "$saved_tty"
            tui_cursor on
            case $k in
                ENTER) return 0 ;;
                ESC|q|Q|n|N) return 1 ;;
                RESIZE) ui_measure ;;
                b|B) go_home_if_b b || true ;;
            esac
            continue
        fi
        ui_rule
        read_line '按回车确认添加，q/Esc 或 n 取消：' answer '' numeric || return 1
        case $answer in
            ''|y|Y) return 0 ;;
            *) return 1 ;;
        esac
    done
}

edit_landings() {
    local n key link cur=0 tag
    while :; do
        tui_menu ld_build "$cur" ''
        cur=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        key=${TUI_IKEYS[$TUI_CUR]}
        if [[ $key == a ]]; then
            n=$(jq '.landings | length' "$DRAFT")
            if (( n >= 10 )); then TUI_MSG='最多添加 10 个落地。'; continue; fi
            INPUT_FOOT='回车 下一步   Ctrl+U 清空   Esc 取消' input_page '添加落地' '' $'粘贴 ss:// 或 vless:// 链接，按回车继续。\n下一页核对服务器地址和端口，确认后才会保存。'
            while :; do
                read_line '落地链接：' link '' link || break
                [[ -n $link ]] || break
                ui_note '正在核对链接…'
                if parse_landing_link "$link"; then
                    if confirm_landing_add; then
                        add_landing "$(normalize_link "$link")" || return 1
                        TUI_MSG='落地已加入草稿，应用修改后生效。'
                    else
                        TUI_MSG='已取消添加，草稿没有变化。'
                    fi
                    break
                fi
                ui_warn "这个链接用不了：$PARSE_ERR"
            done
        else
            tag="landing$key"
            ask_no "删除$(landing_label "$tag")（$(jq -r --arg t "$tag" '.landings[] | select(.tag == $t) | "\(if (.host | contains(":")) then "[\(.host)]" else .host end):\(.port)"' "$DRAFT")）？" || continue
            st_filter --arg t "$tag" '.landings |= map(select(.tag != $t)) | .users |= map(select(.out != $t))'
            cur=0
        fi
    done
}

normalize_landing_outbounds() {
    # Only flatten the single-endpoint shapes emitted by previous versions.
    # Leave other forms intact for Xray to validate, including extra fields.
    st_filter '
      def fields($required; $optional):
        type == "object" and (keys_unsorted as $k |
          ($required - $k | length) == 0 and ($k - ($required + $optional) | length) == 0);
      def single: type == "array" and length == 1;
      .landings |= map(
        .outbound |= (
          if .protocol == "vless" and (.settings | fields(["vnext"]; []))
              and (.settings.vnext | single)
              and (.settings.vnext[0] | fields(["address","port","users"]; []))
              and (.settings.vnext[0].users | single)
              and (.settings.vnext[0].users[0] | fields(["encryption","id"]; ["flow"])) then
            .settings = (.settings.vnext[0] as $v |
              {address:$v.address, port:$v.port, id:$v.users[0].id,
               encryption:$v.users[0].encryption}
              + (if ($v.users[0].flow // "") != "" then {flow:$v.users[0].flow} else {} end))
          elif .protocol == "shadowsocks" and (.settings | fields(["servers"]; []))
              and (.settings.servers | single)
              and (.settings.servers[0] | fields(["address","method","password","port"]; [])) then
            .settings = (.settings.servers[0] |
              {address, port, method, password})
          else . end
          | if .streamSettings.network? != null and .streamSettings.method? == null then
              .streamSettings.method = .streamSettings.network
              | del(.streamSettings.network)
            else . end
        )
      )'
}

add_landing() {
    local link=$1 idx tag port=0
    idx=$(next_landing_index)
    tag="landing$idx"
    if [[ $(scheme) == ss ]]; then port=$(random_free_port) || return 1; fi
    st_filter --arg tag "$tag" --rawfile link <(printf '%s' "$link") --slurpfile ob <(printf '%s' "$PARSED_OUTBOUND_JSON") --arg kind "$PARSED_KIND" \
        --arg host "$PARSED_HOST" --argjson port "$PARSED_PORT" --arg node_label "$PARSED_LABEL" --argjson up "$port" \
        '.landings += [{tag:$tag, link:$link, outbound:$ob[0], kind:$kind, host:$host, port:$port, label:$node_label}]
         | .users += [{name:$tag, id:"", out:$tag} + (if $up > 0 then {port:$up} else {} end)]'
}

landing_label() {
    local out=$1
    if [[ $out == direct ]]; then printf '直出'
    elif [[ $out == home* ]]; then home_label "$out"
    else printf '落地%s' "${out#landing}"; fi
}
