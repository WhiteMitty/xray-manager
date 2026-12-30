# The Xray core: download, version, configuration.

arch_of() {
    local machine
    machine=$(uname -m) || return 1
    case "$machine" in
        x86_64|amd64) printf 'amd64' ;;
        aarch64|arm64|armv8) printf 'arm64' ;;
        armv7l|armv7|armv8l) printf 'arm' ;;
        armv6l) printf 'armv6' ;;
        armv5tel|armv5tejl) printf 'armv5' ;;
        i[3-6]86) printf '386' ;;
        s390x) printf 's390x' ;;
        riscv64|ppc64le|loongarch64) printf '%s' "$machine" ;;
        *) printf 'unknown' ;;
    esac
}

valid_xray_version() {
    local LC_ALL=C
    [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

xray_version_of() {
    local out v bin
    [[ ! -L $1 ]] && bin=$(trusted_executable_path "$1") || return 1
    out=$(timeout -k 2 5 "$bin" version 2>>"${STEP_LOG:-/dev/null}") || return 1
    v=$(awk 'NR==1 && $1=="Xray" {print $2; exit}' <<< "$out")
    valid_xray_version "$v" || return 1
    printf '%s' "$v"
}

download_xray() {
    local tag=$1 out=$2 asset digest base arch
    arch=$(arch_of) || return 1
    if [[ $arch == arm || $arch == armv6 ]]; then
        # Xray's GOARM=6/7 builds need hardware floating point; use its soft-float ZIP otherwise.
        grep -Eq '^[[:blank:]]*Features[[:blank:]]*:[[:blank:]]*([^[:blank:]]+[[:blank:]]+)*vfp([[:blank:]]|$)' \
            "$ROOT/proc/cpuinfo" 2>/dev/null || arch=armv5
    fi
    case $arch in
        amd64) asset=Xray-linux-64.zip ;;
        arm64) asset=Xray-linux-arm64-v8a.zip ;;
        arm) asset=Xray-linux-arm32-v7a.zip ;;
        armv6) asset=Xray-linux-arm32-v6.zip ;;
        armv5) asset=Xray-linux-arm32-v5.zip ;;
        386) asset=Xray-linux-32.zip ;;
        s390x) asset=Xray-linux-s390x.zip ;;
        riscv64) asset=Xray-linux-riscv64.zip ;;
        ppc64le) asset=Xray-linux-ppc64le.zip ;;
        loongarch64) asset=Xray-linux-loong64.zip ;;
        *) die "此脚本不支持在 $(uname -m) 上安装 Xray。"; return 1 ;;
    esac
    if [[ $tag == latest || $tag == compat ]]; then latest_tag XTLS/Xray-core tag || return 1; fi
    valid_xray_version "${tag#v}" || { die 'Xray 版本号格式不正确。'; return 1; }
    tag=$(normalize_tag "$tag")
    base=https://github.com/XTLS/Xray-core/releases/download/$tag
    mkdir -p "$out" || return 1
    fetch "$base/$asset" "$out/$asset" || return 1
    fetch "$base/$asset.dgst" "$out/$asset.dgst" || return 1
    digest=$(awk -F'= *' '/^SHA(2-)?256=/{print $2; exit}' "$out/$asset.dgst" | tr -d '[:space:]')
    [[ $digest =~ ^[0-9a-fA-F]{64}$ ]] || { die 'Xray 校验文件格式异常。'; return 1; }
    [[ $(sha256_of "$out/$asset") == "${digest,,}" ]] || { die 'Xray 安装包 SHA-256 校验失败。'; return 1; }
    unzip -p "$out/$asset" xray > "$out/xray" \
        && unzip -p "$out/$asset" geoip.dat > "$out/geoip.dat" \
        && unzip -p "$out/$asset" geosite.dat > "$out/geosite.dat" || {
        die '提取 Xray 安装包失败。'; return 1;
    }
    geodata_files_ok "$out" || { die 'Xray 安装包缺少有效的 geoip.dat 或 geosite.dat。'; return 1; }
    chmod 755 "$out/xray" || return 1
    rm -f -- "$out/$asset" "$out/$asset.dgst"
    local v
    v=$(xray_version_of "$out/xray") || { die '无法读取安装包中的 Xray 版本，请检查日志。'; return 1; }
    ver_ge "$v" "$XRAY_MIN_VERSION" || { die "需要 Xray $XRAY_MIN_VERSION 或更新版本，当前为 $v。"; return 1; }
    [[ $v == "${tag#v}" ]] || { die "Xray 安装包版本与目标 $tag 不符，已停止安装。"; return 1; }
    printf 'v%s' "$v" > "$out/xray.version"
}

