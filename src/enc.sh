# VLESS Encryption.

verify_mlkem_pair() {
    local xray=$1 private=$2 public=$3 server_port client_port uuid version closed answer cfg
    loopback_ports server_port client_port || return 1
    uuid=$(new_uuid) && [[ -n $uuid ]] || return 1
    version=$(xray_version_of "$xray") || return 1
    closed=$(block_outbound_json "$version" closed) && answer=$(block_outbound_json "$version" answer http) || return 1
    cfg=$(jq -cn --rawfile seed <(printf '%s' "$private") --arg pub "$public" --arg id "$uuid" \
        --argjson c "$client_port" --argjson s "$server_port" --argjson closed "$closed" --argjson answer "$answer" '{
        log:{loglevel:"none"},
        inbounds:[
            {tag:"probe",listen:"127.0.0.1",port:$c,protocol:"tunnel",settings:{address:"127.0.0.1",port:80,network:"tcp"}},
            {tag:"verify",listen:"127.0.0.1",port:$s,protocol:"vless",
             settings:{clients:[{id:$id}],decryption:("mlkem768x25519plus.native.0s."+$seed)}}],
        outbounds:[
            $closed,
            {tag:"link",protocol:"vless",settings:{address:"127.0.0.1",port:$s,id:$id,
             encryption:("mlkem768x25519plus.native.1rtt."+$pub)}},
            $answer],
        routing:{rules:[
            {type:"field",inboundTag:["probe"],outboundTag:"link"},
            {type:"field",inboundTag:["verify"],outboundTag:"answer"}]}}') || return 1
    loopback_handshake "$xray" "$cfg" "$server_port" "$client_port" 5
}

valid_vless_encryption() {
    local value=$1 segment bytes padding='' keys=0
    [[ $value == none ]] && return 0
    local -a parts=()
    IFS=. read -r -a parts <<< "$value"
    (( ${#parts[@]} >= 4 )) || return 1
    [[ ${parts[0]} == mlkem768x25519plus && ${parts[1]} =~ ^(native|xorpub|random)$ && ${parts[2]} =~ ^(0rtt|1rtt)$ && $value != *. ]] || return 1
    for segment in "${parts[@]:3}"; do
        [[ -n $segment ]] || return 1
        if (( ${#segment} < 20 )); then
            (( keys == 0 )) || return 1
            padding+=${padding:+.}$segment
        else
            [[ $segment =~ ^[A-Za-z0-9_-]+$ ]] || return 1
            bytes=$(b64_decode_relaxed "$segment" 1 | wc -c) || return 1
            [[ $bytes == 32 || $bytes == 1184 ]] || return 1
            keys=$((keys + 1))
        fi
    done
    (( keys > 0 )) || return 1
    [[ -z $padding ]] || valid_padding "$padding"
}

normalize_enc_auth() {
    local auth seed
    auth=$(st .enc.auth) || return 1
    [[ -z $auth ]] || return 0
    seed=$(st .enc.server_key) || return 1
    auth=x25519
    if valid_raw_key "$seed" 64; then auth=mlkem768; fi
    st_sets .enc.auth "$auth"
}

needs_enc_keys() {
    local s
    s=$(scheme)
    scheme_has_enc_inbound "$s" && return 0
    [[ $s == reality-xhttp && $(st .xhttp.enc) == 1 ]]
}

enc_padding_preset() {
    case $1:$2 in
        gentle:client) printf '100-96-768.60-0-80.40-0-1600' ;;
        gentle:server) printf '100-128-1024.70-0-96.45-0-2048' ;;
        aggressive:client) printf '100-128-1024.75-0-96.55-0-2400.35-24-320' ;;
        aggressive:server) printf '100-160-1536.80-0-128.60-0-3200.40-32-480' ;;
        *) printf '' ;;
    esac
}

enc_string() {
    local side=$1 pad mid key
    case $(st .enc.pad) in
        off) pad='' ;;
        custom) if [[ $side == server ]]; then pad=$(st .enc.pad_server); else pad=$(st .enc.pad_client); fi ;;
        *) pad=$(enc_padding_preset "$(st .enc.pad)" "$side") ;;
    esac
    if [[ $side == server ]]; then mid=$(st .enc.ticket); key=$(st .enc.server_key)
    else mid=$(st .enc.rtt); key=$(st .enc.client_key); fi
    if [[ -n $pad ]]; then
        printf 'mlkem768x25519plus.%s.%s.%s.%s' "$(st .enc.shape)" "$mid" "$pad" "$key"
    else
        printf 'mlkem768x25519plus.%s.%s.%s' "$(st .enc.shape)" "$mid" "$key"
    fi
}

