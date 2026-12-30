# The domain, its DNS check, and a certificate from a public CA that renews itself.

readonly ACME_VERSION=3.1.8
readonly ACME_SHA256=b605e8d65db2002d4c54d1f065d67c3317b7758cf1fe2ebb61bbefc5635d2c7b
readonly ACME_CF_SHA256=a908b175d0347c2a5d76d631e509318cb73d1e552fdedb27fd5e83a4354b5dcc
readonly ACME_SERVER=letsencrypt
# Published at https://www.cloudflare.com/ips/
readonly CLOUDFLARE_V4='173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18
    108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15
    104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22'

DOMAIN_CHECKED='' DOMAIN_STATE='' DOMAIN_NOTE='' CERT_ERR=''

ipv4_number() {
    local a b c d
    IFS=. read -r a b c d <<< "$1"
    printf '%d' $(( (10#$a << 24) + (10#$b << 16) + (10#$c << 8) + 10#$d ))
}

cloudflare_ip() {
    local key net n bits
    key=$(ip_key "$1") || return 1
    case $key in
        v6:2400:cb00:*|v6:2405:8100:*|v6:2405:b500:*|v6:2606:4700:*|v6:2803:f800:*|v6:2a06:98c[0-7]:*|v6:2c0f:f248:*) return 0 ;;
        v6:*) return 1 ;;
    esac
    valid_ipv4 "$1" || return 1
    n=$(ipv4_number "$1")
    for net in $CLOUDFLARE_V4; do
        bits=$(( 32 - ${net#*/} ))
        (( n >> bits != $(ipv4_number "${net%/*}") >> bits )) || return 0
    done
    return 1
}

# Ask public resolvers directly. The local one may still cache the record from before a change.
dns_public_ips() {
    local domain=$1 base type body rows part
    for base in https://cloudflare-dns.com/dns-query https://dns.google/resolve; do
        rows=''
        for type in A AAAA; do
            body=$(curl -q --proto '=https' --tlsv1.2 -fsS --connect-timeout 4 --max-time 8 --max-filesize 65536 \
                -H 'accept: application/dns-json' "$base?name=$domain&type=$type" 2>/dev/null) &&
                part=$(jq -r 'if .Status == 0 or .Status == 3 then (.Answer // [])[] | select(.type == 1 or .type == 28) | .data
                    else error("dns") end' <<< "$body" 2>/dev/null) || continue 2
            [[ -z $part ]] || rows+=$part$'\n'
        done
        printf '%s' "$rows"
        return 0
    done
    return 1
}

# DOMAIN_STATE: ok, none, proxied (orange cloud), other (another machine) or unknown.
domain_check() {
    local domain=$1 rows ip key mine='' proxied=0 match=0 other='' v
    DOMAIN_CHECKED=$domain DOMAIN_STATE=unknown DOMAIN_NOTE='解析未核实'
    for v in "$NET_V4" "$NET_V6" "$(st .net.v4)" "$(st .net.v6)"; do
        [[ -n $v ]] && key=$(ip_key "$v") && mine+=" $key "
    done
    rows=$(dns_public_ips "$domain") || return 0
    if [[ -z $rows ]]; then
        DOMAIN_STATE=none DOMAIN_NOTE='还没有解析记录'
        return 0
    fi
    while IFS= read -r ip; do
        key=$(ip_key "$ip") || continue
        if [[ $mine == *" $key "* ]]; then match=1
        elif cloudflare_ip "$ip"; then proxied=1
        else other=$ip; fi
    done <<< "$rows"
    if (( proxied )); then DOMAIN_STATE=proxied DOMAIN_NOTE='橙色云朵，须改为仅 DNS'
    elif [[ -n $other ]]; then DOMAIN_STATE=other DOMAIN_NOTE="解析到了 $other，不是本机"
    elif (( match )); then DOMAIN_STATE=ok DOMAIN_NOTE='解析正确'; fi
}

domain_state_help() {
    case $1 in
        none) printf '%s' '查不到解析记录。请先在 Cloudflare 添加记录，等一两分钟再检查。' ;;
        proxied) printf '%s' '域名开着 Cloudflare 代理（橙色云朵），流量到不了本机。请改为「仅 DNS」，云朵变灰后再检查。' ;;
        other) printf '%s' '解析指向另一台机器。请核对记录；本机没有 IPv6 时，请删掉 AAAA 记录。' ;;
        unknown) printf '%s' '暂时查不到解析结果，请确认域名已指向本机。' ;;
    esac
}

cert_live_dir() { printf '%s/live/%s' "$CERT_DIR" "$1"; }

cert_verify_mode() { if [[ $(st .hy2.verify) == dns ]]; then printf 'dns'; else printf 'http'; fi; }

# Port 80 stays open for renewals.
cert_needs_port80() { cert_on && [[ $(cert_verify_mode) == http ]]; }

# Accept only a certificate that ends at a root this system trusts. A self-signed one never passes.
cert_check() {
    local domain=$1 dir=${2:-} min=${3:-0} crt key a b
    [[ -n $dir ]] || dir=$(cert_live_dir "$domain")
    crt=$dir/fullchain.pem key=$dir/key.pem CERT_ERR=''
    if [[ -L $crt || ! -f $crt || -L $key || ! -f $key ]]; then CERT_ERR='还没有证书'; return 1; fi
    a=$(timeout -k 2 5 openssl x509 -in "$crt" -noout -pubkey 2>/dev/null) &&
        b=$(timeout -k 2 5 openssl pkey -in "$key" -pubout 2>/dev/null) && [[ -n $a && $a == "$b" ]] ||
        { CERT_ERR='证书与私钥不匹配'; return 1; }
    timeout -k 2 5 openssl x509 -in "$crt" -noout -checkend "$min" >/dev/null 2>&1 || { CERT_ERR='证书已过期或即将过期'; return 1; }
    a=$(openssl x509 -in "$crt" -noout -subject_hash 2>/dev/null) && b=$(openssl x509 -in "$crt" -noout -issuer_hash 2>/dev/null) &&
        [[ $a != "$b" ]] || { CERT_ERR='自签证书不可用'; return 1; }
    timeout -k 2 10 openssl verify -purpose sslserver -verify_hostname "$domain" -untrusted "$crt" "$crt" >/dev/null 2>&1 ||
        { CERT_ERR='证书不受系统信任，或与域名不符'; return 1; }
}

# Print the days left and whether a third or less of the lifetime remains.
cert_age() {
    local crt start end now
    crt=$(cert_live_dir "$1")/fullchain.pem
    start=$(openssl x509 -in "$crt" -noout -startdate 2>/dev/null) && end=$(openssl x509 -in "$crt" -noout -enddate 2>/dev/null) &&
        start=$(date -d "${start#*=}" +%s) && end=$(date -d "${end#*=}" +%s) && now=$(date +%s) && (( end > start )) || return 1
    printf '%d %d' $(( end > now ? (end - now) / 86400 : 0 )) $(( (end - now) * 3 <= end - start ))
}

cert_needed() {
    cert_on || return 1
    ! cert_check "$(st .hy2.domain)" '' 259200
}

acme_prepare() {
    local home=$CERT_DIR/acme file sum want
    [[ ! -L $CERT_DIR ]] && (umask 022 && mkdir -p -- "$CERT_DIR") && mkdir -p -- "$home/dnsapi" &&
        chmod 755 "$CERT_DIR" && chmod 700 "$home" "$home/dnsapi" || { die "无法创建证书目录：$CERT_DIR"; return 1; }
    for file in acme.sh dnsapi/dns_cf.sh; do
        want=$ACME_SHA256; [[ $file == acme.sh ]] || want=$ACME_CF_SHA256
        if [[ -f $home/$file && ! -L $home/$file ]] && sum=$(sha256sum < "$home/$file") && [[ ${sum%% *} == "$want" ]]; then continue; fi
        fetch "https://raw.githubusercontent.com/acmesh-official/acme.sh/$ACME_VERSION/$file" "$STAGE/acme-download" || return 1
        sum=$(sha256sum < "$STAGE/acme-download") && [[ ${sum%% *} == "$want" ]] ||
            { die 'acme.sh 的校验值不符，已停止使用。'; return 1; }
        atomic_install "$STAGE/acme-download" "$home/$file" 700 || return 1
    done
}

cert_failure_hint() {
    if grep -qiE 'rateLimited|too many (certificates|failed|new orders)' "$STEP_LOG"; then
        printf '%s' "申请次数已达 Let's Encrypt 上限，请按日志提示的时间再试。"
    elif [[ $1 == dns ]] && grep -qiE 'invalid domain|invalid access token|authentication error|invalid request headers|error add txt|didn.t specify a cloudflare' "$STEP_LOG"; then
        printf '%s' 'Cloudflare Token 无效，或没有这个域名的 DNS 编辑权限。'
    elif grep -qiE 'timeout during connect|connection refused|error getting validation data' "$STEP_LOG"; then
        printf '%s' '验证服务器连不上本机 TCP 80。请放行云安全组，或改用 Cloudflare API。'
    elif grep -qiE 'dns problem|nxdomain|no valid ip' "$STEP_LOG"; then
        printf '%s' '域名解析还没有生效，请稍后再试。'
    elif grep -qiE 'invalid response|unauthorized' "$STEP_LOG"; then
        printf '%s' '验证请求到了别的服务器，请核对域名解析。'
    elif [[ $1 == http ]]; then
        printf '%s' '请确认域名指向本机，并且公网能访问本机的 TCP 80。'
    else
        printf '%s' '请核对 Token 的权限和域名，详情见下方日志。'
    fi
}

# Get a certificate and publish it. Nothing in use changes before the new one passes cert_check.
cert_issue() {
    local domain=$1 mode home=$CERT_DIR/acme new=$STAGE/cert-new child rc=0 token=''
    local -a args=(--issue --home "$home" --server "$ACME_SERVER" --keylength ec-256 --force -d "$domain")
    mode=$(cert_verify_mode)
    if [[ $mode == dns ]]; then
        token=$(st .hy2.cf_token)
        [[ -n $token ]] || { die '还没有填写 Cloudflare API Token。'; return 1; }
        args+=(--dns dns_cf)
    elif web_answers_80; then
        (umask 022 && mkdir -p -- "$CERT_DIR/webroot") || return 1
        args+=(--webroot "$CERT_DIR/webroot")
    else
        port_foreign tcp 80 || rc=$?
        (( rc <= 1 )) || { port_query_failed; return 1; }
        if (( rc == 0 )); then
            die "TCP 80 被 $(port_owner_label tcp 80) 占用，无法完成 HTTP 验证。" '请停掉该程序，或在「域名证书」改用 Cloudflare API。'; return 1
        fi
        if [[ -n $(listeners tcp 80) ]]; then
            die '现在运行的方案正在使用 TCP 80，无法完成 HTTP 验证。' '请先把用到 80 的端口映射或入站换个端口并应用，再回来更换方案。'; return 1
        fi
        # Without socat acme.sh answers through python3, but closes before it has read the request.
        # The check then sees a reset connection now and then, so python3 is only the second choice.
        if ! have socat; then
            pkg_refresh >> "$STEP_LOG" 2>&1 || true
            pkg_install --no-remove socat >> "$STEP_LOG" 2>&1 || have python3 || { die '安装 socat 失败，无法完成 HTTP 验证。'; return 1; }
        fi
        args+=(--standalone)
    fi
    acme_prepare || return 1
    rc=0
    CF_Token=$token timeout -k 5 420 sh "$home/acme.sh" "${args[@]}" \
        </dev/null >> "$STEP_LOG" 2>&1 3>&- 4>&- 5>&- 8>&- 9>&- &
    child=$!
    wait "$child" || rc=$?
    # The token lives in the settings only.
    [[ ! -f $home/account.conf ]] || sed -i '/^SAVED_CF_/d' "$home/account.conf" || return 1
    if (( rc )); then die "域名证书申请失败：$domain" "$(cert_failure_hint "$mode")"; return 1; fi
    rm -rf -- "$new" && mkdir -m 700 -- "$new" &&
        cp -- "$home/${domain}_ecc/fullchain.cer" "$new/fullchain.pem" && cp -- "$home/${domain}_ecc/$domain.key" "$new/key.pem" ||
        { die '找不到新证书文件。'; return 1; }
    cert_check "$domain" "$new" 86400 || { die "新证书未通过检查：$CERT_ERR。"; return 1; }
    cert_publish "$domain" "$new"
}

cert_owner() {
    if timeout -k 2 5 getent group "$SERVICE_USER" >/dev/null 2>&1; then printf 'root:%s' "$SERVICE_USER"; else printf 'root:root'; fi
}

cert_publish() {
    local live owner
    live=$(cert_live_dir "$1")
    owner=$(cert_owner)
    (umask 022 && mkdir -p -- "$CERT_DIR/live" "$live") && atomic_install "$2/key.pem" "$live/key.pem" 640 '' "$owner" &&
        atomic_install "$2/fullchain.pem" "$live/fullchain.pem" 640 '' "$owner"
}

# The service account may not exist yet when the certificate arrives.
cert_grant_access() {
    local live
    live=$(cert_live_dir "$1")
    chown "$(cert_owner)" "$live/key.pem" "$live/fullchain.pem"
}

# Runs before the configuration is written, because the core reads the files when it tests it.
cert_obtain() {
    local domain kind proto port rc=0
    domain=$(st .hy2.domain)
    valid_domain "$domain" || { die '还没有填写有效的域名。'; return 1; }
    domain_check "$domain"
    case $DOMAIN_STATE in
        none|proxied) die "$domain：$DOMAIN_NOTE。" "$(domain_state_help "$DOMAIN_STATE")"; return 1 ;;
        other) ui_warn "$domain $DOMAIN_NOTE，验证可能失败。" ;;
    esac
    if cert_needs_port80; then
        while read -r proto port kind; do
            [[ $proto/$port != tcp/80 || $kind == 网页 ]] || { die 'HTTP 验证要用 TCP 80，请给入站换一个端口。'; return 1; }
        done <<< "$(public_ports)"
        kind=$(fw_kind)
        if [[ -n $kind && $(st '.firewall // "auto"') == auto ]]; then
            rc=0; fw_has "$kind" 80/tcp || rc=$?
            if (( rc )); then
                # Firewall changes need a transaction, so that a failure takes them back.
                tx_begin repair || return 1
                fw_sync keep || return 1
            fi
        fi
    fi
    cert_issue "$domain"
}

