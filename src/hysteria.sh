# Hysteria 2 on the Xray core.

# The domain and its certificate are kept here too when only REALITY uses them.
hy2_defaults() {
    st_filter '.hy2 = ({port: 443, domain: "", verify: "http", cf_token: "", obfs: 0, obfs_password: "",
        masq: "404", masq_url: "", cc: "auto"} + (.hy2 // {})) | .site = ({page: "cat", source: "", stamp: ""} + (.site // {}))' && sync_self_site
}

hy2_obfs_on() { [[ $(st .hy2.obfs) == 1 ]]; }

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
        *) printf '自动' ;;
    esac
}

hy2_summary() {
    # Scrambled traffic cannot answer a browser, so the decoy page has no part in it.
    if hy2_obfs_on; then printf 'Salamander 开，拥塞控制 %s' "$(hy2_cc_label)"
    elif self_site_on; then printf 'Salamander 关，拥塞控制 %s' "$(hy2_cc_label)"
    else printf 'Salamander 关，拥塞控制 %s\n伪装 %s' "$(hy2_cc_label)" "$(hy2_masq_label)"; fi
}

finalize_hy2() {
    local pw domain
    domain=$(st .hy2.domain)
    valid_domain "$domain" || { die 'Hysteria 2 还没有填写有效的域名。'; return 1; }
    valid_port "$(st .hy2.port)" || { die 'Hysteria 2 的端口无效。'; return 1; }
    if [[ $(st .hy2.masq) == proxy ]]; then
        valid_masq_url "$(st .hy2.masq_url)" || { die 'Hysteria 2 的伪装网址无效。'; return 1; }
    fi
    hy2_obfs_on || return 0
    pw=$(st .hy2.obfs_password)
    if [[ -z $pw ]]; then
        pw=$(rand_hex 16) && st_sets .hy2.obfs_password "$pw" || return 1
    fi
    valid_obfs_password "$pw" || { die 'Salamander 密码须为 8-64 位字母、数字或 . _ ~ -。'; return 1; }
}

# Users share their UUID with the REALITY inbound, so every landing gets a link here too.
hy2_inbound_json() {
    local listen=$1 sniff=$2 live sock='' dir=''
    if self_site_on; then sock=unix://$NGINX_RUN/h3.sock; elif web_on; then dir=$(web_live_dir); fi
    live=$(cert_live_dir "$(st .hy2.domain)")
    jq -c --arg l "$listen" --arg live "$live" --argjson sn "$sniff" --arg sock "$sock" --arg dir "$dir" '
        .hy2 as $h | {tag:"in-hy2", listen:$l, port:$h.port, protocol:"hysteria",
         settings:{version:2, clients:[.users[] | select((.port // 0) == 0) | {auth:.id, email:.name}]},
         streamSettings:{method:"hysteria", security:"tls",
            tlsSettings:{alpn:["h3"], rejectUnknownSni:true,
                certificates:[{certificateFile:($live + "/fullchain.pem"), keyFile:($live + "/key.pem")}]},
            hysteriaSettings:{version:2, masquerade:(if $sock != "" then {type:"proxy", url:$sock}
                elif $dir != "" then {type:"file", dir:$dir}
                elif $h.masq == "proxy" then {type:"proxy", url:$h.masq_url, rewriteHost:true}
                else {type:"404"} end)},
            finalmask:({quicParams:(if $h.cc == "bbr" then {congestion:"bbr"}
                    elif $h.cc == "bbr-fast" then {congestion:"bbr", bbrProfile:"aggressive"} else {} end)}
                + (if $h.obfs == 1 then {udp:[{type:"salamander", settings:{password:$h.obfs_password}}]} else {} end))}}
        + (if $sn == null then {} else {sniffing:$sn} end)' "$DRAFT"
}

# QUIC needs larger socket buffers than most systems allow. Raise the limit, never lower it.
# cat is needed: dash reads byte by byte, and these files answer only the first read.
readonly HY2_BUFFER_CMD="-+/bin/sh -c 'for f in /proc/sys/net/core/rmem_max /proc/sys/net/core/wmem_max; do v=\$\$(cat \$\$f); [ \$\$v -ge 8388608 ] || echo 8388608 2>/dev/null >\$\$f; done 2>/dev/null'"

hy2_link_query() {
    printf 'sni=%s' "$(st .hy2.domain)"
    if hy2_obfs_on; then printf '&obfs=salamander&obfs-password=%s' "$(url_encode "$(st .hy2.obfs_password)")"; fi
}

hy_build() {
    ui_page 'Hysteria 2'
    if hy2_obfs_on; then
        tui_item 1 'Salamander' '开' '把流量打乱成随机数据' '只在运营商屏蔽或限速 QUIC 时开启。'
        tui_item 2 '混淆密码' "$(st .hy2.obfs_password | grep . || printf '安装时生成')" '' '客户端须填同一个密码，已写进节点链接。'
    else
        tui_item 1 'Salamander' '关' '保持标准 HTTP/3 外观' '只在运营商屏蔽或限速 QUIC 时开启。'
        if self_site_on; then tui_item 2 '伪装响应' "$(hy2_masq_label)" '与 REALITY 相同' '两边须是同一个网站，在上一页的「伪装网页」更换。'
        else tui_item 2 '伪装响应' "$(hy2_masq_label)" '' '别人用浏览器访问时看到的内容。'; fi
    fi
    tui_item 3 '拥塞控制' "$(hy2_cc_label)" '' '自动：客户端填了带宽用 Brutal，没填用 BBR。'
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
                cur=1; ! hy2_obfs_on || cur=2
                option_page c "$cur" 'Salamander' $'把 QUIC 流量混淆成随机数据，网络屏蔽或限速 QUIC 时使用。\n开启后不再像正常网站，网络正常时建议关闭。' \
                    '关|标准 HTTP/3 外观' '开|客户端需要同样的混淆密码'
                [[ -n $c && $c != "$cur" ]] || continue
                confirm_identity_change '切换 Salamander' || continue
                if [[ $c == 2 && -z $(st .hy2.obfs_password) ]]; then st_sets .hy2.obfs_password "$(rand_hex 16)"; fi
                st_set .hy2.obfs "$(( c - 1 ))" ;;
            2) if hy2_obfs_on; then edit_obfs_password; elif self_site_on; then edit_site; else edit_masq; fi ;;
            3)
                index_of cur "$(st .hy2.cc)" auto bbr bbr-fast
                option_page c "$cur" '拥塞控制' '控制本机发送数据的节奏。' \
                    '自动|客户端填带宽用 Brutal，否则 BBR' '固定 BBR|忽略客户端填写的带宽' 'BBR 激进|抢占更多带宽，重传也更多'
                case $c in
                    1) st_sets .hy2.cc auto ;;
                    2) st_sets .hy2.cc bbr ;;
                    3) st_sets .hy2.cc bbr-fast ;;
                esac ;;
        esac
    done
}

edit_obfs_password() {
    local v cur
    cur=$(st .hy2.obfs_password)
    input_page '混淆密码' '' '客户端须使用同一个密码。' '当前' "$cur" '可以填' '8-64 位字母、数字或 . _ ~ -，输入 r 随机生成'
    while :; do
        read_line '新密码：' v "$cur" || return 0
        [[ -n $v && $v != "$cur" ]] || return 0
        [[ $v != [rR] ]] || v=$(rand_hex 16)
        if valid_obfs_password "$v"; then st_sets .hy2.obfs_password "$v"; return 0; fi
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
