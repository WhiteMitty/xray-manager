# Moving to a fresh system: write every setting that shapes the nodes as plain text, and read it back.

# The text is the only source, so this table serves both directions.
# section|label|path in the settings|type|written when
# Labels are part of the format. Rename one only together with MG_FORMAT.
readonly MG_FORMAT=1
readonly MG_SPEC='基本|方案|.scheme|scheme|all
基本|节点名称|.name|name|all
基本|节点地址|-|host|host
基本|公网 IPv4|-|ipv4|v4
基本|公网 IPv6|-|ipv6|v6
基本|IPv6 链接|.net.v6_link|bool|v6link
基本|出站 IP|.outbound|enum:v4first=IPv4 优先;v6first=IPv6 优先;v4only=只用 IPv4;v6only=只用 IPv6|all
基本|BBR|.bbr|bool|all
基本|防火墙|.firewall|enum:auto=自动放行;off=手动放行|all
基本|Xray 版本|.core.xray|version|xray
基本|SS-Rust 版本|.core.ss|ssversion|ss
REALITY|端口|.reality.port|port|reality
REALITY|SNI|.reality.sni|domain|reality
REALITY|偷自己|.reality.self|bool|self
REALITY|私钥|.reality.private_key|key:32|reality
REALITY|公钥|.reality.public_key|key:32|reality
REALITY|shortId|.reality.short_ids|list|reality
REALITY|过滤方式|.reality.guard|enum:nginx=Nginx 前置;xray=Xray 内置|borrow
REALITY|单 IP 连接|.reality.conn_ip|number|nginx
REALITY|总连接数|.reality.conn_total|number|nginx
REALITY|回落限速|.reality.limit|enum:orig=严格;std=宽松;custom=自定义;off=不限速|borrow
REALITY|限速系数|.reality.limit_jitter|numbers|borrow
REALITY|限速数值|.reality.limit_custom|limits|custom
REALITY|ML-DSA-65|.reality.mldsa65|bool|borrow
REALITY|ML-DSA 私钥|.reality.mldsa65_seed|key:32|mldsa
REALITY|ML-DSA 公钥|.reality.mldsa65_verify|key:1952|mldsa
XHTTP|路径|.xhttp.path|path|xhttp
XHTTP|XMUX|.xhttp.xmux|json|single
XHTTP|VLESS 加密|.xhttp.enc|bool|single
XHTTP|上下行方向|.xhttp.split|enum:v6_up_v4_down=IPv6 上行 IPv4 下行;v4_up_v6_down=IPv4 上行 IPv6 下行|split
VLESS-ENC|端口|.enc.port|port|encport
VLESS-ENC|认证方式|.enc.auth|enum:x25519=X25519;mlkem768=ML-KEM-768|enc
VLESS-ENC|握手方式|.enc.rtt|enum:1rtt=1-RTT;0rtt=0-RTT|enc
VLESS-ENC|外观|.enc.shape|enum:random=random;xorpub=xorpub;native=native|enc
VLESS-ENC|票据有效期|.enc.ticket|ticket|enc
VLESS-ENC|填充|.enc.pad|enum:off=关;gentle=轻度;aggressive=强;custom=自定义|enc
VLESS-ENC|客户端填充|.enc.pad_client|padding|encpadc
VLESS-ENC|服务端填充|.enc.pad_server|padding|encpads
VLESS-ENC|私钥|.enc.server_key|enckey|enc
VLESS-ENC|公钥|.enc.client_key|enckey|enc
SS2022|端口|.ss.port|port|ss
SS2022|加密方式|.ss.method|enum:2022-blake3-aes-128-gcm=2022-blake3-aes-128-gcm;2022-blake3-aes-256-gcm=2022-blake3-aes-256-gcm|ss
SS2022|密码|.ss.password|secret|ss
Hysteria 2|端口|.hy2.port|port|hy2
Hysteria 2|域名|.hy2.domain|domain|hy2
Hysteria 2|证书验证|.hy2.verify|enum:http=HTTP;dns=Cloudflare API|hy2
Hysteria 2|CF Token|.hy2.cf_token|secret|dns
Hysteria 2|Salamander|.hy2.obfs|bool|never
Hysteria 2|混淆|.hy2.obfs|enum:0=关;1=Salamander;2=Gecko|hy2
Hysteria 2|混淆密码|.hy2.obfs_password|secret|obfs
Hysteria 2|拥塞控制|.hy2.cc|enum:auto=自动;brutal-flat=Brutal 限速;bbr=固定 BBR;bbr-fast=BBR 激进|hy2
Hysteria 2|ECH|.hy2.ech|bool|ech
Hysteria 2|ECH 域名|.hy2.ech_name|domain|ech
Hysteria 2|ECH 密钥|.hy2.ech_key|echkey|ech
Hysteria 2|伪装响应|.hy2.masq|enum:404=返回 404;site=伪装网页;proxy=转发网站|hy2only
Hysteria 2|转发网址|.hy2.masq_url|secret|masqurl
域名证书|域名|.hy2.domain|domain|self
域名证书|证书验证|.hy2.verify|enum:http=HTTP;dns=Cloudflare API|self
域名证书|CF Token|.hy2.cf_token|secret|selfdns
伪装网页|网页|.site.page|enum:cat=猫咪网站;drive=网盘入口;search=搜索导航;own=自己的网页|web
伪装网页|来源|.site.source|text|own
出口限制|屏蔽域名|.egress.block_domains|list|all
出口限制|大陆网站|.egress.cn|deny|all
出口限制|BT 下载|.egress.bt|deny|all
校验|格式版本|-|number|never
校验|节点指纹|-|secret|never
校验|校验码|-|secret|never'
# "ML-DSA 公钥" and "SS-Rust 版本" are the widest labels. A row stays within 80 columns.
readonly MG_LABEL_W=12 MG_VALUE_W=60

