# Saved settings and the draft being edited.

st() { jq -r "($1) // empty | if type == \"string\" or type == \"number\" then . else tojson end" "$DRAFT"; }

stj() { jq -c "$1" "$DRAFT"; }

st_filter() {
    local tmp
    [[ ! -L $DRAFT && -f $DRAFT ]] || { die '配置草稿不可读。'; return 1; }
    tmp=$(mktemp "$DRAFT.XXXXXX") || return 1
    if jq -e "$@" "$DRAFT" > "$tmp" && [[ -s $tmp ]] && mv -fT -- "$tmp" "$DRAFT"; then return 0; fi
    rm -f -- "$tmp"
    die '更新配置草稿失败，已保留原文件。'
    return 1
}

st_set() { st_filter --argjson v "$2" "$1 = \$v"; }

st_sets() { st_filter --arg v "$2" "$1 = \$v"; }

# Secrets go through a pipe, never as an argument that every local user can see.
st_secret() { st_filter --rawfile v <(printf '%s' "$2") "$1 = \$v"; }

load_state_draft() {
    DRAFT=$STAGE/draft.json
    cp -f -- "$STATE" "$DRAFT" || return 1
    normalize_draft_for_apply
}

normalize_draft_layout() {
    if [[ $(st .core.xray) == compat ]]; then st_sets .core.xray latest || return 1; fi
    local domains s
    s=$(scheme) || return 1
    if scheme_has_enc_inbound "$s" || [[ $s == reality-xhttp ]]; then normalize_enc_auth || return 1; fi
    domains=$(blocked_domains_json "$DRAFT" "${1:-}") || { die '配置中的屏蔽域名列表无效。'; return 1; }
    st_filter --rawfile domains <(printf '%s' "$domains") \
        "$JQ_EGRESS_FLAG"'.egress = {cn: (.egress.cn | egress_flag), bt: (.egress.bt | egress_flag), block_domains: ($domains | fromjson)}' || return 1
    normalize_landing_outbounds
}

normalize_draft_for_apply() {
    normalize_draft_layout "${1:-}" || return 1
    normalize_node_name || return 1
    sync_self_site || return 1
    if scheme_has_reality "$(scheme)" && [[ $(st .reality.fp) != chrome ]]; then st_sets .reality.fp chrome; fi
}

scheme() { st .scheme; }

needs_nginx() {
    scheme_has_reality "$(scheme)" && [[ $(st .reality.guard) == nginx ]]
}

ss_core() {
    if jq -e "$JQ_EGRESS_FLAG"'.scheme == "ss" and (.landings | length) == 0
        and (.egress.cn | egress_flag) == 0 and (.egress.bt | egress_flag) == 0
        and (.outbound == "v4first" or .outbound == "v6first")' "$DRAFT" >/dev/null && ss_arch_supported; then
        printf 'ss-rust'
    else
        printf 'xray'
    fi
}

needs_xray() { ! needs_ss_rust; }

needs_ss_rust() { [[ $(ss_core) == ss-rust ]]; }

