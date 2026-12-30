# Where traffic leaves: exits, address family and blocked domains.

# An outbound that refuses everything. Xray 26.12.22 deprecated "blackhole" in favour of a
# freedom outbound with a blocking firewall rule; older cores only know the former.
block_outbound_json() {
    local version=$1 tag=$2 reply=${3:-}
    if ver_ge "$version" 26.12.22; then
        jq -cn --arg tag "$tag" --arg reply "$reply" '{tag:$tag, protocol:"freedom", settings:{firewall:[
            {action:"block", delay:"0", logLevel:"none"} + (if $reply == "" then {} else {reply:{type:$reply}} end)]}}'
    else
        jq -cn --arg tag "$tag" --arg reply "$reply" '{tag:$tag, protocol:"blackhole"}
            + (if $reply == "" then {} else {settings:{response:{type:$reply}}} end)'
    fi
}

# Old state files may store the switches as text. Compare the same values in
# core selection and draft normalization, including when updating an installed core.
readonly JQ_EGRESS_FLAG='def egress_flag:
    if . == null or . == false or . == 0 or . == "0" then 0
    elif . == 1 or . == "1" then 1
    else error("出口开关须为 0 或 1") end;'

# Return a checked list for both Xray and SS-Rust. A historical snapshot
# without this field describes an installation with no domain rule.
blocked_domains_json() {
    local file=${1:-$DRAFT} default=$DEFAULT_BLOCK_DOMAIN
    [[ ${2:-} != installed ]] || default=''
    jq -ce --arg default "$default" --rawfile batch <(printf '%s' "${3:-}") '
        def domain:
            if type != "string" then error("domain must be a string") else ascii_downcase | rtrimstr(".") end
            | split(".") as $labels
            | if length <= 253 and (test("[^a-z0-9.-]") | not) and ($labels | length) >= 2
                 and all($labels[]; length >= 1 and length <= 63 and ((startswith("-") or endswith("-")) | not))
                 and ($labels[-1] | test("[a-z]"))
              then . else error("invalid domain") end;
        if .egress == null then {} elif (.egress | type) == "object" then .egress else error("invalid egress") end
        | if has("block_domains") then .block_domains else [$default | select(length > 0)] end
        | if type == "array" then . else error("block_domains must be an array") end
        | . + (if $batch == "" then []
               else $batch | gsub("[ \\t]*[,，][ \\t]*"; ",") | gsub("[ \\t]+"; ",") | split(",") end)
        | map(domain) | unique
    ' "$file"
}

outbound_label() {
    case $1 in
        v4first) printf 'IPv4 优先' ;; v6first) printf 'IPv6 优先' ;;
        v4only) printf '只用 IPv4' ;; v6only) printf '只用 IPv6' ;;
    esac
}

outbound_xray_strategy() {
    case $1 in
        v4first) printf 'UseIPv4v6' ;; v6first) printf 'UseIPv6v4' ;;
        v4only) printf 'ForceIPv4' ;; v6only) printf 'ForceIPv6' ;;
    esac
}