co_build() {
    ui_page '核心版本'
    if needs_xray; then tui_item 1 'Xray' "$(core_label xray)" '' '默认获取 GitHub 最新正式版；也可指定版本号。'; fi
    if needs_ss_rust; then tui_item 2 'SS-Rust' "$(core_label ss)" '' '跟随 shadowsocks-rust 的正式版，或固定一个版本。'; fi
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 修改   Esc 返回'
}

ask_core_version() {
    local __av_cur=$1 __av_v __av_mode=numeric __av_check=valid_xray_version
    if [[ $3 == ss ]]; then __av_mode=text; __av_check=valid_ss_version; fi
    while :; do
        read_line '版本号：' __av_v "$__av_cur" "$__av_mode" || return 1
        [[ -n $__av_v ]] || return 1
        if "$__av_check" "${__av_v#v}"; then printf -v "$2" '%s' "$(normalize_tag "$__av_v")"; return 0; fi
        ui_warn '版本号格式有误，请检查主版本、次版本和修订号。'
    done
}

edit_core() {
    local c cur v sel=0 iv
    while :; do
        tui_menu co_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        if [[ ${TUI_IKEYS[$TUI_CUR]} == 1 ]]; then
            case $(st .core.xray) in latest|compat) cur=1 ;; *) cur=2 ;; esac
            option_page c "$cur" 'Xray 版本' '安装或更新时获取所选版本。' \
                '最新正式版|跟随 GitHub 正式发布' '指定版本|固定版本号'
            [[ -n $c ]] || continue
            case $c in
                1) st_sets .core.xray latest ;;
                2)
                    iv=$(installed_version xray)
                    [[ $(st .core.xray) == latest || $(st .core.xray) == compat ]] || iv=$(st .core.xray)
                    input_page 'Xray 版本' '指定版本' "最低版本为 v$XRAY_MIN_VERSION。"
                    ask_core_version "${iv:-v$XRAY_MIN_VERSION}" v xray || continue
                    if ! ver_ge "${v#v}" "$XRAY_MIN_VERSION"; then ui_warn "最低需要 v$XRAY_MIN_VERSION。"; ui_pause; continue; fi
                    st_sets .core.xray "$v" ;;
            esac
        else
            cur=1; [[ $(st .core.ss) == latest ]] || cur=2
            option_page c "$cur" 'SS-Rust 版本' '' '最新版|跟随正式版' '指定版本|填写一个版本号'
            [[ -n $c ]] || continue
            if [[ $c == 1 ]]; then st_sets .core.ss latest; continue; fi
            input_page 'SS-Rust 版本' '指定版本' '示例：v1.24.0。'
            iv=$(installed_version ss)
            [[ $(st .core.ss) == latest ]] || iv=$(st .core.ss)
            ask_core_version "${iv:-v1.24.0}" v ss || continue
            st_sets .core.ss "$v"
        fi
    done
}

# On Linux, Xray's Go wildcard listener and SS-Rust's ipv6_only:false
# request a dual-stack socket even when net.ipv6.bindv6only defaults to 1.
listen_any() { if has_ipv6_stack; then printf '::'; else printf '0.0.0.0'; fi; }

shared_users_json() {
    local flow=$1 scope=${2:-all}
    jq -c --arg flow "$flow" --arg scope "$scope" --argjson tunnels "$(home_tunnel_users_json "$flow")" '[.users[] | select((.port // 0) == 0 and ($scope == "all" or .out == "direct"))
        | {id, email: .name} + (if $flow == "" then {} else {flow: $flow} end)] + $tunnels' "$DRAFT"
}

