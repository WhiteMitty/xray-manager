# Hysteria 2 on the Xray core.

readonly ECH_DEFAULT_NAME=www.bing.com

# The domain and its certificate are kept here too when only REALITY uses them.
hy2_defaults() {
    st_filter '.hy2 = ({port: 443, domain: "", verify: "http", cf_token: "", auth: "password", obfs: 0, obfs_password: "",
        masq: "404", masq_url: "", cc: "auto", ech: 0, ech_name: "", ech_key: ""} + (.hy2 // {})) | .site = ({page: "cat", source: "", stamp: ""} + (.site // {}))' && sync_self_site
}

# Every user has a password of its own. Installations from before that signed in with the UUID.
readonly JQ_HY2_AUTH='(if .hy2.auth == "password" then "pass" else "id" end) as $auth | .users[] | select((.port // 0) == 0) | .auth = (.[$auth] // "") | '

hy2_own_auth() { [[ $(st .hy2.auth) == password ]]; }

hy2_fill_passwords() {
    local i pw
    for i in $(jq -r '.users | to_entries[] | select((.value.port // 0) == 0 and (.value.pass // "") == "") | .key' "$DRAFT"); do
        pw=$(new_password) && st_secret ".users[$i].pass" "$pw" || { die '生成 HY2 密码失败。'; return 1; }
    done
}

# True while some node still signs in with its UUID, as every node did in earlier versions.
hy2_uses_uuid() {
    ! hy2_own_auth || jq -e 'any(.users[]; (.port // 0) == 0 and (.pass // "") != "" and .pass == .id)' "$DRAFT" >/dev/null
}

# Moves an older configuration to passwords. Its links change, so only an editor may call this.
hy2_adopt_passwords() {
    scheme_has_hy2 "$(scheme)" && hy2_uses_uuid || return 0
    st_filter '.hy2.auth = "password" | .users |= map(if .pass == .id then del(.pass) else . end)' && hy2_fill_passwords
}

valid_hy2_password() { [[ $1 =~ ^[A-Za-z0-9._~-]{16,64}$ ]]; }

# 1 is Salamander, 2 is Gecko. Gecko also splits the handshake and shares the password setting.
hy2_obfs_on() { [[ $(st .hy2.obfs) == [12] ]]; }

hy2_obfs_label() { case $(st .hy2.obfs) in 1) printf 'Salamander' ;; 2) printf 'Gecko' ;; *) printf '关' ;; esac; }

# ECH hides the domain in the handshake. Scrambled traffic shows no handshake, so it has no use for it.
hy2_ech_on() { [[ $(st '.hy2.ech // 0') == 1 ]] && ! hy2_obfs_on; }

# The server key is two length-prefixed fields: a private key of 32 bytes, then the public part for clients.
ech_public() { base64 -d <<< "$1" 2>/dev/null | tail -c +35 | base64 -w 0; }

