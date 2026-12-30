# System detection and apt packages.

detect_system() {
    local id='' line manager os_file=$ROOT/etc/os-release
    [[ -e $os_file || -L $os_file ]] || os_file=$ROOT/usr/lib/os-release
    if [[ -f $os_file && -r $os_file ]]; then
        # Read the exact ID as data. A derivative's ID_LIKE is insufficient.
        while IFS= read -r line || [[ -n $line ]]; do
            [[ $line != ID=* ]] || id=${line#ID=}
        done < "$os_file"
    fi
    case $id in
        debian|ubuntu|'"debian"'|'"ubuntu"'|"'debian'"|"'ubuntu'") ;;
        *) die '仅支持 Debian 和 Ubuntu。请核对 /etc/os-release 中的 ID。'; return 1 ;;
    esac
    if [[ ! -d $ROOT/run/systemd/system ]]; then
        if grep -qi microsoft "$ROOT/proc/sys/kernel/osrelease" 2>/dev/null; then
            die '当前 WSL 发行版未启用 systemd。' '请在 /etc/wsl.conf 的 [boot] 节设置 systemd=true，再从 Windows 重启该发行版。'
        else
            die '需要正在运行的 systemd 系统管理器。'
        fi
        return 1
    fi
    if ! manager=$(timeout -k 2 5 systemctl --system show -p Version --value 2>/dev/null) || [[ -z $manager ]]; then
        die '无法连接 systemd 系统管理器。' '请运行 systemctl --system status 检查连接。'
        return 1
    fi
}

# Output goes to a log, so a question could never be seen. Without a terminal it fails at once.
pkg_run() { (umask 022 && "$@") </dev/null 3>&- 4>&- 5>&- 8>&- 9>&-; }

# DEBIAN_FRONTEND only answers for debconf. dpkg itself asks when a configuration file it did
# not install is in the way: keep that file.
pkg_install() {
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 pkg_run apt-get -o DPkg::Lock::Timeout=180 \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y -qq "$@"
}

pkg_refresh() {
    pkg_run apt-get -o DPkg::Lock::Timeout=180 -o APT::Update::Error-Mode=any update -qq
}