valid_enc_ticket() {
    [[ $1 =~ ^([0-9]{1,5})(-([0-9]{1,5}))?$ ]] || return 1
    local lo=${BASH_REMATCH[1]} hi=${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}
    (( 10#$lo <= 10#$hi && 10#$hi <= 86400 ))
}

valid_padding() {
    local p=$1 seg idx=0 prob min max total=0
    [[ $p =~ ^[0-9]+-[0-9]+-[0-9]+(\.[0-9]+-[0-9]+-[0-9]+)*$ ]] || return 1
    local -a segs=()
    IFS=. read -r -a segs <<< "$p"
    for seg in "${segs[@]}"; do
        [[ $seg =~ ^([0-9]{1,3})-([0-9]{1,5})-([0-9]{1,5})$ ]] || return 1
        prob=$(( 10#${BASH_REMATCH[1]} )); min=$(( 10#${BASH_REMATCH[2]} )); max=$(( 10#${BASH_REMATCH[3]} ))
        (( prob <= 100 && max >= min )) || return 1
        if (( idx == 0 )); then (( prob == 100 && min >= 35 && max >= 35 )) || return 1; fi
        if (( idx % 2 == 0 )); then total=$(( total + max )); fi
        idx=$(( idx + 1 ))
    done
    # Xray ParsePadding permits 18 + 65535 bytes across length segments.
    (( total <= 65553 ))
}

auth_label() {
    case $1 in mlkem768) printf 'ML-KEM-768' ;; mldsa65) printf 'ML-DSA-65' ;; *) printf 'X25519' ;; esac
}

pad_label() {
    case $1 in
        gentle) printf '温和' ;; aggressive) printf '激进' ;; custom) printf '自定义' ;; *) printf '核心默认' ;;
    esac
}

enc_summary() {
    printf '%s，%s' "$(rtt_label "$(st .enc.rtt)")" "$(auth_label "$(st .enc.auth)")"
}

enc_detail() {
    local v
    v="外观 $(st .enc.shape)"
    [[ $(st .enc.pad) == off ]] || v+="，$(pad_label "$(st .enc.pad)")填充"
    printf '%s' "$v"
}

ec_build() {
    ui_page 'VLESS-ENC 参数'
    tui_item 1 '握手方式' "$(rtt_label "$(st .enc.rtt)")" '' '0-RTT 可复用票据。1-RTT 每次完整握手。'
    tui_item 2 '认证方式' "$(auth_label "$(st .enc.auth)")" '' 'X25519 密钥短。ML-KEM-768 抗量子，公钥较长。'
    tui_item 3 '握手外观' "$(st .enc.shape)" '' '握手数据在网络上看起来的样子。'
    tui_item 4 '填充' "$(pad_label "$(st .enc.pad)")" '' '在握手数据里加入随机长度的填充。'
    tui_item 5 '票据有效期' "$(st .enc.ticket | tr -d s) 秒" '只影响服务端' '0-RTT 会话票据在服务端保留多久。'
    tui_item 6 '导入密钥对' '' '复用已有配置' '可输入原始密钥对，或成对粘贴 decryption 和 encryption。'
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 修改   Esc 返回'
}

