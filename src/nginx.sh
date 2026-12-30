# Nginx in front of REALITY.

nginx_banner_version() {
    local LC_ALL=C line
    local release='^(nginx version:[[:space:]]+)?nginx/([0-9]+\.[0-9]+\.[0-9]+([-+~][[:alnum:]][[:alnum:].+~-]*)?)([[:space:]]|$)'
    while IFS= read -r line; do
        if [[ $line =~ $release ]]; then printf '%s' "${BASH_REMATCH[2]}"; return 0; fi
    done <<< "$1"
    return 1
}

nginx_probe() {
    local build v m module_dir=''
    local -a modules=()
    NGINX_MODULE_LINE='' NGINX_SUPPORTS_E=0 NGINX_SUPPORTS_KEEPALIVE=0 NGINX_PROBE_ERR=''
    if ! build=$(LC_ALL=C LANGUAGE=C timeout -k 2 5 nginx -V 2>&1); then
        printf '%s\n' "$build" >> "${STEP_LOG:-/dev/null}"
        NGINX_PROBE_ERR='读取 Nginx 编译信息失败或超时。'; return 2
    fi
    # Match complete options: --with-stream_ssl_module alone is not Stream.
    if [[ ! $build =~ (^|[[:space:]])--with-stream(=dynamic)?([[:space:]]|$) ]]; then
        NGINX_PROBE_ERR='当前 Nginx 没有编译 Stream 模块。'; return 2
    fi
    if [[ ! $build =~ (^|[[:space:]])--with-stream_ssl_preread_module([[:space:]]|$) ]]; then
        NGINX_PROBE_ERR='Nginx 缺少读取 SNI 所需的 ssl_preread 模块。'; return 2
    fi
    if [[ $build =~ (^|[[:space:]])--without-stream_(map|return|limit_conn)_module([[:space:]]|$) ]]; then
        NGINX_PROBE_ERR='当前 Nginx 缺少前置防护需要的 Stream 功能。'; return 2
    fi
    if [[ $build =~ (^|[[:space:]])--with-stream=dynamic([[:space:]]|$) ]]; then
        if [[ $build =~ --modules-path=([^[:space:]]+) ]]; then
            module_dir=${BASH_REMATCH[1]}
            module_dir=${module_dir#\'}; module_dir=${module_dir%\'}
            module_dir=${module_dir#\"}; module_dir=${module_dir%\"}
            if [[ $module_dir =~ ^/[A-Za-z0-9_./+-]+$ && $module_dir != */../* && $module_dir != */.. ]]; then
                modules+=("$ROOT$module_dir/ngx_stream_module.so")
            fi
        fi
        modules+=("$ROOT/usr/lib/nginx/modules/ngx_stream_module.so"
                  "$ROOT/usr/share/nginx/modules/ngx_stream_module.so")
        for m in "${modules[@]}"; do
            if [[ -f $m ]]; then NGINX_MODULE_LINE="load_module \"$m\";"; break; fi
        done
        # Only a missing dynamic library is eligible for a module package install.
        [[ -n $NGINX_MODULE_LINE ]] || { NGINX_PROBE_ERR='找不到 Nginx Stream 动态模块。'; return 1; }
    fi
    v=$(nginx_banner_version "$build") || v=''
    v=${v%%[-+~]*}
    if [[ -n $v ]] && ver_ge "$v" 1.15.6; then NGINX_SUPPORTS_KEEPALIVE=1; fi
    # -e overrides the compiled-in error log before nginx parses our config (since 1.19.5).
    if [[ -n $v ]] && ver_ge "$v" 1.19.5; then NGINX_SUPPORTS_E=1; else NGINX_SUPPORTS_E=0; fi
}

nginx_detect() {
    nginx_probe && return 0
    die "$NGINX_PROBE_ERR"
    return 1
}

test_nginx_config() {
    local -a opts=()
    local file config=${1:-$NGINX_DIR/nginx.conf}
    check_private_dirs "$NGINX_DIR" "$NGINX_RUN" || return 1
    for file in "$NGINX_DIR/error.log" "$NGINX_RUN/nginx.pid"; do
        if [[ -L $file || ( -e $file && ! -f $file ) ]] ||
            { [[ -f $file ]] && [[ $(stat -c %h -- "$file") != 1 ]]; }; then
            die "Nginx 日志或 PID 文件路径异常：$file"; return 1
        fi
    done
    if (( NGINX_SUPPORTS_E )); then opts=(-e "$NGINX_DIR/error.log"); fi
    timeout -k 2 15 nginx "${opts[@]}" -t -c "$config" -p "$NGINX_DIR/" >> "$STEP_LOG" 2>&1 || {
        die 'Nginx 配置校验失败，详见下方日志。'; return 1
    }
}

render_nginx() {
    local out=$1 user group sni slots nofile=65535
    user=nobody
    group=$(id -gn nobody 2>/dev/null || echo nogroup)
    sni=$(st .reality.sni)
    # A session takes two connections, the client's and the one to Xray. One worker may get them all.
    slots=$(( $(st .reality.conn_total) * 2 + 1024 ))
    (( slots > 8192 )) || slots=8192
    (( slots < nofile )) || nofile=$(( slots + 1024 ))
    {
        printf '%s\n' "$MANAGED_TAG"
        [[ -z $NGINX_MODULE_LINE ]] || printf '%s\n' "$NGINX_MODULE_LINE"
        cat <<EOF
user $user $group;
worker_processes auto;
worker_rlimit_nofile $nofile;
pid $NGINX_RUN/nginx.pid;
error_log $NGINX_DIR/error.log warn;

events {
    worker_connections $slots;
}

stream {
    map_hash_bucket_size 512;
    map \$ssl_preread_server_name \$zxray_backend {
        $sni   127.0.0.1:$(st .reality.internal);
        default   unix:$NGINX_RUN/reject.sock;
    }
    map \$remote_addr \$zxray_all {
        default all;
    }
    limit_conn_zone \$binary_remote_addr zone=zxray_ip:10m;
    limit_conn_zone \$zxray_all zone=zxray_total:1m;

    server {
        listen 0.0.0.0:$(st .reality.port);
EOF
        if has_ipv6_stack; then printf '        listen [::]:%s ipv6only=on;\n' "$(st .reality.port)"; fi
        if (( NGINX_SUPPORTS_KEEPALIVE )); then printf '        proxy_socket_keepalive on;\n'; fi
        cat <<EOF
        ssl_preread on;
        preread_timeout 5s;
        proxy_connect_timeout 5s;
        proxy_timeout 24h;
        limit_conn zxray_ip $(st .reality.conn_ip);
        limit_conn zxray_total $(st .reality.conn_total);
        # Below the level of error_log on purpose: refused connections must not fill the disk.
        limit_conn_log_level notice;
        proxy_protocol on;
        proxy_pass \$zxray_backend;
    }
EOF
        cat <<EOF

    server {
        listen unix:$NGINX_RUN/reject.sock proxy_protocol;
        proxy_protocol_timeout 1s;
        error_log /dev/null crit;
        return "";
    }
EOF
        printf '}\n'
        if self_site_on; then render_nginx_site; fi
    } > "$out"
}

nginx_system_hash() {
    local format=${1:-v2} sum path
    [[ -d $ROOT/etc/nginx && ! -L $ROOT/etc/nginx ]] || return 1
    sum=$(cd "$ROOT/etc/nginx" && {
        # New v2 hashes always use byte order. old-v2 and legacy reproduce
        # the original regular-file order in the caller's locale.
        if [[ $format == v2 ]]; then export LC_ALL=C; fi
        find . -type f -print0 | sort -z | xargs -0 -r sha256sum || exit 1
        if [[ $format != legacy ]]; then
            find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' path; do
                printf '\0%s\0' "$path" && readlink -- "$path" || exit 1
            done
        fi
    } | sha256sum) || return 1
    [[ $format == legacy ]] || printf 'v2:'
    printf '%s' "${sum%% *}"
}

# Read static module links from the package postinst, never execute it.
nginx_deb_module_link() {
    local file=$1 owner base=${1##*/} name
    [[ $base =~ ^[a-zA-Z0-9_.+-]+[.]conf$ ]] || return 1
    owner=$(timeout -k 2 15 dpkg-query -S "$file") || return 1
    [[ $owner == *": $file" ]] || return 1
    owner=${owner%": $file"}
    [[ $owner =~ ^[a-z0-9][a-z0-9.+-]*(:[a-z0-9-]+)?$ ]] || return 1
    name=$(timeout -k 2 15 dpkg-query --control-show "$owner" postinst |
        awk -v base="$base" '
        function remember(value) {
            if (found && name != value) bad=1
            name=value; found=1
        }
        function pairs(s, n, a, i, p) {
            gsub(/^[ \t]+|[ \t]+$/, "", s)
            n=split(s, a, /[ \t]+/)
            for (i=1; i<=n; i++) {
                if (a[i] !~ /^[a-zA-Z0-9_.+-]+[.]conf:[0-9][0-9]-[a-zA-Z0-9_.+-]+[.]conf$/) bad=1
                else if (split(a[i], p, ":") == 2 && p[1] == base) remember(p[2])
            }
        }
        function literal(s, q) {
            q=substr(s, 1, 1)
            if (q == "\"" || q == sprintf("%c", 39)) {
                if (substr(s, length(s), 1) != q) return ""
                s=substr(s, 2, length(s)-2)
            }
            return s
        }
        {
            line=continued $0; continued=""
            if (sub(/\\$/, "", line)) {continued=line; next}
            sub(/[ \t]+#.*/, "", line)
            gsub(/^[ \t]+|[ \t]+$/, "", line)
            if (line == "" || line ~ /^#/) next
            if (!pending && sub(/^for[ \t]+confpair[ \t]+in([ \t]+|$)/, "", line)) pending=1
            if (pending) {
                if (line == "do" || sub(/;[ \t]*do$/, "", line)) {
                    if (line == "do") {line=""; sub(/;[ \t]*$/, "", header)}
                    pairs(header " " line); header=""; pending=0
                } else header=header " " line
                next
            }
            if (line !~ /^ln[ \t]+/) next
            sub(/[ \t]*;$/, "", line)
            n=split(line, a, /[ \t]+/); i=2; flags=""
            while (a[i] ~ /^-[sfnT]+$/) {flags=flags a[i]; i++}
            if (a[i] == "--") i++
            if (!index(flags, "s") || n != i+1) next
            from=literal(a[i]); to=literal(a[i+1])
            if (from != "/usr/share/nginx/modules-available/" base) next
            if (!sub(/^\/etc\/nginx\/modules-enabled\//, "", to)) bad=1
            else remember(to)
        }
        END {if (bad || pending || continued != "" || !found) exit 1; print name}') || return 1
    [[ $name == [0-9][0-9]-"$base" ]] || return 1
    printf '%s' "$name"
}

# Only adopt a changed baseline when the installed packages account for the
# configuration. In particular dpkg does not record the targets of symlinks.
nginx_stock_config() {
    local paths changes dir=$ROOT/etc/nginx file target name conffiles
    local -A module_links=()
    (( $# )) && [[ -d $dir && ! -L $dir ]] || return 1
    # dpkg lists package directories. Unknown empty subdirectories are still user data.
    paths=$(timeout -k 2 15 dpkg-query -L -- "$@") && changes=$(timeout -k 2 30 dpkg --verify -- "$@" 2>&1) || return 1
    # A package directory replaced by an ordinary file has no dpkg content digest.
    conffiles=$(timeout -k 2 15 dpkg-query -W -f='${Conffiles}\n' -- "$@" | awk '
        length($NF) == 32 && $NF ~ /^[[:xdigit:]]+$/ {
            sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+[[:xdigit:]]+$/, ""); print
        }') || return 1
    while IFS= read -r file; do
        case $file in
            /etc/nginx/modules) [[ -L $dir/modules ]] || return 1 ;;
            /etc/nginx/sites-available/default) [[ -L $dir/sites-enabled/default ]] || return 1 ;;
            /usr/share/nginx/modules-available/*.conf)
                name=$(nginx_deb_module_link "$file") || return 1
                module_links["$name"]=$file
                [[ -L $dir/modules-enabled/$name ]] || return 1 ;;
        esac
    done <<< "$paths"
    [[ -z $changes ]] || return 1
    find "$dir" -mindepth 1 -print0 | while IFS= read -r -d '' file; do
        [[ $file != *[[:cntrl:]]* ]] || exit 1
        if [[ ! -L $file ]]; then
            if grep -Fx -- "${file#"$ROOT"}" <<< "$conffiles" >/dev/null; then
                [[ -f $file ]] || exit 1
            else
                [[ -d $file ]] || exit 1
            fi
        else
            target=$(readlink -- "$file") || exit 1
            case $file in
                "$dir/modules")
                    [[ $target == /usr/lib/nginx/modules || $target == ../../usr/lib/nginx/modules ]] || exit 1
                    [[ -d $ROOT/usr/lib/nginx/modules && ! -L $ROOT/usr/lib/nginx/modules ]] || exit 1
                    grep -Fx -- /etc/nginx/modules <<< "$paths" >/dev/null || exit 1
                    grep -Fx -- /usr/lib/nginx/modules <<< "$paths" >/dev/null || exit 1
                    continue ;;
                "$dir/sites-enabled/default")
                    [[ $target == ../sites-available/default || $target == /etc/nginx/sites-available/default ]] || exit 1
                    file=$dir/sites-available/default ;;
                "$dir/modules-enabled/"[0-9][0-9]-*.conf)
                    name=${file##*/}
                    [[ $name =~ ^[0-9][0-9]-[a-zA-Z0-9_.+-]+[.]conf$ && -n $target ]] || exit 1
                    [[ ${module_links["$name"]:-} == "$target" ]] || exit 1
                    file=$ROOT$target ;;
                *) exit 1 ;;
            esac
            [[ -f $file && ! -L $file ]] || exit 1
        fi
        grep -Fx -- "${file#"$ROOT"}" <<< "$paths" >/dev/null || exit 1
    done
}

# Purging Nginx deletes whole directories, whoever filled them. Debian's nginx-common and
# nginx.org's nginx name different ones, so read them from the packages' own purge scripts.
nginx_deb_purge_safe() {
    local conf=$ROOT/etc/nginx data=$ROOT/var/lib/nginx cache=$ROOT/var/cache/nginx logs=$ROOT/var/log/nginx
    local dir path p entry text script=''
    local -a dirs=() config_packages=()
    for p in "$@"; do
        case ${p%%:*} in nginx|nginx-*|libnginx-mod-*) config_packages+=("$p") ;; *) continue ;; esac
        # A module only removes its own link below /etc/nginx.
        [[ $p != libnginx-mod-* ]] || continue
        text=$(timeout -k 2 15 dpkg-query --control-list "$p") || return 1
        grep -Fxq postrm <<< "$text" || continue
        text=$(timeout -k 2 15 dpkg-query --control-show "$p" postrm) || return 1
        script+=$text$'\n'
    done
    for dir in "$conf" "$data" "$cache" "$logs"; do
        [[ $script == *"${dir#"$ROOT"}"* ]] || continue
        [[ ! -L $dir ]] || return 1
        [[ -e $dir ]] || continue
        [[ -d $dir ]] || return 1
        dirs+=("$dir")
    done
    check_transaction_mounts "${dirs[@]}" || return 1
    for dir in "${dirs[@]}"; do
        if [[ $dir == "$conf" ]]; then
            entry=$(find "$conf" -mindepth 1 -printf x -quit) || return 1
            if [[ -n $entry ]]; then nginx_stock_config "${config_packages[@]}" || return 1; fi
            continue
        fi
        find "$dir" -mindepth 1 -print0 | while IFS= read -r -d '' path; do
            [[ ! -L $path ]] || exit 1
            case $path in
                "$data/body"|"$data/fastcgi"|"$data/proxy"|"$data/scgi"|"$data/uwsgi"|\
                "$cache/client_temp"|"$cache/fastcgi_temp"|"$cache/proxy_temp"|"$cache/scgi_temp"|"$cache/uwsgi_temp")
                    [[ -d $path ]] || exit 1 ;;
                "$logs/access.log"|"$logs/error.log")
                    [[ -f $path && ! -s $path ]] || exit 1 ;;
                *) exit 1 ;;
            esac
        done || return 1
    done
    return 0
}

nginx_hash_matches() {
    local baseline=$1 current format loc key first_utf8=''
    local effective=${LC_ALL:-${LC_COLLATE:-${LANG:-C}}}
    local -a candidates=()
    local -A installed=([c]=C) tried=()
    shift
    if [[ $baseline =~ ^v2:[0-9a-f]{64}$ ]]; then
        current=$(nginx_system_hash) || return 1
        [[ $current != "$baseline" ]] || return 0
        (( $# )) || return 1
        format=old-v2
    elif [[ $baseline =~ ^[0-9a-f]{64}$ ]]; then
        # This old hash did not cover symlinks. Verify package defaults too.
        nginx_stock_config "$@" || return 1
        format=legacy
    else
        return 1
    fi
    current=$(nginx_system_hash "$format") || return 1
    [[ $current != "$baseline" ]] || return 0
    # Older installs used the UI/SSH locale. Only retry stock files, and
    # always require the original digest; package defaults alone are not proof.
    if [[ $format == old-v2 ]]; then nginx_stock_config "$@" || return 1; fi
    key=${effective,,}; key=${key//-/}; [[ $key != posix ]] || key=c
    tried[$key]=1
    # v2 already checked this exact hash with LC_ALL=C.
    if [[ $format == old-v2 ]]; then tried[c]=1; fi
    while IFS= read -r loc; do
        [[ -n $loc ]] || continue
        key=${loc,,}; key=${key//-/}; [[ $key != posix ]] || key=c
        [[ -n ${installed[$key]:-} ]] || installed[$key]=$loc
        case $key in *utf8*) [[ -n $first_utf8 ]] || first_utf8=$loc ;; esac
    done < <(locale -a 2>/dev/null || true)
    # Bound the candidates regardless of locales-all size. Match aliases
    # to installed names so unsupported locales never cause retry warnings.
    candidates=("$NGINX_LEGACY_COLLATE" C C.UTF-8 en_US.UTF-8 "$first_utf8" "${LANG:-}" "${LC_CTYPE:-}")
    for loc in "${candidates[@]}"; do
        [[ -n $loc ]] || continue
        key=${loc,,}; key=${key//-/}; [[ $key != posix ]] || key=c
        [[ -n ${installed[$key]:-} && -z ${tried[$key]:-} ]] || continue
        tried[$key]=1
        loc=${installed[$key]}
        current=$(LC_ALL="$loc" nginx_system_hash "$format") || return 1
        [[ $current != "$baseline" ]] || return 0
    done
    return 1
}

record_nginx_install() {
    local path arch observed current delta previous
    local -a touched=()
    for path in "$TX/pkgs-plan" "$TX/pkgs-before" "$TX/pkgs-events" "$TX/new-packages"; do
        [[ -f $path && ! -L $path ]] || return 1
    done
    [[ -s $TX/pkgs-plan && -s $TX/pkgs-before ]] || return 1
    arch=$(dpkg --print-architecture) && [[ -n $arch ]] || return 1
    # Only dpkg children of this apt invocation write this receipt. Match native
    # packages in the simulated plan and an actual unpack/configure transition.
    observed=$(LC_ALL=C awk -v arch="$arch" '
        function native_name(token,    n, parts) {
            n = split(token, parts, ":")
            if (n != 1 && (n != 2 || (parts[2] != arch && parts[2] != "all"))) return ""
            return (parts[1] in plan || token in plan) ? parts[1] : ""
        }
        NR == FNR {plan[$0] = 1; next}
        NF == 3 && $1 == "processing:" && $2 == "install:" {
            name = native_name($3); if (name != "") started[name] = 1; next
        }
        NF == 3 && $1 == "status:" && $2 ~ /:$/ &&
            $3 ~ /^(half-installed|unpacked|half-configured|triggers-awaited|triggers-pending|installed)$/ {
            sub(/:$/, "", $2); name = native_name($2)
            if (name in started) print name
        }
    ' "$TX/pkgs-plan" "$TX/pkgs-events" | LC_ALL=C sort -u) || return 1
    if [[ -n $observed ]]; then mapfile -t touched <<< "$observed"; fi
    current=$(pkg_snapshot native-present) || return 1
    delta=$(pkg_added_since "$TX/pkgs-before" "$current" "${touched[@]}") || return 1
    if [[ -n $delta ]]; then
        previous=$(cat -- "$TX/new-packages") || return 1
        printf '%s\n' "$previous" "$delta" | awk 'NF && !seen[$0]++' | atomic_write "$TX/new-packages" 600 || return 1
    fi
    if (( $# )); then printf -v "$1" '%s' "${delta//$'\n'/ }"; fi
}

nginx_install_batch() {
    local __nb_var=$1 __nb_shared=$2 __nb_plan __nb_op __nb_pkg __nb_rest __nb_before __nb_added='' __nb_rc=0 __nb_mask='' __nb_mrc=0
    shift 2
    printf -v "$__nb_var" '%s' ''
    local -a __nb_args=(--no-remove --no-upgrade --no-install-recommends "$@") __nb_expected=("$@")
    [[ -f $TX/ready ]] || { die '缺少 Nginx 安装恢复记录，已停止。'; return 1; }
    # Include unfinished installs and residual conffiles. If apt would configure
    # one of these, rolling back just our newly installed packages cannot undo it.
    __nb_before=$(pkg_snapshot present) || { die '无法记录安装前的软件包状态。'; return 1; }
    if ! __nb_plan=$(LC_ALL=C LANGUAGE=C timeout -k 5 30 apt-get -s install "${__nb_args[@]}" 2>&1); then
        printf '%s\n' "$__nb_plan" >> "$STEP_LOG"
        die 'Nginx 依赖无法满足。' '请检查 Nginx 与模块的软件源、版本及软件包锁定（hold）状态。'; return 1
    fi
    printf '%s\n' "$__nb_plan" >> "$STEP_LOG"
    while read -r __nb_op __nb_pkg __nb_rest; do
        case $__nb_op in
            Remv|Purg) die '安装 Nginx 会移除已有软件包，已停止。'; return 1 ;;
            Inst|Conf)
                __nb_expected+=("$__nb_pkg")
                if [[ $'\n'$__nb_before$'\n' == *$'\n'"${__nb_pkg%%:*}"$'\n'* || ( $__nb_op == Inst && $__nb_rest == \[* ) ]]; then
                    die "安装 Nginx 需要改动已有软件包 $__nb_pkg，已停止。" '请检查软件源和软件包版本后重试。'; return 1
                fi ;;
        esac
    done <<< "$__nb_plan"
    printf '%s\n' "${__nb_expected[@]}" | LC_ALL=C sort -u | atomic_write "$TX/pkgs-plan" 600 || return 1
    # Bind an interrupted-install recovery to the exact release in apt's proposal.
    awk '$1 == "Inst" && $3 ~ /^\(/ {sub(/^\(/, "", $3); print $2, $3}' <<< "$__nb_plan" |
        atomic_write "$TX/pkgs-versions" 600 || return 1
    : > "$TX/pkgs-events" || return 1
    printf '%s\n' "$__nb_before" | atomic_write "$TX/pkgs-before" 600 || return 1
    if (( ! __nb_shared )); then
        __nb_mask=$(timeout -k 2 5 systemctl is-enabled nginx 2>/dev/null) || __nb_mrc=$?
        if [[ $__nb_mask != masked && $__nb_mask != masked-runtime ]]; then
            case $__nb_mrc in 0|1|4) ;; *) die '无法确认 Nginx 系统服务状态。'; return 1 ;; esac
            : > "$TX/nginx-masked" || return 1
            timeout -k 2 15 systemctl mask nginx >> "$STEP_LOG" 2>&1 || { die '无法暂时阻止系统 Nginx 自动启动。'; return 1; }
        fi
    fi
    # dpkg executes this fixed logger via /bin/sh. The root-private receipt
    # complements apt's status fd and survives interruption before apt returns.
    ZXRAY_DPKG_EVENTS="$TX/pkgs-events" pkg_install -o 'Dpkg::Options::=--status-logger=cat >> "$ZXRAY_DPKG_EVENTS"' \
        "${__nb_args[@]}" >> "$STEP_LOG" 2>&1 || __nb_rc=$?
    record_nginx_install __nb_added || { die '无法核实本次安装的软件包，已保留恢复记录。'; return 1; }
    printf -v "$__nb_var" '%s' "$__nb_added"
    if (( __nb_rc == 0 )); then
        rm -f -- "$TX/pkgs-before" || return 1
        rm -f -- "$TX/pkgs-plan" "$TX/pkgs-events" "$TX/pkgs-versions" || return 1
    fi
    if [[ -f $TX/nginx-masked ]]; then
        timeout -k 2 15 systemctl unmask nginx >> "$STEP_LOG" 2>&1 || { die '恢复 Nginx 系统服务状态失败。'; return 1; }
        rm -f -- "$TX/nginx-masked" || return 1
    fi
    if (( __nb_rc != 0 )); then
        die 'Nginx 软件包安装失败。' '详细原因见下方日志。'; return 1
    fi
}

prepare_nginx() {
    local had_nginx=0 rc=0 added='' all_added='' own_config=0 hash
    [[ -e $ROOT/etc/nginx || -L $ROOT/etc/nginx ]] || own_config=1
    if have nginx; then
        had_nginx=1
        nginx_probe || rc=$?
        (( rc != 0 )) || return 0
        if (( rc != 1 )); then die "$NGINX_PROBE_ERR" '请使用包含所需功能的 Nginx，或改用「Xray 内置」防护。'; return 1; fi
    else
        svc_exists nginx || rc=$?
        (( rc <= 1 )) || { die '无法确认已有 Nginx 服务，已停止安装。'; return 1; }
        if (( rc == 0 )) || pkg_installed nginx; then
            die '检测到已有 Nginx，但 nginx 命令不可用。' '请先修复已有安装后重试。'; return 1
        fi
    fi
    (( ! had_nginx )) || : > "$TX/shared-nginx" || return 1
    pkg_refresh >> "$STEP_LOG" 2>&1 || { die '软件源索引更新失败，已停止安装 Nginx。'; return 1; }
    if (( ! had_nginx )); then
        # nginx.org includes Stream in nginx itself; do not mix in Debian modules.
        nginx_install_batch added "$had_nginx" nginx || return 1
        all_added=$added
        rc=0; nginx_probe || rc=$?
    fi
    if (( rc == 1 )); then
        nginx_install_batch added "$had_nginx" libnginx-mod-stream || return 1
        all_added+=" $added"
        nginx_detect || return 1
    elif (( rc != 0 )); then die "$NGINX_PROBE_ERR"; return 1; fi
    if (( ! had_nginx )); then
        svc_stop_disable nginx || return 1
        st_filter --argjson add "$(json_words "$all_added")" '.meta.nginx_packages = ((.meta.nginx_packages + $add) | unique)'
        if (( own_config )); then
            hash=$(nginx_system_hash) || return 1
            st_sets .meta.nginx_hash "$hash"
        else
            st_sets .meta.nginx_hash ''
        fi
    elif [[ -n $all_added ]]; then
        st_filter --argjson add "$(json_words "$all_added")" '.meta.extra_packages = (((.meta.extra_packages // []) + $add) | unique)'
    fi
}

remove_nginx_runtime() {
    local reuse=$1 socket rows
    for socket in "$NGINX_RUN"/{reject,site,h3}.sock; do
        [[ ! -L $NGINX_RUN && ! -L $socket && -S $socket ]] || continue
        if ! rows=$(timeout -k 2 5 ss -H -xa 2>>"${STEP_LOG:-/dev/null}") ||
            ! awk -v path="$socket" '{for (i=1; i<=NF; i++) if ($i == path) found=1} END {exit found ? 1 : 0}' <<< "$rows"; then
            if (( reuse )); then die "无法确认 Nginx 套接字已释放：$socket"; return 1; fi
            ui_note "保留可能仍在使用的 Nginx 运行目录：$NGINX_RUN"
            return 0
        fi
        rm -f -- "$socket" || return 1
    done
    remove_xray_files "$NGINX_RUN" nginx.pid reject.sock site.sock h3.sock
}

nginx_may_be_running() {
    local rc=0
    timeout -k 2 5 pgrep -x '^nginx(-light|-extras|-core|-full|[.]dpkg-new)?$' >/dev/null 2>&1 || rc=$?
    # Only the documented "no matches" result proves the packages are unused.
    (( rc != 1 ))
}

nginx_packages_in_use() (
    local state
    # An inconclusive package-use query must not mark the uninstall step failed.
    die() { return 1; }
    svc_state_line state nginx package || return 0
    case $state in
        ''|'nginx 0 disabled'|'nginx 0 static'|'nginx 0 indirect'|'nginx 0 generated'|'nginx 0 transient') nginx_may_be_running ;;
        *) return 0 ;;
    esac
)

release_nginx_packages() {
    local pk hash
    local -a pkgs=()
    pk=$(jq -c '.meta.nginx_packages // []' "$STATE" 2>/dev/null || echo '[]')
    [[ $pk != '[]' ]] || return 0
    hash=$(jq -r '.meta.nginx_hash // empty' "$STATE")
    mapfile -t pkgs < <(jq -r '.[]' <<< "$pk")
    if [[ -z $hash ]] || nginx_packages_in_use \
        || ! nginx_hash_matches "$hash" "${pkgs[@]}"; then
        ui_note '保留 Nginx 软件包：仍在使用、状态不明或配置已改动。'
        return 0
    fi
    pkg_remove_safe "${pkgs[@]}" >/dev/null 2>&1 || { ui_warn 'Nginx 软件包未能卸载，已保留安装记录。'; return 1; }
    jq -e '.meta.nginx_packages = [] | .meta.nginx_hash = ""' "$STATE" > "$STAGE/state-clean.json" || return 1
    atomic_install "$STAGE/state-clean.json" "$STATE" 600
}

nginx_binary_package() {
    local bin=$1 owner
    owner=$(timeout -k 2 15 dpkg-query -S -- "$bin") || return 1
    [[ $owner != *$'\n'* && $owner == *": $bin" ]] || return 1
    owner=${owner%": $bin"}
    [[ $owner =~ ^(nginx|nginx-(core|full|light|extras|mainline|stable))(:[a-z0-9-]+)?$ ]] || return 1
    printf '%s' "${BASH_REMATCH[1]}"
}

nginx_main_pid() {
    local pid cmd
    pid=$(timeout -k 2 5 systemctl show zxray-nginx -p MainPID --value 2>>"${STEP_LOG:-/dev/null}") || return 2
    [[ $pid =~ ^[1-9][0-9]*$ && -L /proc/$pid/exe ]] || return 1
    cmd=$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline") && [[ " $cmd " == *" -c $NGINX_DIR/nginx.conf "* ]] || return 1
    printf '%s' "$pid"
}

nginx_running_current() {
    local bin=$1 pid=$2 rc=0
    [[ /proc/$pid/exe -ef $bin ]] || return 1
    # A distro security revision can replace only the loaded module or library.
    awk '$NF == "(deleted)" && $(NF-1) ~ /[.]so([.]|$)/ {stale=1} END {if (stale) exit 10}' "/proc/$pid/maps" 2>/dev/null || rc=$?
    case $rc in 0) return 0 ;; 10) return 1 ;; *) return 2 ;; esac
}

nginx_package_version() {
    timeout -k 2 15 dpkg-query -W -f='${Version}' -- "$1"
}

check_running_nginx() {
    local bin=$1 refresh=${2:-1} i master port rows reason state rc=0
    if (( refresh )); then
        master=$(nginx_main_pid) || { service_log_to_step zxray-nginx; svc_fail zxray-nginx '无法确认托管 Nginx 的主进程。'; return 1; }
        nginx_running_current "$bin" "$master" || rc=$?
        if (( rc == 2 )); then
            svc_fail zxray-nginx '无法读取 Nginx 主进程已加载的程序或模块。'; return 1
        elif (( rc )); then
            check_service_ownership zxray-nginx || return 1
            svc_do restart zxray-nginx || { service_log_to_step zxray-nginx; svc_fail zxray-nginx '更新后 Nginx 前置服务重启失败。'; return 1; }
        fi
    fi
    port=$(st .reality.port) || return 1
    for (( i=0; i<20; i++ )); do
        reason='无法确认托管 Nginx 的主进程。'
        rc=0; master=$(nginx_main_pid) || rc=$?
        if (( rc == 2 )); then break
        elif (( rc == 0 )); then
            if (( refresh )); then nginx_running_current "$bin" "$master" || rc=$?; fi
            if (( rc )); then
                reason='无法确认 Nginx 前置服务已加载更新后的程序和模块。'
                (( rc != 2 )) || break
            else
                rows=$(listeners tcp "$port") || { port_query_failed; return 1; }
                reason="Nginx 前置服务未监听 TCP $port。"
                if [[ -n $rows ]]; then
                    service_owns_listeners "$rows" zxray-nginx "$master" reason && break
                fi
            fi
        fi
        (( i == 19 )) || sleep 0.3
    done
    [[ -z $reason ]] || { service_log_to_step zxray-nginx; svc_fail zxray-nginx "$reason"; return 1; }
    svc_state_line state xray update || return 1
    if [[ $state != 'xray 1 '* ]]; then
        ui_note 'Xray 未运行，已跳过本轮 REALITY 端到端检查。'
        return 0
    fi
    reality_check
}

cleanup_nginx_test_runtime() {
    local dir_ref=$1 pid_ref=$2 state pid=$1/nginx.pid
    [[ -e $NGINX_RUN || -L $NGINX_RUN ]] || return 0
    # If systemd took over, its RuntimeDirectory now follows the real service.
    if [[ ! -L $NGINX_RUN && $NGINX_RUN -ef $dir_ref ]] &&
        state=$(timeout -k 2 5 systemctl show zxray-nginx --all -p ActiveState -p ControlPID -p Job -p MainPID 2>/dev/null | LC_ALL=C sort) &&
        [[ $state == $'ActiveState=inactive\nControlPID=0\nJob=\nMainPID=0' || $state == $'ActiveState=failed\nControlPID=0\nJob=\nMainPID=0' ]]; then
        # The open descriptors pin both inodes, including if either pathname was replaced.
        if [[ -n $pid_ref && ! -L $pid && -f $pid && ! -s $pid && $pid -ef $pid_ref ]]; then
            rm -f -- "$pid" || return 1
        fi
        if [[ ! -L $NGINX_RUN && $NGINX_RUN -ef $dir_ref ]] && rmdir -- "$NGINX_RUN" 2>/dev/null; then return 0; fi
    fi
    ui_note "运行目录已有其他内容、归属变化或服务正在使用，已保留：$NGINX_RUN"
}

test_nginx_custom_runtime() (
    local dir_fd pid_fd='' ref pid_ref='' interrupted=0
    # mkdir without -p grants cleanup ownership only to the creator.
    trap 'interrupted=1' HUP INT TERM
    if ! mkdir -m 755 -- "$NGINX_RUN"; then
        [[ ! -L $NGINX_RUN && -d $NGINX_RUN ]] || { die "无法创建 Nginx 运行目录：$NGINX_RUN"; return 1; }
        (( ! interrupted )) || return 1
        test_nginx_config
        return
    fi
    exec {dir_fd}<"$NGINX_RUN" || return 1
    ref=/proc/$BASHPID/fd/$dir_fd
    trap 'cleanup_nginx_test_runtime "$ref" "$pid_ref"' EXIT
    trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
    (( ! interrupted )) || return 1
    # nginx -t opens the PID file without writing a PID. Precreate our own inode
    # exclusively; an existing/replaced file is never ours to unlink.
    set -C
    if { exec {pid_fd}>"$ref/nginx.pid"; } 2>/dev/null; then pid_ref=/proc/$BASHPID/fd/$pid_fd; fi
    set +C
    test_nginx_config
)

test_nginx_for_update() {
    local running=$1 candidate=$STAGE/nginx-check.conf
    check_private_dirs "$NGINX_DIR" "$NGINX_RUN" || return 1
    if [[ ! -d $NGINX_RUN ]]; then
        if (( ! running )); then
            render_nginx "$candidate" || return 1
            if cmp -s -- "$candidate" "$NGINX_DIR/nginx.conf"; then
                # This exact managed template uses absolute paths. Keep nginx -t's
                # PID file and Unix socket inside the disposable action directory.
                local NGINX_RUN=$STAGE/nginx-check-run
                mkdir -p -m 700 -- "$NGINX_RUN" || return 1
                render_nginx "$candidate" && test_nginx_config "$candidate"
                return
            fi
        fi
        # Keep the original configuration path, including relative includes.
        if (( running )); then
            die "运行中的 Nginx 缺少运行目录：$NGINX_RUN"; return 1
        fi
        test_nginx_custom_runtime
        return
    fi
    test_nginx_config
}

update_nginx() {
    local bin owner installed p before after active=0 state baseline='' new_hash verified_hash
    local -a packages=() service_env=()
    ui_step '更新 Nginx 和模块'
    check_service_ownership || return 1
    bin=$(type -P nginx) && bin=$(readlink -f -- "$bin") || { die '找不到当前方案使用的 Nginx。'; return 1; }
    svc_state_line state zxray-nginx update || return 1
    [[ -n $state ]] || { die '缺少 Nginx 前置服务，请先重新应用配置。'; return 1; }
    if [[ $state == 'zxray-nginx 1 '* ]]; then active=1; fi
    if ! owner=$(nginx_binary_package "$bin" 2>>"$STEP_LOG"); then
        if (( active )); then check_running_nginx "$bin" 0 || return 1; fi
        ui_step_skip '未自动更新'
        ui_warn "无法确认 $bin 的软件包来源，请通过原安装方式更新 Nginx。"
        return 0
    fi
    installed=$(pkg_snapshot) || { die '无法核实已安装的 Nginx 软件包。'; return 1; }
    while IFS= read -r p; do
        case $p in
            "$owner"|nginx|nginx-common|nginx-core|nginx-full|nginx-light|nginx-extras|nginx-module-*|libnginx-mod-*) packages+=("$p") ;;
        esac
    done <<< "$installed"
    in_list "$owner" "${packages[@]}" || { die 'Nginx 软件包状态异常，已停止更新。'; return 1; }
    before=$(nginx_package_version "$owner") || { die '无法读取已安装的 Nginx 软件包版本。'; return 1; }
    svc_state_line state nginx update || return 1
    if [[ $state != 'nginx 1 '* ]]; then
        # The distro's default web server is separate from the managed SNI gate.
        service_env=(SYSTEMD_OFFLINE=1)
    fi
    nginx_detect && test_nginx_for_update "$active" || return 1
    if jq -e '(.meta.nginx_packages // []) | length > 0' "$DRAFT" >/dev/null; then
        baseline=$(st .meta.nginx_hash)
        nginx_hash_matches "$baseline" "${packages[@]}" || baseline=''
    fi
    {
        pkg_refresh && pkg_run env "${service_env[@]}" DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
            apt-get -o DPkg::Lock::Timeout=180 -o Dpkg::Options::=--force-confold install -y \
            --only-upgrade --no-remove --no-install-recommends "${packages[@]}"
    } >> "$STEP_LOG" 2>&1 || { die 'Nginx 软件包更新失败，请检查软件源、版本锁定和日志。'; return 1; }
    if [[ -n $baseline ]]; then
        new_hash=$(nginx_system_hash) || return 1
        if [[ $new_hash != "$baseline" ]] && nginx_stock_config "${packages[@]}"; then
            # Stock-file verification traverses the tree. Re-read the digest so a
            # concurrent configuration edit cannot become a trusted package baseline.
            verified_hash=$(nginx_system_hash) || return 1
            if [[ $verified_hash == "$new_hash" ]]; then
                # Package changes survive a later core-update failure.
                st_sets .meta.nginx_hash "$new_hash" && atomic_install "$DRAFT" "$STATE" 600 || return 1
            fi
        fi
    fi
    nginx_detect && test_nginx_for_update "$active" || return 1
    if (( active )); then check_running_nginx "$bin" || return 1; fi
    after=$(nginx_package_version "$owner") || { die '无法核实更新后的 Nginx 软件包版本。'; return 1; }
    ui_step_done
    if [[ $before == "$after" ]]; then ui_line "  Nginx $after（已按当前软件源检查）"
    else ui_line "  Nginx $before → $after"; fi
}