MG_ERR='' MG_SUM='' MG_MOVED=0
MG_KEYS=()
declare -A MG_VAL=() MG_PATH=() MG_TYPE=()

mg_table() {
    (( ! ${#MG_TYPE[@]} )) || return 0
    local section label path type cond
    while IFS='|' read -r section label path type cond; do
        MG_PATH["$section/$label"]=$path
        MG_TYPE["$section/$label"]=$type
    done <<< "$MG_SPEC"
}

# Besides the table: one row for every user, and one link for every landing.
mg_known() {
    [[ -z ${MG_TYPE["$1/$2"]+x} ]] || return 0
    case $1 in
        用户) [[ $2 == '直出 UUID' || $2 == '直出 密码' || $2 =~ ^UUID[1-9][0-9]{0,8}(\ 密码)?$ || $2 =~ ^落地[1-9][0-9]{0,8}\ (UUID|端口|密码)$ || $2 =~ ^内网[1-9][0-9]{0,8}\ (UUID|密码)$ ]] ;;
        落地) [[ $2 =~ ^落地[1-9][0-9]{0,8}\ 链接$ ]] ;;
        反向代理) [[ $2 =~ ^内网[1-9][0-9]{0,8}\ (名称|隧道|访问|范围|映射)$ ]] ;;
        *) return 1 ;;
    esac
}

mg_wanted() {
    local s
    s=$(scheme)
    case $1 in
        all) return 0 ;;
        host) ! scheme_is_split "$s" && [[ -n $(st .net.host) ]] ;;
        v4) [[ -n $(st .net.v4) ]] ;;
        v6) [[ -n $(st .net.v6) ]] ;;
        v6link) ! scheme_is_split "$s" && can_attach_v6_link ;;
        xray) needs_xray ;;
        ss) scheme_has_ss "$s" ;;
        reality) scheme_has_reality "$s" ;;
        borrow) scheme_has_reality "$s" && ! self_site_on ;;
        nginx) needs_nginx ;;
        self) self_site_on && ! scheme_has_hy2 "$s" ;;
        selfdns) self_site_on && ! scheme_has_hy2 "$s" && [[ -n $(st .hy2.cf_token) ]] ;;
        custom) scheme_has_reality "$s" && [[ $(st .reality.limit) == custom ]] ;;
        mldsa) scheme_has_reality "$s" && ! self_site_on && [[ -n $(st .reality.mldsa65_seed) ]] ;;
        xhttp) [[ $(scheme_transport "$s") == xhttp ]] ;;
        single) [[ $s == reality-xhttp ]] ;;
        split) scheme_is_split "$s" ;;
        enc) needs_enc_keys ;;
        encport) scheme_has_enc_inbound "$s" ;;
        encpadc) needs_enc_keys && [[ $(st .enc.pad) == custom && -n $(st .enc.pad_client) ]] ;;
        encpads) needs_enc_keys && [[ $(st .enc.pad) == custom && -n $(st .enc.pad_server) ]] ;;
        hy2) scheme_has_hy2 "$s" ;;
        hy2only) [[ $s == hy2 ]] ;;
        dns) scheme_has_hy2 "$s" && [[ -n $(st .hy2.cf_token) ]] ;;
        obfs) scheme_has_hy2 "$s" && [[ -n $(st .hy2.obfs_password) ]] ;;
        ech) scheme_has_hy2 "$s" && hy2_ech_on ;;
        masqurl) [[ $s == hy2 && -n $(st .hy2.masq_url) ]] ;;
        web) web_on ;;
        own) web_on && [[ $(web_page) == own ]] ;;
        *) return 1 ;;
    esac
}

# --- writing ---

mg_section() { printf '\n[ %s ]\n' "$1"; }

# Colons line up whatever the label is made of: a Chinese character takes two columns.
# Long values are broken here rather than by the terminal, and go on below their own start.
# One with a space stays whole: reading it back trims both ends of every line.
mg_row() {
    local label=$1 value=$2 w indent
    str_width "$label" w
    printf '%s%*s : ' "$label" $(( MG_LABEL_W > w ? MG_LABEL_W - w : 0 )) ''
    if [[ $value == *[!!-~]* ]] || (( ${#value} <= MG_VALUE_W )); then printf '%s\n' "$value"; return 0; fi
    printf -v indent '%*s' $(( MG_LABEL_W + 3 )) ''
    printf '%s\n' "${value:0:MG_VALUE_W}"
    value=${value:MG_VALUE_W}
    while [[ -n $value ]]; do
        printf '%s%s\n' "$indent" "${value:0:MG_VALUE_W}"
        value=${value:MG_VALUE_W}
    done
}

mg_show() {
    local type=$1 raw=$2 pair
    case $type in
        bool) if [[ $raw == 1 ]]; then printf '开'; else printf '关'; fi ;;
        deny) if [[ $raw == 1 ]]; then printf '禁止'; else printf '允许'; fi ;;
        list|numbers) raw=$(jq -r 'map(tostring) | join(",")' <<< "${raw:-[]}") || return 1; printf '%s' "${raw:-无}" ;;
        limits) jq -r '[.ua, .ur, .da, .dr] | map(tostring) | join(",")' <<< "$raw" ;;
        json) printf '%s' "${raw:-默认}" ;;
        enum:*)
            local -a pairs=()
            IFS=';' read -r -a pairs <<< "${type#enum:}"
            for pair in "${pairs[@]}"; do [[ ${pair%%=*} != "$raw" ]] || { printf '%s' "${pair#*=}"; return 0; }; done
            return 1 ;;
        *) printf '%s' "$raw" ;;
    esac
}