cert_timer_sync() {
    local unit=$SYSTEMD_DIR/zxray-cert file
    if ! cert_on; then cert_timer_remove; return; fi
    for file in "$unit.service" "$unit.timer"; do
        [[ ! -e $file && ! -L $file ]] || is_managed_file "$file" || { ui_warn "$file 不由本工具管理，未设置自动续期。"; return 1; }
    done
    atomic_write "$unit.service" 644 <<EOT && atomic_write "$unit.timer" 644 <<EOT2 || return 1
$MANAGED_TAG
[Unit]
Description=Renew the Xray Manager certificate
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment=HOME=/root
ExecStart=/bin/bash $SELF_SCRIPT_PATH --renew-cert
TimeoutStartSec=900
EOT
$MANAGED_TAG
[Unit]
Description=Check the Xray Manager certificate twice a day

[Timer]
OnCalendar=*-*-* 03,15:20:00
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOT2
    svc_reload_units && timeout -k 5 20 systemctl enable --now zxray-cert.timer >/dev/null 2>>"$STEP_LOG" ||
        { ui_warn '自动续期没有启用，请运行 systemctl enable --now zxray-cert.timer。'; return 1; }
}

cert_timer_remove() {
    local unit=$SYSTEMD_DIR/zxray-cert file found=0
    for file in "$unit.timer" "$unit.service"; do
        is_managed_file "$file" || continue
        if (( ! found )); then timeout -k 5 20 systemctl disable --now zxray-cert.timer >/dev/null 2>&1 || true; fi
        found=1
        rm -f -- "$file" || return 1
    done
    (( ! found )) || svc_reload_units
}