valid_ech_key() {
    (( ${#1} >= 100 && ${#1} <= 512 )) && [[ $1 =~ ^AC[A-D][A-Za-z0-9+/]+=*$ && $(ech_public "$1") =~ ^A[A-Za-z0-9+/]{2}[+]DQ[A-Za-z0-9+/]+=*$ ]]
}

finalize_ech() {
    local key
    hy2_ech_on || return 0
    key=$(st .hy2.ech_key)
    if [[ -z $key ]]; then
        key=$(timeout -k 2 15 "$1" tls ech --serverName "$(st .hy2.ech_name)" 2>/dev/null | awk '/ECH server keys:/{getline; print; exit}') && st_secret .hy2.ech_key "$key" ||
            { die '生成 ECH 密钥失败。' '请关闭 ECH 后重试。'; return 1; }
    fi
    valid_ech_key "$key" || { die 'ECH 密钥无效。' '请关闭 ECH 后重试。'; return 1; }
}

valid_obfs_password() { [[ $1 =~ ^[A-Za-z0-9._~-]{8,64}$ ]]; }

valid_masq_url() {
    local rest port
    [[ ${#1} -le 200 && $1 =~ ^https://([A-Za-z0-9.-]+)(:([0-9]{1,5}))?(/[A-Za-z0-9._~/%-]*)?$ ]] || return 1
    rest=${BASH_REMATCH[1]} port=${BASH_REMATCH[3]:-443}
    valid_domain "$rest" && valid_port "$port"
}

hy2_masq_label() {
    if web_on; then printf '%s' "$(web_page_label "$(web_page)")"
    elif [[ $(st .hy2.masq) == proxy ]]; then printf '转发 %s' "$(st .hy2.masq_url)"
    else printf '返回 404'; fi
}

hy2_cc_label() {
    case $(st .hy2.cc) in
        bbr) printf '固定 BBR' ;;
        bbr-fast) printf 'BBR 激进' ;;
        brutal-flat) printf 'Brutal 限速' ;;
        *) printf '自动' ;;
    esac
}

hy2_summary() {
    ! hy2_uses_uuid || printf '密码沿用 UUID，'
    # Scrambled traffic cannot answer a browser, so the decoy page has no part in it.
    if hy2_obfs_on; then printf '混淆 %s，拥塞控制 %s' "$(hy2_obfs_label)" "$(hy2_cc_label)"
    else
        printf '混淆 关，拥塞控制 %s' "$(hy2_cc_label)"
        if hy2_ech_on; then printf '，ECH %s' "$(st .hy2.ech_name)"; fi
        self_site_on || printf '\n伪装 %s' "$(hy2_masq_label)"
    fi
}

finalize_hy2() {
    local pw domain xray=$1
    domain=$(st .hy2.domain)
    valid_domain "$domain" || { die 'Hysteria 2 还没有填写有效的域名。'; return 1; }
    valid_port "$(st .hy2.port)" || { die 'Hysteria 2 的端口无效。'; return 1; }
    if [[ $(st .hy2.masq) == proxy ]]; then
        valid_masq_url "$(st .hy2.masq_url)" || { die 'Hysteria 2 的伪装网址无效。'; return 1; }
    fi
    if hy2_own_auth; then
        hy2_fill_passwords || return 1
        jq -e '[.users[] | select((.port // 0) == 0) | .pass] | all(.[]; test("^[A-Za-z0-9._~-]{16,64}$")) and length == (unique | length)' "$DRAFT" >/dev/null ||
            { die 'HY2 密码无效或有重复，请在「Hysteria 2 → 认证密码」更换。'; return 1; }
    fi
    finalize_ech "$xray" || return 1
    hy2_obfs_on || return 0
    pw=$(st .hy2.obfs_password)
    if [[ -z $pw ]]; then
        pw=$(new_password) && st_secret .hy2.obfs_password "$pw" || return 1
    fi
    valid_obfs_password "$pw" || { die '混淆密码须为 8-64 位字母、数字或 . _ ~ -。'; return 1; }
}

# The same users as in the REALITY inbound, so every landing gets a link here too.
hy2_inbound_json() {
    local listen=$1 sniff=$2 live sock='' dir='' ech=''
    if self_site_on; then sock=unix://$NGINX_RUN/h3.sock; elif web_on; then dir=$(web_live_dir); fi
    if hy2_ech_on; then ech=1; fi
    live=$(cert_live_dir "$(st .hy2.domain)")
    jq -c --arg l "$listen" --arg live "$live" --argjson sn "$sniff" --arg sock "$sock" --arg dir "$dir" --arg ech "$ech" '
        .hy2 as $h | {tag:"in-hy2", listen:$l, port:$h.port, protocol:"hysteria",
         settings:{version:2, clients:['"$JQ_HY2_AUTH"'{auth, email:.name}]},
         streamSettings:{method:"hysteria", security:"tls",
            tlsSettings:({alpn:["h3"], rejectUnknownSni:true,
                certificates:[{certificateFile:($live + "/fullchain.pem"), keyFile:($live + "/key.pem")}]}
                + (if $ech == "" then {} else {echServerKeys:$h.ech_key} end)),
            hysteriaSettings:{version:2, masquerade:(if $sock != "" then {type:"proxy", url:$sock}
                elif $dir != "" then {type:"file", dir:$dir}
                elif $h.masq == "proxy" then {type:"proxy", url:$h.masq_url, rewriteHost:true}
                else {type:"404"} end)},
            finalmask:({quicParams:(if $h.cc == "bbr" then {congestion:"bbr"}
                    elif $h.cc == "bbr-fast" then {congestion:"bbr", bbrProfile:"aggressive"}
                    elif $h.cc == "brutal-flat" then {brutalDisableLossCompensation:true} else {} end)}
                + (if $h.obfs == 1 or $h.obfs == 2 then {udp:[{type:"salamander",
                    settings:({password:$h.obfs_password} + (if $h.obfs == 2 then {packetSize:"512-1200"} else {} end))}]} else {} end))}}
        + (if $sn == null then {} else {sniffing:$sn} end)' "$DRAFT"
}

# QUIC needs larger socket buffers than most systems allow. Raise the limit, never lower it.
# cat is needed: dash reads byte by byte, and these files answer only the first read.
readonly HY2_BUFFER_CMD="-+/bin/sh -c 'for f in /proc/sys/net/core/rmem_max /proc/sys/net/core/wmem_max; do v=\$\$(cat \$\$f); [ \$\$v -ge 8388608 ] || echo 8388608 2>/dev/null >\$\$f; done 2>/dev/null'"

hy2_link_query() {
    printf 'sni=%s' "$(st .hy2.domain)"
    if hy2_obfs_on; then printf '&obfs=%s&obfs-password=%s' "$(hy2_obfs_label | tr '[:upper:]' '[:lower:]')" "$(url_encode "$(st .hy2.obfs_password)")"; fi
    if hy2_ech_on; then printf '&ech=%s' "$(url_encode "$(ech_public "$(st .hy2.ech_key)")")"; fi
}

hy2_auth_label() {
    if ! hy2_own_auth || jq -e 'any(.users[]; .name == "direct" and (.id // "") != "" and .pass == .id)' "$DRAFT" >/dev/null; then printf '沿用 UUID'
    elif [[ -z $(jq -r '.users[] | select(.name == "direct") | .pass // ""' "$DRAFT") ]]; then printf '安装时生成'
    else jq -r '.users[] | select(.name == "direct") | .pass' "$DRAFT"; fi
}

edit_hy2_password() {
    local c v cur
    option_page c 0 '认证密码' '改了以后，客户端需要重新导入 HY2 链接。' \
        '全部换新|每个节点重新生成 32 位随机密码' '自己填写|只改直出节点'
    case $c in
        1) confirm_identity_change '更换全部 HY2 密码' || return 0
            st_filter '.users |= map(del(.pass))' && hy2_fill_passwords && TUI_MSG='已生成新密码，应用修改后生效。' ;;
        2) cur=$(jq -r '.users[] | select(.name == "direct") | .pass // ""' "$DRAFT")
            input_page '认证密码' '直出节点' '' '当前' "${cur:-安装时生成}" '可以填' '16-64 位字母、数字或 . _ ~ -，输入 r 随机生成'
            while :; do
                read_line '新密码：' v '' || return 0
                [[ -n $v && $v != "$cur" ]] || return 0
                [[ $v != [rR] ]] || v=$(new_password)
                if ! valid_hy2_password "$v"; then ui_warn '须为 16-64 位字母、数字或 . _ ~ -。'
                elif jq -e --rawfile v <(printf '%s' "$v") 'any(.users[]; .pass == $v)' "$DRAFT" >/dev/null; then ui_warn '其他节点已在用这个密码。'
                else st_secret '(.users[] | select(.name == "direct") | .pass)' "$v"; return; fi
            done ;;
    esac
}

