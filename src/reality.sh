# REALITY and XHTTP: keys, short IDs, ML-DSA-65, limits and the self-test.

valid_raw_key() {
    local LC_ALL=C key=$1 bytes=$2 canonical
    (( ${#key} == (bytes * 8 + 5) / 6 )) && [[ $key =~ ^[A-Za-z0-9_-]+$ ]] || return 1
    canonical=$(b64_decode_relaxed "$key" 1 | base64 | tr -d '\r\n=' | tr '+/' '-_') || return 1
    [[ $key == "$canonical" ]]
}

keypair_public() {
    local algorithm=$1 private=$2 pubbytes=32
    case $algorithm in mlkem768) pubbytes=1184 ;; mldsa65) pubbytes=1952 ;; esac
    # Wrap the raw private key in PKCS#8 (RFC 8410 / RFC 9935 / RFC 9881). The raw
    # public key is the final BIT STRING payload of SubjectPublicKeyInfo.
    {
        case $algorithm in
            mlkem768) printf '\x30\x54\x02\x01\x00\x30\x0b\x06\x09\x60\x86\x48\x01\x65\x03\x04\x04\x02\x04\x42\x80\x40' ;;
            mldsa65) printf '\x30\x34\x02\x01\x00\x30\x0b\x06\x09\x60\x86\x48\x01\x65\x03\x04\x03\x12\x04\x22\x80\x20' ;;
            *) printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20' ;;
        esac
        b64_decode_relaxed "$private" 1
    } | openssl pkey -inform DER -pubout -outform DER 2>/dev/null |
        tail -c "$pubbytes" | base64 | tr -d '\r\n=' | tr '+/' '-_'
}

# Leave in $1 the words that run program $2 without root, or the program alone where that does
# not work. The ID must be unused. "nobody" would let Nginx workers read the private keys that
# these tests hold in memory. systemd leaves 60706-61183 free and hands out the range above it.
unprivileged() {
    local -n __up_cmd=$1
    local __up_id
    for __up_id in {61101..61109}; do
        if getent passwd "$__up_id" >/dev/null 2>&1 || getent group "$__up_id" >/dev/null 2>&1 ||
            pgrep -u "$__up_id" >/dev/null 2>&1; then continue; fi
        __up_cmd=(setpriv --reuid="$__up_id" --regid="$__up_id" --clear-groups --no-new-privs -- "$2")
        ! timeout -k 1 5 "${__up_cmd[@]}" version >/dev/null 2>&1 3>&- 4>&- 5>&- 8>&- 9>&- || return 0
        break
    done
    __up_cmd=("$2")
}

# Start one private Xray over stdin with an inbound and a matching outbound on loopback.
# Every possible exit is closed or returns a local HTTP 403, and a 403 can only follow a
# complete handshake. A REALITY debug log, when given, settles the result sooner.
loopback_handshake() {
    local xray=$1 cfg=$2 server_port=$3 client_port=$4 limit=$5 log=${6:-} child probe i rows status='' ready=0 bin
    local -a core_cmd=()
    # A new core still lies in a directory only root can enter. Its open descriptor works for all.
    exec {bin}< "$xray" || return 1
    unprivileged core_cmd "/proc/self/fd/$bin"
    "${core_cmd[@]}" run -format json -config stdin: <<< "$cfg" >"${log:-/dev/null}" 2>&1 3>&- 4>&- 5>&- 8>&- 9>&- &
    child=$!
    exec {bin}<&-
    for i in {1..25}; do
        kill -0 "$child" 2>/dev/null || break
        rows=$(listeners tcp "$server_port") || break
        if listeners_only_pid "$rows" "$child"; then
            rows=$(listeners tcp "$client_port") || break
            if listeners_only_pid "$rows" "$child"; then ready=1; break; fi
        fi
        sleep 0.2
    done
    if (( ready )); then
        curl -q --noproxy '*' --max-time "$limit" -s -o /dev/null -w '%{http_code}' \
            "http://127.0.0.1:$client_port/" > "$STAGE/loopback.status" 2>/dev/null 3>&- 4>&- 5>&- 8>&- 9>&- &
        probe=$!
        while kill -0 "$probe" 2>/dev/null; do
            if [[ -n $log ]]; then
                # The client finishes only after it has accepted the certificate.
                if grep -Fq 'hs.readClientFinished() err: <nil>' "$log"; then status=403; break; fi
                if grep -Eq 'hs\.(handshake\(\) err: .*padding: -[0-9]|readClientFinished\(\) err: .*bad certificate)' "$log"; then status=000; break; fi
            fi
            sleep 0.1
        done
        if [[ -z $status ]]; then status=$(<"$STAGE/loopback.status") || status=''; fi
        kill -0 "$child" 2>/dev/null || status=''
        kill -KILL "$probe" 2>/dev/null || true
        wait "$probe" 2>/dev/null || true
        rm -f -- "$STAGE/loopback.status"
    fi
    kill -KILL "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    [[ $status == 403 ]]
}

# A different free port for each variable named, for loopback_handshake.
loopback_ports() {
    local __lp_name __lp_port __lp_try __lp_seen=' '
    for __lp_name in "$@"; do
        for __lp_try in {1..5}; do
            __lp_port=$(random_free_port) || return 1
            [[ $__lp_seen == *" $__lp_port "* ]] || break
        done
        [[ $__lp_seen != *" $__lp_port "* ]] || return 1
        __lp_seen+="$__lp_port "
        printf -v "$__lp_name" '%d' "$__lp_port"
    done
}