egress_label() {
    local count
    local -a marks=()
    count=$(st '.egress.block_domains | length')
    (( ! count )) || marks+=("屏蔽域名 $count 个")
    [[ $(st '.egress.cn // 0') != 1 ]] || marks+=('阻止大陆域名/IP')
    [[ $(st '.egress.bt // 0') != 1 ]] || marks+=('阻止 BT（可识别部分）')
    if (( ${#marks[@]} )); then join_by '，' "${marks[@]}"; else printf '均关闭'; fi
    if [[ $(scheme) == ss ]] && [[ $(ss_core) == xray ]]; then
        printf '（SS2022 使用 Xray）'
    fi
}

eg_build() {
    local cn bt count LABEL_W=14
    cn=$(st '.egress.cn // 0')
    bt=$(st '.egress.bt // 0')
    count=$(st '.egress.block_domains | length')
    ui_page '出口限制'
    ui_hint '仅限本机直出。BT 仅拦截可识别的流量。'
    ui_blank
    if [[ $cn == 1 ]]; then
        tui_item 1 '大陆域名/IP' '已阻止' '回车关闭'
    else
        tui_item 1 '大陆域名/IP' '未阻止' '回车开启'
    fi
    if [[ $bt == 1 ]]; then
        tui_item 2 'BT 流量' '已阻止' '回车关闭'
    else
        tui_item 2 'BT 流量' '未阻止' '回车开启'
    fi
    tui_item 3 '屏蔽固定域名' "$count 个" '回车管理' '域名与其子域名一起屏蔽。'
    ui_blank
    if needs_ss_rust; then
        ui_kv '基础限制' '阻止私网等特殊地址（SS-Rust）'
        ui_note '开启大陆或 BT 限制后，SS2022 将使用 Xray。'
    else
        ui_kv '基础限制' '阻止私网等特殊地址和常用 SMTP 端口（Xray）'
    fi
    TUI_HELP_H=0
    TUI_FOOT='上下键 移动   回车 选择   Esc 完成'
    TUI_FOOT_PLAIN='1/2 切换   3 管理域名   0 完成'
}

edit_egress() {
    local sel=0 key
    while :; do
        tui_menu eg_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        key=${TUI_IKEYS[$TUI_CUR]}
        case $key in
            1)
                if [[ $(st '.egress.cn // 0') == 1 ]]; then st_set .egress.cn 0
                else st_set .egress.cn 1; fi ;;
            2)
                if [[ $(st '.egress.bt // 0') == 1 ]]; then st_set .egress.bt 0
                else st_set .egress.bt 1; fi ;;
            3) edit_block_domains ;;
        esac
    done
}

