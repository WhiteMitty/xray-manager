# Finding and measuring sites for REALITY to imitate.

sni_pool() {
    local d f=${1:-$(sni_pool_file)}
    local -a pool=()
    if [[ -f $f ]]; then
        while IFS= read -r d || [[ -n $d ]]; do
            d=${d%%#*}
            d=${d//[[:space:]]/}
            [[ -n $d ]] || continue
            if valid_domain "$d"; then pool+=("${d,,}"); fi
        done < "$f"
    fi
    (( ${#pool[@]} )) || pool=("${DEFAULT_SNI_POOL[@]}")
    printf '%s\n' "${pool[@]}"
}

# Only Xray's built-in gate dials the decoy through the configured freedom outbound.
sni_probe_family() {
    jq -er 'if .reality.guard == "xray" and .outbound == "v4only" then "4"
            elif .reality.guard == "xray" and .outbound == "v6only" then "6"
            else "" end' "$DRAFT"
}

sni_probe() (
    local d=$1 log=$2 probe_pid="" rc=0 family=${4:-}
    trap 'trap "" TERM INT HUP; if [[ -n $probe_pid ]]; then kill "$probe_pid" 2>/dev/null || true; wait "$probe_pid" 2>/dev/null || true; fi; exit 143' TERM INT HUP
    if [[ ${3:-0} != 1 ]]; then
        safe_remote_target "$d" 443 1 "$family" || { printf '%s\n' "$PARSE_ERR" > "$log"; return 1; }
    fi
    timeout -k 1 5 openssl s_client ${family:+"-$family"} -connect "$d:443" -servername "$d" -tls1_3 -alpn h2 \
        -showcerts -verify_hostname "$d" -verify_return_error </dev/null > "$log" 2>&1 3>&- 4>&- 5>&- 8>&- 9>&- &
    probe_pid=$!
    wait "$probe_pid" || rc=$?
    probe_pid=''
    (( rc == 0 )) && grep -q 'ALPN protocol: h2' "$log"
)

# The chain as "xray tls ping" counts it: total DER bytes and number of certificates.
cert_chain_stats() {
    awk '
        /^Certificate chain/ {chain=1; next}
        /^Server certificate/ {chain=0}
        /^-----BEGIN CERTIFICATE-----/ {body=chain; count+=chain; next}
        /^-----END CERTIFICATE-----/ {body=0}
        body {pads+=gsub(/=/, "="); chars+=length($0)}
        END {if (!count) exit 1; printf "%d %d\n", chars*3/4-pads, count}' "$1"
}

# Measure the site's TLS 1.3 reply the way REALITY does: by record size, after offering what
# Chrome offers. Sites may compress the certificate for Chrome, and OpenSSL would never show
# that. Prints layout, bytes, cipher suite and key-exchange group, "retry" for a site without
# X25519, or "bare" for one that skips the ChangeCipherSpec record. TLS 1.3 requires it after a
# session ID like ours, and REALITY gives up without it. The key shares are placeholders: the
# reply is measured, not decrypted.
tls_reply_size() {
    local rc=0
    timeout -k 1 8 perl -e '
        use strict; use warnings;
        use Socket qw(getaddrinfo AF_UNSPEC AF_INET AF_INET6 SOCK_STREAM);
        my ($host, $family) = @ARGV;
        $SIG{ALRM} = sub { exit 3 }; alarm 6;
        my %af = (4 => AF_INET, 6 => AF_INET6);
        my ($err, @found) = getaddrinfo($host, 443, {family => $af{$family} // AF_UNSPEC, socktype => SOCK_STREAM});
        my $sock;
        for my $to ($err ? () : @found) {
            last if socket($sock, $to->{family}, SOCK_STREAM, 0) && connect($sock, $to->{addr});
            undef $sock;
        }
        exit 2 unless $sock;
        sub v8 { pack "C/a*", $_[0] }
        sub v16 { pack "n/a*", $_[0] }
        sub ext { pack("n", $_[0]) . v16($_[1]) }
        open my $rng, "<:raw", "/dev/urandom" or exit 2;
        read($rng, my $r, 128) == 128 or exit 2;
        my $x25519 = substr $r, 64, 32;
        my $hybrid = "\0" x 1152 . substr($r, 96, 32) . $x25519;
        my $hello = "\3\3" . substr($r, 0, 32) . v8(substr $r, 32, 32)
            . v16(pack "n*", 0x1301, 0x1302, 0x1303, 0xc02b, 0xc02f, 0xc02c, 0xc030, 0xcca9, 0xcca8, 0xc013, 0xc014, 0x9c, 0x9d, 0x2f, 0x35)
            . v8("\0") . v16(join "",
                ext(0, v16("\0" . v16($host))), ext(23, ""), ext(0xff01, "\0"),
                ext(10, v16(pack "n*", 0x11ec, 29, 23, 24)), ext(11, v8("\0")), ext(35, ""),
                ext(16, v16(v8("h2") . v8("http/1.1"))), ext(5, "\1\0\0\0\0"),
                ext(13, v16(pack "n*", 0x403, 0x804, 0x401, 0x503, 0x805, 0x501, 0x806, 0x601)), ext(18, ""),
                ext(51, v16(pack("n", 0x11ec) . v16($hybrid) . pack("n", 29) . v16($x25519))),
                ext(45, v8("\1")), ext(43, v8(pack "n*", 0x304, 0x303)),
                ext(27, v8("\0\2")), ext(17613, v16(v8("h2"))));
        $hello = "\1" . substr(pack("N", length $hello), 1) . $hello;
        syswrite($sock, "\x16\3\1" . v16($hello)) or exit 3;
        my ($buf, $n, $cipher, $group) = ("", 0, 0, 0);
        while (sysread $sock, $buf, 16384, length $buf) {
            while (length $buf >= 5) {
                my ($type, $size) = unpack "Cxxn", $buf;
                if ($n >= 2) {
                    exit 4 if $type != 23;
                    # The certificate has its own record, or shares one with the rest of the reply.
                    if ($n == 3 || $size + 5 > 512) {
                        printf "%s %d %x %x\n", $n == 3 ? "split" : "joined", $size + 5, $cipher, $group;
                        exit 0;
                    }
                }
                last if length $buf < $size + 5;
                my $body = substr $buf, 5, $size;
                if ($n == 0) {
                    exit 4 if $type != 22 || substr($body, 0, 1) ne "\2";
                    if (substr($body, 6, 4) eq "\xcf\x21\xad\x74") { print "retry 0 0 0\n"; exit 0 }
                    my $p = 39 + unpack "C", substr $body, 38, 1;
                    $cipher = unpack "n", substr $body, $p, 2;
                    my $e = substr $body, $p + 5;
                    while (length $e >= 4) {
                        my ($id, $v) = unpack "n n/a*", $e;
                        $group = unpack "n", $v if $id == 51;
                        substr($e, 0, 4 + length $v) = "";
                    }
                } elsif ($n == 1 && $type != 20) {
                    exit 4 if $type != 23;
                    print "bare 0 0 0\n"; exit 0;
                }
                substr($buf, 0, $size + 5) = "";
                $n++;
            }
        }
        exit 3' "$1" "${2:-0}" 2>/dev/null 3>&- 4>&- 5>&- 8>&- 9>&- || rc=$?
    return "$rc"
}

# Keep what this session learned about a site. SITE_* survive menu redraws, not the action.
site_remember() {
    local chain
    chain=$(cert_chain_stats "$2") || return 1
    SITE_CHAIN[$1]=$chain
    [[ -z ${3:-} ]] || SITE_REPLY[$1]=$3
}

site_measure() {
    local d=$1 family=$2 log=$STAGE/site-check.log
    if [[ -z ${SITE_CHAIN[$d]:-} ]]; then
        sni_probe "$d" "$log" 0 "$family" && site_remember "$d" "$log" || return 1
    fi
    # "unknown" means measured without a result. Pages must not measure again on every redraw.
    [[ -n ${SITE_REPLY[$d]:-} ]] || SITE_REPLY[$d]=$(tls_reply_size "$d" "$family") || SITE_REPLY[$d]=unknown
    return 0
}

# Names that Xray itself warns about when a REALITY inbound uses them: servers get blocked more often.
site_flagged() { [[ $1 == *.ru || $1 == *.ir || $1 == *.cn || $1 == *apple* || $1 == *icloud* || $1 == *microsoft* ]]; }

# REALITY needs X25519, alone or as X25519MLKEM768. An unmeasured site gets the benefit of the doubt.
site_fits_reality() {
    local layout size cipher group
    [[ -n $1 ]] || return 0
    read -r layout size cipher group <<< "${SITE_REPLY[$1]:-unknown}"
    case $layout in
        unknown) return 0 ;;
        retry|bare) return 1 ;;
        *) [[ $group == 11ec || $group == 1d ]] ;;
    esac
}

# Can the ML-DSA-65 signature hide behind this site? 0 yes, 1 no, 2 not measured.
# A refusal is explained in full (SITE_NOTE), in a phrase (SITE_WHY) and in a word (SITE_BRIEF).
site_fits_mldsa() {
    local chain count layout size cipher group need
    SITE_NOTE='' SITE_WHY='' SITE_BRIEF=''
    [[ -n $1 ]] || return 2
    read -r chain count <<< "${SITE_CHAIN[$1]:-}"
    read -r layout size cipher group <<< "${SITE_REPLY[$1]:-}"
    if ! site_fits_reality "$1"; then
        if [[ $layout == bare ]]; then SITE_BRIEF='不兼容' SITE_WHY='握手格式不兼容'
        else SITE_BRIEF='无 X25519' SITE_WHY='不支持 X25519'; fi
        SITE_NOTE="$SITE_WHY，REALITY 无法使用"
        return 1
    fi
    [[ $chain =~ ^[0-9]+$ ]] || return 2
    if (( chain <= MLDSA_MIN_CHAIN )); then
        SITE_BRIEF='过短' SITE_WHY='证书链过短' SITE_NOTE="证书链只有 $chain 字节（$count 张证书），须超过 $MLDSA_MIN_CHAIN 字节"
        return 1
    fi
    [[ $size =~ ^[1-9][0-9]*$ ]] || return 0
    need=$MLDSA_SPLIT_REPLY
    if [[ $layout == joined ]]; then
        # A SHA-384 suite adds 16 bytes. Signatures inside vary by a few bytes each time.
        need=$(( MLDSA_JOINED_REPLY + 8 ))
        [[ $cipher != 1302 ]] || need=$(( need + 16 ))
    fi
    (( size < need )) || return 0
    if (( size < chain )); then
        SITE_BRIEF='压缩' SITE_WHY='会压缩证书' SITE_NOTE="证书链 $chain 字节，但站点会压缩证书，实际只返回 $size 字节"
    else
        need=$(( need - size ))
        SITE_BRIEF="差 $need" SITE_WHY="还差 $need 字节" SITE_NOTE="证书链 $chain 字节，实际返回的数据还差 $need 字节"
    fi
    return 1
}

sni_probe_job() {
    local d=$1 out=$2 i t1 t2 elapsed probe_pid='' rc family=${3:-} want_reply=${4:-0}
    trap 'trap "" TERM INT HUP; if [[ -n $probe_pid ]]; then kill "$probe_pid" 2>/dev/null || true; wait "$probe_pid" 2>/dev/null || true; fi; exit 143' TERM INT HUP
    if ! safe_remote_target "$d" 443 1 "$family"; then
        printf '%s\n' "$PARSE_ERR" > "$out.err"
        : > "$out.done"
        return 0
    fi
    for i in 1 2 3; do
        t1=$(now_ms) || continue
        timeout -k 1 5 openssl s_client ${family:+"-$family"} -connect "$d:443" -servername "$d" -tls1_3 -alpn h2 \
            -showcerts -verify_hostname "$d" -verify_return_error </dev/null > "$out.log" 2>&1 3>&- 4>&- 5>&- 8>&- 9>&- &
        probe_pid=$!
        rc=0
        wait "$probe_pid" || rc=$?
        probe_pid=''
        if (( rc == 0 )) && grep -q 'ALPN protocol: h2' "$out.log"; then
            t2=$(now_ms) || continue
            elapsed=$(( (t2 - t1 + 100000000) % 100000000 ))
            # The handshake has a five-second timeout. Discard measurements
            # distorted by a wall-clock adjustment instead of ranking them.
            if (( elapsed <= 6000 )); then
                printf '%s\n' "$elapsed" >> "$out.ms"
            fi
            [[ -s $out.chain ]] || cert_chain_stats "$out.log" > "$out.chain" || rm -f -- "$out.chain"
        fi
    done
    if (( want_reply )) && [[ -s $out.ms ]]; then
        tls_reply_size "$d" "$family" > "$out.reply" || rm -f -- "$out.reply"
    fi
    : > "$out.done"
}

# One row in the style of the installation steps, rewritten in place.
scan_progress() {
    local label=$1 done=$2 total=$3 w dots
    [[ -t 4 ]] && ui_ansi_tty || return 0
    str_width "$label" w
    dots=$(( UI_W - 2 - w - 2 - 2 * ${#total} - 1 ))
    (( dots <= 34 - w )) || dots=$(( 34 - w ))
    (( dots >= 3 )) || dots=3
    printf -v dots '%*s' "$dots" ''
    printf '\r\e[2K  %s %s%s%s %*d/%d' "$label" "$C_RULE" "${dots// /.}" "$C_RESET" "${#total}" "$done" "$total" >&4
}

# Handshake with every candidate, twelve at a time. Files N.ms, N.chain, N.reply and N.err
# in SCAN_DIR belong to SCAN_POOL[N].
sni_scan() {
    local want_reply=$1 family=$2 label=$3 i total done=0 running pid next=0 deadline budget
    local -a pids=()
    mapfile -t SCAN_POOL < <(sni_pool ${4:+"$4"})
    if (( ${#SCAN_POOL[@]} > 64 )); then
        ui_note '本次仅测试前 64 个站点。'
        SCAN_POOL=("${SCAN_POOL[@]:0:64}")
    fi
    total=${#SCAN_POOL[@]}
    (( total )) || return 1
    budget=$(( ((total + 11) / 12) * 30 ))
    (( budget <= 90 )) || budget=90
    deadline=$(( SECONDS + budget ))
    SCAN_DIR=$STAGE/sni-test
    rm -rf -- "$SCAN_DIR" || return 1
    mkdir -p -- "$SCAN_DIR" || return 1
    if ! [[ -t 4 ]] || ! ui_ansi_tty; then ui_note "正在$label…"; fi
    tui_cursor off
    while (( SECONDS <= deadline )); do
        running=0
        for pid in "${pids[@]}"; do
            if kill -0 "$pid" 2>/dev/null; then running=$(( running + 1 )); fi
        done
        # Limit concurrent TLS handshakes on small VPS machines.
        while (( next < total && running < 12 )); do
            (
                trap - ERR INT TERM HUP EXIT TSTP
                set +e
                sni_probe_job "${SCAN_POOL[$next]}" "$SCAN_DIR/$next" "$family" "$want_reply"
            ) 3>&- 4>&- 5>&- 8>&- 9>&- &
            pids+=("$!")
            next=$(( next + 1 ))
            running=$(( running + 1 ))
        done
        done=$(find "$SCAN_DIR" -maxdepth 1 -name '*.done' 2>/dev/null | wc -l)
        scan_progress "$label" "$done" "$total"
        (( done < total )) || break
        (( running )) || break
        sleep 0.2
    done
    # Never wait forever: terminate only still-running workers when probes did not finish.
    if (( done < total )); then
        for pid in "${pids[@]}"; do
            kill -0 "$pid" 2>/dev/null && kill "$pid" 2>/dev/null || true
        done
    fi
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
    if [[ -t 4 ]] && ui_ansi_tty; then printf '\r\e[2K' >&4; fi
    tui_cursor on
    for i in "${!SCAN_POOL[@]}"; do
        [[ -s $SCAN_DIR/$i.chain ]] || continue
        SITE_CHAIN[${SCAN_POOL[$i]}]=$(<"$SCAN_DIR/$i.chain")
        [[ ! -s $SCAN_DIR/$i.reply ]] || SITE_REPLY[${SCAN_POOL[$i]}]=$(<"$SCAN_DIR/$i.reply")
    done
    return 0
}

# Middle handshake time and number of successes out of three for one scanned site.
scan_result() {
    local -a __sr_ms=()
    [[ -s $SCAN_DIR/$1.ms ]] || return 1
    mapfile -t __sr_ms < <(sort -n "$SCAN_DIR/$1.ms")
    printf -v "$3" '%d' "${#__sr_ms[@]}"
    case ${#__sr_ms[@]} in
        0) return 1 ;;
        2) printf -v "$2" '%d' $(( (__sr_ms[0] + __sr_ms[1]) / 2 )) ;;
        *) printf -v "$2" '%d' "${__sr_ms[$(( ${#__sr_ms[@]} / 2 ))]}" ;;
    esac
}

# Fastest usable candidate. With ML-DSA-65 on, only sites that can carry the signature count.
# Sites Xray warns about are taken only when nothing else works.
sni_auto_select() {
    local __sa_out=$1 __sa_i __sa_ms __sa_ok __sa_want=0 __sa_family __sa_score __sa_d
    local -a __sa_order=()
    SNI_BEST_MS=0
    __sa_family=$(sni_probe_family) || return 1
    if mldsa_on; then __sa_want=1; fi
    sni_scan "$__sa_want" "$__sa_family" '测速伪装站点' || return 1
    for __sa_i in "${!SCAN_POOL[@]}"; do
        scan_result "$__sa_i" __sa_ms __sa_ok || continue
        (( __sa_ok >= 2 )) || continue
        __sa_score=$(( (3 - __sa_ok) * 1000000 + __sa_ms ))
        ! site_flagged "${SCAN_POOL[$__sa_i]}" || __sa_score=$(( __sa_score + 4000000 ))
        __sa_order+=("$__sa_score $__sa_i")
    done
    (( ${#__sa_order[@]} )) || return 1
    mapfile -t __sa_order < <(printf '%s\n' "${__sa_order[@]}" | sort -n)
    for __sa_i in "${__sa_order[@]}"; do
        __sa_score=${__sa_i%% *} __sa_d=${SCAN_POOL[${__sa_i#* }]}
        [[ -n ${SITE_REPLY[$__sa_d]:-} ]] || SITE_REPLY[$__sa_d]=$(tls_reply_size "$__sa_d" "$__sa_family") || SITE_REPLY[$__sa_d]=unknown
        if (( __sa_want )); then site_fits_mldsa "$__sa_d" || continue
        else site_fits_reality "$__sa_d" || continue; fi
        SNI_BEST_MS=$(( __sa_score % 1000000 ))
        printf -v "$__sa_out" '%s' "$__sa_d"
        return 0
    done
    return 1
}

edit_sni() {
    local c d cur auto family old_ms=$SNI_BEST_MS hint drop=0 now=0
    local -a own=()
    cur=$(st .reality.sni)
    if self_site_allowed "$(scheme)"; then own=('偷自己|用自己的域名和网页，自动申请证书'); fi
    if self_site_on; then now=5; fi
    hint=$'SNI 匹配但未通过认证的连接会转给此站。\n站点须支持 TLS 1.3 和 HTTP/2，且证书有效。'
    if mldsa_on; then hint+=$'\n'"已开启 ML-DSA-65，证书链还须超过 $MLDSA_MIN_CHAIN 字节。"; fi
    option_page c "$now" '伪装站点' "$hint" \
        '自动挑选|选择握手最快的可用站点' '手动输入|指定站点域名' '检测候选站点|查看证书链长度和握手耗时' '候选列表|编辑自动测速的站点' "${own[@]}"
    case $c in
        1)
            auto=1
            ui_blank
            if ! sni_auto_select d; then
                SNI_BEST_MS=$old_ms
                if mldsa_on; then ui_warn '候选列表里没有能用于 ML-DSA-65 的站点。请在「候选列表」添加证书链更长的站点，或先关闭 ML-DSA-65。'
                else ui_warn '候选列表里没有可用的站点，请手动输入。'; fi
                ui_pause
                return 0
            fi ;;
        2)
            auto=0
            family=$(sni_probe_family) || return 1
            input_page '伪装站点' '手动输入' '只填域名，例如 www.example.com。回车使用当前域名，q/Esc 取消。' '当前' "${cur:-未选择}"
            while :; do
                read_line '域名：' d "$cur" || return 0
                [[ -n $d ]] || return 0
                d=${d,,}
                [[ $d != "$cur" ]] || break
                if ! valid_domain "$d"; then ui_warn '只填域名，例如 www.example.com，不带 https:// 和路径。'; continue; fi
                if ! safe_remote_target "$d" 443 1 "$family"; then ui_warn "$PARSE_ERR"; continue; fi
                ui_note "正在检测 $d ..."
                if ! sni_probe "$d" "$STAGE/sni-manual.log" 1 "$family"; then
                    ui_warn "$d 未通过检测。请检查连通性、证书和 TLS 1.3 / HTTP/2 支持。"
                    continue
                fi
                site_remember "$d" "$STAGE/sni-manual.log" && site_measure "$d" "$family" || true
                if ! site_fits_reality "$d"; then
                    site_fits_mldsa "$d" || ui_warn "$d $SITE_NOTE，请换一个站点。"
                    continue
                fi
                accept_site "$d" drop && break
            done ;;
        3)
            pick_site || return 0
            d=$PICKED_SITE drop=$PICKED_DROP auto=0 ;;
        4) edit_sni_pool; return ;;
        5)
            (( ! now )) || return 0
            confirm_identity_change '改为偷自己' && choose_self_site
            return ;;
        *) return 0 ;;
    esac
    set_site "$d" "$auto" "$drop" || SNI_BEST_MS=$old_ms
}

# Write a tested site to the draft, with "1" also switching ML-DSA-65 off. Fails when the
# change is declined, and leaves both as they were.
set_site() {
    local d=$1 auto=$2 drop=${3:-0} cur
    cur=$(st .reality.sni) || return 1
    if [[ $d != "$cur" ]]; then confirm_identity_change "把伪装站点改为 $d" || return 1; fi
    if [[ $d != "$cur" || $(st '.reality.sni_auto // 0') != "$auto" || $drop == 1 ]]; then
        st_filter --arg domain "$d" --argjson auto "$auto" --argjson drop "$drop" \
            '.reality |= (.sni = $domain | .sni_auto = $auto | if $drop == 1 then .mldsa65 = 0 else . end
                | if .self == 1 then .self = 0 | .limit = "orig" else . end)' || return 1
    fi
    if (( ! auto )); then SNI_BEST_MS=0; fi
    return 0
}

# With ML-DSA-65 on, a site that cannot carry the signature may only replace the current
# one together with switching the option off. $2 is set to 1 when that was agreed to.
accept_site() {
    local __as_rc=0
    printf -v "$2" 0
    mldsa_on || return 0
    site_fits_mldsa "$1" || __as_rc=$?
    (( __as_rc == 1 )) || return 0
    ui_warn "$SITE_NOTE，不能用于 ML-DSA-65。"
    ask_no '关闭 ML-DSA-65，使用这个站点？' || return 1
    printf -v "$2" 1
}

# ---- Result page for all candidates, best first. Rows are domain, value, note and help,
# separated by tabs.
SL_ROWS=() SL_TITLE='' SL_SUB='' SL_PICK=0 PICKED_SITE='' PICKED_DROP=0

scan_rows() {
    local i d ms ok rc chain key value note help
    local -a rows=()
    for i in "${!SCAN_POOL[@]}"; do
        d=${SCAN_POOL[$i]} chain=${SITE_CHAIN[${SCAN_POOL[$i]}]:-} rc=0
        if ! scan_result "$i" ms ok; then
            key=9 ms=0 value="${C_RED}不可用$C_RESET" note='未通过'
            help='连不上，或证书、TLS 1.3、HTTP/2 不符合要求。'
            [[ ! -s $SCAN_DIR/$i.err ]] || help="$(<"$SCAN_DIR/$i.err")。"
        else
            site_fits_mldsa "$d" || rc=$?
            value="${chain%% *} B" note="$ms ms"
            if ! site_fits_reality "$d"; then key=8 value="${C_RED}不可用$C_RESET" note=$SITE_BRIEF help="$SITE_NOTE。"
            elif (( rc == 0 )); then key=1 value="$C_GREEN$value$C_RESET" help="${chain##* } 张证书，可用于 ML-DSA-65。"
            elif (( rc == 1 )); then key=2 value="$C_YELLOW$value$C_RESET" note="$SITE_BRIEF  $note" help="$SITE_NOTE，只能用于普通 REALITY。"
            else key=3 value='长度未知' help='没有测出证书长度。'; fi
            if site_flagged "$d"; then
                help+='Xray 提示这个站点更容易让 IP 被封。'
                # Behind the equally usable ones.
                [[ $key != 1 ]] || key=1x note+='  慎用'
            fi
        fi
        printf -v key '%s %06d %02d' "$key" "$ms" "$i"
        rows+=("$key"$'\t'"$d"$'\t'"$value"$'\t'"$note"$'\t'"$help")
    done
    mapfile -t SL_ROWS < <(printf '%s\n' "${rows[@]}" | LC_ALL=C sort | cut -f2-)
}

sl_build() {
    local i d value note help
    ui_page "$SL_TITLE" "$SL_SUB"
    ui_hint '证书链长度和握手耗时，合适的在前。'
    if [[ -n $C_GREEN ]]; then ui_hint '绿色可用于 ML-DSA-65，黄色只能用于普通 REALITY。'
    else ui_hint '长度后标有「过短」「压缩」等原因的，只能用于普通 REALITY。'; fi
    ui_blank
    KEY_W=${#SL_ROWS[@]}; KEY_W=${#KEY_W}
    for i in "${!SL_ROWS[@]}"; do
        IFS=$'\t' read -r d value note help <<< "${SL_ROWS[$i]}"
        tui_item $(( i + 1 )) "$d" "$value" "$note" "$help"
    done
    TUI_HELP_H=1
    if (( SL_PICK )); then
        TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
        TUI_FOOT_PLAIN="$(key_range ${#SL_ROWS[@]}) 选择   回车 返回"
    else TUI_FOOT='上下键 查看说明   Esc 返回'; TUI_FOOT_PLAIN='回车 返回'; fi
}

# Scan the candidates, ready for sl_build.
scan_sites() {
    local family
    family=$(sni_probe_family) || return 1
    ui_blank
    sni_scan 1 "$family" '检测候选站点' "${1:-}" || return 1
    scan_rows
}

# List the scanned sites, to read or with "1" to choose from. Returns with the menu's key
# and position.
show_sites() {
    local i w LABEL_W=12 SL_PICK=${3:-0}
    for i in "${SL_ROWS[@]}"; do
        str_width "${i%%$'\t'*}" w
        (( w + 2 <= LABEL_W )) || LABEL_W=$(( w + 2 ))
    done
    # One very long name must not push every other row onto two lines.
    (( LABEL_W <= UI_W - 27 )) || LABEL_W=$(( UI_W - 27 ))
    (( LABEL_W >= 12 )) || LABEL_W=12
    SL_TITLE=$1 SL_SUB="${#SL_ROWS[@]} 个"
    tui_menu sl_build "${2:-0}" ''
}

# Let one candidate be chosen and leave its name in PICKED_SITE. With "signed", only a site
# that can carry the ML-DSA-65 signature is accepted. Otherwise PICKED_DROP is 1 when the
# option has to be switched off for this site.
pick_site() {
    local want=${1:-} sel=0 d value
    PICKED_SITE='' PICKED_DROP=0
    scan_sites || return 1
    while :; do
        show_sites '选择伪装站点' "$sel" 1
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 1
        IFS=$'\t' read -r d value _ <<< "${SL_ROWS[$TUI_CUR]}"
        if [[ $value == *不可用* ]]; then TUI_MSG="$d 没有通过检测，请选择其他站点。"
        elif [[ $want == signed ]] && ! site_fits_mldsa "$d"; then TUI_MSG="$d 不能用于 ML-DSA-65，请选择其他站点。"
        elif accept_site "$d" PICKED_DROP; then PICKED_SITE=$d; return 0; fi
    done
}

snapshot_sni_pool() {
    local src=$1 dest=$2
    if [[ -L $src || ( -e $src && ! -f $src ) ]]; then
        die "候选站点列表须为普通文件：$src"; return 1
    fi
    if [[ -f $src ]]; then cp -- "$src" "$dest"; else rm -f -- "$dest"; fi
}

sni_stage_begin() {
    SNI_POOL_STAGED=1
    rm -f -- "$STAGE/sni-pool.txt" "$STAGE/sni-pool-base.txt"
    if [[ -f $SNI_POOL_FILE ]]; then
        cp -f -- "$SNI_POOL_FILE" "$STAGE/sni-pool.txt"
        cp -f -- "$SNI_POOL_FILE" "$STAGE/sni-pool-base.txt"
    fi
}

sni_pool_changed() {
    (( SNI_POOL_STAGED )) || return 1
    local old=$STAGE/sni-pool-base.txt new=$STAGE/sni-pool.txt
    if [[ -f $old && ! -f $new || ! -f $old && -f $new ]]; then return 0; fi
    [[ ! -f $old ]] && return 1
    ! cmp -s -- "$old" "$new"
}

sni_pool_file() {
    if (( SNI_POOL_STAGED )); then printf '%s' "$STAGE/sni-pool.txt"
    else printf '%s' "$SNI_POOL_FILE"; fi
}

POOL=()

pool_build() {
    local i f=${pool_view:-$(sni_pool_file)}
    mapfile -t POOL < <(sni_pool "$f")
    if [[ -f $f ]]; then ui_page '候选站点' '自定义列表'; else ui_page '候选站点' '默认列表'; fi
    ui_hint $'自动测速并选择可用站点，最多同时检测 12 个。'
    if (( SNI_POOL_STAGED )); then ui_note '应用配置时保存列表。'
    else ui_note '列表修改立即保存。'; fi
    ui_blank
    KEY_W=${#POOL[@]}
    KEY_W=${#KEY_W}
    for i in "${!POOL[@]}"; do tui_item $(( i + 1 )) "${POOL[$i]}" '' '' '回车后确认删除此站点。'; done
    ui_blank
    tui_item t '检测全部' '' '证书链长度和握手耗时' '标出哪些站点能用于 ML-DSA-65，便于整理列表。'
    tui_item a '添加站点' '' '添加后立即检测' '输入支持 TLS 1.3 和 HTTP/2 的站点域名。'
    if [[ -f $f ]]; then tui_item r '恢复默认' '' '' '删除自定义列表，恢复默认站点。'; fi
    TUI_HELP_H=1
    TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
    if [[ -f $f ]]; then TUI_FOOT_PLAIN='编号 删除   t 检测   a 添加   r 恢复默认   回车 返回'
    else TUI_FOOT_PLAIN='编号 删除   t 检测   a 添加   回车 返回'; fi
}

# Tell the person editing the list what the new entry is good for.
describe_site() {
    local family chain rc=0
    family=$(sni_probe_family) || family=''
    if ! site_measure "$1" "$family"; then
        TUI_MSG="已添加 $1，但没有通过检测，自动挑选时会跳过。"; return 0
    fi
    chain=${SITE_CHAIN[$1]}
    site_fits_mldsa "$1" || rc=$?
    case $rc in
        0) TUI_MSG="已添加 $1。证书链 ${chain%% *} 字节，可用于 ML-DSA-65。" ;;
        1) TUI_MSG="已添加 $1。$SITE_NOTE，不能用于 ML-DSA-65。" ;;
        *) TUI_MSG="已添加 $1。" ;;
    esac
    if site_flagged "$1"; then TUI_MSG+='Xray 提示这个站点更容易让 IP 被封。'; fi
}

edit_sni_pool() {
    local d key f pool_view sel=0
    local -a rest=()
    f=$(sni_pool_file)
    pool_view=$f
    if (( ! SNI_POOL_STAGED )); then pool_view=$STAGE/editor-pool.txt; fi
    while :; do
        if (( ! SNI_POOL_STAGED )) && [[ -z $DRAFT_GENERATION ]]; then
            snapshot_sni_pool "$f" "$pool_view" || return 1
            pause_draft_lock || return 1
        fi
        tui_menu pool_build "$sel" ''
        sel=$TUI_CUR
        [[ $TUI_KEY == ENTER ]] || return 0
        key=${TUI_IKEYS[$TUI_CUR]}
        case $key in
            t) if scan_sites "$pool_view"; then show_sites '检测结果'; fi ;;
            a)
                if (( ${#POOL[@]} >= 64 )); then TUI_MSG='列表已满（64 个站点），请先删除一项。'; continue; fi
                input_page '添加站点' '' '只填域名，例如 www.example.com。'
                read_line '域名（回车取消）：' d || continue
                [[ -n $d ]] || continue
                d=${d,,}
                if ! valid_domain "$d"; then TUI_MSG='格式不对：只填域名，例如 www.example.com。'; continue; fi
                if in_list "$d" "${POOL[@]}"; then
                    TUI_MSG='该站点已经在列表里了。'
                    continue
                fi
                ui_note "正在检测 $d ..."
                describe_site "$d"
                if (( ! SNI_POOL_STAGED )); then resume_draft_lock || return 1; fi
                printf '%s\n' "${POOL[@]}" "$d" | atomic_write "$f" 600 || return 1
                # The new entry pushed this item down by one.
                sel=$(( sel + 1 )) ;;
            r)
                ask_no '删除自定义列表，恢复默认？' || continue
                if (( ! SNI_POOL_STAGED )); then resume_draft_lock || return 1; fi
                rm -f -- "$f" || return 1 ;;
            *)
                if (( ${#POOL[@]} == 1 )); then TUI_MSG='列表里至少要留一个站点。'; continue; fi
                ask_no "从列表里删除 ${POOL[$((key - 1))]}？" || continue
                if (( ! SNI_POOL_STAGED )); then resume_draft_lock || return 1; fi
                rest=("${POOL[@]}")
                unset "rest[$(( key - 1 ))]"
                printf '%s\n' "${rest[@]}" | atomic_write "$f" 600 || return 1
                sel=0 ;;
        esac
    done
}

action_sni_pool() {
    require_state
    (( STATE_READY )) || return 0
    edit_sni_pool
    exit "$RC_QUIET"
}