# Let the selected core shake hands with itself, using this draft's site and keys. Size
# checks cannot foresee every site; this can. REALITY_GAP becomes the number of missing
# bytes, or "pair" when the client refuses the signature made with the server's seed.
reality_selftest() {
    local xray=$1 server_port client_port gate_port uuid version closed answer strategy cfg log=$STAGE/reality-selftest.log rc=0
    REALITY_GAP=''
    loopback_ports server_port client_port gate_port || return 1
    # Behind Xray's own gate the outbound setting decides which of the site's addresses is used.
    strategy=$(outbound_xray_strategy "$(st .outbound)") || return 1
    uuid=$(new_uuid) && [[ -n $uuid ]] || return 1
    version=$(xray_version_of "$xray") || return 1
    closed=$(block_outbound_json "$version" closed) && answer=$(block_outbound_json "$version" answer http) || return 1
    cfg=$(jq -ce --arg id "$uuid" --argjson c "$client_port" --argjson s "$server_port" --argjson g "$gate_port" \
        --arg strategy "$strategy" --argjson closed "$closed" --argjson answer "$answer" '
        .reality as $r | ($r.short_ids[0] // $r.short_id) as $sid | (($r.mldsa65 // 0) == 1) as $pq | ($r.guard == "xray") as $gate | {
        log:{loglevel:"warning"},
        inbounds:[
            (if $gate then {tag:"reality-gate",listen:"127.0.0.1",port:$g,protocol:"tunnel",settings:{address:"127.0.0.1",port:443,network:"tcp"},
             sniffing:{enabled:true,destOverride:["tls"],routeOnly:false}} else empty end),
            {tag:"probe",listen:"127.0.0.1",port:$c,protocol:"tunnel",settings:{address:"127.0.0.1",port:80,network:"tcp"}},
            {tag:"verify",listen:"127.0.0.1",port:$s,protocol:"vless",
             settings:{clients:[{id:$id,flow:"xtls-rprx-vision"}],decryption:"none"},
             streamSettings:{method:"raw",security:"reality",realitySettings:({show:true,
                target:(if $gate then "127.0.0.1:\($g)" else $r.sni+":443" end),
                serverNames:[$r.sni],privateKey:$r.private_key,shortIds:[$sid],minClientVer:"0.0.0"}
                + (if $pq then {mldsa65Seed:$r.mldsa65_seed} else {} end))}}],
        outbounds:[
            $closed,
            {tag:"link",protocol:"vless",settings:{address:"127.0.0.1",port:$s,id:$id,flow:"xtls-rprx-vision",encryption:"none"},
             streamSettings:{method:"raw",security:"reality",realitySettings:({serverName:$r.sni,fingerprint:"chrome",
                publicKey:$r.public_key,shortId:$sid,spiderX:"/"}
                + (if $pq then {mldsa65Verify:$r.mldsa65_verify} else {} end))}},
            (if $gate then {tag:"reality-fallback",protocol:"freedom",streamSettings:{sockopt:{domainStrategy:$strategy}}} else empty end),
            $answer],
        routing:{rules:[
            (if $gate then {type:"field",inboundTag:["reality-gate"],domain:["full:"+$r.sni],network:"tcp",outboundTag:"reality-fallback"} else empty end),
            {type:"field",inboundTag:["probe"],outboundTag:"link"},
            {type:"field",inboundTag:["verify"],outboundTag:"answer"}]}} | .log.loglevel = "info"' "$DRAFT") || return 1
    # The core first watches the site for five seconds, sometimes twice.
    loopback_handshake "$xray" "$cfg" "$server_port" "$client_port" 16 "$log" || rc=1
    if (( rc )); then
        REALITY_GAP=$(sed -n 's/.*hs\.handshake() err: .*padding: -\([0-9]\{1,\}\).*/\1/p' "$log" | head -n 1) || REALITY_GAP=''
        if [[ -z $REALITY_GAP ]] && grep -q 'hs\.readClientFinished() err: .*bad certificate' "$log"; then REALITY_GAP=pair; fi
        # Session secrets stay out of the step log.
        sed -n 's/^REALITY remoteAddr: [^[:space:]]*[[:space:]]\{1,\}\(hs\..* err: .*\)$/REALITY \1/p; /[Ff]ailed\|MITM/p' "$log" | tail -n 5 >> "$STEP_LOG" || true
    fi
    rm -f -- "$log"
    return "$rc"
}

store_keypair() {
    # Both fields are written in one atomic draft replacement. Pass the
    # private value through a pipe, never as an external process argument.
    local protocol=$1 private=$2 public=$3 settings=${4:-null}
    case $protocol in
        reality) st_filter --rawfile priv <(printf '%s' "$private") --arg pub "$public" '.reality += {private_key:$priv, public_key:$pub}' ;;
        mldsa) st_filter --rawfile priv <(printf '%s' "$private") --arg pub "$public" '.reality += {mldsa65_seed:$priv, mldsa65_verify:$pub}' ;;
        *) st_filter --rawfile priv <(printf '%s' "$private") --arg pub "$public" --argjson settings "$settings" '.enc += ($settings + {server_key:$priv, client_key:$pub})' ;;
    esac
}