action_renew_cert() {
    local domain days due usable=0
    require_state
    (( STATE_READY )) || return 0
    if ! cert_on; then ui_line '当前方案不使用域名证书。'; return 0; fi
    domain=$(st .hy2.domain)
    if cert_check "$domain" && read -r days due < <(cert_age "$domain"; echo); then
        usable=1
        if (( ! due )); then
            ui_ok "$domain 的证书有效，还剩 $days 天。"
            [[ $ACTION == menu ]] || return 0
            ui_note '到期前会自动续期。同一域名每周只能申请 5 次。'
            # The timer and other sessions need not wait while someone reads this.
            pause_draft_lock || return 1
            ask_no '现在重新申请？' || return 0
            resume_draft_lock || return 1
        fi
    fi
    STEP_NO=0 STEP_TOTAL=1
    ui_blank
    ui_step '申请域名证书'
    : > "$STEP_LOG"
    cert_issue "$domain" || return 1
    cert_grant_access "$domain" || return 1
    web_reload_cert || true
    # Xray reads a replaced certificate within an hour. After an unusable one it may have stopped looking.
    if (( ! usable )) && scheme_has_hy2 "$(scheme)"; then svc_do restart xray || { die 'Xray 重启失败。'; return 1; }; fi
    ui_step_done
    read -r days due < <(cert_age "$domain"; echo) || true
    ui_ok "证书已更新，还剩 ${days:-?} 天。"
    (( ! usable )) || ! scheme_has_hy2 "$(scheme)" || ui_note 'Xray 会在一小时内自动载入，不中断连接。'
}

