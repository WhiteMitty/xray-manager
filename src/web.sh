# The page a visitor sees at the domain, and REALITY pointing at this machine's own website.

# Pages live in web/ of the repository. Add one by adding its name here and a file there.
readonly WEB_REPO=https://raw.githubusercontent.com/WhiteMitty/xray-manager
readonly WEB_BRANCHES='main'
readonly -a WEB_PAGES=(cat drive search)
readonly WEB_MAX_FILE=20971520 WEB_MAX_TOTAL=52428800 WEB_MAX_COUNT=2000
WEB_ERR='' WEB_STAMP='' WEB_SEED=''

web_page_label() {
    case $1 in
        cat) printf '猫咪网站' ;;
        drive) printf '网盘入口' ;;
        search) printf '搜索导航' ;;
        own) printf '自己的网页' ;;
        *) printf '%s' "$1" ;;
    esac
}

# REALITY and Hysteria 2 share port 443 and the domain. TCP and UDP must then show one and the
# same website, so REALITY borrows the handshake of the site on this machine, not a stranger's.
# Alone, REALITY can do the same by choice.
self_site_allowed() { in_list "$1" reality-raw reality-xhttp triple; }

self_site_on() {
    local s
    s=$(scheme)
    [[ $s == reality-hy2 ]] || { self_site_allowed "$s" && [[ $(st .reality.self) == 1 ]]; }
}

# A domain with a certificate is in use.
cert_on() { scheme_has_hy2 "$(scheme)" || self_site_on; }

web_on() { self_site_on || { [[ $(scheme) == hy2 && $(st .hy2.masq) == site ]]; }; }

# Nginx answers on port 80 as real websites do. Renewals go through it as well.
web_port80_on() { self_site_on && [[ $(cert_verify_mode) == http ]]; }