set_custom_keypair() {
    local protocol=$1 private=$2 public=$3 algorithm=x25519 private_bytes=32 public_bytes=32 derived settings='{}'
    local shape='' ticket='' rtt='' pad_server='' pad_client=''
    CREDENTIAL_ERR='' CREDENTIAL_NOTE=''
    case $protocol in
        reality) scheme_has_reality "$(scheme)" || { CREDENTIAL_ERR='当前方案没有 REALITY 入站。'; return 1; } ;;
        mldsa)
            scheme_has_reality "$(scheme)" || { CREDENTIAL_ERR='当前方案没有 REALITY 入站。'; return 1; }
            algorithm=mldsa65 public_bytes=1952
            # Xray refuses to start when both private values are the same.
            [[ $private != "$(st .reality.private_key)" ]] || { CREDENTIAL_ERR='Seed 不能和 REALITY 私钥相同。'; return 1; } ;;
        enc)
            needs_enc_keys || { CREDENTIAL_ERR='当前方案没有启用 VLESS-ENC。'; return 1; }
            if [[ $private == *.* || $public == *.* ]]; then
                # Each inbound supports one matching key pair and one shared handshake mode.
                local prefix='^mlkem768x25519plus[.](native|random|xorpub)[.]'
                local suffix='[.](([0-9.-]+)[.])?([A-Za-z0-9_-]+)$'
                local dec_re="$prefix"'([0-9-]+)s'"$suffix"
                local enc_re="$prefix"'(0rtt|1rtt)'"$suffix"
                if [[ ! $private =~ $dec_re ]]; then CREDENTIAL_ERR='decryption 格式无效，请粘贴单密钥配置的完整字段值。'; return 1; fi
                shape=${BASH_REMATCH[1]} ticket=${BASH_REMATCH[2]} pad_server=${BASH_REMATCH[4]} private=${BASH_REMATCH[5]}
                if [[ ! $public =~ $enc_re ]]; then CREDENTIAL_ERR='encryption 格式无效，请粘贴同一组的完整字段值。'; return 1; fi
                rtt=${BASH_REMATCH[2]} pad_client=${BASH_REMATCH[4]} public=${BASH_REMATCH[5]}
                if [[ $shape != "${BASH_REMATCH[1]}" ]]; then CREDENTIAL_ERR='两端的握手外观不同。'; return 1; fi
                if ! valid_enc_ticket "$ticket"; then CREDENTIAL_ERR='票据有效期须为 0–86400 秒，可写成范围。'; return 1; fi
                if { [[ -n $pad_server ]] && ! valid_padding "$pad_server"; } ||
                   { [[ -n $pad_client ]] && ! valid_padding "$pad_client"; }; then
                    CREDENTIAL_ERR='填充参数无效。'; return 1
                fi
            fi
            if (( ${#private} == 86 )); then algorithm=mlkem768; private_bytes=64; public_bytes=1184; fi ;;
        *) CREDENTIAL_ERR='无法识别密钥协议。'; return 1 ;;
    esac
    if ! valid_raw_key "$private" "$private_bytes" || ! valid_raw_key "$public" "$public_bytes"; then
        if [[ $algorithm == mldsa65 ]]; then CREDENTIAL_ERR="Seed 应为 43 个字符，Verify 应为 2603 个字符。现在是 ${#private} 和 ${#public} 个，请重新粘贴。"
        else CREDENTIAL_ERR="$(auth_label "$algorithm") 需要无填充的 Base64URL 密钥，私钥 $private_bytes 字节，公钥 $public_bytes 字节。"; fi
        return 1
    fi
    if derived=$(keypair_public "$algorithm" "$private") && [[ -n $derived ]]; then
        if [[ $derived != "$public" ]]; then
            CREDENTIAL_ERR='公钥与私钥不配对，请核对后重新输入。'
            [[ $algorithm != mldsa65 ]] || CREDENTIAL_ERR='Seed 和 Verify 不是同一对，请核对后重新粘贴。'
            return 1
        fi
    elif [[ $algorithm == mlkem768 ]]; then
        local ver
        if ver=$(xray_version_of "$XRAY_BIN") && ver_ge "$ver" "$XRAY_MIN_VERSION"; then
            verify_mlkem_pair "$XRAY_BIN" "$private" "$public" || {
                CREDENTIAL_ERR='ML-KEM 本机握手未通过，请检查密钥对和回环监听。'; return 1;
            }
        else
            CREDENTIAL_NOTE='已暂存 ML-KEM 密钥。应用时将用选定的 Xray 核验配对。'
        fi
    elif [[ $algorithm == mldsa65 ]]; then
        # Deriving it needs OpenSSL 3.5. The REALITY self-test checks the pair otherwise.
        CREDENTIAL_NOTE='已暂存密钥对。应用时会用一次真实握手核验是否配对。'
    else
        CREDENTIAL_ERR='本机 OpenSSL 无法从 X25519 私钥派生公钥。'; return 1
    fi
    if [[ $protocol == enc ]]; then
        settings=$(jq -cn --arg auth "$algorithm" --arg shape "$shape" --arg rtt "$rtt" --arg ticket "$ticket" \
            --arg pc "$pad_client" --arg ps "$pad_server" '{auth:$auth} +
                (if $shape == "" then {} else {shape:$shape, rtt:$rtt, ticket:($ticket+"s"),
                 pad:(if $pc == "" and $ps == "" then "off" else "custom" end), pad_client:$pc, pad_server:$ps} end)') || return 1
    fi
    store_keypair "$protocol" "$private" "$public" "$settings"
}

valid_xmux_range() {
    local value=$1 digits=${2:-4} lo hi
    [[ $value =~ ^[0-9]+(-[0-9]+)?$ ]] || return 1
    lo=${value%%-*}; hi=${value##*-}
    (( ${#lo} <= digits && ${#hi} <= digits )) || return 1
    # Xray uses zero for defaults / disabling some XMUX limits.
    (( 10#$lo <= 10#$hi ))
}

mldsa_on() { scheme_has_reality "$(scheme)" && [[ $(st '.reality.mldsa65 // 0') == 1 ]]; }

# REALITY compares eight bytes. E.g. ab and ab00 select the same identity.
readonly JQ_SHORT_ID_KEY='def short_id_key:
    if type == "string" and length <= 16 and (length % 2) == 0 and (test("[^0-9a-fA-F]") | not)
    then (ascii_downcase + "0000000000000000")[:16] else error("invalid REALITY shortId") end;'

reality_short_ids() {
    # Keep the first spelling and the subscription order when reading old state.
    jq -ce "$JQ_SHORT_ID_KEY"'.reality | (.short_ids // [.short_id | select(type == "string" and length > 0)])
        | if type != "array" then error("short_ids must be an array") else
            reduce .[] as $id ({seen:{}, ids:[]}; ($id | short_id_key) as $key |
                if .seen[$key] then . else .seen[$key] = true | .ids += [$id] end) | .ids end' "${1:-$DRAFT}"
}

reality_short_id() { reality_short_ids | jq -r '.[0] // empty'; }

set_reality_short_ids() {
    st_filter --argjson ids "$1" '.reality.short_ids = $ids | .reality.short_id = $ids[0]'
}

reality_short_id_note() {
    local DRAFT=${1:-$DRAFT} ids
    [[ -f $DRAFT ]] || return 0
    scheme_has_reality "$(scheme)" || return 0
    ids=$(reality_short_ids) || return 1
    (( $(jq 'length' <<< "$ids") > 1 )) || return 0
    jq -r '"REALITY shortID：\(.[0])（订阅默认）\n其他可用 shortID：\(.[1:] | join("、"))\n客户端可选用其中任意一个 shortID。"' <<< "$ids"
}

# Keep the pair when the option is switched off, so that switching it on again does not
# break the links already handed out.
finalize_mldsa_keys() {
    local xray=$1 out seed verify derived
    seed=$(st .reality.mldsa65_seed) && verify=$(st .reality.mldsa65_verify) || return 1
    if [[ -z $seed ]]; then
        [[ -z $verify ]] || { die 'ML-DSA-65 的 Seed 缺失。请从备份恢复，或在「ML-DSA-65」导入密钥对并重新分发链接。'; return 1; }
        out=$(timeout -k 2 15 "$xray" mldsa65) || { die 'Xray 生成 ML-DSA-65 密钥失败或超时。'; return 1; }
        seed=$(awk '$1 == "Seed:" {print $2; exit}' <<< "$out")
        verify=$(awk '$1 == "Verify:" {print $2; exit}' <<< "$out")
        valid_raw_key "$seed" 32 && valid_raw_key "$verify" 1952 || { die '无法解析 ML-DSA-65 密钥。'; return 1; }
        store_keypair mldsa "$seed" "$verify"
        return
    fi
    valid_raw_key "$seed" 32 && valid_raw_key "$verify" 1952 || { die 'ML-DSA-65 密钥格式有误，请在「ML-DSA-65」重新导入。'; return 1; }
    # An OpenSSL without ML-DSA prints nothing. The self-test then checks the pair.
    if derived=$(keypair_public mldsa65 "$seed") && [[ -n $derived && $derived != "$verify" ]]; then
        die 'ML-DSA-65 的 Seed 和 Verify 不配对，请在「ML-DSA-65」重新导入。'; return 1
    fi
    return 0
}

limit_jitter_new() {
    shuf -i 80-125 -n 4 | jq -cs .
}

limit_preset() {
    # 6 values: upload threshold / steady rate / burst, download threshold / steady rate / burst.
    # 4 independent jitter percentages are retained for per-machine variability.
    local base
    case $1 in
        orig) base='1048576 262144 524288 4194304 1048576 2097152' ;;
        std) base='4194304 524288 1048576 16777216 2097152 4194304' ;;
        *) return 1 ;;
    esac
    jq -r --arg b "$base" '
      (.reality.limit_jitter // [100,100,100,100]) as $j
      | ($b | split(" ") | map(tonumber)) as $v
      | [($v[0]*$j[0]/100|floor), ($v[1]*$j[1]/100|floor), ($v[2]*$j[1]/100|floor),
         ($v[3]*$j[2]/100|floor), ($v[4]*$j[3]/100|floor), ($v[5]*$j[3]/100|floor)]
      | map(tostring) | join(" ")' "$DRAFT"
}

limit_values() {
    case $(st .reality.limit) in
        off) return 0 ;;
        orig|std) limit_preset "$(st .reality.limit)" ;;
        custom)
            jq -r '.reality.limit_custom |
              "\(.ua) \(.ur) \(.ur * 2) \(.da) \(.dr) \(.dr * 2)"' "$DRAFT" ;;
        *) return 1 ;;
    esac
}

limit_label() {
    case $(st .reality.limit) in
        off) printf '回落不限速' ;;
        orig) printf '严格' ;;
        std) printf '宽松' ;;
        custom) printf '自定义' ;;
    esac
}