hy_build() {
    ui_page 'Hysteria 2'
    if hy2_obfs_on; then
        tui_item 1 '混淆' "$(hy2_obfs_label)" '把流量打乱成随机数据' '只在运营商屏蔽或限速 QUIC 时开启。'
        tui_item 2 '混淆密码' "$(st .hy2.obfs_password | grep . || printf '安装时生成')" '' '客户端须填同一个密码，已写进节点链接。'
    else
        tui_item 1 '混淆' '关' '保持标准 HTTP/3 外观' '只在运营商屏蔽或限速 QUIC 时开启。'
        if self_site_on; then tui_item 2 '伪装响应' "$(hy2_masq_label)" '与 REALITY 相同' '两边须是同一个网站，在上一页的「伪装网页」更换。'
        else tui_item 2 '伪装响应' "$(hy2_masq_label)" '' '别人用浏览器访问时看到的内容。'; fi
    fi
    tui_item 3 '拥塞控制' "$(hy2_cc_label)" '' '客户端填了带宽时可用 Brutal，没填用 BBR。'
    tui_item 4 '认证密码' "$(hy2_auth_label)" '' '每个节点各有一个密码，不与 REALITY 共用。'
    hy2_obfs_on || tui_item 5 'ECH' "$(if hy2_ech_on; then printf '开  外层域名 %s' "$(st .hy2.ech_name)"; else printf '关'; fi)" '' '加密握手里的域名，别人只看到外层域名。'
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 修改   Esc 返回'
}