cert_summary() {
    local domain days due
    domain=$(st .hy2.domain)
    if ! cert_check "$domain"; then printf '%s' "$C_RED$CERT_ERR$C_RESET"; return 0; fi
    read -r days due < <(cert_age "$domain"; echo) || true
    if (( ${due:-0} && ${days:-0} < 10 )); then printf '%s' "${C_YELLOW}还剩 $days 天$C_RESET"
    else printf '%s' "${C_GREEN}有效，还剩 $days 天$C_RESET"; fi
}

# Status page rows.
cert_status() {
    local domain v
    domain=$(st .hy2.domain)
    ui_blank
    ui_group '域名证书'
    ui_kv '证书' "$(cert_summary)" "$domain"
    if ! timeout -k 2 5 systemctl is-active --quiet zxray-cert.timer 2>/dev/null; then v="${C_YELLOW}未启用$C_RESET"
    elif timeout -k 2 5 systemctl is-failed --quiet zxray-cert.service 2>/dev/null; then v="${C_YELLOW}上次失败$C_RESET"
    else v="${C_GREEN}已启用$C_RESET"; fi
    ui_kv '自动续期' "$v" '日志：journalctl -u zxray-cert'
    if web_on; then ui_kv '伪装网页' "$(web_page_label "$(web_page)")" "$(! self_site_on || web_url)"; fi
}