pkg_remove() {
    (( $# )) || return 0
    # apt's simulation checked reverse dependencies. The real removal must not
    # re-solve the transaction and add packages if another apt session ran since.
    DEBIAN_FRONTEND=noninteractive pkg_run dpkg --refuse-depends --purge "$@"
}

pkg_installed() {
    [[ $(dpkg-query -W -f='${db:Status-Status}' -- "$1" 2>/dev/null) == installed ]]
}

pkg_snapshot() {
    local snapshot purpose=${1:-installed} arch=''
    case $purpose in
        native-installed|native-present) arch=$(dpkg --print-architecture) && [[ -n $arch ]] || return 1 ;;
        installed|present) ;;
        *) return 1 ;;
    esac
    # Protect residual and unfinished pre-existing packages of every architecture.
    snapshot=$(timeout -k 2 15 dpkg-query -W -f='${db:Status-Status} ${Package} ${Architecture}\n' 2>/dev/null |
        awk -v purpose="$purpose" -v arch="$arch" '
            arch != "" && $3 != arch && $3 != "all" {next}
            $1 == "installed" || ((purpose == "present" || purpose == "native-present") && $1 != "not-installed") {print $2}' |
        LC_ALL=C sort -u) || return 1
    [[ -n ${snapshot//[[:space:]]/} ]] || return 1
    printf '%s\n' "$snapshot"
}

pkg_added_since() {
    local before after package added LC_ALL=C
    [[ -s $1 && -n $2 ]] || return 1
    (( $# >= 3 )) || return 0
    # Re-sort older baselines; recovery may run under a different SSH locale.
    before=$(LC_ALL=C sort -u -- "$1") || return 1
    after=$(LC_ALL=C sort -u <<< "$2") || return 1
    [[ -n $before && -n $after ]] || return 1
    while IFS= read -r package; do
        [[ $package =~ ^[a-zA-Z0-9][a-zA-Z0-9.+_:-]*$ ]] || return 1
    done <<< "$before"$'\n'"$after"
    # Never expose comm's partial output if reading/comparing either side fails.
    added=$(LC_ALL=C comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after")) || return 1
    shift 2
    while IFS= read -r package; do
        [[ -n $package ]] || continue
        if in_list "$package" "$@"; then printf '%s\n' "$package" || return 1; fi
    done <<< "$added"
}

# dpkg purge also removes old conffile and editor backups, even outside
# /etc/nginx. dpkg --verify alone does not inspect those adjacent files.
pkg_conffiles_ok() {
    local configs row path file expected hash backup
    configs=$(LC_ALL=C timeout -k 2 15 dpkg-query -W -f='${Conffiles}\n' -- "$@") || return 1
    while IFS= read -r row; do
        [[ -n $row ]] || continue
        [[ $row =~ ^[[:blank:]]+(/.*)[[:blank:]]([[:xdigit:]]{32})([[:blank:]]obsolete)?$ ]] || return 1
        path=${BASH_REMATCH[1]} expected=${BASH_REMATCH[2]}
        file=$ROOT$path
        [[ ! -L $file ]] || return 1
        for backup in "$file".dpkg-* "$file"~ "$file"% "${file%/*}/#${file##*/}#" "$file".~*~; do
            [[ ! -e $backup && ! -L $backup ]] || return 1
        done
        [[ -e $file ]] || continue
        [[ -f $file ]] && hash=$(md5sum < "$file") && [[ ${hash%% *} == "$expected" ]] || return 1
    done <<< "$configs"
}

# Interrupted unpack may leave absent non-configuration payloads.
pkg_partial_files_ok() {
    local pkg=$1 changes row file sums rc=0
    sums=$(LC_ALL=C timeout -k 2 15 dpkg-query --control-show "$pkg" md5sums 2>/dev/null) && [[ -n $sums ]] || return 1
    pkg_conffiles_ok "$pkg" || return 1
    changes=$(LC_ALL=C timeout -k 2 30 dpkg --verify-format=rpm --verify -- "$pkg" 2>&1) || rc=$?
    (( rc == 0 )) || { (( rc == 1 )) && [[ -n $changes ]]; } || return 1
    while IFS= read -r row; do
        [[ -n $row ]] || continue
        [[ $row =~ ^missing[[:blank:]]+(/usr/(bin|sbin|lib|libexec|share)/[^[:space:]]+)$ ]] || return 1
        file=$ROOT${BASH_REMATCH[1]}
        [[ ! -e $file && ! -L $file ]] || return 1
    done <<< "$changes"
}

pkg_rollback_partial() {
    local receipt=$1 arch name query_name version package_arch want flag state protected info
    shift
    [[ -n $receipt && ! -L $TX/pkgs-versions && -f $TX/pkgs-versions && -s $TX/pkgs-versions ]] || return 1
    arch=$(dpkg --print-architecture) && [[ -n $arch ]] || return 1
    local -a confirmed=() targets=() names=()
    read -r -a confirmed <<< "$receipt"
    local format='${Package} ${Architecture} ${Version} ${db:Status-Want} ${db:Status-Eflag} ${db:Status-Status} ${Essential}:${Protected}\n'
    for name in "$@"; do
        [[ $name =~ ^[a-z0-9][a-z0-9.+-]*$ ]] && in_list "$name" "${confirmed[@]}" || continue
        info=$(timeout -k 2 10 dpkg-query -W -f="$format" -- "$name" 2>/dev/null) || continue
        [[ $info != *$'\n'* ]] || continue
        read -r query_name package_arch version want flag state protected <<< "$info"
        [[ $query_name == "$name" && ( $package_arch == "$arch" || $package_arch == all ) &&
           $want == install && $flag == ok && $protected =~ ^(no)?:(no)?$ ]] || continue
        case $state in unpacked|half-configured|half-installed) ;; *) continue ;; esac
        grep -Fxq -e "$name $version" -e "$name:$package_arch $version" -- "$TX/pkgs-versions" || continue
        pkg_partial_files_ok "$name:$package_arch" || continue
        targets+=("$name:$package_arch")
        names+=("$name")
    done
    (( ${#targets[@]} )) || return 1
    nginx_deb_purge_safe "${names[@]}" || return 1
    # No solver or force option. A changed reverse dependency can still veto
    # removal under dpkg's lock. Leave unrelated pending triggers alone.
    local -a opts=(--no-triggers --refuse-depends,depends-version,remove-essential,remove-reinstreq --purge)
    LC_ALL=C timeout -k 2 30 dpkg --no-act "${opts[@]}" "${targets[@]}" >/dev/null 2>&1 || return 1
    DEBIAN_FRONTEND=noninteractive pkg_run dpkg "${opts[@]}" "${targets[@]}"
}

pkg_report_retained() {
    local all p arch state
    (( $# )) || return 0
    all=$(timeout -k 2 15 dpkg-query -W -f='${Package} ${Architecture} ${db:Status-Status}\n') || {
        ui_warn '未能核实软件包清理结果，请运行 dpkg --audit 检查。'; return 0;
    }
    while read -r p arch state; do
        [[ $state != not-installed ]] && in_list "$p" "$@" || continue
        # dpkg --audit has nothing to say about an intact package.
        if [[ $state == installed ]]; then ui_note "已保留 $p:$arch，不再需要时请自行卸载。"
        else ui_warn "已保留 $p:$arch（$state），请用 dpkg --audit 核查。"; fi
    done <<< "$all"
}

pkg_remove_safe() {
    local p x plan removed set installed changes qualified arch name package_arch want selection=native-installed
    if [[ ${1:-} == --rollback ]]; then selection=native-present; shift; fi
    local -a safe=() installed_names=() targets=()
    local -A by_name=()
    (( $# )) || return 0
    for p in "$@"; do
        # Metadata must never become package-manager switches or glob patterns.
        [[ $p =~ ^[a-zA-Z0-9][a-zA-Z0-9.+_:-]*$ ]] || return 1
    done
    # A failed package lookup does not prove absence. Only a complete,
    # successful database snapshot may select or verify removals.
    installed=$(pkg_snapshot "$selection") || return 1
    mapfile -t installed_names <<< "$installed"
    for p in "$@"; do
        in_list "$p" "${installed_names[@]}" || continue
        safe+=("$p")
    done
    (( ${#safe[@]} )) || return 0
    mapfile -t safe < <(printf '%s\n' "${safe[@]}" | sort -u)
    set=" ${safe[*]} "
    # Validate the complete removal transaction, including automatically removed
    # dependencies. Failed or unrecognised plans are never permission to remove.
    plan=$(LC_ALL=C LANGUAGE=C timeout -k 5 30 apt-get -o APT::Get::AutomaticRemove=false -s purge "${safe[@]}" 2>/dev/null) || return 1
    if ! pkg_conffiles_ok "${safe[@]}"; then
        ui_warn '无法确认配置文件及其备份可安全删除，已保留软件包。'
        return 1
    fi
    changes=$(LC_ALL=C timeout -k 2 30 dpkg --verify -- "${safe[@]}" 2>&1) && [[ -z $changes ]] || return 1
    ! grep -Eq '^(Inst|Conf) ' <<< "$plan" || return 1
    removed=$(awk '$1 == "Purg" || $1 == "Remv" {print $2}' <<< "$plan")
    [[ -n $removed ]] || return 1
    while IFS= read -r x; do
        [[ -n $x && $set == *" $x "* ]] || return 1
    done <<< "$removed"
    for p in "${safe[@]}"; do
        [[ $'\n'$removed$'\n' == *$'\n'"$p"$'\n'* ]] || return 1
    done
    nginx_deb_purge_safe "${safe[@]}" || {
        ui_warn 'Nginx 目录里有不属于软件包的文件，清除软件包会一并删除，因此已保留。'
        return 1
    }
    # Pin the native/all architecture as well as the package name. dpkg must
    # not select a foreign replacement that appeared after the simulation.
    arch=$(dpkg --print-architecture) && [[ -n $arch ]] || return 1
    qualified=$(timeout -k 2 15 dpkg-query -W -f='${Package} ${Architecture} ${db:Status-Want}\n' -- "${safe[@]}") || return 1
    while read -r name package_arch want; do
        [[ $package_arch == "$arch" || $package_arch == all ]] || continue
        # An explicit dpkg --purge ignores hold, even without --force-hold.
        case $want in
            hold) ui_warn "软件包 $name 已设置 hold，已跳过清理。"; return 1 ;;
            install|deinstall|purge|unknown) ;;
            *) return 1 ;;
        esac
        in_list "$name" "${safe[@]}" && [[ -z ${by_name[$name]:-} ]] || return 1
        by_name[$name]="$name:$package_arch"
    done <<< "$qualified"
    for p in "${safe[@]}"; do
        [[ -n ${by_name[$p]:-} ]] || return 1
        targets+=("${by_name[$p]}")
    done
    pkg_remove "${targets[@]}" || return 1
    installed=$(pkg_snapshot native-present) || return 1
    mapfile -t installed_names <<< "$installed"
    for p in "${safe[@]}"; do in_list "$p" "${installed_names[@]}" && return 1; done
    return 0
}

ensure_deps() {
    local c refresh_log install_log
    local -a need=() missing=()
    local -A pkg_of=(
        [curl]=curl [jq]=jq [openssl]=openssl [unzip]=unzip [tar]=tar [xz]=xz-utils [gzip]=gzip
        [sha256sum]=coreutils [timeout]=coreutils [shuf]=coreutils [base64]=coreutils [date]=coreutils
        [flock]=util-linux [setpriv]=util-linux [ss]=iproute2 [ip]=iproute2 [pgrep]=procps
        [cmp]=diffutils [getent]=libc-bin [perl]=perl-base [useradd]=passwd [userdel]=passwd [groupdel]=passwd
    )
    pkg_installed ca-certificates || need+=(ca-certificates)
    for c in "${!pkg_of[@]}"; do
        if ! have "$c"; then need+=("${pkg_of[$c]}"); missing+=("$c"); fi
    done
    (( ${#need[@]} )) || return 0
    mapfile -t need < <(printf '%s\n' "${need[@]}" | sort -u)
    ui_line "正在安装依赖：${need[*]}"
    if refresh_log=$(pkg_refresh 2>&1 | tail -n 6 | terminal_text); then refresh_log=''; fi
    if ! install_log=$(pkg_install --no-remove "${need[@]}" 2>&1 | tail -n 12 | terminal_text); then
        die "依赖安装失败：${need[*]}" ${refresh_log:+"更新软件源：$refresh_log"} ${install_log:+"安装依赖：$install_log"}
        return 1
    fi
    hash -r
    for c in "${missing[@]}"; do
        have "$c" || { die "已安装 ${pkg_of[$c]}，命令 $c 仍不可用，请检查软件包和 PATH。"; return 1; }
    done
}

release_extra_packages() {
    local p shared_nginx=1 rc=0
    local -a pkgs=() safe=()
    mapfile -t pkgs < <(jq -r '.meta.extra_packages // [] | .[]' "$1" 2>/dev/null)
    (( ${#pkgs[@]} )) || return 0
    # A stopped system Nginx may still load these modules on its next start.
    if ! have nginx; then
        svc_exists nginx || rc=$?
        if (( rc == 1 )); then shared_nginx=0; fi
    fi
    for p in "${pkgs[@]}"; do
        if (( shared_nginx )) && [[ $p == *nginx* ]]; then
            ui_note "系统 Nginx 仍需 $p，已保留。"
        else
            safe+=("$p")
        fi
    done
    (( ${#safe[@]} )) || return 0
    pkg_remove_safe "${safe[@]}" >/dev/null 2>&1 || ui_warn "保留仍被依赖或未能移除的软件包：${safe[*]}"
    return 0
}