# The same links give the same print on another address, so a move can be checked as well.
mg_fingerprint() {
    local sum
    sum=$(jq -rs --arg h "$(st .net.host)" --arg a "$(st .net.v4)" --arg b "$(st .net.v6)" '
        (if length == 1 and (.[0] | type) == "array" then .[0] else . end) as $nodes
        | ([$a, $b, ($h | select(test("^[0-9.]+$|:")))] | map(select(length > 0)) | unique | sort_by(-length)) as $ips
        | $nodes | map(.link | reduce $ips[] as $ip (.; split($ip) | join("ip") | split($ip | @uri) | join("ip"))) | sort | .[]
        ' "$1" | sha256sum) || return 1
    printf '%s' "${sum:0:12}"
}

mg_write_body() {
    local section label path type cond last='' shown='' raw value
    while IFS='|' read -r section label path type cond; do
        if [[ $last == 基本 && $section != "$last" ]]; then mg_write_users || return 1; fi
        if mg_wanted "$cond"; then
            [[ $section == "$shown" ]] || { mg_section "$section"; shown=$section; }
            case $label in
                节点地址) raw=$(st .net.host) ;;
                '公网 IPv4') raw=$(st .net.v4) ;;
                '公网 IPv6') raw=$(st .net.v6) ;;
                shortId) raw=$(reality_short_ids) ;;
                XMUX) raw=$(stj .xhttp.xmux); [[ $raw != null ]] || raw='' ;;
                *) raw=$(st "$path") ;;
            esac
            value=$(mg_show "$type" "$raw") || { die "无法导出 [$section] $label。"; return 1; }
            mg_row "$label" "$value"
        fi
        last=$section
    done <<< "$MG_SPEC"
}