dm_build() {
    local mode domain note=''
    domain=$(st .hy2.domain)
    mode=$(cert_verify_mode)
    ui_page '域名证书'
    ui_hint "证书由 Let's Encrypt 签发并自动续期，不使用自签证书。"
    ui_blank
    [[ $DOMAIN_CHECKED != "$domain" ]] || note=$DOMAIN_NOTE
    tui_item 1 '域名' "${domain:-未填写}" "$note" "$(domain_state_help "$DOMAIN_STATE")"
    if [[ $mode == http ]]; then tui_item 2 '验证方式' 'HTTP' '使用 TCP 80，续期时也要用' '80 端口被网站占用或被屏蔽时，可改用 Cloudflare API。'
    elif [[ -n $(st .hy2.cf_token) ]]; then tui_item 2 '验证方式' 'Cloudflare API' '已填写 Token' '续期时继续使用这个 Token。'
    else tui_item 2 '验证方式' 'Cloudflare API' '还没有填写 Token' ''; fi
    tui_item 3 '检查解析' '' '重新查询域名记录' '须为「仅 DNS」（灰色云朵），并指向本机。'
    TUI_HELP_H=2
    TUI_FOOT='上下键 移动   回车 修改   Esc 返回'
}

ask_domain() {
    local v cur v4 v6 why='橙色云朵会挡在前面，流量到不了本机。' eg=www
    if scheme_has_hy2 "$(scheme)"; then why='橙色云朵不转发 UDP，hy2 会连不上。' eg=hy2; fi
    cur=$(st .hy2.domain)
    v4=${NET_V4:-$(st .net.v4)} v6=${NET_V6:-$(st .net.v6)}
    local -a rows=()
    [[ -z $v4 ]] || rows+=('A 记录' "$v4")
    [[ -z $v6 ]] || rows+=('AAAA 记录' "$v6${v4:+（可不加）}")
    [[ -z $cur ]] || rows+=('当前' "$cur")
    input_page '域名证书' '填写域名' "先在 Cloudflare 把域名解析到本机："$'\n'"1. DNS 里添加下面的记录，名称例如 $eg。"$'\n2. 代理状态选「仅 DNS」，云朵须是灰色。\n'"$why"$'\n'"记录生效后，填写完整域名，例如 $eg.example.com。" "${rows[@]}"
    while :; do
        read_line '域名：' v "$cur" || return 1
        [[ -n $v ]] || return 1
        v=${v,,}; v=${v%.}
        if valid_domain "$v"; then break; fi
        ui_warn '域名格式不正确，请填写完整域名，不带 https://。'
    done
    ui_line '正在检查解析…'
    domain_check "$v"
    [[ $v != "$cur" ]] || return 0
    set_hy2_domain "$v"
}