edit_hy2() {
    local c cur sel=0
    while :; do
        tui_menu hy_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        case ${TUI_IKEYS[$TUI_CUR]} in
            1)
                cur=$(( $(st '.hy2.obfs // 0') + 1 ))
                option_page c "$cur" '混淆' $'网络屏蔽或限速 QUIC 时使用，客户端须支持同一种混淆。\n开启后不再像正常网站，网络正常时建议关闭。' \
                    '关|标准 HTTP/3 外观' 'Salamander|打乱成随机数据，多数客户端支持' 'Gecko|再打散握手包，实验性，支持的客户端少'
                [[ -n $c && $c != "$cur" ]] || continue
                confirm_identity_change '切换混淆' || continue
                if [[ $c != 1 && -z $(st .hy2.obfs_password) ]]; then st_secret .hy2.obfs_password "$(new_password)"; fi
                st_set .hy2.obfs "$(( c - 1 ))"
                (( c == 1 )) || [[ $(st '.hy2.ech // 0') != 1 ]] || st_set .hy2.ech 0 ;;
            2) if hy2_obfs_on; then edit_obfs_password; elif self_site_on; then edit_site; else edit_masq; fi ;;
            3)
                index_of cur "$(st .hy2.cc)" auto brutal-flat bbr bbr-fast
                option_page c "$cur" '拥塞控制' $'控制本机发送数据的节奏。\n前两项由客户端填写的下行带宽决定速度，没填时都用 BBR。' \
                    '自动|Brutal，丢包时提速最多 25% 来抵消' 'Brutal 限速|丢包时不额外提速，不超过填写的带宽' \
                    '固定 BBR|忽略客户端填写的带宽' 'BBR 激进|抢占更多带宽，重传也更多'
                case $c in
                    1) st_sets .hy2.cc auto ;;
                    2) st_sets .hy2.cc brutal-flat ;;
                    3) st_sets .hy2.cc bbr ;;
                    4) st_sets .hy2.cc bbr-fast ;;
                esac ;;
            4) edit_hy2_password ;;
            5) edit_ech ;;
        esac
    done
}

edit_ech() {
    local c v cur=1 name hint
    ! hy2_ech_on || cur=2
    hint=$'加密握手里的域名，别人只看到外层域名。公钥写在链接里，\n不用查 DNS。不支持 ECH 的客户端仍可连接，但不会隐藏域名。'
    [[ $(scheme) != reality-hy2 ]] || hint+=$'\nREALITY 节点仍会露出同一个域名，同时使用时作用有限。'
    option_page c "$cur" 'ECH' "$hint" '关|标准握手' '开|隐藏域名，可设置外层域名'
    case $c in
        1) [[ $cur == 2 ]] || return 0
            ask_no '关闭 ECH？带 ech 参数的旧链接会连不上。' || return 0
            st_filter '.hy2 += {ech: 0, ech_key: ""}' ;;
        2) name=$(st .hy2.ech_name); [[ -n $name ]] || name=$ECH_DEFAULT_NAME
            input_page 'ECH' '外层域名' $'别人能看到的域名，填一个常见网站，不要填自己的域名。\n更换后，带 ech 参数的旧链接会连不上。' '当前' "$name"
            while :; do
                read_line '外层域名：' v "$name" || return 0
                v=${v,,}
                if ! valid_domain "$v"; then ui_warn '域名格式不正确。'
                elif [[ $v == "$(st .hy2.domain)" ]]; then ui_warn '不能填自己的域名。'
                elif [[ $cur == 2 && $v == "$name" ]]; then return 0
                else st_filter --arg n "$v" '.hy2 += {ech: 1, ech_name: $n, ech_key: ""}'; return; fi
            done ;;
    esac
}

edit_obfs_password() {
    local v cur
    cur=$(st .hy2.obfs_password)
    input_page '混淆密码' '' '客户端须使用同一个密码。' '当前' "$cur" '可以填' '8-64 位字母、数字或 . _ ~ -，输入 r 随机生成'
    while :; do
        read_line '新密码：' v "$cur" || return 0
        [[ -n $v && $v != "$cur" ]] || return 0
        [[ $v != [rR] ]] || v=$(new_password)
        if valid_obfs_password "$v"; then st_secret .hy2.obfs_password "$v"; return 0; fi
        ui_warn '须为 8-64 位字母、数字或 . _ ~ -。'
    done
}

edit_masq() {
    local c v cur=1 url
    case $(st .hy2.masq) in site) cur=2 ;; proxy) cur=3 ;; esac
    option_page c "$cur" '伪装响应' '没有通过认证的 HTTP/3 请求会得到这个响应。' \
        '返回 404|最简单，像一个空网站' '伪装网页|三个模板，或自己的 HTML' '转发网站|显示指定网站的内容'
    [[ -n $c ]] || return 0
    if [[ $c == 1 ]]; then st_sets .hy2.masq 404; return 0; fi
    if [[ $c == 2 ]]; then st_sets .hy2.masq site; edit_site; return 0; fi
    url=$(st .hy2.masq_url)
    input_page '伪装响应' '转发网站' '填写 https:// 开头的网址，本机须能访问。' '当前' "${url:-未填写}"
    while :; do
        read_line '网址：' v "$url" || return 0
        [[ -n $v ]] || return 0
        if valid_masq_url "$v"; then st_filter --arg u "$v" '.hy2.masq = "proxy" | .hy2.masq_url = $u'; return 0; fi
        ui_warn '网址格式不正确，例如 https://www.example.com/。'
    done
}