# In the order of the subscription, which the links keep after a restore.
mg_write_users() {
    local name id out port tag link rows label pass own=0
    if scheme_has_hy2 "$(scheme)"; then own=1; hy2_own_auth || own=2; fi
    rows=$(jq -r '.users[] | [.name, .out, (.port // 0), .id // "", .pass // ""] | @tsv' "$DRAFT") || return 1
    if [[ $(scheme) != ss || $rows == *$'\n'* ]]; then mg_section 用户; fi
    while IFS=$'\t' read -r name out port id pass; do
        if (( port > 0 )); then
            mg_row "落地${out#landing} 端口" "$port"
            mg_row "落地${out#landing} 密码" "$id"
        elif [[ $(scheme) == ss ]]; then continue
        else
            if [[ $name == direct ]]; then label=直出; mg_row '直出 UUID' "$id"
            elif [[ $out == direct ]]; then label=UUID${name#uuid}; mg_row "$label" "$id"
            else label=$(landing_label "$out"); mg_row "$label UUID" "$id"; fi
            (( own < 2 )) || pass=$id
            if (( own )) && [[ -n $pass ]]; then mg_row "$label 密码" "$pass"; fi
        fi
    done <<< "$rows"
    # Names in landing links may hold any character. Encoded, they survive every copy.
    mg_write_landings && mg_write_homes
}

mg_write_landings() {
    local rows tag link
    rows=$(jq -r '.landings[] | [.tag, (.link | gsub("(?<c>[^!-~])"; .c | @uri))] | join(" ")' "$DRAFT") || return 1
    [[ -n $rows ]] || return 0
    mg_section 落地
    while read -r tag link; do mg_row "落地${tag#landing} 链接" "$link"; done <<< "$rows"
}

readonly MG_ACCESS='lan=访问内网;both=内网和上网;exit=从它上网;map=只用端口映射'

mg_write_homes() {
    local rows tag name key access nets maps l
    rows=$(jq -r '(.homes // [])[] | [.tag, .name, .key, .access, (.nets | join(",")), ([.maps[] | "\(.port)/\(.net | sub(","; "+"))>\(if (.host | contains(":")) then "[\(.host)]" else .host end):\(.to)"] | join(","))] | join("\u001f")' "$DRAFT") || return 1
    [[ -n $rows ]] || return 0
    mg_section 反向代理
    while IFS=$'\x1f' read -r tag name key access nets maps; do
        l=$(home_label "$tag")
        mg_row "$l 名称" "$name"
        mg_row "$l 隧道" "$key"
        mg_row "$l 访问" "$(mg_show "enum:$MG_ACCESS" "$access")"
        mg_row "$l 范围" "${nets:-无}"
        mg_row "$l 映射" "${maps:-无}"
    done <<< "$rows"
}

mg_write() {
    local out=$1 nodes=$2 line n print
    mg_table
    printf -v line '%*s' $(( MG_LABEL_W + 3 + MG_VALUE_W - 2 )) ''; line="# ${line// /=}"
    n=$(jq -s 'if length == 1 and (.[0] | type) == "array" then .[0] | length else length end' "$nodes") && print=$(mg_fingerprint "$nodes") || return 1
    {
        printf '%s\n#  Xray Manager 迁移文本    %s\n' "$line" "$(scheme_label "$(scheme)")"
        printf '#  导出时间 %s    节点 %s 个    脚本 v%s\n' "$(date '+%Y-%m-%d %H:%M')" "$n" "$SCRIPT_VERSION"
        printf '#  含私钥和密码，请当作密码保管。从首行复制到「校验码」这一行。\n%s\n' "$line"
        mg_write_body || return 1
        mg_section 校验
        mg_row 格式版本 "$MG_FORMAT"
        mg_row 节点指纹 "$print"
    } > "$out" || return 1
    # The code is taken over what a reader of this very text gets.
    mg_parse "$out" || { die "导出内容无法读回：$MG_ERR。"; return 1; }
    mg_row 校验码 "$(mg_checksum)" >> "$out"
}

# --- reading ---

mg_checksum() {
    local key sum
    sum=$(for key in "${!MG_VAL[@]}"; do
        [[ $key == 校验/校验码 ]] || printf '%s=%s\n' "$key" "${MG_VAL[$key]}"
    done | LC_ALL=C sort | sha256sum) || return 1
    printf '%s' "${sum:0:12}"
}

mg_trim() {
    local __mt=$2
    __mt=${__mt#"${__mt%%[! ]*}"}
    printf -v "$1" '%s' "${__mt%"${__mt##*[! ]}"}"
}

# Accept what survives a copy: other line ends, lost indents, extra breaks inside long values.
mg_parse() {
    local file=$1 line head value section='' last='' alt n=0
    local -a words=()
    mg_table
    MG_VAL=() MG_KEYS=() MG_ERR='' MG_SUM=''
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line#$'\xef\xbb\xbf'}
        line=${line//[$'\r\t']/ }; line=${line//$'\u00a0'/ }; line=${line//$'\u3000'/ }
        mg_trim line "$line"
        [[ -n $line && $line != '# '* ]] || continue
        if [[ $line == '['*']' && $line != *:* ]]; then
            mg_trim section "${line:1:${#line}-2}"; last=''
            continue
        fi
        # A label ends at the first colon of either width.
        head=${line%%:*} alt=${line%%：*}
        if (( ${#alt} < ${#head} )); then head=$alt value=${line#*：}; else value=${line#*:}; fi
        if [[ $head != "$line" && ${#head} -le 40 ]]; then
            read -r -a words <<< "$head"
            mg_trim value "$value"
            if (( ${#words[@]} )) && mg_known "$section" "${words[*]}"; then
                last="$section/${words[*]}"
                [[ -z ${MG_VAL["$last"]+x} ]] || { MG_ERR="[$section] ${words[*]} 出现了两次"; return 1; }
                MG_VAL["$last"]=$value; MG_KEYS+=("$last")
                n=$(( n + 1 ))
                [[ $last != 校验/校验码 ]] || { MG_SUM=$value; break; }
                continue
            elif [[ $head == *' ' ]]; then
                # A row this version does not know. Its value belongs to no other row.
                MG_VAL["$section/${words[*]}"]=$value; last="$section/${words[*]}"
                continue
            fi
        fi
        [[ -z $last ]] || MG_VAL["$last"]+=$line
    done < "$file"
    (( n >= 3 )) && [[ -n ${MG_VAL[基本/方案]:-} ]] || { MG_ERR='没有找到迁移内容'; return 1; }
}

# Print the stored form of one value, or fail.
mg_store() {
    local type=$1 v=$2 pair
    case $type in
        bool) case $v in 开|1) printf 1 ;; 关|0) printf 0 ;; *) return 1 ;; esac ;;
        deny) case $v in 禁止|1) printf 1 ;; 允许|0) printf 0 ;; *) return 1 ;; esac ;;
        port) valid_port "$v" && printf '%d' $(( 10#$v )) ;;
        number) [[ $v =~ ^[0-9]{1,9}$ ]] && printf '%d' $(( 10#$v )) ;;
        numbers) [[ $v =~ ^[0-9]{1,9}(,[0-9]{1,9})*$ ]] && jq -cn --arg v "$v" '$v | split(",") | map(tonumber)' ;;
        limits) [[ $v =~ ^[0-9]{1,9}(,[0-9]{1,9}){3}$ ]] && jq -cn --arg v "$v" '$v | split(",") | map(tonumber) | {ua:.[0], ur:.[1], da:.[2], dr:.[3]}' ;;
        list) [[ $v != 无 ]] || v=''; jq -cn --arg v "$v" '$v | [splits("[,，、 ]+")] | map(select(length > 0))' ;;
        json) if [[ $v == 默认 ]]; then printf null; else jq -ce 'select(type == "object")' <<< "$v"; fi ;;
        enum:*)
            local -a pairs=()
            IFS=';' read -r -a pairs <<< "${type#enum:}"
            for pair in "${pairs[@]}"; do
                [[ $v != "${pair%%=*}" && $v != "${pair#*=}" ]] || { printf '%s' "${pair%%=*}"; return 0; }
            done
            return 1 ;;
        scheme) in_list "$v" "${SCHEMES[@]}" && printf '%s' "$v" ;;
        name) valid_node_name "$v" && printf '%s' "$v" ;;
        domain) valid_domain "$v" && printf '%s' "${v,,}" ;;
        host) valid_host "$v" && printf '%s' "$v" ;;
        ipv4) valid_ipv4 "$v" && printf '%s' "$v" ;;
        ipv6) valid_ipv6 "$v" && printf '%s' "$v" ;;
        version) [[ $v =~ ^(latest|v[0-9]+\.[0-9]+\.[0-9]+)$ ]] && printf '%s' "$v" ;;
        ssversion) { [[ $v == latest ]] || { [[ $v == v* ]] && valid_ss_version "${v#v}"; }; } && printf '%s' "$v" ;;
        key:*) valid_raw_key "$v" "${type#key:}" && printf '%s' "$v" ;;
        enckey) { valid_raw_key "$v" 32 || valid_raw_key "$v" 64 || valid_raw_key "$v" 1184; } && printf '%s' "$v" ;;
        ticket) valid_enc_ticket "${v%s}" && printf '%s' "$v" ;;
        padding) valid_padding "$v" && printf '%s' "$v" ;;
        path) [[ $v =~ ^/[A-Za-z0-9._/-]{0,63}$ ]] && printf '%s' "$v" ;;
        echkey) valid_ech_key "$v" && printf '%s' "$v" ;;
        secret) [[ $v != *[!!-~]* && ${#v} -le 512 ]] && printf '%s' "$v" ;;
        *) valid_text_value "$v" && printf '%s' "$v" ;;
    esac
}

# Set the addresses of the machine this runs on. A name, or an address in front of it, stays.
mg_set_net() {
    local h=${MG_VAL[基本/节点地址]:-} o4=${MG_VAL['基本/公网 IPv4']:-} o6=${MG_VAL['基本/公网 IPv6']:-}
    local v4=$NET_V4 v6=$NET_V6 host=$h same=0
    MG_MOVED=0
    if [[ -z $v4$v6 || ( -n $v4 && $v4 == "$o4" ) ]] || { [[ -n $v6 && -n $o6 ]] && [[ $(ip_key "$v6") == "$(ip_key "$o6")" ]]; }; then same=1; fi
    if (( same )); then v4=${v4:-$o4} v6=${v6:-$o6}; else MG_MOVED=1; fi
    if [[ -z $h || $h == "$o4" ]]; then host=${v4:-$v6}
    elif [[ -n $o6 && $(ip_key "$h") == "$(ip_key "$o6")" ]]; then host=${v6:-$v4}; fi
    st_filter --arg h "$host" --arg a "$v4" --arg b "$v6" '.net += {host:$h, v4:$a, v6:$b, manual:0}' || return 1
    (( MG_MOVED )) || return 0
    if scheme_is_split "$(scheme)"; then note_add "本机 IP 与导出时不同：IPv4 ${v4:-无}，IPv6 ${v6:-无}。其余参数不变。"
    elif [[ $host == "$(st .hy2.domain)" ]]; then return 0
    elif [[ $host == "$h" ]]; then note_add "本机 IP 与导出时不同，节点地址仍是 $h，请确认它指向本机。"
    else note_add "本机 IP 与导出时不同，节点地址改为 $host，其余参数不变。"; fi
}

# Port mappings are written as 8080/tcp>192.168.1.10:80, separated by commas.
mg_set_homes() {
    local key n l one port net target host to homes=$STAGE/mg-homes.ndjson maps nets access
    local -a list=()
    : > "$homes"
    for key in "${MG_KEYS[@]}"; do
        [[ $key == 反向代理/*' 名称' ]] || continue
        l=${key#反向代理/}; l=${l% 名称}; n=${l#内网}
        valid_node_name "${MG_VAL[$key]}" || { MG_ERR="[反向代理] $l 名称无效"; return 1; }
        [[ ${MG_VAL["反向代理/$l 隧道"]:-} =~ $VLESS_UUID_RE ]] || { MG_ERR="[反向代理] $l 隧道无效"; return 1; }
        [[ -n ${MG_VAL["用户/$l UUID"]:-} ]] || { MG_ERR="缺少$l 的用户"; return 1; }
        access=$(mg_store "enum:$MG_ACCESS" "${MG_VAL["反向代理/$l 访问"]:-}") || { MG_ERR="[反向代理] $l 访问无效"; return 1; }
        nets=${MG_VAL["反向代理/$l 范围"]:-无}; [[ $nets != 无 ]] || nets=''
        read_home_nets "$nets" || { MG_ERR="[反向代理] $l 范围无效：$HOME_NET_BAD"; return 1; }
        nets=$HOME_NETS
        [[ $access != @(lan|both) || $nets != '[]' ]] || { MG_ERR="[反向代理] $l 还没有填写内网范围"; return 1; }
        maps='[]'; list=()
        [[ ${MG_VAL["反向代理/$l 映射"]:-无} == 无 ]] || IFS=, read -r -a list <<< "${MG_VAL["反向代理/$l 映射"]}"
        for one in "${list[@]}"; do
            port=${one%%/*} net=${one#*/}; target=${net#*>}; net=${net%%>*}
            if [[ $one != */*'>'* ]] || ! valid_port "$port" || ! in_list "$net" tcp udp tcp+udp || ! split_home_target "$target" host to; then
                MG_ERR="[反向代理] $l 映射无效：$one"; return 1
            fi
            maps=$(jq -c --argjson p "$(( 10#$port ))" --arg n "${net/+/,}" --arg h "$host" --argjson to "$to" '. + [{port:$p, net:$n, host:$h, to:$to}]' <<< "$maps") || return 1
        done
        jq -cn --arg t "home$n" --arg name "${MG_VAL[$key]}" --rawfile key <(printf '%s' "${MG_VAL["反向代理/$l 隧道"]}") --arg a "$access" --argjson nets "$nets" --argjson maps "$maps" \
            '{tag:$t, name:$name, key:$key, access:$a, nets:$nets, maps:$maps}' >> "$homes" || return 1
    done
    [[ ! -s $homes ]] || st_filter --slurpfile h "$homes" '.homes = $h'
}

mg_set_users() {
    local s key label id n tag users=$STAGE/mg-users.ndjson landings=$STAGE/mg-landings.ndjson
    local -A row=() have_link=()
    : > "$users"; : > "$landings"
    s=$(scheme)
    for key in "${MG_KEYS[@]}"; do
        label=${key#*/}
        # Only SS2022 has an entrance of its own for each landing. The scheme may have been edited by hand.
        if [[ $key == 用户/* ]]; then
            if [[ $s == ss ]]; then [[ $label == 落地*\ @(端口|密码) ]]; else [[ $label != *\ 端口 ]]; fi ||
                { MG_ERR="[用户] $label 与方案 $s 不符"; return 1; }
        fi
        [[ $key != 用户/* || $label != *' 密码' || $(scheme) == ss ]] || valid_hy2_password "${MG_VAL[$key]}" || { MG_ERR="[用户] $label 无效"; return 1; }
        case $key in
            用户/内网*' 密码'|用户/UUID*' 密码') continue ;;
            '用户/直出 UUID') valid_vless_id "${MG_VAL[$key]}" || { MG_ERR="[用户] $label 无效"; return 1; }
                jq -cn --rawfile id <(printf '%s' "${MG_VAL[$key]}") '{name:"direct", id:$id, out:"direct"}' >> "$users" ;;
            用户/UUID*) valid_vless_id "${MG_VAL[$key]}" || { MG_ERR="[用户] $label 无效"; return 1; }
                jq -cn --rawfile id <(printf '%s' "${MG_VAL[$key]}") --arg n "uuid${label#UUID}" '{name:$n, id:$id, out:"direct"}' >> "$users" ;;
            用户/内网*) valid_vless_id "${MG_VAL[$key]}" || { MG_ERR="[用户] $label 无效"; return 1; }
                n=${label#内网}; n=${n%% *}
                [[ -n ${MG_VAL["反向代理/内网$n 名称"]:-} ]] || { MG_ERR="缺少内网$n 的设置"; return 1; }
                jq -cn --rawfile id <(printf '%s' "${MG_VAL[$key]}") --arg t "home$n" '{name:$t, id:$id, out:$t}' >> "$users" ;;
            用户/落地*)
                n=${label#落地}; n=${n%% *}
                case $label in
                    *' UUID') valid_vless_id "${MG_VAL[$key]}" || { MG_ERR="[用户] $label 无效"; return 1; }
                        jq -cn --rawfile id <(printf '%s' "${MG_VAL[$key]}") --arg t "landing$n" '{name:$t, id:$id, out:$t}' >> "$users" ;;
                    *' 端口') valid_port "${MG_VAL[$key]}" || { MG_ERR="[用户] $label 无效"; return 1; }
                        jq -cn --rawfile id <(printf '%s' "${MG_VAL["用户/落地$n 密码"]:-}") --arg t "landing$n" --argjson p "$(( 10#${MG_VAL[$key]} ))" '{name:$t, id:$id, out:$t, port:$p}' >> "$users" ;;
                    *) continue ;;
                esac
                row[$n]=1 ;;
            落地/*)
                n=${label#落地}; n=${n%% *}; tag=landing$n
                parse_landing_link "${MG_VAL[$key]}" || { MG_ERR="[落地] $label 用不了：$PARSE_ERR"; return 1; }
                jq -cn --arg tag "$tag" --rawfile link <(printf '%s' "${MG_VAL[$key]}") --slurpfile ob <(printf '%s' "$PARSED_OUTBOUND_JSON") \
                    --arg kind "$PARSED_KIND" --arg host "$PARSED_HOST" --argjson port "$PARSED_PORT" --arg label "$PARSED_LABEL" \
                    '{tag:$tag, link:$link, outbound:$ob[0], kind:$kind, host:$host, port:$port, label:$label}' >> "$landings" || return 1
                have_link[$n]=1 ;;
        esac
    done
    for n in "${!row[@]}"; do [[ -n ${have_link[$n]:-} ]] || { MG_ERR="缺少落地$n 的链接"; return 1; }; done
    for n in "${!have_link[@]}"; do [[ -n ${row[$n]:-} ]] || { MG_ERR="缺少落地$n 的用户"; return 1; }; done
    if [[ $(scheme) == ss ]]; then
        # Its direct entrance has no row of its own.
        { echo '{"name":"direct","id":"","out":"direct"}'; cat -- "$users"; } > "$users.all" && mv -f -- "$users.all" "$users" || return 1
    elif [[ -z ${MG_VAL['用户/直出 UUID']:-} ]]; then MG_ERR='缺少直出 UUID'; return 1; fi
    st_filter --slurpfile u "$users" --slurpfile l "$landings" '.users = $u | .landings = $l' || return 1
    scheme_has_hy2 "$(scheme)" || return 0
    # In a text of an earlier version the UUID is the password. Keeping it keeps the links.
    st_filter '.users |= map(.pass = .id)' || return 1
    for key in "${MG_KEYS[@]}"; do
        [[ $key == 用户/*' 密码' ]] || continue
        label=${key#用户/}; label=${label% 密码}
        case $label in 直出) tag=direct ;; UUID*) tag=uuid${label#UUID} ;; 落地*) tag=landing${label#落地} ;; *) tag=home${label#内网} ;; esac
        st_filter --arg t "$tag" --rawfile v <(printf '%s' "${MG_VAL[$key]}") '(.users[] | select(.name == $t) | .pass) = $v' || return 1
    done
}

# Turn the text into a draft. What it does not mention keeps the default of a new installation.
mg_build_draft() {
    local s key type value patch=$STAGE/mg-patch.ndjson
    s=$(mg_store scheme "${MG_VAL[基本/方案]}") || { MG_ERR="不认识的方案：${MG_VAL[基本/方案]}"; return 1; }
    draft_new "$s" || { MG_ERR='无法建立新配置'; return 1; }
    carry_meta_from_state || return 1
    PORT_NOTE='' PREVIEW_NOTES=()
    : > "$patch"
    for key in "${MG_KEYS[@]}"; do
        [[ -n ${MG_PATH[$key]:-} && ${MG_PATH[$key]} != - ]] || continue
        type=${MG_TYPE[$key]}
        value=$(mg_store "$type" "${MG_VAL[$key]}") || { MG_ERR="[${key%%/*}] ${key#*/} 的内容不完整或格式不对"; return 1; }
        case $type in bool|deny|port|number|numbers|limits|list|json) ;; *) value=$(printf '%s' "$value" | jq -Rs .) || return 1 ;; esac
        printf '{"p":"%s","v":%s}\n' "${MG_PATH[$key]#.}" "$value" >> "$patch"
    done
    st_filter --slurpfile rows "$patch" 'reduce $rows[] as $r (.; setpath($r.p | split("."); $r.v))
        | (if (.hy2.obfs? | type) == "string" then .hy2.obfs |= tonumber else . end)
        | .name_initialized = 1 | .reality.sni_auto = 0 | .reality.short_id = (.reality.short_ids[0]? // "")' || return 1
    if scheme_has_ss "$s"; then
        value=$(ss_key_bytes "$(st .ss.method)") && valid_ss_password "$(st .ss.password)" "$value" saved || { MG_ERR='[SS2022] 密码长度或格式不对'; return 1; }
    fi
    if cert_on; then hy2_defaults || return 1; fi
    mg_set_users || return 1
    mg_set_homes || return 1
    mg_set_net || return 1
    if web_on && [[ $(web_page) == own && $(st .site.source) != https://* && ! -e $(st .site.source) ]] && ! web_source_installed; then
        note_add "本机没有 $(st .site.source)，先用猫咪网站。传上来后可在「伪装网页」换回。"
        st_filter '.site = {page:"cat", source:"", stamp:""}' || return 1
    fi
    normalize_draft_for_apply installed
}

# Rebuild the nodes from the text alone and compare them with the ones in use.
mg_selfcheck() {
    local text=$1 a b DRAFT=$STAGE/mg-check.json NET_V4='' NET_V6='' PORT_NOTE='' MODE=new
    local -a PREVIEW_NOTES=()
    mg_parse "$text" && mg_build_draft && render_nodes "$STAGE/mg-nodes.ndjson" || return 1
    a=$(jq -r '.link' "$STAGE/mg-nodes.ndjson" | LC_ALL=C sort) && b=$(jq -r '.link' "$STAGE/mg-source.json" | LC_ALL=C sort) || return 1
    [[ -n $a && $a == "$b" ]]
}

# --- pages ---

mg_prepare_export() {
    require_state
    (( STATE_READY )) || return 1
    # Taken from the settings: a link list written by an older version may look different.
    render_nodes "$STAGE/mg-source.json" || { die '无法读取节点设置，请先在「修改配置」中重新应用。'; return 1; }
    mg_write "$STAGE/migrate.txt" "$STAGE/mg-source.json" || return 1
    MG_CHECKED=0
    if mg_selfcheck "$STAGE/migrate.txt"; then MG_CHECKED=1; fi
}
MG_CHECKED=0

mg_check_note() {
    if (( MG_CHECKED )); then ui_ok '已自动核对：用这份文本能重建出完全相同的节点。'
    else ui_warn "自动核对没有通过${MG_ERR:+（$MG_ERR）}。请同时备份 $STATE。"; fi
}

action_migrate_export() {
    mg_prepare_export || return 1
    release_lock || return 1
    if [[ ! -t 1 ]] || (( ASSUME_YES )) || [[ $ACTION == export ]]; then
        cat -- "$STAGE/migrate.txt" >&4
        (( MG_CHECKED )) || mg_check_note
        return 0
    fi
    ui_clear
    cat -- "$STAGE/migrate.txt" >&4
    ui_rule
    mg_check_note
    ui_note '鼠标从首行选到「校验码」即可复制。看不到首行时请向上滚动。'
}

action_migrate_save() {
    local file
    mg_prepare_export || return 1
    file=$ROOT/root/zxray-migrate-$(date '+%Y%m%d-%H%M%S').txt
    [[ -d ${file%/*} && ! -e $file && ! -L $file ]] || { die "无法写入：$file"; return 1; }
    atomic_install "$STAGE/migrate.txt" "$file" 600 || return 1
    mg_check_note
    ui_line "已保存：$file"
    ui_note '重装系统会清空磁盘，请先下载到自己的电脑。'
}

# Read pasted lines without echo, until the row with the checksum.
mg_read_terminal() {
    local out=$1 line='' part rc idle=0 n=0 told=0 saved='' done=0
    ui_page '导入迁移文本'
    ui_hint $'粘贴完整的迁移文本，收到「校验码」后自动继续。\n粘贴的内容不显示在屏幕上。取消请输入 q 再按回车。'
    ui_rule
    ui_flush
    tty_paste_marks off
    if input_is_tty; then saved=$(stty -g <&"$INPUT_FD" 2>/dev/null || true); stty -echo icanon <&"$INPUT_FD" 2>/dev/null || true; fi
    : > "$out"
    while (( ! done )); do
        part='' rc=0
        IFS= read -r -t 1 -u "$INPUT_FD" part || rc=$?
        line+=$part
        if (( rc > 128 )); then
            check_input_session
            idle=$(( idle + 1 ))
            if (( n && idle == 2 && ! told )); then
                printf '\r\e[2K' >&4; ui_warn "收到 $n 行，还没有看到校验码。可继续粘贴，或按回车用已收到的内容。"; told=1
            fi
            continue
        fi
        if (( rc )) && [[ -z $line ]]; then break; fi
        if [[ -z ${line//[[:space:]]/} ]] && (( n && told )); then break; fi
        if (( ! n )) && [[ $line == [qQ] || $line == $'\e'* ]]; then n=-1; break; fi
        printf '%s\n' "$line" >> "$out"
        [[ -z ${line//[[:space:]]/} ]] || n=$(( n + 1 ))
        mg_trim part "$line"; [[ $part != 校验码* ]] || done=1
        line='' idle=0
        if (( n % 10 == 0 || done )); then printf '\r\e[2K  已收到 %d 行' "$n" >&4; fi
        (( n < 5000 )) || break
    done
    [[ -z $saved ]] || stty "$saved" <&"$INPUT_FD" 2>/dev/null || true
    ui_flush
    (( n <= 0 )) || printf '\n' >&4
    (( n > 0 ))
}

mg_load() {
    local file=$1 want
    if ! mg_parse "$file"; then die "读取失败：$MG_ERR。" '请从导出文本的首行复制到「校验码」这一行。'; return 1; fi
    if [[ ${MG_VAL[校验/格式版本]:-$MG_FORMAT} != "$MG_FORMAT" ]]; then
        die "这份文本来自更新的版本（格式 ${MG_VAL[校验/格式版本]}），请先更新脚本。"; return 1
    fi
    want=$(mg_checksum) || return 1
    [[ $MG_SUM != "$want" ]] || return 0
    if [[ -z $MG_SUM ]]; then ui_warn '没有校验码，内容可能没有复制完整。'
    else ui_warn '内容与导出时不一致：可能漏了几行，或手动改过。'; fi
    if (( ASSUME_YES && ! FORCE )); then die '已停止导入。确认内容无误时，可加 --force。'; return 1; fi
    ask_no '仍然使用这份内容？' || exit "$RC_QUIET"
}

mg_edit_import() {
    local STATE=$STAGE/editor-state.json SNI_POOL_FILE=$STAGE/editor-pool.txt domain note
    sni_stage_begin
    MODE=new
    [[ -z $CLI_CORE_TAG ]] || MG_VAL['基本/Xray 版本']=$CLI_CORE_TAG
    if ! mg_build_draft; then die "无法导入：${MG_ERR:-配置内容无效}。"; return 1; fi
    if cert_on; then
        domain=$(st .hy2.domain)
        domain_check "$domain"
        case $DOMAIN_STATE in ok) ;; unknown) note_add "请确认 $domain 已解析到本机。" ;; *) note_add "$domain：$DOMAIN_NOTE。请先在 Cloudflare 改好记录。" ;; esac
    fi
    if (( ASSUME_YES )); then
        # Without the preview page nobody would see these.
        for note in "${PREVIEW_NOTES[@]}"; do ui_note "$note"; done
        return 0
    fi
    preview_loop
    [[ $PREVIEW_RESULT == 0 ]] || exit "$RC_QUIET"
}

action_migrate_import() {
    local source=${1:-} text=$STAGE/migrate-in.txt
    check_launcher_slot || return 1
    check_foreign_install || return 1
    DRAFT=$STAGE/draft.json
    if state_ok; then
        if (( ASSUME_YES && ! FORCE )); then die '本机已经安装过，导入会替换现有方案。' '确定要替换，请加 --force。'; return 1; fi
        cp -- "$STATE" "$STAGE/editor-state.json" || return 1
        snapshot_node_links || return 1
        homes_snapshot_before
    fi
    snapshot_sni_pool "$SNI_POOL_FILE" "$STAGE/editor-pool.txt" || return 1
    if [[ -n $source ]]; then
        [[ -f $source && -r $source ]] || { die "找不到文件：$source"; return 1; }
        (( $(stat -Lc %s -- "$source") <= 1048576 )) || { die '文件过大，不像迁移文本。'; return 1; }
        cp -- "$source" "$text" || return 1
    fi
    if (( ! ASSUME_YES )); then pause_draft_lock || return 1; fi
    if [[ -z $source ]]; then mg_read_terminal "$text" || exit "$RC_QUIET"; fi
    mg_load "$text" || return 1
    ui_line '正在检测本机公网地址…'
    detect_public_ips
    mg_edit_import || return 1
    apply_draft
    show_install_result
    mg_report
}

mg_report() {
    local want=${MG_VAL[校验/节点指纹]:-} now
    [[ -n $want ]] || return 0
    now=$(mg_fingerprint "$NODES_JSON") || return 0
    if [[ $now != "$want" ]]; then ui_note '节点链接与导出时有差别，请以上面的新链接为准。'
    elif (( ! MG_MOVED )); then ui_ok '节点链接与导出时完全相同，客户端不用改。'
    elif ! ip_key "$(node_host)" >/dev/null; then ui_ok '节点链接与导出时完全相同，域名解析生效后即可使用。'
    else ui_ok '节点参数与导出时相同，只有服务器 IP 变了。客户端改地址或重新导入即可。'; fi
}

mg_import_file() {
    local v
    input_page --literal '文件导入' '' '填写迁移文本在本机的完整路径。' '例如' '/root/zxray-migrate-20261229-223000.txt'
    while :; do
        read_line '路径：' v '' literal || return 1
        [[ -n $v ]] || return 1
        if [[ -f $v && -r $v ]]; then MG_FILE=$v; return 0; fi
        ui_warn "找不到 $v。"
    done
}
MG_FILE=''

mg_build() {
    ui_page '迁移'
    ui_hint $'把全部节点参数导出成一份文本，重装或换机器后粘贴回来，\n就能得到相同的节点。'
    ui_blank
    if state_ok; then
        tui_item 1 '显示文本' '' '在屏幕上直接复制' '包含方案、密钥对、UUID、SNI、端口、落地等全部参数。'
        tui_item 2 '保存文件' '' '存到 /root，仅 root 可读' '重装前请把文件下载到自己的电脑。'
    fi
    tui_item 3 '粘贴导入' '' '粘贴文本，重建相同节点' '应用前会先进入预览页，可以核对和修改。'
    tui_item 4 '文件导入' '' '读取本机的迁移文件' '应用前会先进入预览页，可以核对和修改。'
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
}

action_migrate() {
    local sel=0
    release_lock || return 1
    while :; do
        tui_menu mg_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        case ${TUI_IKEYS[$TUI_CUR]} in
            1) run_sub action_migrate_export ;;
            2) run_sub action_migrate_save ;;
            3) run_sub action_migrate_import ;;
            4) ! mg_import_file || run_sub action_migrate_import "$MG_FILE" ;;
        esac
    done
}