limit_text() {
    if (( $# == 0 )) && [[ $(st .reality.limit) == off ]]; then
        printf '回落不限速，匹配站点的未认证连接仍可转发'
        return 0
    fi
    local -a lv=()
    read -r -a lv <<< "${1:-$(limit_values)}"
    (( ${#lv[@]} == 6 )) || return 1
    printf '上行 %s 后 %s/s\n下行 %s 后 %s/s' "$(human_bytes "${lv[0]}")" "$(human_bytes "${lv[1]}")" \
        "$(human_bytes "${lv[3]}")" "$(human_bytes "${lv[4]}")"
}

rtt_label() { if [[ $1 == 1rtt ]]; then printf '1-RTT'; else printf '0-RTT'; fi; }

split_label() {
    if [[ $(st .xhttp.split) == v6_up_v4_down ]]; then printf 'IPv6 上行，IPv4 下行'
    else printf 'IPv4 上行，IPv6 下行'; fi
}

xmux_mode_index() {
    jq -r '.xhttp.xmux | if . == null or . == {} then 1 elif has("maxConcurrency") then 2 else 3 end' "$DRAFT"
}

xmux_label() {
    case $(xmux_mode_index) in
        2) printf '每条连接 %s 路' "$(st .xhttp.xmux.maxConcurrency)" ;;
        3) printf '%s 条底层连接' "$(st .xhttp.xmux.maxConnections)" ;;
        *) printf '客户端默认' ;;
    esac
}

ml_build() {
    local on site chain count layout size cipher group note pair='沿用已有的 Seed 和 Verify' rc=0
    on=$(st '.reality.mldsa65 // 0') && site=$(st .reality.sni) || return 1
    [[ -z $(st '.reality.mldsa65_verify // ""') ]] || pair='已有密钥对，可以更换'
    if (( on == 1 )); then ui_page 'ML-DSA-65 验证' '已开启'; else ui_page 'ML-DSA-65 验证' '未开启'; fi
    ui_hint $'给 REALITY 证书附加抗量子签名，由客户端核验。默认关闭。\n开启后链接多出约 2600 个字符的 pqv 参数，旧链接照常可用。'
    ui_blank
    ui_kv '当前站点' "${site:-未选择}"
    if [[ -n $site ]]; then
        read -r chain count <<< "${SITE_CHAIN[$site]:-}"
        read -r layout size cipher group <<< "${SITE_REPLY[$site]:-}"
        site_fits_mldsa "$site" || rc=$?
        if [[ -n $chain ]]; then ui_kv '证书链' "$chain 字节" "$count 张证书"; fi
        case $rc in
            0) ui_kv '检测结果' "${C_GREEN}符合要求$C_RESET" "超过 $MLDSA_MIN_CHAIN 字节" ;;
            1)
                case $SITE_BRIEF in
                    过短) note="须超过 $MLDSA_MIN_CHAIN 字节" ;;
                    压缩) note="站点压缩证书后只返回 $size 字节" ;;
                    *) note=$SITE_WHY ;;
                esac
                ui_kv '检测结果' "${C_YELLOW}不符合要求$C_RESET" "$note" ;;
            *) ui_kv '检测结果' "${C_YELLOW}没有测出证书长度$C_RESET" '请检查网络后重新打开' ;;
        esac
        if [[ $group == 1d ]]; then ui_kv '密钥交换' 'X25519' '站点不支持抗量子的 X25519MLKEM768'; fi
    fi
    ui_rule
    if (( on == 1 )); then tui_item 1 '关闭验证' '' '链接去掉 pqv 参数' '关闭后，带 pqv 参数的旧链接会连不上。'
    elif (( rc == 0 )) && [[ -n $site ]]; then tui_item 1 '开启验证' '' '应用时会先做一次真实握手' '客户端用链接里的 pqv 参数核验签名，导入新链接后生效。'
    elif [[ -z $site ]]; then tui_item 1 '开启验证' '' '需要先选择伪装站点' "站点的证书链须超过 $MLDSA_MIN_CHAIN 字节。"
    else tui_item 1 '开启验证' '' '当前站点不符合要求' '证书链长度由站点决定，脚本无法加长，只能换站点。'; fi
    tui_item 2 '更换站点' '' '检测候选站点，从中选择' '逐个检测候选站点，标出能用于 ML-DSA-65 的。'
    tui_item 3 '导入密钥对' '' "$pair" '重装后导入原密钥对，已分发的链接不用更换。'
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
}