render_xray_config() {
    local out=$1 s listen mode strategy cn bt sniff fallback_json version base_rules domains delay_key=blockDelay rules_key=finalRules blocked
    version=$(xray_version_of "$USE_XRAY") || { die '生成配置前无法读取所选 Xray 核心版本。'; return 1; }
    # Upstream renames these fields and drops the old names later. Write what the core calls them.
    if ver_ge "$version" 26.11.9; then delay_key=delay; fi
    if ver_ge "$version" 26.12.22; then rules_key=firewall; fi
    blocked=$(block_outbound_json "$version" blocked) || return 1
    base_rules=$(base_final_rules_json "$delay_key") || return 1
    s=$(scheme)
    listen=$(listen_any)
    mode=$(st .outbound)
    strategy=$(outbound_xray_strategy "$mode")
    cn=$(st '.egress.cn // 0')
    bt=$(st '.egress.bt // 0')
    domains=$(blocked_domains_json) || { die '屏蔽域名列表无效。'; return 1; }
    local inb=$STAGE/xr-in.ndjson rules=$STAGE/xr-rules.ndjson
    : > "$inb"
    : > "$rules"
    : > "$STAGE/xr-gate.ndjson"
    local -a direct_tags=() vless_tags=()
    sniff='null'
    if [[ $cn == 1 || $bt == 1 || $domains != '[]' ]]; then
        # routeOnly never changes the client's original requested destination.
        # BT sniffing is basic signature detection only, not a complete BT firewall.
        sniff='{"enabled":true,"destOverride":["http","tls","quic"],"routeOnly":true}'
    fi

    if scheme_has_reality "$s"; then
        local net flow dec stream users
        net=$(scheme_transport "$s")
        flow=xtls-rprx-vision dec=none
        if [[ $net == xhttp ]]; then
            if [[ $s == reality-xhttp && $(st .xhttp.enc) == 1 ]]; then dec=$(enc_string server); else flow=''; fi
        fi
        [[ $s != triple ]] || net=raw
        if [[ $s == triple ]]; then users=$(shared_users_json "$flow" direct); else users=$(shared_users_json "$flow"); fi
        fallback_json=$(reality_limits_json)
        stream=$(jq -c --arg net "$net" --arg sni "$(st .reality.sni)" \
            --argjson sids "$(reality_short_ids)" --arg path "$(st .xhttp.path)" --arg guard "$(st .reality.guard)" \
            --arg gate "127.0.0.1:$(st .reality.gate)" --argjson limits "$fallback_json" \
            --arg own "$(self_site_on && printf '%s/site.sock' "$NGINX_RUN")" '
            {method: $net, security: "reality",
             realitySettings: ({show: false, target: (if $own != "" then $own elif $guard == "nginx" then ($sni + ":443") else $gate end),
                serverNames: [$sni], privateKey: .reality.private_key, shortIds: $sids, minClientVer: "0.0.0"}
                + (if (.reality.mldsa65 // 0) == 1 then {mldsa65Seed: .reality.mldsa65_seed} else {} end) + $limits)}
            + (if $net == "xhttp" then {xhttpSettings: {path: $path, mode: "auto"}} else {} end)
            + (if $guard == "nginx" then {sockopt: {acceptProxyProtocol: true}} else {} end)' "$DRAFT")
        if [[ $(st .reality.guard) == nginx ]]; then
            jq -c --argjson p "$(st .reality.internal)" --slurpfile u <(printf '%s' "$users") --rawfile dec <(printf '%s' "$dec") \
                --argjson sn "$sniff" '
                {tag:"in-reality", listen:"127.0.0.1", port:$p, protocol:"vless",
                 settings:{clients:$u[0], decryption:$dec}, streamSettings:.}
                + (if $sn == null then {} else {sniffing:$sn} end)' <<< "$stream" >> "$inb"
        else
            jq -c --arg l "$listen" --argjson p "$(st .reality.port)" --slurpfile u <(printf '%s' "$users") --rawfile dec <(printf '%s' "$dec") \
                --argjson sn "$sniff" '
                {tag:"in-reality", listen:$l, port:$p, protocol:"vless",
                 settings:{clients:$u[0], decryption:$dec}, streamSettings:.}
                + (if $sn == null then {} else {sniffing:$sn} end)' <<< "$stream" >> "$inb"
            jq -cn --argjson p "$(st .reality.gate)" \
                '{tag:"reality-gate", listen:"127.0.0.1", port:$p, protocol:"tunnel",
                  settings:{address:"127.0.0.1", port:443, network:"tcp"},
                  sniffing:{enabled:true, destOverride:["tls"], routeOnly:false}}' >> "$inb"
            jq -cn --arg sni "$(st .reality.sni)" \
                '{type:"field", inboundTag:["reality-gate"], domain:["full:" + $sni], network:"tcp", outboundTag:"reality-fallback"}' \
                >> "$STAGE/xr-gate.ndjson"
            jq -cn '{type:"field", inboundTag:["reality-gate"], network:"tcp", outboundTag:"blocked"}' >> "$STAGE/xr-gate.ndjson"
        fi
        direct_tags+=(in-reality)
        vless_tags+=(in-reality)
    fi

    if scheme_has_hy2 "$s"; then
        hy2_inbound_json "$listen" "$sniff" >> "$inb" || return 1
        direct_tags+=(in-hy2)
        # The policies below only need inbounds with named users.
        vless_tags+=(in-hy2)
    fi

    if scheme_has_enc_inbound "$s"; then
        local users stream dec
        dec=$(enc_string server)
        case $s in
            enc-split) users=$(shared_users_json '' direct) ;;
            enc) users=$(shared_users_json xtls-rprx-vision) ;;
            *) users=$(shared_users_json xtls-rprx-vision direct) ;;
        esac
        if [[ $s == enc-split ]]; then
            stream=$(jq -cn --arg path "$(st .xhttp.path)" '{method:"xhttp", security:"none", xhttpSettings:{path:$path, mode:"auto"}}')
        else
            stream='{"method":"raw","security":"none"}'
        fi
        jq -cn --arg l "$listen" --argjson p "$(st .enc.port)" --slurpfile u <(printf '%s' "$users") --rawfile dec <(printf '%s' "$dec") --argjson st "$stream" \
            --argjson sn "$sniff" '
            {tag:"in-enc", listen:$l, port:$p, protocol:"vless",
             settings:{clients:$u[0], decryption:$dec}, streamSettings:$st}
            + (if $sn == null then {} else {sniffing:$sn} end)' >> "$inb"
        direct_tags+=(in-enc)
        vless_tags+=(in-enc)
    fi

    if scheme_has_ss "$s"; then
        jq -c --arg l "$listen" --argjson sn "$sniff" '
            {tag:"in-ss", listen:$l, port:.ss.port, protocol:"shadowsocks",
             settings:{method:.ss.method, password:.ss.password, network:"tcp,udp"}}
            + (if $sn == null then {} else {sniffing:$sn} end)' "$DRAFT" >> "$inb"
        direct_tags+=(in-ss)
        if [[ $s == ss ]]; then
            jq -c --arg l "$listen" --arg m "$(st .ss.method)" '.users[] | select((.port // 0) > 0) |
                {tag:("in-ss-" + .name), listen:$l, port:.port, protocol:"shadowsocks",
                 settings:{method:$m, password:.id, network:"tcp,udp"}}' "$DRAFT" >> "$inb"
            jq -c '.users[] | select((.port // 0) > 0) | {type:"field", inboundTag:["in-ss-" + .name], outboundTag:.out}' "$DRAFT" >> "$rules"
        fi
    fi

    local shared_tags=''
    case $s in
        hy2) shared_tags='["in-hy2"]' ;;
        reality-hy2) shared_tags='["in-reality","in-hy2"]' ;;
        reality-*) shared_tags='["in-reality"]' ;;
        enc) shared_tags='["in-enc"]' ;;
    esac
    if [[ -n $shared_tags ]]; then
        jq -c --argjson t "$shared_tags" '.users[] | select((.port // 0) == 0 and .out != "direct") |
            {type:"field", inboundTag:$t, user:[.name], outboundTag:.out}' "$DRAFT" >> "$rules"
    fi

    home_inbounds "$listen" >> "$inb" || return 1
    home_rules >> "$rules" || return 1

    # Egress restrictions apply to all locally terminating "direct" users.
    # Other VLESS users are routed to their own remote landing and must not be blocked on A.
    # "in-ss" is always direct. "in-ss-landingN" is always a landing.
    local vtags='[]'
    if (( ${#vless_tags[@]} )); then
        vtags=$(printf '%s\n' "${vless_tags[@]}" | jq -R . | jq -cs .)
    fi
    if [[ $cn == 1 || $bt == 1 ]]; then
        local has_ss=false
        if scheme_has_ss "$s"; then has_ss=true; fi
        # Read user names from the draft. Large lists must not become one argv string.
        jq -c --argjson ts "$vtags" --argjson ss "$has_ss" --argjson cn "$cn" --argjson bt "$bt" '
            def block_rules:
                (if $cn == 1 then . + {domain:["geosite:cn"], outboundTag:"blocked"} else empty end),
                (if $bt == 1 then . + {protocol:["bittorrent"], outboundTag:"blocked"} else empty end);
            ((if ($ts | length) > 0 then
                {type:"field", inboundTag:$ts,
                 user:[.users[] | select(.out == "direct" and (.port // 0) == 0) | .name]}
              else empty end),
             (if $ss then {type:"field", inboundTag:["in-ss"]} else empty end))
            | block_rules' "$DRAFT" >> "$rules" || return 1
    fi

    local gate='[]' tags_json='[]' fallback_out='[]'
    [[ ! -s $STAGE/xr-gate.ndjson ]] || gate=$(jq -cs . "$STAGE/xr-gate.ndjson")
    rm -f -- "$STAGE/xr-gate.ndjson"
    if (( ${#direct_tags[@]} )); then tags_json=$(printf '%s\n' "${direct_tags[@]}" | jq -R . | jq -cs .); fi
    if scheme_has_reality "$s" && [[ $(st .reality.guard) == xray ]]; then
        # Keep decoy/guard traffic isolated from optional CN/BT policies.
        fallback_out=$(jq -cn --argjson rules "$base_rules" --arg key "$rules_key" --arg strategy "$strategy" '[
          {tag:"reality-fallback", protocol:"freedom",
           settings:{($key):$rules},
           streamSettings:{sockopt:{domainStrategy:$strategy}}}]')
    fi
    # Remote users and the internal gate have been routed before the local direct policy.
    jq -n --slurpfile inb "$inb" --slurpfile routed "$rules" --slurpfile domains <(printf '%s' "$domains") \
        --argjson gate "$gate" --argjson tags "$tags_json" --arg strategy "$strategy" \
        --argjson final "$(egress_final_rules_json "$base_rules" "$delay_key" "$cn" "$mode")" --argjson fallback "$fallback_out" \
        --arg key "$rules_key" --argjson blocked "$blocked" --slurpfile draft "$DRAFT" '{
        log: {loglevel: "warning", access: "none"},
        inbounds: $inb,
        outbounds: ([{tag: "direct", protocol: "freedom",
                     settings: {($key):$final},
                     streamSettings: {sockopt: {domainStrategy: $strategy}}},
                     $blocked] + $fallback + [$draft[0].landings[] | .outbound + {tag}]),
        routing: {domainStrategy: "AsIs", rules: ($gate + $routed
            + (if ($domains[0] | length) > 0 then [{type:"field", inboundTag:$tags,
                    domain:($domains[0] | map("domain:" + .) | . + map(. + ".")), outboundTag:"blocked"}] else [] end)
            + [{type: "field", inboundTag: $tags, network: "tcp,udp", outboundTag: "direct"},
               {type: "field", network: "tcp,udp", outboundTag: "blocked"}])}
    }' > "$out"
}

is_core_link() {
    local target
    [[ -L $PUBLIC_XRAY ]] || return 1
    target=$(readlink -- "$PUBLIC_XRAY" && printf x) || return 1
    [[ $target == "$CORE_BIN"$'\nx' ]]
}

other_xray_on_path() {
    local p
    while IFS= read -r p; do
        [[ -f $p && -x $p && ! $p -ef $PUBLIC_XRAY && ! $p -ef $QUICK_BIN &&
            ! $p -ef $SELF_SCRIPT_PATH ]] || continue
        is_manager_launcher "$p" || return 0
    done < <(type -aP xray 2>/dev/null)
    return 1
}

check_launcher_slot() {
    [[ ! -e $QUICK_BIN && ! -L $QUICK_BIN ]] || is_manager_launcher "$QUICK_BIN" || {
        die "$QUICK_BIN 已被其他程序占用，无法创建 zxray 管理命令。"; return 1;
    }
}

# Only an existing state and our exact service command authorize the old core path.
legacy_core_owned() {
    local file schema
    [[ ! -L $STATE && -f $STATE && ! -L $PUBLIC_XRAY ]] || return 1
    [[ ! -e $PUBLIC_XRAY || -f $PUBLIC_XRAY ]] || return 1
    schema=$(jq -r '.schema // 0' "$STATE" 2>/dev/null) || return 1
    [[ $schema == 4 || $schema == "$STATE_SCHEMA" ]] || return 1
    file=$SYSTEMD_DIR/xray.service
    is_managed_file "$file" && grep -Fxq "ExecStart=$PUBLIC_XRAY run -config $CONFIG_FILE" "$file" || return 1
    ! is_managed_file "$PUBLIC_XRAY"
}

select_core_path() {
    XRAY_BIN=$CORE_BIN
    LEGACY_CORE_OWNED=0
    if legacy_core_owned; then
        LEGACY_CORE_OWNED=1
        XRAY_BIN=$PUBLIC_XRAY
    fi
    return 0
}

# Keep older services on their native executable; expose private cores with a link.
sync_native_command() {
    local tmp
    if ! needs_xray; then
        if is_core_link || is_manager_launcher "$PUBLIC_XRAY"; then rm -f -- "$PUBLIC_XRAY" || return 1; fi
        return 0
    fi
    is_regular_executable "$XRAY_BIN" || {
        die "找不到可执行的 Xray 核心：$XRAY_BIN"; return 1;
    }
    [[ $XRAY_BIN != "$PUBLIC_XRAY" ]] || return 0
    if [[ -e $PUBLIC_XRAY || -L $PUBLIC_XRAY ]] && ! is_core_link && ! is_manager_launcher "$PUBLIC_XRAY"; then
        ui_note "保留已有的 $PUBLIC_XRAY，本工具使用的核心位于 $CORE_BIN。"
        return 0
    fi
    if other_xray_on_path; then
        # The public slot is empty or belongs to us. Expose the existing command again.
        rm -f -- "$PUBLIC_XRAY" || return 1
        return 0
    fi
    is_core_link && return 0
    tmp=$(mktemp "$PUBLIC_XRAY.new.XXXXXX") || return 1
    if ! ln -sf -- "$CORE_BIN" "$tmp" || ! mv -fT -- "$tmp" "$PUBLIC_XRAY"; then
        rm -f -- "$tmp"
        die "无法创建 Xray 核心命令：$PUBLIC_XRAY"; return 1
    fi
    return 0
}

core_satisfied() {
    local which=$1 want cur old
    state_ok || return 1
    want=$(st ".core.$which")
    case $which in
        xray)
            is_regular_executable "$XRAY_BIN" || return 1
            service_readable_files --exec "$XRAY_BIN" >/dev/null || return 1
            needs_full_geo || installed_geodata_usable || return 1
            cur=$(xray_version_of "$XRAY_BIN") && ver_ge "$cur" "$XRAY_MIN_VERSION" || return 1 ;;
        ss)
            is_regular_executable "$SS_BIN" || return 1
            service_readable_files --exec "$SS_BIN" >/dev/null || return 1
            cur=$(ss_version_of "$SS_BIN") || return 1 ;;
        *) return 1 ;;
    esac
    old=$(jq -r ".core.$which // empty" "$STATE" 2>/dev/null || true)
    [[ -n $cur ]] || return 1
    case $want in
        compat) return 1 ;;
        latest) [[ $old == latest || ( $which == xray && $old == compat ) ]] ;;
        *) [[ ${cur#v} == "${want#v}" ]] ;;
    esac
}

needs_full_geo() {
    needs_xray && [[ $(st '.egress.cn // 0') == 1 ]]
}

check_xray_asset_dir() {
    if [[ -L $XRAY_ASSET_DIR || ( -e $XRAY_ASSET_DIR && ! -d $XRAY_ASSET_DIR ) ]]; then
        die "地理规则需要普通目录，请先移走异常路径：$XRAY_ASSET_DIR"; return 1
    fi
}

geodata_files_ok() {
    local file
    [[ ! -L $1 && -d $1 ]] || return 1
    for file in "$1/geoip.dat" "$1/geosite.dat"; do
        [[ ! -L $file && -f $file && -s $file ]] || return 1
    done
}

installed_geodata_usable() {
    geodata_files_ok "$XRAY_ASSET_DIR" && service_readable_files "$XRAY_ASSET_DIR/geoip.dat" "$XRAY_ASSET_DIR/geosite.dat" >/dev/null
}

readonly FULL_GEO_LABEL='XTLS/Xray-rules-dat: GeoIP Full, GeoSite Expanded'

full_geo_receipt() (
    cd -- "$1" && printf '%s\n' "$FULL_GEO_LABEL" && sha256sum -- geoip.dat geosite.dat
)

full_geo_fresh() {
    local m=$XRAY_ASSET_DIR/.zxray-full-geo t now receipt
    [[ ! -L $m && -f $m && -s $m ]] || return 1
    t=$(stat -c %Y -- "$m") && now=$(date +%s) || return 1
    [[ $t =~ ^[0-9]+$ ]] && (( t > 0 && now >= t && now - t <= 604800 )) || return 1
    installed_geodata_usable || return 1
    if cmp -s -- "$m" <(printf '%s\n' "$FULL_GEO_LABEL"); then
        # Old receipts have no hashes. A newer data file no longer belongs to this refresh.
        [[ ! $XRAY_ASSET_DIR/geoip.dat -nt $m && ! $XRAY_ASSET_DIR/geosite.dat -nt $m ]]
        return
    fi
    # Hash fixed names only. Never let a receipt supply filenames or checksum options.
    receipt=$(full_geo_receipt "$XRAY_ASSET_DIR") || return 1
    cmp -s -- "$m" <(printf '%s\n' "$receipt")
}

download_full_geodata() {
    # Same official XTLS/Xray-rules-dat Full / Expanded assets used by Xray-install.
    # Download before touching installed files; verify both compressed archives.
    local name gz digest got base tag
    FULL_GEO_DIR=$STAGE/core/full-geodata
    mkdir -p -- "$FULL_GEO_DIR" || return 1
    latest_tag XTLS/Xray-rules-dat tag || return 1
    base="https://github.com/XTLS/Xray-rules-dat/releases/download/$tag"
    for name in geoip-full geosite-expand; do
        gz=$name.dat.gz
        fetch "$base/$gz" "$FULL_GEO_DIR/$gz" || return 1
        fetch "$base/$gz.sha256sum" "$FULL_GEO_DIR/$gz.sha256sum" || return 1
        digest=$(awk 'NR==1 {print $1}' "$FULL_GEO_DIR/$gz.sha256sum")
        [[ $digest =~ ^[0-9a-fA-F]{64}$ ]] || {
            die "$gz 的 SHA-256 文件格式不正确。"; return 1;
        }
        got=$(sha256_of "$FULL_GEO_DIR/$gz")
        [[ ${got,,} == "${digest,,}" ]] || {
            die "$gz 的 SHA-256 校验失败。"; return 1;
        }
        if [[ $name == geoip-full ]]; then
            gzip -dc -- "$FULL_GEO_DIR/$gz" > "$FULL_GEO_DIR/geoip.dat" || {
                die '解压 GeoIP Full 失败。'; return 1;
            }
        else
            gzip -dc -- "$FULL_GEO_DIR/$gz" > "$FULL_GEO_DIR/geosite.dat" || {
                die '解压 GeoSite Expanded 失败。'; return 1;
            }
        fi
        rm -f -- "$FULL_GEO_DIR/$gz" "$FULL_GEO_DIR/$gz.sha256sum"
    done
    geodata_files_ok "$FULL_GEO_DIR" || {
        die '解压后的 geoip.dat 或 geosite.dat 无效。'; return 1;
    }
    full_geo_receipt "$FULL_GEO_DIR" > "$FULL_GEO_DIR/.zxray-full-geo" || {
        die '无法记录完整地理规则的校验值。'; return 1;
    }
    USE_XRAY_ASSET=$FULL_GEO_DIR
    GEO_REFRESH=1
}

install_xray_geodata() {
    local src=$USE_XRAY_ASSET file
    check_xray_asset_dir || return 1
    [[ $src != "$XRAY_ASSET_DIR" ]] || return 0
    geodata_files_ok "$src" || { die '待安装的 geoip.dat 或 geosite.dat 无效。'; return 1; }
    make_dir "$XRAY_ASSET_DIR" && chmod 755 -- "$XRAY_ASSET_DIR" || return 1
    for file in geoip.dat geosite.dat; do
        atomic_install "$src/$file" "$XRAY_ASSET_DIR/$file" 644 replace-link || return 1
    done
    if (( GEO_REFRESH )); then
        atomic_install "$src/.zxray-full-geo" "$XRAY_ASSET_DIR/.zxray-full-geo" 644 replace-link
    else
        rm -f -- "$XRAY_ASSET_DIR/.zxray-full-geo"
    fi
}

plan_cores() {
    USE_XRAY='' USE_SS='' NEW_XRAY=0 NEW_SS=0 GEO_REFRESH=0 FULL_GEO_DIR=''
    if needs_xray; then
        check_xray_asset_dir || return 1
        if needs_full_geo && ! full_geo_fresh; then GEO_REFRESH=1; fi
        if core_satisfied xray; then
            USE_XRAY=$XRAY_BIN USE_XRAY_ASSET=$XRAY_ASSET_DIR
        else NEW_XRAY=1; fi
    fi
    if needs_ss_rust; then
        if core_satisfied ss; then USE_SS=$SS_BIN
        else NEW_SS=1; fi
    fi
}

download_cores() {
    local dir=$STAGE/core
    mkdir -p "$dir"
    if (( NEW_XRAY )); then
        download_xray "$(st .core.xray)" "$dir/xray-pkg"
        USE_XRAY=$dir/xray-pkg/xray USE_XRAY_ASSET=$dir/xray-pkg
    fi
    if (( NEW_SS )); then
        download_ss "$(st .core.ss)" "$dir/ss-pkg"
        USE_SS=$dir/ss-pkg/ssserver
    fi
    if (( GEO_REFRESH )); then download_full_geodata
    elif needs_full_geo; then
        if full_geo_fresh; then USE_XRAY_ASSET=$XRAY_ASSET_DIR
        else download_full_geodata; fi
    fi
}

validate_xray_config() {
    local cfg=$1
    if XRAY_LOCATION_ASSET=$USE_XRAY_ASSET timeout -k 2 20 "$USE_XRAY" run -test -config "$cfg" >> "$STEP_LOG" 2>&1; then
        return 0
    fi
    if grep -Fq 'vless without TLS or other encryption is prohibited' "$STEP_LOG"; then
        die '此 VLESS 落地需要加密。请核对链接的 REALITY 或 VLESS-ENC 参数。'
    else
        die 'Xray 配置校验失败，详见下方日志。'
    fi
    return 1
}

action_geo_update() {
    if ! state_ok; then ui_warn '还没有安装，请先在主页选择「安装」。'; return 0; fi
    load_update_draft || return 1
    if ! needs_full_geo; then
        ui_warn '当前方案未启用 Xray 大陆拦截，无需更新完整地理规则。'
        return 0
    fi
    check_launcher_slot || return 1
    require_update_core "$XRAY_BIN" Xray || return 1
    MODE=modify
    STEP_NO=0 STEP_TOTAL=1
    ui_step '下载并校验地理规则'
    : > "$STEP_LOG"
    download_full_geodata
    USE_XRAY=$XRAY_BIN
    ui_step_done
    replace_cores '地理规则已更新，连接参数不变。'
}