edit_encp() {
    local v cur sel=0 auth
    local -a baseline
    while :; do
        tui_menu ec_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        case ${TUI_IKEYS[$TUI_CUR]} in
            1)
                cur=1; [[ $(st .enc.rtt) != 1rtt ]] || cur=2
                option_page v "$cur" '握手方式' '0-RTT 使用旧票据时，服务端重启后可能暂时连不上。重启客户端核心可重新握手。' '0-RTT|复用会话票据，重连更快' '1-RTT|每次都完整握手'
                [[ -n $v && $v != "$cur" ]] || continue
                confirm_identity_change '修改握手方式' || continue
                if [[ $v == 1 ]]; then st_sets .enc.rtt 0rtt; else st_sets .enc.rtt 1rtt; fi ;;
            2)
                cur=1; [[ $(st .enc.auth) != mlkem768 ]] || cur=2
                option_page v "$cur" '认证方式' '修改现有方案时，改回原认证方式可恢复原密钥。' 'X25519|密钥较短' 'ML-KEM-768|抗量子，公钥较长'
                [[ -n $v && $v != "$cur" ]] || continue
                confirm_identity_change '切换 VLESS-ENC 认证方式' || continue
                if [[ $v == 1 ]]; then auth=x25519; else auth=mlkem768; fi
                baseline=(--argjson base '[]')
                if [[ $MODE == modify && -f $STAGE/pv-base.json ]]; then baseline=(--slurpfile base "$STAGE/pv-base.json"); fi
                st_filter --arg auth "$auth" "${baseline[@]}" '
                    (if $base[0].enc.auth == $auth then $base[0].enc else {} end) as $old
                    | .enc += {auth:$auth, server_key:($old.server_key // ""), client_key:($old.client_key // "")}' || return 1 ;;
            3)
                index_of cur "$(st .enc.shape)" random xorpub native
                option_page v "$cur" '握手外观' '握手数据在网络上看起来的样子。' \
                    'random|全部看起来是随机字节，推荐' 'xorpub|公钥部分做混淆' 'native|不做处理'
                [[ -n $v && $v != "$cur" ]] || continue
                confirm_identity_change '修改握手外观' || continue
                case $v in 1) st_sets .enc.shape random ;; 2) st_sets .enc.shape xorpub ;; 3) st_sets .enc.shape native ;; esac ;;
            4) edit_padding ;;
            5)
                input_page '票据有效期' '' '0 关闭票据。600 表示 300–600 秒，也可填 100-600 指定范围。' \
                    '当前' "$(st .enc.ticket | tr -d s) 秒"
                while :; do
                    read_line '新有效期（回车保留）：' v '' numeric || break
                    [[ -n $v ]] || break
                    if ! valid_enc_ticket "$v"; then ui_warn '请输入 0–86400 秒，或从小到大的范围。'; continue; fi
                    st_sets .enc.ticket "${v}s" || return 1
                    break
                done ;;
            6) edit_keypair enc ;;
        esac
    done
}

edit_padding() {
    local c p q cur mode old_p old_q side label prev value
    mode=$(st .enc.pad) || return 1
    index_of cur "$mode" off gentle aggressive custom
    option_page c "$cur" '填充' '在握手数据里加入随机长度的填充，让流量特征更不明显。' \
        '核心默认|不额外设置' '温和|填充较少' '激进|填充较多，开销稍大' '自定义|分别填写客户端和服务端规则'
    [[ -n $c ]] || return 0
    if [[ $c == "$cur" && $c != 4 ]]; then return 0; fi
    confirm_identity_change '修改填充' || return 0
    case $c in
        1) st_sets .enc.pad off ;;
        2) st_sets .enc.pad gentle ;;
        3) st_sets .enc.pad aggressive ;;
        4)
            if [[ $mode == custom ]]; then
                old_p=$(st .enc.pad_client) && old_q=$(st .enc.pad_server) || return 1
            else
                old_p=$(enc_padding_preset "$mode" client); old_q=$(enc_padding_preset "$mode" server)
            fi
            input_page '填充' '自定义' $'例如 100-96-768.60-0-80。首段概率须为 100，最小长度至少 35 字节。\n回车保留当前规则，输入 - 恢复核心默认值。' \
                '客户端' "${old_p:-核心默认}" '服务端' "${old_q:-核心默认}"
            for side in client server; do
                if [[ $side == client ]]; then label=客户端; prev=$old_p; else label=服务端; prev=$old_q; fi
                while :; do
                    read_line "${label}规则：" value '' numeric || return 0
                    [[ -n $value ]] || { value=$prev; break; }
                    [[ $value != - ]] || { value=''; break; }
                    valid_padding "$value" && break
                    ui_warn '填充规则格式有误。'
                done
                if [[ $side == client ]]; then p=$value; else q=$value; fi
            done
            [[ $p != "$old_p" || $q != "$old_q" ]] || return 0
            st_filter --arg p "$p" --arg q "$q" '.enc.pad = (if $p == "" and $q == "" then "off" else "custom" end)
                | .enc.pad_client = $p | .enc.pad_server = $q' ;;
    esac
}