edit_mldsa() {
    local sel=0 family site rc
    family=$(sni_probe_family) || return 1
    while :; do
        site=$(st .reality.sni) || return 1
        if [[ -n $site && ( -z ${SITE_CHAIN[$site]:-} || -z ${SITE_REPLY[$site]:-} ) ]]; then
            ui_blank
            ui_note "正在检测 $site 的证书…"
            site_measure "$site" "$family" || true
        fi
        tui_menu ml_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        case ${TUI_IKEYS[$TUI_CUR]} in
            1)
                if [[ $(st '.reality.mldsa65 // 0') == 1 ]]; then
                    if [[ $MODE == modify && $(jq -r '.reality.mldsa65 // 0' "$STAGE/pv-base.json" 2>/dev/null) == 1 ]]; then
                        ask_no '关闭后，带 pqv 参数的旧链接会连不上，需要重新导入。确定关闭？' || continue
                    fi
                    st_set .reality.mldsa65 0 || return 1
                    if [[ $MODE == modify ]]; then TUI_MSG='已关闭，应用修改后生效。'; else TUI_MSG='已关闭。'; fi
                    continue
                fi
                rc=0; site_fits_mldsa "$site" || rc=$?
                if [[ -n $site ]] && (( rc == 2 )); then
                    TUI_MSG='没有测出站点的证书长度，暂时不能开启。请检查网络，或更换站点。'; continue
                fi
                if (( rc )); then
                    ui_blank
                    if [[ -z $site ]]; then ui_warn '还没有选择伪装站点。'
                    else ui_warn "$SITE_NOTE。"; ui_warn '开启后 REALITY 节点都会连不上。'; fi
                    ask_yes '从候选站点里找一个符合要求的？' || continue
                    pick_site signed && set_site "$PICKED_SITE" 0 || continue
                fi
                st_set .reality.mldsa65 1 || return 1
                if [[ $MODE == modify ]]; then TUI_MSG='已开启。应用修改后，请重新导入链接。'
                else TUI_MSG='已开启，安装完成后的链接会带上 pqv 参数。'; fi ;;
            2) if pick_site "$( ! mldsa_on || printf signed)"; then set_site "$PICKED_SITE" 0 || true; fi ;;
            3) edit_keypair mldsa ;;
        esac
    done
}

xh_build() {
    local v
    ui_page 'XHTTP 传输'
    tui_item 1 '路径' "$(st .xhttp.path)" '' '客户端请求的路径，须与服务端一致。'
    tui_item 2 'XMUX' "$(xmux_label)" '客户端连接复用' '参数随分享链接导出，在客户端生效。'
    if [[ $(st .xhttp.enc) == 1 ]]; then v='开'; else v='关'; fi
    tui_item 3 'VLESS 加密' "$v" '叠加到 REALITY' '开启前请确认客户端支持 VLESS 加密。'
    if [[ $(st .xhttp.enc) == 1 ]]; then
        tui_item 4 '加密参数' "$(enc_summary)" "$(enc_detail)" 'VLESS 加密的握手方式、认证方式、外观和填充。'
    fi
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 修改   Esc 返回'
}

edit_xhttp() {
    local c v cur=0
    while :; do
        tui_menu xh_build "$cur" ''
        cur=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        case ${TUI_IKEYS[$TUI_CUR]} in
            1) edit_path ;;
            2) edit_xmux ;;
            3)
                v=1; [[ $(st .xhttp.enc) != 1 ]] || v=2
                option_page c "$v" 'VLESS 加密' '在 REALITY 之外再加一层 VLESS 加密，客户端需要支持。' \
                    '关|只用 REALITY' '开|REALITY + VLESS 加密'
                [[ -n $c && $c != "$v" ]] || continue
                confirm_identity_change '切换 VLESS 加密' || continue
                st_set .xhttp.enc "$(( c - 1 ))" ;;
            4) edit_encp ;;
        esac
    done
}