sync_self_site() {
    self_site_on || return 0
    st_filter '.reality += {sni: (.hy2.domain // ""), sni_auto: 0, guard: "nginx", limit: "off", mldsa65: 0}
        | .meta.selinux_note = 0 | .site = (.site // {page: "cat", source: "", stamp: ""})'
}

# Turn on what REALITY needs to show this machine's own website. Asks for a domain if there is none.
choose_self_site() {
    hy2_defaults || return 1
    if [[ -z $(st .hy2.domain) ]]; then ask_domain || return 0
    elif [[ $DOMAIN_CHECKED != "$(st .hy2.domain)" ]]; then domain_check "$(st .hy2.domain)"; fi
    st_set .reality.self 1 && sync_self_site || return 1
    SNI_BEST_MS=0
    TUI_MSG='已改为偷自己。证书和网页可在下面两项中调整。'
}

web_page() { st '.site.page // "cat"'; }

# Browsers need the port as soon as it is not 443.
web_url() {
    local port
    port=$(st .reality.port)
    printf 'https://%s' "$(st .hy2.domain)"
    [[ $port == 443 ]] || printf ':%s' "$port"
}

web_live_dir() { printf '%s/%s' "$WEB_DIR" "$(web_page)"; }

web_stage_dir() { printf '%s/web-%s' "$STAGE" "$1"; }

web_download() {
    curl -q --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 1 --connect-timeout 10 --max-time 90 \
        --max-filesize "$WEB_MAX_FILE" -o "$2" -- "$1" 2>>"${STEP_LOG:-/dev/null}" 3>&- 4>&- 5>&- 8>&- 9>&-
}

web_index_ok() {
    [[ ! -L $1 && -f $1 && -s $1 ]] || { WEB_ERR='缺少 index.html，或文件是空的'; return 1; }
    LC_ALL=C grep -aqiE '<(!doctype html|html|head|body)' "$1" || { WEB_ERR='内容不像 HTML 网页'; return 1; }
}

web_stamp_of() {
    local sum
    sum=$(cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum) || return 1
    printf '%s' "${sum:0:12}"
}

# A share link to a file on GitHub shows GitHub's own page around it. Take the file itself.
web_raw_url() {
    if [[ $1 =~ ^https://github\.com/([^/]+/[^/]+)/(blob|raw)/(.+)$ ]]; then
        printf 'https://raw.githubusercontent.com/%s/%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]%%\?*}"
    else printf '%s' "$1"; fi
}

web_copy_folder() {
    local from=${1%/} to=$2 count bytes
    from=${from:-/}
    [[ -f $from/index.html ]] || { WEB_ERR='文件夹里没有 index.html'; return 1; }
    [[ ! -L $from/index.html ]] || { WEB_ERR='index.html 是链接，请换成文件本身'; return 1; }
    # Hidden files and links stay behind: the folder becomes public.
    count=$(cd "$from" && find . -mindepth 1 -name '.*' -prune -o -type f -printf x | wc -c) &&
        bytes=$(cd "$from" && find . -mindepth 1 -name '.*' -prune -o -type f -printf '%s\n' | awk '{s += $1} END {printf "%d", s}') ||
        { WEB_ERR='无法读取文件夹'; return 1; }
    (( count <= WEB_MAX_COUNT && bytes <= WEB_MAX_TOTAL )) || { WEB_ERR="网页最多 $WEB_MAX_COUNT 个文件、$(human_bytes "$WEB_MAX_TOTAL")"; return 1; }
    (cd "$from" && find . -mindepth 1 -name '.*' -prune -o -type f -print0 | tar --no-recursion --null -cf - -T -) | tar -xf - -C "$to" ||
        { WEB_ERR='复制文件夹失败'; return 1; }
}

# The templates are public, so an unchanged copy would mark every machine that uses one.
# A line such as <!-- vary: this | or this | or that --> lists stand-ins for its first text.
# Each machine draws its own with a secret seed, and gets the same page again after an update.
web_vary() {
    local file=$1 map=$STAGE/web-vary.txt line sum i=0 sep=' | ' nl=$'\n'
    local -a opts=()
    : > "$map"
    while IFS= read -r line; do
        line=${line#*'<!-- vary: '}; line=${line%% -->*}
        mapfile -t opts <<< "${line//"$sep"/$nl}"
        i=$(( i + 1 ))
        (( ${#opts[@]} > 1 )) && [[ -n ${opts[0]} ]] || continue
        sum=$(printf '%s:%s' "$WEB_SEED" "$i" | sha256sum) || return 1
        printf '%s\n%s\n' "${opts[0]}" "${opts[$(( 16#${sum:0:7} % ${#opts[@]} ))]}" >> "$map"
    done < <(grep -E '^[[:space:]]*<!-- vary: .* -->[[:space:]]*$' "$file" || true)
    (( i )) || return 0
    # One pass from left to right, so that a stand-in is never replaced again.
    LC_ALL=C awk 'FILENAME == ARGV[1] {if (FNR % 2) from[++n]=$0; else to[n]=$0; next}
        /^[ \t]*<!-- vary: .* -->[ \t\r]*$/ {next}
        {
            out=""
            while (1) {
                best=0
                for (i=1; i<=n; i++) {p=index($0, from[i]); if (p && (!best || p < best || (p == best && length(from[i]) > length(from[k])))) {best=p; k=i}}
                if (!best) break
                out=out substr($0, 1, best - 1) to[k]; $0=substr($0, best + length(from[k]))
            }
            print out $0
        }' "$map" "$file" > "$file.new" && mv -f -- "$file.new" "$file"
}

# Put a page into the staging directory. The files in use stay as they are until the change is applied.
web_stage() {
    local page=$1 source=$2 dir branch url got=0
    WEB_ERR='' WEB_STAMP='' WEB_SEED=$(st .site.seed)
    [[ -n $WEB_SEED ]] || WEB_SEED=$(rand_hex 16) || return 1
    dir=$(web_stage_dir "$page")
    rm -rf -- "$dir" && mkdir -m 700 -- "$dir" || { WEB_ERR='无法创建临时目录'; return 1; }
    if [[ $page != own ]]; then
        for branch in $WEB_BRANCHES; do
            if web_download "$WEB_REPO/$branch/web/$page.html" "$dir/index.html" && web_vary "$dir/index.html"; then got=1; break; fi
        done
        (( got )) || WEB_ERR="没有从 GitHub 下载到 web/$page.html"
    elif [[ $source == https://* ]]; then
        url=$(web_raw_url "$source")
        if web_download "$url" "$dir/index.html"; then got=1; else WEB_ERR='网址无法下载，或文件超过 20M'; fi
    elif [[ $source == /* && -d $source ]]; then
        ! web_copy_folder "$source" "$dir" || got=1
    elif [[ $source == /* && -f $source ]]; then
        if (( $(stat -Lc %s -- "$source") > WEB_MAX_FILE )); then WEB_ERR='文件超过 20M'
        elif cp -- "$source" "$dir/index.html"; then got=1
        else WEB_ERR='无法读取文件'; fi
    else WEB_ERR="找不到 $source"; fi
    if (( got )) && web_index_ok "$dir/index.html" && WEB_STAMP=$(web_stamp_of "$dir") &&
        find "$dir" -type d -exec chmod 755 {} + && find "$dir" -type f -exec chmod 644 {} + && chown -R root:root "$dir"; then return 0; fi
    rm -rf -- "$dir"
    WEB_ERR=${WEB_ERR:-网页处理失败}
    return 1
}

# Have the chosen page at hand before anything is changed.
web_prepare() {
    local page source stamp dir
    web_on || return 0
    page=$(web_page) source=$(st .site.source) stamp=$(st .site.stamp)
    in_list "$page" "${WEB_PAGES[@]}" own || { die "没有这个伪装网页：$page"; return 1; }
    dir=$(web_stage_dir "$page")
    if [[ -d $dir ]]; then
        # Left over from an edit that was given up.
        if [[ -n $stamp && $(web_stamp_of "$dir") == "$stamp" ]]; then return 0; fi
        rm -rf -- "$dir" || return 1
    fi
    if ! web_index_ok "$WEB_DIR/$page/index.html"; then
        if web_stage "$page" "$source"; then web_remember; return; fi
    elif [[ $page != own ]]; then
        # Settings made from scratch have no seed yet. Take over the one this page was made with.
        if [[ -z $(st .site.seed) ]]; then
            WEB_SEED=$(jq -r '.site.seed // ""' "$STATE" 2>/dev/null) || WEB_SEED=''
            if [[ -n $WEB_SEED ]]; then WEB_STAMP=$(web_stamp_of "$WEB_DIR/$page") && web_remember || return 1; fi
        fi
        return 0
    else
        # Going back may find another page of the user's own in this place. Without a stamp nobody has read
        # the source yet: it was just named on the command line or in a migration text.
        if [[ -n $stamp && $(web_stamp_of "$WEB_DIR/own") == "$stamp" ]]; then return 0; fi
        if web_stage own "$source"; then web_remember; return; fi
        if [[ -n $stamp ]] || web_source_installed; then
            ui_warn "没有找到原来的网页（$WEB_ERR），继续使用现有网页。"
            WEB_STAMP=$(web_stamp_of "$WEB_DIR/own") && web_remember; return
        fi
    fi
    die "伪装网页「$(web_page_label "$page")」不可用：$WEB_ERR。" '请在「伪装网页」换一个，或使用自己的 HTML。'
    return 1
}

# The page in use came from the same place as the chosen one.
web_source_installed() {
    [[ -f $WEB_DIR/own/index.html ]] &&
        jq -e --arg s "$(st .site.source)" '.site.page == "own" and .site.source == $s' "$STATE" >/dev/null 2>&1
}

web_remember() { st_filter --arg h "$WEB_STAMP" --arg seed "$WEB_SEED" '.site += {stamp: $h, seed: $seed}'; }

# Swap in one directory, so that a visitor never meets half a site.
web_publish() {
    local page=$1 dir=$WEB_DIR/$1 stage new=$WEB_DIR/.new old=$WEB_DIR/.old
    stage=$(web_stage_dir "$page")
    [[ ! -L $WEB_DIR && ! -L $dir ]] || { die "网页目录异常：$dir"; return 1; }
    (umask 022 && mkdir -p -- "$WEB_DIR") && chmod 755 "$WEB_DIR" || return 1
    [[ -d $stage ]] || return 0
    rm -rf -- "$new" "$old" && cp -a -- "$stage" "$new" && chmod 755 "$new" || { die '写入网页失败。'; return 1; }
    [[ ! -e $dir ]] || mv -T -- "$dir" "$old" || return 1
    mv -T -- "$new" "$dir" && rm -rf -- "$old" "$stage"
}

web_publish_current() { ! web_on || web_publish "$(web_page)"; }

nginx_http_ready() {
    local build
    build=$(LC_ALL=C timeout -k 2 5 nginx -V 2>&1) || { die '读取 Nginx 编译信息失败。'; return 1; }
    [[ $build == *--with-http_ssl_module* && $build == *--with-http_v2_module* ]] ||
        { die '当前 Nginx 缺少 HTTPS 或 HTTP/2 模块，无法提供伪装网页。'; return 1; }
}

render_nginx_site() {
    local domain live version h2_listen='' h2_line='' alt=''
    domain=$(st .hy2.domain)
    live=$(cert_live_dir "$domain")
    version=$(nginx_banner_version "$(LC_ALL=C timeout -k 2 5 nginx -v 2>&1)") || version=0
    if ver_ge "${version%%[-+~]*}" 1.25.1; then h2_line='        http2 on;'; else h2_listen=' http2'; fi
    # Tell browsers about HTTP/3, which Hysteria 2 answers with this same site.
    if scheme_has_hy2 "$(scheme)" && ! hy2_obfs_on; then alt="        add_header Alt-Svc 'h3=\":$(st .hy2.port)\"; ma=86400' always;"; fi
    cat <<EOT

http {
    types {
        text/html html htm;
        text/css css;
        text/plain txt;
        text/xml xml;
        application/javascript js mjs;
        application/json json map;
        application/manifest+json webmanifest;
        application/pdf pdf;
        application/zip zip;
        image/svg+xml svg svgz;
        image/png png;
        image/jpeg jpg jpeg;
        image/gif gif;
        image/webp webp;
        image/avif avif;
        image/x-icon ico;
        font/woff woff;
        font/woff2 woff2;
        audio/mpeg mp3;
        video/mp4 mp4;
        video/webm webm;
    }
    default_type application/octet-stream;
    charset utf-8;
    access_log off;
    server_tokens off;
    absolute_redirect off;
    server_names_hash_bucket_size 512;
    sendfile on;
    gzip on;
    gzip_types text/css application/javascript application/json image/svg+xml;
    client_body_temp_path $NGINX_DIR/temp;
    proxy_temp_path $NGINX_DIR/temp;
    fastcgi_temp_path $NGINX_DIR/temp;
    uwsgi_temp_path $NGINX_DIR/temp;
    scgi_temp_path $NGINX_DIR/temp;

    server {
        # REALITY hands every visitor without a key to the first socket, Hysteria 2 to the second.
        listen unix:$NGINX_RUN/site.sock ssl$h2_listen;
        listen unix:$NGINX_RUN/h3.sock;
${h2_line:+$h2_line
}        server_name $domain;
        ssl_certificate $live/fullchain.pem;
        ssl_certificate_key $live/key.pem;
        ssl_protocols TLSv1.2 TLSv1.3;
        root $(web_live_dir);
        index index.html;
${alt:+$alt
}        location / { try_files \$uri \$uri/ =404; }
        location ~ /\\. { return 404; }
    }
EOT
    if web_port80_on; then
        # A visitor who only knows the address must not learn the domain.
        printf '\n    server {\n        listen 80 default_server;\n'
        if has_ipv6_stack; then printf '        listen [::]:80 default_server ipv6only=on;\n'; fi
        cat <<EOT
        location ^~ /.well-known/acme-challenge/ { root $CERT_DIR/webroot; default_type text/plain; }
        location / { return 444; }
    }

    server {
        listen 80;
EOT
        if has_ipv6_stack; then printf '        listen [::]:80;\n'; fi
        cat <<EOT
        server_name $domain;
        location ^~ /.well-known/acme-challenge/ { root $CERT_DIR/webroot; default_type text/plain; }
        location / { return 301 $(web_url)\$request_uri; }
    }
EOT
    fi
    printf '}\n'
}

# REALITY studies its target once, when the core starts. The site must be up by then.
readonly WEB_WAIT_CMD="-/bin/sh -c 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -S __SOCK__ ] && exit 0; sleep 0.25; done'"

# True when the managed Nginx can answer a validation request itself.
web_answers_80() {
    [[ -f $NGINX_DIR/nginx.conf ]] && grep -Fq '/.well-known/acme-challenge/' "$NGINX_DIR/nginx.conf" && svc_active zxray-nginx
}

# Nginx reads certificates only when told to. Open connections are not cut.
web_reload_cert() {
    local pid
    self_site_on || return 0
    pid=$(nginx_main_pid) && kill -HUP "$pid" 2>/dev/null || { ui_warn 'Nginx 没有载入新证书，请重启服务。'; return 1; }
}

# Visit the site the way a browser does: through the public port, the filter and REALITY.
web_check() {
    local domain port code='' i
    self_site_on || return 0
    domain=$(st .hy2.domain) port=$(st .reality.port)
    for i in 1 2 3 4; do
        code=$(curl -q --noproxy '*' -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 8 \
            --resolve "$domain:$port:127.0.0.1" "https://$domain:$port/" 2>>"$STEP_LOG") || true
        [[ $code != 200 ]] || return 0
        sleep 1
    done
    service_log_to_step zxray-nginx
    die "伪装网页没有正常打开（状态 ${code:-无}）。" '请检查网页内容和域名证书。'
    return 1
}

ask_own_page() {
    local v cur
    cur=$(st .site.source)
    input_page --literal '伪装网页' '自己的网页' $'支持三种来源：\n1. 本机的 HTML 文件，例如 /root/index.html\n2. 本机的文件夹，里面要有 index.html\n3. https:// 开头的 HTML 网址，GitHub 文件链接也可以\n内容会公开，请勿放私人文件。单个文件最大 20M。' '当前' "${cur:-未填写}"
    while :; do
        read_line '来源：' v "$cur" literal || return 1
        [[ -n $v ]] || return 1
        if ! valid_text_value "$v" || [[ $v != /* && $v != https://* ]]; then ui_warn '请填写 / 开头的完整路径，或 https:// 网址。'; continue; fi
        ui_line '正在读取…'
        if web_stage own "$v"; then
            st_filter --arg s "$v" '.site += {page: "own", source: $s}' && web_remember; return
        fi
        ui_warn "$WEB_ERR。"
    done
}

edit_site() {
    local c cur page hint
    local -a opts=()
    index_of cur "$(web_page)" "${WEB_PAGES[@]}" own
    hint=$'直接打开域名的人会看到这个网页。'
    if self_site_on && ! scheme_has_hy2 "$(scheme)"; then hint+=$'\n没有通过 REALITY 认证的连接也会看到它。'
    elif self_site_on; then hint=$'REALITY 与 hy2 共用 443 时，TCP 和 UDP 须是同一个网站，\n所以 REALITY 固定用你自己的域名和网页（偷自己）。'; fi
    for page in "${WEB_PAGES[@]}"; do opts+=("$(web_page_label "$page")|web/$page.html"); done
    option_page c "$cur" '伪装网页' "$hint" "${opts[@]}" '自己的网页|文件、文件夹或网址'
    [[ -n $c ]] || return 0
    if (( c > ${#WEB_PAGES[@]} )); then ask_own_page || true; return 0; fi
    page=${WEB_PAGES[$((c - 1))]}
    [[ $c != "$cur" || -z $(st .site.stamp) ]] || return 0
    ui_line '正在下载…'
    if web_stage "$page" ''; then
        st_filter --arg p "$page" '.site += {page: $p, source: ""}' && web_remember
    else
        ui_warn "$WEB_ERR。"
        ui_note '请先把网页传到 GitHub 的 web 文件夹，或选「自己的网页」。'
        ui_pause
    fi
}

action_web_update() {
    local page source
    require_state
    (( STATE_READY )) || return 0
    if ! web_on; then ui_line '当前方案没有使用伪装网页。'; return 0; fi
    page=$(web_page) source=$(st .site.source)
    ui_blank
    ui_line "正在获取「$(web_page_label "$page")」…"
    web_stage "$page" "$source" || { die "网页更新失败：$WEB_ERR。现有网页没有变化。"; return 1; }
    if [[ -f $WEB_DIR/$page/index.html && $(web_stamp_of "$WEB_DIR/$page") == "$WEB_STAMP" ]]; then ui_ok '网页已是最新。'; return 0; fi
    web_publish "$page" || return 1
    # Only the stamp and the seed change in the saved settings.
    jq --arg h "$WEB_STAMP" --arg seed "$WEB_SEED" '.site += {stamp: $h, seed: $seed}' "$STATE" > "$STAGE/state-web.json" && atomic_install "$STAGE/state-web.json" "$STATE" 600 || return 1
    ui_ok '网页已更新，不用重启服务。'
}