# Hysteria 2 and mappings that take UDP. Hysteria 2 itself is the only caller with "udp".
udp_in_draft() {
    local rc=0
    [[ -n $DRAFT ]] || return 1
    valid_port "$1" || return 2
    jq -e --argjson p "$((10#$1))" --arg who "$2" '[(if $who != "udp" and (.scheme | endswith("hy2")) then .hy2.port else empty end),
        ((.homes // [])[].maps[] | select(.net | contains("udp")) | .port)] | index($p) != null' "$DRAFT" >/dev/null 2>&1 || rc=$?
    (( rc <= 1 )) && return "$rc"
    return 2
}

port_in_draft() {
    local rc
    [[ -n $DRAFT ]] || return 1
    valid_port "$1" || return 2
    jq -se --argjson p "$((10#$1))" '
        if length == 1 and (.[0].users | type) == "array" then .[0] else error("invalid draft") end
        | [.reality.port, .reality.internal, .reality.gate, .enc.port, .ss.port, .users[].port, (.homes // [])[].maps[].port]
        | map(select(. != null))
        | if all(.[]; type == "number" and . == floor and . >= 0 and . <= 65535)
          then index($p) != null else error("invalid port") end' "$DRAFT" >/dev/null 2>&1 && return 0
    rc=$?
    (( rc == 1 )) && return 1
    return 2
}

public_ports() {
    local s reality=false enc=false ss=false hy2=false web=false
    s=$(scheme) && in_list "$s" "${SCHEMES[@]}" || return 1
    if scheme_has_reality "$s"; then reality=true; fi
    if scheme_has_enc_inbound "$s"; then enc=true; fi
    if scheme_has_ss "$s"; then ss=true; fi
    if scheme_has_hy2 "$s"; then hy2=true; fi
    if web_port80_on; then web=true; fi
    jq -er --argjson reality "$reality" --argjson enc "$enc" --argjson ss "$ss" --argjson hy2 "$hy2" --argjson web "$web" '
        def port:
            if type == "number" and . == floor and . >= 1 and . <= 65535 then . else error("invalid port") end;
        def row($proto; $p; $port_name): "\($proto) \($p | port) \($port_name)";
        .scheme as $scheme
        | [if $reality then row("tcp"; .reality.port; "REALITY") else empty end,
           if $web then row("tcp"; 80; "网页") else empty end,
           if $hy2 then row("udp"; .hy2.port; "HY2") else empty end,
           if $enc then row("tcp"; .enc.port; "VLESS-ENC") else empty end,
           if $ss then row("tcp"; .ss.port; "SS2022"), row("udp"; .ss.port; "SS2022") else empty end,
           (.users[] | select(.port != null and .port != 0)
             | ("落地" + (.name | ltrimstr("landing"))) as $port_name
             | if ($port_name | test("[[:cntrl:]]")) then error("invalid port label") else
                 row("tcp"; .port; $port_name), (if $scheme == "ss" then row("udp"; .port; $port_name) else empty end) end),
           ((.homes // [])[] | ("内网" + (.tag | ltrimstr("home")) + "映射") as $n | .maps[] | .port as $p | .net | split(",")[] | row(.; $p; $n))]
        | .[]' "$DRAFT"
}

draft_new() {
    local s=$1 p rc
    PREVIEW_NOTES=()
    jq -n --arg s "$s" --arg v4 "$NET_V4" --arg v6 "$NET_V6" --argjson schema "$STATE_SCHEMA" \
        --arg default_domain "$DEFAULT_BLOCK_DOMAIN" --arg name "$(default_node_name)" --argjson jitter "$(limit_jitter_new)" '{
        schema: $schema, scheme: $s, name: $name, name_initialized: 1, script: "", installed_at: "",
        net: {host: (if $v4 != "" then $v4 elif $v6 != "" then $v6 else "" end), v4: $v4, v6: $v6, manual: 0, v6_link: 1},
        outbound: (if $v4 == "" and $v6 != "" then "v6first" else "v4first" end),
        bbr: 1, firewall: "auto",
        egress: {cn: 0, bt: 0, block_domains: [$default_domain]},
        core: {xray: "latest", ss: "latest"},
        reality: {port: 0, internal: 0, gate: 0, sni: "", sni_auto: 1, private_key: "", public_key: "", short_id: "",
                  fp: "chrome", guard: "nginx", limit: "orig", limit_custom: {ua: 8192, ur: 1024, da: 32768, dr: 2048},
                  limit_jitter: $jitter, conn_ip: 256, conn_total: 4096,
                  mldsa65: 0, mldsa65_seed: "", mldsa65_verify: ""},
        xhttp: {path: "", xmux: null, enc: 0, split: "v6_up_v4_down"},
        enc: {port: 0, rtt: "1rtt", shape: "random", auth: "x25519", ticket: "600s", pad: "off",
              pad_client: "", pad_server: "", server_key: "", client_key: ""},
        ss: {port: 0, method: "2022-blake3-aes-128-gcm", password: ""},
        users: [{name: "direct", id: "", out: "direct"}],
        landings: [],
        meta: {nginx_packages: [], nginx_hash: "", created_user: 0, selinux_note: 0, fw_rules: [], extra_packages: []}
    }' > "$DRAFT"
    PORT_NOTE=''
    if scheme_has_reality "$s"; then
        p=443
        rc=0; port_foreign tcp 443 || rc=$?
        (( rc <= 1 )) || { port_query_failed; return 1; }
        if (( rc == 0 )); then
            p=$(random_free_port) || return 1
            if [[ $s == triple ]]; then note_add "TCP 443 被 $(port_owner_label tcp 443) 占用，REALITY 改用随机端口 $p。"
            else PORT_NOTE="443 已被 $(port_owner_label tcp 443) 占用"; fi
        fi
        st_set .reality.port "$p"
        if selinux_enforcing; then
            st_sets .reality.guard xray
            st_set .meta.selinux_note 1
        fi
    fi
    if scheme_has_hy2 "$s"; then
        hy2_defaults || return 1
        rc=0; port_foreign udp 443 || rc=$?
        (( rc <= 1 )) || { port_query_failed; return 1; }
        if (( rc == 0 )); then
            p=$(random_free_port) || return 1
            st_set .hy2.port "$p" || return 1
            note_add "UDP 443 被 $(port_owner_label udp 443) 占用，Hysteria 2 改用随机端口 $p。"
        fi
    fi
    if scheme_has_ss "$s"; then
        p=$(random_free_port) || return 1
        st_set .ss.port "$p"
    fi
    if scheme_has_enc_inbound "$s"; then
        p=$(random_free_port) || return 1
        st_set .enc.port "$p"
    fi
    if [[ $(scheme_transport "$s") == xhttp ]]; then
        p=$(random_path) || return 1
        st_sets .xhttp.path "$p"
    fi
    if [[ $s == enc-split ]]; then
        st_filter '.enc.auth = "mlkem768" | .enc.pad = "aggressive"'
    fi
    return 0
}

finalize_identity() {
    local xray=$1 s out i kind id rows p private public secret field rc ids ss_bytes=0 ss_format=saved
    local -a generated=()
    s=$(scheme)
    if scheme_has_ss "$s"; then
        ss_bytes=$(ss_key_bytes "$(st .ss.method)") || return 1
        if needs_ss_rust; then ss_format=canonical; fi
    fi
    # Validate the JSON strings before Bash can strip NULs or trailing newlines.
    # Existing VLESS IDs need no update. SS entry passwords also need length checks.
    rows=$(jq -r --arg scheme "$s" '.users | to_entries[] | .value as $user |
        ($user.id | if . == null then "" elif type == "string" and (test("[[:cntrl:]]") | not)
            then . else error("invalid entry credential") end) as $id |
        (if $scheme == "ss" and $user.name != "direct" then [.key, "ss", $id]
         elif $id == "" then [.key, "uuid", ""]
         else empty end) | @tsv' "$DRAFT") || {
        die '入口凭据须为不含控制字符的文本，请核对草稿。'; return 1;
    }
    while IFS=$'\t' read -r i kind id; do
        [[ -n $i ]] || continue
        if [[ $kind == ss ]]; then
            if [[ -n $id ]]; then
                valid_ss_password "$id" "$ss_bytes" saved || { die 'SS2022 独立入口密码长度或格式有误，请在「SS2022 → 填写密码」修正。'; return 1; }
                continue
            fi
            id=$(rand_b64 "$ss_bytes") || return 1
        else
            id=$(new_uuid) || return 1
        fi
        [[ -n $id ]] || { die '生成用户凭据失败。'; return 1; }
        generated+=("$i"$'\t'"$id")
    done <<< "$rows"
    if (( ${#generated[@]} )); then
        st_filter --argjson count "${#generated[@]}" --rawfile updates <(printf '%s\n' "${generated[@]}") '
            ($updates | split("\n")) as $rows
            | if ($rows | length) != ($count + 1) or $rows[-1] != "" then error("incomplete credential list")
              else reduce ($rows[:-1][] | split("\t")) as $pair
                (.; .users[($pair[0] | tonumber)].id = $pair[1]) end' || return 1
    fi
    if scheme_has_reality "$s"; then
        private=$(st .reality.private_key) || return 1
        public=$(st .reality.public_key) || return 1
        if [[ -z $private ]]; then
            [[ -z $public ]] || { die 'REALITY 私钥缺失。请从备份恢复原密钥对，或在「高级设置 → 密钥对」导入新密钥对并重新分发链接。'; return 1; }
            out=$(timeout -k 2 15 "$xray" x25519) || { die 'Xray 生成 REALITY 密钥失败或超时。'; return 1; }
            private=$(awk '/PrivateKey:|Private key:/{print $NF; exit}' <<< "$out")
            public=$(awk '/Password \(PublicKey\):|Password:|Public key:/{print $NF; exit}' <<< "$out")
            valid_raw_key "$private" 32 && valid_raw_key "$public" 32 || { die '无法解析 REALITY 密钥。'; return 1; }
            store_keypair reality "$private" "$public" || return 1
        else
            local derived
            valid_raw_key "$private" 32 && derived=$(keypair_public x25519 "$private") && valid_raw_key "$derived" 32 ||
                { die '无法从 REALITY 私钥派生公钥，请检查密钥和 OpenSSL。'; return 1; }
            if [[ -z $public ]]; then
                st_sets .reality.public_key "$derived" || return 1
            elif [[ $derived != "$public" ]]; then
                die 'REALITY 公私钥不匹配，请在「高级设置 → 密钥对」重新导入。'; return 1
            fi
        fi
        if mldsa_on; then finalize_mldsa_keys "$xray" || return 1; fi
        ids=$(reality_short_ids) || return 1
        if [[ $ids == '[]' ]]; then
            secret=$(rand_hex 8) || return 1
            [[ $secret =~ ^[0-9a-f]{16}$ ]] || { die '生成 REALITY shortId 失败。'; return 1; }
            ids=$(jq -cn --arg sid "$secret" '[$sid]') || return 1
        fi
        set_reality_short_ids "$ids" || return 1
        if [[ $(st .reality.guard) == nginx ]]; then field=.reality.internal; else field=.reality.gate; fi
        p=$(st "$field")
        rc=0
        if [[ $p != 0 ]]; then
            port_foreign tcp "$p" || rc=$?
            (( rc <= 1 )) || { port_query_failed; return 1; }
        fi
        if [[ $p == 0 ]] || (( rc == 0 )); then
            p=$(random_free_port) || return 1
            st_set "$field" "$p"
        fi
    fi
    if scheme_has_hy2 "$s"; then finalize_hy2 "$xray" || return 1
    elif self_site_on; then valid_domain "$(st .hy2.domain)" || { die '偷自己还没有填写有效的域名。'; return 1; }; fi
    if needs_enc_keys; then
        private=$(st .enc.server_key) || return 1
        public=$(st .enc.client_key) || return 1
        if [[ -z $private && -n $public ]]; then
            die 'VLESS-ENC 私钥缺失。请从备份恢复原密钥对，或在「高级设置 → 密钥对」导入新密钥对并重新分发链接。'
            return 1
        fi
        local auth want line_dec line_enc private_bytes=32 public_bytes=32
        normalize_enc_auth || return 1
        auth=$(st .enc.auth) || return 1
        case $auth in
            x25519) want='Authentication: X25519' ;;
            mlkem768) want='Authentication: ML-KEM-768'; private_bytes=64; public_bytes=1184 ;;
            *) die '无法识别 VLESS-ENC 的认证方式，请检查草稿或恢复备份。'; return 1 ;;
        esac
        if [[ -z $public ]]; then
            if [[ -n $private ]]; then
                valid_raw_key "$private" "$private_bytes" && public=$(keypair_public "$auth" "$private") && valid_raw_key "$public" "$public_bytes" ||
                    { die "无法从 $(auth_label "$auth") 私钥恢复公钥。请检查本机 OpenSSL 是否支持该算法，或从备份恢复原密钥对。"; return 1; }
            else
                out=$(timeout -k 2 15 "$xray" vlessenc) || { die 'Xray 生成 VLESS-ENC 密钥失败或超时。'; return 1; }
                line_dec=$(awk -v w="$want" '/Authentication:/{f=index($0,w)>0;next} f && /"decryption":/{sub(/.*"decryption": *"/,""); sub(/".*/,""); print; exit}' <<< "$out")
                line_enc=$(awk -v w="$want" '/Authentication:/{f=index($0,w)>0;next} f && /"encryption":/{sub(/.*"encryption": *"/,""); sub(/".*/,""); print; exit}' <<< "$out")
                private=${line_dec##*.}; public=${line_enc##*.}
                valid_raw_key "$private" "$private_bytes" && valid_raw_key "$public" "$public_bytes" ||
                    { die '无法解析 Xray 生成的 VLESS-ENC 密钥。'; return 1; }
            fi
            store_keypair enc "$private" "$public" || return 1
        else
            valid_raw_key "$private" "$private_bytes" && valid_raw_key "$public" "$public_bytes" ||
                { die 'VLESS-ENC 密钥格式与认证方式不符，请从备份导入原密钥对。'; return 1; }
            # Older OpenSSL versions need an actual handshake to verify a saved ML-KEM pair.
            local derived_enc
            if derived_enc=$(keypair_public "$auth" "$private"); then
                [[ $derived_enc == "$public" ]] || { die 'VLESS-ENC 公私钥不匹配，请从备份导入配对的密钥。'; return 1; }
            elif [[ $auth == mlkem768 ]]; then
                verify_mlkem_pair "$xray" "$private" "$public" || {
                    die 'ML-KEM 本机握手未通过。请检查密钥对和回环监听后重新应用。'; return 1;
                }
            else
                die '无法核验 VLESS-ENC 的 X25519 密钥，请检查 OpenSSL。'; return 1
            fi
        fi
    fi
    if (( ss_bytes )); then
        secret=$(jq -er '.ss.password | if . == null then "" else strings | select(test("[[:cntrl:]]") | not) end' "$DRAFT") || {
            die 'SS2022 主入口密码须为不含控制字符的文本，请在「SS2022 → 填写密码」修正。'; return 1;
        }
        if [[ -z $secret ]]; then
            secret=$(rand_b64 "$ss_bytes") && valid_ss_password "$secret" "$ss_bytes" || { die '生成 SS2022 密钥失败。'; return 1; }
            st_filter --rawfile pw <(printf '%s' "$secret") '.ss.password = $pw' || return 1
        elif ! valid_ss_password "$secret" "$ss_bytes" "$ss_format"; then
            die 'SS2022 主入口密码无效，请在「SS2022 → 填写密码」输入对应长度的标准 Base64。'; return 1
        fi
    fi
    return 0
}

state_ok() {
    local file=${1:-$STATE} schema=${2:-$STATE_SCHEMA}
    [[ ! -L $file && -f $file ]] || return 1
    jq -es --argjson schema "$schema" --arg schemes "${SCHEMES[*]}" '
        length == 1 and (.[0] |
            type == "object" and (.schema | tostring) == ($schema | tostring)
            and (.scheme | type) == "string"
            and (.scheme as $s | ($schemes | split(" ") | index($s)) != null)
            and (.net | type) == "object" and (.core | type) == "object"
            and (.users | type) == "array" and any(.users[]; .name == "direct" and .out == "direct")
            and (.landings | type) == "array" and (.meta | type) == "object")
    ' "$file" >/dev/null 2>&1
}

migrate_state() {
    local f tmp jitter
    for f in "$STATE" "$DATA_DIR/state.prev.json"; do
        state_ok "$f" 4 || continue
        jitter=$(limit_jitter_new) || return 1
        tmp=$(mktemp "$f.XXXXXX") || return 1
        if jq -e --argjson s "$STATE_SCHEMA" --argjson j "$jitter" '.schema = $s
            | .reality.limit_jitter = (.reality.limit_jitter // $j)' "$f" > "$tmp" \
            && [[ -s $tmp ]] && chmod 600 "$tmp" && mv -fT -- "$tmp" "$f"; then continue; fi
        rm -f -- "$tmp"
        die "迁移配置失败，已保留原文件：$f"
        return 1
    done
    return 0
}

prepare_new_draft() {
    local s
    s=$(scheme)
    if scheme_has_reality "$s" && ! self_site_on && [[ -z $(st .reality.sni) ]]; then
        local d
        if sni_auto_select d; then
            st_sets .reality.sni "$d"
            st_set .reality.sni_auto 1
            if (( ASSUME_YES )); then
                ui_line "伪装站点 $d（$SNI_BEST_MS ms）"
                ! site_flagged "$d" || ui_warn 'Xray 提示这个站点更容易让 IP 被封，建议安装后更换。'
            fi
        else
            note_add '未找到可用伪装站点，请在「伪装站点」中填写。'
        fi
    fi
    if [[ $(st .meta.selinux_note) == 1 ]]; then
        note_add 'SELinux 处于强制模式，前置防护改用 Xray 内置方式。'
    fi
}

carry_meta_from_state() {
    local domains
    state_ok || return 0
    domains=$(blocked_domains_json "$STATE") || { die '已安装配置中的屏蔽域名列表无效。'; return 1; }
    st_filter --slurpfile o "$STATE" --rawfile domains <(printf '%s' "$domains") '
        .egress.block_domains = ($domains | fromjson)
        | .meta = (.meta + ($o[0].meta // {}
            | {nginx_packages, nginx_hash, created_user, created_user_ids, created_dirs, fw_rules, extra_packages, source_files}
            | with_entries(select(.value != null))))
        | .name = ($o[0].name // .name)
        | .name_initialized = ($o[0].name_initialized // 0)
        | .firewall = ($o[0].firewall // .firewall)' || return 1
    normalize_node_name
}

# These three schemes share the same users. Moving between them keeps UUIDs, keys and landings.
carry_users_from_state() {
    local new old
    state_ok || return 0
    new=$(scheme) && old=$(jq -r .scheme "$STATE") || return 1
    in_list "$new" reality-raw reality-hy2 hy2 && in_list "$old" reality-raw reality-hy2 hy2 && [[ $new != "$old" ]] || return 0
    st_filter --slurpfile o "$STATE" --argjson reality "$(scheme_has_reality "$new" && scheme_has_reality "$old" && echo true || echo false)" \
        --argjson hy2 "$(scheme_has_hy2 "$new" && scheme_has_hy2 "$old" && echo true || echo false)" '$o[0] as $s
        | .users = $s.users | .landings = $s.landings | .homes = ($s.homes // []) | .outbound = $s.outbound | .bbr = $s.bbr | .core = $s.core
        | .egress = ($s.egress // .egress)
        | if $s.net.manual == 1 then .net = $s.net else
            .net.v4 = (if .net.v4 == "" then ($s.net.v4 // "") else .net.v4 end) | .net.v6 = (if .net.v6 == "" then ($s.net.v6 // "") else .net.v6 end)
            | .net.v6_link = ($s.net.v6_link // 1)
            | ($s.net.host // "") as $h | .net.host = (if $h == "" then .net.host elif $h == $s.net.v4 then .net.v4 elif $h == $s.net.v6 then .net.v6 else $h end) end
        | (if $s.scheme == "reality-hy2" or $s.reality.self == 1 then $s.hy2 else null end) as $own
        | if $reality then .reality = $s.reality else . end
        | if $hy2 then .hy2 = $s.hy2 | .site = ($s.site // .site)
          elif $own != null and (.hy2 != null or $reality) then .hy2 = ($own + (if .hy2 != null then {port: .hy2.port} else {} end)) | .site = $s.site else . end
        | if $reality and .scheme == "reality-raw" and $own != null then .reality.self = 1 else . end' || return 1
    if ! reverse_supported "$new" && [[ $(homes_json) != '[]' ]]; then
        st_filter '.homes = [] | .users |= map(select(.out | startswith("home") | not))' || return 1
        note_add '这个方案不支持反向代理，内网机器的设置不会保留。'
    fi
    hy2_adopt_passwords || return 1
    PORT_NOTE=''
    PREVIEW_NOTES=("${PREVIEW_NOTES[@]/确认安装后，将替换现有方案并生成新节点。/沿用现有的 UUID、密钥、落地和出口设置。}")
    if [[ $new == reality-hy2 && $old == reality-raw && $(jq -r '.reality.self // 0' "$STATE") != 1 ]]; then note_add 'REALITY 会改用你自己的域名，旧 REALITY 链接需要更新。'
    elif [[ $new != hy2 && $old != hy2 ]]; then note_add 'REALITY 继续偷自己，旧 REALITY 链接照常可用。'; fi
    normalize_draft_for_apply
}

check_state_file() {
    [[ -e $STATE || -L $STATE ]] || return 0
    [[ ! -L $STATE && -f $STATE ]] || fatal "状态文件须为普通文件，请先核查：$STATE"
    state_ok && return 0
    local sv
    sv=$(jq -r '.schema // 0' "$STATE" 2>/dev/null || true)
    if [[ $sv =~ ^[1-9][0-9]{0,8}$ ]] && (( 10#$sv > STATE_SCHEMA )); then
        fatal "配置格式 $sv 高于脚本 v$SCRIPT_VERSION 的支持范围，请用新版脚本打开。"
    fi
    ui_err "状态文件无法识别：$STATE"
    if prev_state_ok; then
        ui_note '可用以下命令恢复上一次配置，再运行脚本：'
        ui_code "  cp $DATA_DIR/state.prev.json $STATE"
    fi
    exit 1
}

prev_state_ok() {
    state_ok "$DATA_DIR/state.prev.json"
}

save_prev_state() {
    state_ok || return 0
    local a b
    a=$(jq -S -c 'del(.installed, .installed_at, .updated_at, .script, .meta, .name_initialized)' "$STATE") || return 1
    b=$(jq -S -c 'del(.installed, .installed_at, .updated_at, .script, .meta, .name_initialized)' "$DRAFT") || return 1
    [[ $a != "$b" ]] || return 0
    atomic_install "$STATE" "$DATA_DIR/state.prev.json" 600
}

require_state() {
    STATE_READY=0
    if ! state_ok; then
        ui_warn '还没有安装，请先在主页选择「安装」。'
        return 0
    fi
    load_state_draft
    STATE_READY=1
}

load_update_draft() {
    DRAFT=$STAGE/draft.json
    cp -f -- "$STATE" "$DRAFT" || return 1
    # Updating a core must preserve the installed state without normalizing it.
    jq -e "$JQ_EGRESS_FLAG"'[.egress.cn, .egress.bt] | map(egress_flag)' "$DRAFT" >/dev/null 2>&1 ||
        { die '出口限制的开关无效，请检查 state.json 中的 egress.cn 和 egress.bt。'; return 1; }
}