edit_xmux() {
    local c r s cur r0 s0
    cur=$(xmux_mode_index)
    option_page c "$cur" 'XMUX' '控制客户端怎样复用连接。参数写进节点链接，只在客户端生效。' \
        '客户端默认|推荐' '按并发数|每条连接最多承载几路请求' '按连接数|最多开几条底层连接'
    [[ -n $c ]] || return 0
    [[ $c != 1 || $cur != 1 ]] || return 0
    case $c in
        1) st_set .xhttp.xmux null ;;
        2|3)
            r0=$(jq -r '.xhttp.xmux | (.maxConcurrency // .maxConnections // "") ' "$DRAFT")
            s0=$(jq -r '.xhttp.xmux.hMaxReusableSecs // "1800-3000"' "$DRAFT")
            [[ $c == "$cur" ]] || r0=''
            if [[ $c == 2 ]]; then input_page 'XMUX' '按并发数' '填写每条连接的并发请求数，可用整数或区间。q/Esc 取消。'
            else input_page 'XMUX' '按连接数' '填写客户端连接数上限，可用整数或区间。q/Esc 取消。'; fi
            while :; do
                if [[ $c == 2 ]]; then read_line '每条连接承载几路（例如 16-32）：' r "$r0" numeric || return 0
                else read_line '底层连接数（例如 2-4）：' r "$r0" numeric || return 0; fi
                [[ -n $r ]] || return 0
                valid_xmux_range "$r" 4 && break
                ui_warn '请输入非负整数或递增区间，例如 16-32。'
            done
            while :; do
                read_line '每条连接最长复用几秒：' s "$s0" numeric || return 0
                [[ -n $s ]] || s=$s0
                valid_xmux_range "$s" 6 && break
                ui_warn '请输入非负整数或递增区间，例如 1800-3000。'
            done
            if [[ $c == 2 ]]; then
                st_set .xhttp.xmux "$(jq -cn --arg r "$r" --arg s "$s" '{maxConcurrency:$r, hMaxReusableSecs:$s}')"
            else
                st_set .xhttp.xmux "$(jq -cn --arg r "$r" --arg s "$s" '{maxConnections:$r, hMaxReusableSecs:$s}')"
            fi ;;
    esac
}

edit_guard() {
    local c cur=1
    [[ $(st .reality.guard) == nginx ]] || cur=2
    option_page c "$cur" '过滤方式' '仅放行伪装站点的 SNI，其他域名的连接会被拒绝。' \
        'Nginx 前置|可以限制连接数，推荐' 'Xray 内置|无需 Nginx，不设置并发上限'
    [[ -n $c && $c != "$cur" ]] || return 0
    if [[ $c == 1 ]]; then
        if selinux_enforcing; then ui_warn 'SELinux 处于强制模式，用不了 Nginx 前置。'; ui_pause; return 0; fi
        st_sets .reality.guard nginx
    else
        st_sets .reality.guard xray
    fi
    # The built-in gate may reach the site over another address family.
    SITE_CHAIN=() SITE_REPLY=()
}

edit_conn() {
    local a b total
    input_page '连接上限' '' $'Nginx 在验证之前限制并发连接，超出的直接断开。\n对正常客户端同样生效，多人共用时请适当调大。' \
        '每个 IP' "$(st .reality.conn_ip)，可以填 16-65535" '总计' "$(st .reality.conn_total)，不能小于每个 IP 的上限"
    ask_number '每个 IP 最多几条' 16 65535 "$(st .reality.conn_ip)" a || return 0
    total=$(st .reality.conn_total)
    (( total >= a )) || total=$a
    ask_number '总计最多几条' "$a" 65535 "$total" b || return 0
    st_set .reality.conn_ip "$a"
    st_set .reality.conn_total "$b"
}

edit_limit() {
    local c ua ur da dr cur
    index_of cur "$(st .reality.limit)" orig std custom off
    option_page c "$cur" '回落限速' $'限制未认证连接转发到伪装站点时的速度。\n不影响已认证代理流量，也不会关闭伪装站点连接。' \
        "严格|$(limit_text "$(limit_preset orig)")" "宽松|$(limit_text "$(limit_preset std)")" \
        '自定义|分别填写 4 个数值，突发带宽自动取速率两倍' \
        '回落不限速|保留向伪装站点的转发'
    [[ -n $c ]] || return 0
    if [[ $c == "$cur" && $c != 3 ]]; then return 0; fi
    case $c in
        1) st_sets .reality.limit orig ;;
        2) st_sets .reality.limit std ;;
        3)
            input_page '回落限速' '自定义' '单位是字节，1KiB = 1024，1MiB = 1048576。'
            ask_number '上行传多少字节后限速' 0 104857600 "$(st .reality.limit_custom.ua)" ua || return 0
            ask_number '上行每秒多少字节' 1 104857600 "$(st .reality.limit_custom.ur)" ur || return 0
            ask_number '下行传多少字节后限速' 0 104857600 "$(st .reality.limit_custom.da)" da || return 0
            ask_number '下行每秒多少字节' 1 104857600 "$(st .reality.limit_custom.dr)" dr || return 0
            st_set .reality.limit_custom "$(jq -cn --argjson a "$ua" --argjson b "$ur" --argjson c "$da" --argjson d "$dr" \
                '{ua:$a, ur:$b, da:$c, dr:$d}')"
            st_sets .reality.limit custom ;;
        4) st_sets .reality.limit off ;;
    esac
}