# Links that name the old domain as their address move along.
set_hy2_domain() {
    st_filter --arg d "$1" '(if (.net.host // "") != "" and .net.host == .hy2.domain then .net.host = $d else . end) | .hy2.domain = $d' && sync_self_site
}

valid_cf_token() { [[ $1 =~ ^[A-Za-z0-9_-]{30,128}$ ]]; }

ask_cf_token() {
    local v
    input_page --literal '域名证书' 'Cloudflare API Token' $'在 Cloudflare「我的个人资料 → API 令牌」创建。\n选模板「编辑区域 DNS」，区域只选你的主域名。\nToken 仅 root 可读，保存在本机用于续期。'
    while :; do
        read_line 'Token：' v '' literal || return 1
        [[ -n $v ]] || return 1
        if valid_cf_token "$v"; then st_secret .hy2.cf_token "$v"; return; fi
        ui_warn 'Token 格式不正确，请复制完整内容。'
    done
}

edit_domain() {
    local c cur sel=0
    if [[ -z $(st .hy2.domain) ]]; then ask_domain || return 0
    elif [[ $DOMAIN_CHECKED != "$(st .hy2.domain)" ]]; then domain_check "$(st .hy2.domain)"; fi
    while :; do
        tui_menu dm_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        case ${TUI_IKEYS[$TUI_CUR]} in
            1) ask_domain || true ;;
            2)
                cur=1; [[ $(cert_verify_mode) == http ]] || cur=2
                option_page c "$cur" '验证方式' '向证书机构证明域名归你所有。' \
                    'HTTP|只需放行 TCP 80' 'Cloudflare API|不占用 80 端口，需要 API Token'
                case $c in
                    1) st_sets .hy2.verify http ;;
                    2) ! ask_cf_token || st_sets .hy2.verify dns ;;
                esac ;;
            3) domain_check "$(st .hy2.domain)" ;;
        esac
    done
}