block_domains_build() {
    local i start=$(( page * page_size )) count=${#domains_list[@]} visible sub
    visible=$(( count - start ))
    (( visible <= page_size )) || visible=$page_size
    sub="$count 个"
    (( pages <= 1 )) || sub+=" · 第 $(( page + 1 ))/$pages 页"
    ui_page '屏蔽固定域名' "$sub"
    ui_hint $'只屏蔽本机直出，名单同时匹配子域名。\n'"$domain_hint"
    ui_blank
    KEY_W=${#visible}
    tui_item a '添加域名' '' '可批量添加'
    for (( i = 0; i < visible; i++ )); do
        tui_item "$(( i + 1 ))" "${domains_list[start + i]}" '' '' '回车后确认删除。'
    done
    if (( page > 0 )); then tui_item p '上一页'; fi
    if (( page + 1 < pages )); then tui_item n '下一页'; fi
    if (( count )); then tui_item x '清空列表' '' '关闭域名屏蔽'; fi
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
    if (( count )); then TUI_FOOT_PLAIN='a 添加   编号 删除   x 清空   0 返回'
    else TUI_FOOT_PLAIN='a 添加   0 返回'; fi
}

edit_block_domains() {
    local sel=0 key batch domains updated domain names page=0 pages page_size=10 reload=1
    local -a domains_list=()
    local domain_hint='Xray 也会尝试从 HTTP、TLS 或 QUIC 识别域名。'
    if needs_ss_rust; then domain_hint='SS-Rust 只匹配客户端请求携带的域名。'; fi
    while :; do
        if (( reload )); then
            domains=$(blocked_domains_json) || { die '配置中的屏蔽域名列表无效。'; return 1; }
            names=$(jq -r '.[]' <<< "$domains") || { die '无法读取屏蔽域名。'; return 1; }
            domains_list=()
            [[ -z $names ]] || mapfile -t domains_list <<< "$names"
            pages=$(( (${#domains_list[@]} + page_size - 1) / page_size ))
            if (( page >= pages )); then page=$(( pages > 0 ? pages - 1 : 0 )); fi
            reload=0
        fi
        tui_menu block_domains_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        key=${TUI_IKEYS[$TUI_CUR]}
        case $key in
            p) page=$(( page - 1 )); sel=0; continue ;;
            n) page=$(( page + 1 )); sel=0; continue ;;
            a)
                input_page '添加屏蔽域名' '' '用逗号、空格或换行分隔，例如 example.com,example.org。'
                read_line '域名（回车取消）：' batch || continue
                [[ -n $batch ]] || continue
                if ! updated=$(blocked_domains_json "$DRAFT" '' "$batch" 2>/dev/null); then
                    TUI_MSG='整批未添加。请检查域名和多余的逗号。'
                    continue
                fi
                if [[ $updated == "$domains" ]]; then TUI_MSG='域名已在列表中。'; continue; fi
                st_filter --rawfile list <(printf '%s' "$updated") '.egress.block_domains = ($list | fromjson)' || return 1 ;;
            x)
                ask_no '清空全部屏蔽域名？' || continue
                st_set .egress.block_domains '[]' || return 1 ;;
            *)
                domain=${domains_list[page * page_size + key - 1]}
                ask_no "从屏蔽名单删除 ${domain}？" || continue
                st_filter --rawfile list <(printf '%s' "$domains") --arg domain "$domain" \
                    '.egress.block_domains = (($list | fromjson) - [$domain])' || return 1 ;;
        esac
        reload=1
        sel=0
    done
}

edit_outbound() {
    local c cur m host
    local -a modes=(v4first v6first v4only v6only) opts=()
    opts=('IPv4 优先|推荐' 'IPv6 优先|' '只用 IPv4|' '只用 IPv6|')
    host=$(st .net.host)
    [[ -n $NET_V4 || -n $(st .net.v4) ]] || valid_ipv4 "$host" || opts[2]='只用 IPv4|未检测到 IPv4，不可选'
    [[ -n $NET_V6 || -n $(st .net.v6) ]] || valid_ipv6 "$host" || opts[3]='只用 IPv6|未检测到 IPv6，不可选'
    opts+=('屏蔽固定域名|管理本机直出的屏蔽域名')
    index_of cur "$(st .outbound)" "${modes[@]}"
    option_page c "$cur" '出站 IP' $'本机直出时使用哪种 IP。\n落地节点按自己的地址连接，不受影响。' "${opts[@]}"
    if [[ $c == 5 ]]; then edit_block_domains; return; fi
    [[ -n $c && $c != "$cur" ]] || return 0
    if [[ ${opts[$((c - 1))]} == *不可选* ]]; then ui_warn '未检测到对应地址，请先在「节点地址」中填写。'; ui_pause; return 0; fi
    m=${modes[$((c - 1))]}
    local old_core=''
    [[ $(scheme) != ss ]] || old_core=$(ss_core)
    st_sets .outbound "$m"
    SITE_CHAIN=() SITE_REPLY=()
    if [[ $old_core == ss-rust && $(ss_core) == xray ]]; then
        ui_note 'SS-Rust 不支持这种出站方式，SS2022 将改用 Xray 核心。'
        ui_pause
    fi
}

base_final_rules_json() {
    # These freedom rules execute at the last outbound dial stage.
    # Do NOT put them in global routing: remote landings must retain autonomy.
    jq -cn --arg delay_key "$1" '[
      {action:"block", ip:["geoip:private"], ($delay_key):"0"},
      {action:"block", network:"tcp", port:"25,465,587,2525", ($delay_key):"0"}
    ]'
}

egress_final_rules_json() {
    jq -cn --argjson base "$1" --arg delay_key "$2" --argjson cn "$3" --arg mode "$4" '
      $base
      + (if $cn == 1 then [{action:"block", ip:["geoip:cn"], ($delay_key):"0"}] else [] end)
      + (if $mode == "v4only" then [{action:"block", ip:["::/0"], ($delay_key):"0"}]
         elif $mode == "v6only" then [{action:"block", ip:["0.0.0.0/0"], ($delay_key):"0"}] else [] end)'
}