edit_short_id() {
    local ids current='' value choice selected index=0 i title hint existing=''
    local -a values=() opts=('新增 shortID|追加到末尾，订阅仍使用第一个') entries=()
    ids=$(reality_short_ids) || return 1
    mapfile -t values < <(jq -r '.[]' <<< "$ids")
    for i in "${!values[@]}"; do
        existing+="${existing:+$'\n'}$(( i + 1 )). ${values[$i]}"
        if (( i == 0 )); then
            existing+='（订阅默认）'
            entries+=("订阅默认|${values[$i]}")
        else
            entries+=("可用|${values[$i]}")
        fi
    done
    if (( ${#values[@]} )); then opts+=('替换已有 shortID|选择一个条目替换，其他条目继续保留'); fi
    if (( ${#values[@]} > 1 )); then opts+=('删除一个 shortID|保留其余条目'); fi
    option_page choice 0 'REALITY shortID' "已有 shortID：${existing:+$'\n'}${existing:-安装时自动生成}" "${opts[@]}"
    case $choice in
        1) title='新增 shortID' ;;
        2|3)
            if [[ $choice == 3 ]]; then
                (( ${#values[@]} > 1 )) || return 0
                title='删除 shortID'; hint='删除第一个时，订阅改用下一个 shortID。'
            else
                title='替换 shortID'; hint='选择要替换的条目。第一个用于默认订阅。'
            fi
            option_page selected 0 "$title" "$hint" "${entries[@]}"
            [[ -n $selected ]] || return 0
            index=$(( selected - 1 ))
            current=${values[$index]}
            if [[ $choice == 3 ]]; then
                ask_no "删除 $current？应用后，使用它的客户端需要更新 shortID。" || return 0
                ids=$(jq -c --argjson i "$index" 'del(.[$i])' <<< "$ids") || return 1
                set_reality_short_ids "$ids" || return 1
                TUI_MSG='所选 shortID 已从草稿移除。'
                return 0
            fi ;;
        *) return 0 ;;
    esac
    hint='填 2–16 位十六进制字符，位数须为偶数。留空保留当前设置。'
    if [[ $choice == 2 ]]; then hint+=$'\n应用后，使用被替换值的客户端需要更新 shortID。'; fi
    input_page "$title" 'REALITY' "$hint" '当前条目' "${current:-新增到末尾}"
    while :; do
        read_line '新 shortId：' value '' numeric || return 0
        [[ -n $value ]] || return 0
        if ! valid_short_id "$value"; then
            ui_warn '需为 2–16 位，长度为偶数，只能使用 0–9 和 A–F（不区分大小写）。'
            continue
        fi
        value=${value,,}
        [[ $value != "${current,,}" ]] || return 0
        if jq -e --arg value "$value" "$JQ_SHORT_ID_KEY"'any(.[]; short_id_key == ($value | short_id_key))' <<< "$ids" >/dev/null; then
            ui_warn '已有等效的 shortID。末尾补 00 或更改大小写都代表同一个值。'
            continue
        fi
        if [[ $choice == 1 ]]; then
            ids=$(jq -c --arg value "$value" '. + [$value]' <<< "$ids") || return 1
        else
            ids=$(jq -c --arg value "$value" --argjson i "$index" '.[$i] = $value' <<< "$ids") || return 1
        fi
        set_reality_short_ids "$ids" || return 1
        TUI_MSG='shortID 列表已写入草稿。'
        return 0
    done
}

# Accept what "xray x25519", "xray mldsa65" and "xray vlessenc" print, pasted whole or line by
# line: names, quotes and commas around a key are not part of it. Keys contain no colon.
split_key_output() {
    local __sk_all=${!1} __sk_name __sk_want='Authentication:X25519'
    __sk_all=${__sk_all//[\",[:space:]]/}
    # "xray vlessenc" prints one pair per algorithm. Keep the pair for the one in use.
    if [[ $__sk_all == *encryption:*Authentication:*encryption:* ]]; then
        [[ $(st .enc.auth) != mlkem768 ]] || __sk_want='Authentication:ML-KEM-768'
        [[ $__sk_all != *"$__sk_want"* ]] || __sk_all=${__sk_all#*"$__sk_want"}
        __sk_all=${__sk_all%%Authentication:*}
    fi
    for __sk_name in 'Password(PublicKey):' 'Password:' 'Publickey:' 'Verify:' 'encryption:'; do
        [[ $__sk_all == ?*"$__sk_name"?* ]] || continue
        printf -v "$2" '%s' "${__sk_all#*"$__sk_name"}"
        __sk_all=${__sk_all%%"$__sk_name"*}
        break
    done
    printf -v "$1" '%s' "${__sk_all##*:}"
}

edit_keypair() {
    local kind=$1 label hint secret public private_prompt='私钥：' public_prompt='公钥：'
    if [[ $kind == reality ]]; then
        label='REALITY · X25519'
        hint=$'粘贴 xray x25519 的输出，可以一次粘贴，也可以分两次。\n私钥输入时隐藏。'
    elif [[ $kind == mldsa ]]; then
        label='REALITY · ML-DSA-65'
        hint=$'粘贴 xray mldsa65 的输出，可以一次粘贴，也可以分两次。\nVerify 就是链接里的 pqv 参数。Seed 输入时隐藏。'
        private_prompt='Seed：'; public_prompt='Verify：'
    else
        label='VLESS-ENC'
        hint=$'粘贴 xray vlessenc 的输出，可以一次粘贴，也可以分两次。\n握手参数和填充会一并恢复。每端限一个密钥。\n只有原始密钥时，先填私钥再填公钥，算法自动识别。'
        private_prompt='私钥 / decryption：'; public_prompt='公钥 / encryption：'
    fi
    if [[ $MODE == modify ]]; then hint+=$'\n更换后，请更新使用这组密钥的节点。'; fi
    input_page '导入密钥对' "$label" "$hint"
    while :; do
        public=''
        read_secret_line "$private_prompt" secret || return 0
        [[ -n $secret ]] || return 0
        split_key_output secret public
        if [[ -z $public ]]; then read_line "$public_prompt" public '' long || return 0; fi
        [[ -n $public ]] || return 0
        public=${public%%Hash32:*}; public=${public%%Authentication:*}; public=${public#pqv=}
        split_key_output public public
        if set_custom_keypair "$kind" "$secret" "$public"; then
            TUI_MSG=${CREDENTIAL_NOTE:-密钥对校验通过，已写入草稿。}
            [[ $kind != mldsa ]] || mldsa_on || TUI_MSG+='开启验证后使用。'
            return 0
        fi
        secret=''
        ui_warn "$CREDENTIAL_ERR"
    done
}

reality_limits_json() {
    if [[ $(st .reality.limit) == off ]]; then
        printf '{}'
        return 0
    fi
    local -a lv=()
    read -r -a lv <<< "$(limit_values)"
    (( ${#lv[@]} == 6 )) || { die '回落限速参数个数不正确。'; return 1; }
    jq -cn --argjson ua "${lv[0]}" --argjson ur "${lv[1]}" --argjson ub "${lv[2]}" \
        --argjson da "${lv[3]}" --argjson dr "${lv[4]}" --argjson db "${lv[5]}" '{
      limitFallbackUpload:{afterBytes:$ua, bytesPerSec:$ur, burstBytesPerSec:$ub},
      limitFallbackDownload:{afterBytes:$da, bytesPerSec:$dr, burstBytesPerSec:$db}
    }'
}

reality_check() {
    local rp sni internal deadline rows rc probe=$STAGE/reality-probe.log ok=0 t
    rp=$(st .reality.port)
    sni=$(st .reality.sni)
    if [[ $(st .reality.guard) == nginx ]]; then internal=$(st .reality.internal)
    else internal=$(st .reality.gate); fi
    deadline=$(( SECONDS + 10 ))
    while :; do
        rows=$(listeners tcp "$internal") || { port_query_failed; return 1; }
        if [[ -n $rows ]]; then
            rc=0; check_xray_listener_owners "$internal" "$rows" || rc=$?
            (( rc == 0 )) && break
            (( rc == 2 )) || return 1
        fi
        if (( SECONDS >= deadline )); then
            service_log_to_step xray
            svc_fail xray "等待超时：未检测到 Xray 在 127.0.0.1:$internal 稳定监听。"
            return 1
        fi
        sleep 0.5
    done
    if ! awk -v expected="127.0.0.1:$internal" '$4 != expected {exit 1}' <<< "$rows"; then
        service_log_to_step xray
        svc_fail xray "Xray 的内部端口监听了非预期地址，仅允许 127.0.0.1:$internal。"
        return 1
    fi
    if timeout -k 1 6 openssl s_client -connect "127.0.0.1:$rp" -servername invalid.example -tls1_3 -brief </dev/null > "$probe" 2>&1; then
        die 'SNI 过滤失败：测试域名 invalid.example 也完成了 TLS 握手。'
        return 1
    fi
    for t in 1 2; do
        if timeout -k 1 10 openssl s_client -connect "127.0.0.1:$rp" -servername "$sni" -tls1_3 -brief \
            -verify_hostname "$sni" -verify_return_error </dev/null > "$probe" 2>&1; then ok=1; break; fi
        sleep 1
    done
    if (( ! ok )); then
        tail -n 5 "$probe" >> "$STEP_LOG" 2>/dev/null || true
        if self_site_on; then die "通过本机 REALITY 入口打开 $sni 时，TLS 握手或证书校验失败。" '请查看下方日志，并检查域名证书。'
        else die "通过本机 REALITY 入口连接 $sni 时，TLS 握手或证书校验失败。" '请查看下方日志。如站点不可用，可在「伪装站点」更换。'; fi
        return 1
    fi
}

# Nothing has been changed yet, so a site that does not work can still be dealt with here.
check_reality_handshake() {
    local sni next='请更换伪装站点后重试。' effect='开着 ML-DSA-65，REALITY 节点都会连不上。'
    scheme_has_reality "$(scheme)" || return 0
    # The site is not up yet. health_check visits it through the real entrance instead.
    ! self_site_on || return 0
    if reality_selftest "$1"; then return 0; fi
    sni=$(st .reality.sni) || return 1
    if ! mldsa_on; then
        ui_warn "用 $sni 做 REALITY 自检没有通过，节点可能连不上。"
        ui_note '会继续应用。如果客户端连不上，请在「伪装站点」更换站点。'
        return 0
    fi
    if [[ $REALITY_GAP == pair ]]; then
        next='请在「ML-DSA-65」重新导入密钥对。' effect='用这组密钥生成的链接都会连不上。'
        ui_warn 'ML-DSA-65 的 Seed 和 Verify 不是同一对，客户端会拒绝这个签名。'
    elif [[ -n $REALITY_GAP ]]; then
        ui_warn "$sni 返回的证书太短，还差 $REALITY_GAP 字节，放不下 ML-DSA-65 签名。"
    else
        next='请检查网络或更换伪装站点后重试。'
        ui_warn "用 $sni 做 ML-DSA-65 握手自检没有通过。"
    fi
    ui_note "$effect"
    if (( ASSUME_YES )) || ! ask_no '关闭 ML-DSA-65，继续应用其他设置？'; then
        if [[ -e $STATE ]]; then die "已停止，现有配置没有变化。$next"; else die "已停止安装。$next"; fi
        return 1
    fi
    st_set .reality.mldsa65 0
}

# A renewed certificate can become too short for the signature at any time. The services
# keep running then, but every client is refused.
warn_mldsa_site() {
    local site family rc=0
    mldsa_on || return 0
    site=$(st .reality.sni) && family=$(sni_probe_family) || return 0
    site_measure "$site" "$family" || return 0
    site_fits_mldsa "$site" || rc=$?
    (( rc == 1 )) || return 0
    ui_warn "伪装站点 $site：$SITE_NOTE。REALITY 节点会连不上。"
    ui_note '请在「修改配置」中更换伪装站点，或关闭 ML-DSA-65。'
}
