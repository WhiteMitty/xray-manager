# The installation schemes.

scheme_label() {
    case $1 in
        reality-raw) printf 'REALITY / RAW + Vision' ;;
        reality-xhttp) printf 'REALITY / XHTTP 单路' ;;
        reality-split) printf 'REALITY / XHTTP 上下行分离' ;;
        hy2) printf 'Hysteria 2' ;;
        reality-hy2) printf 'REALITY + Hysteria 2' ;;
        ss) printf 'SS2022' ;;
        enc) printf 'VLESS-ENC' ;;
        dual) printf 'SS2022 + VLESS-ENC' ;;
        triple) printf 'REALITY + SS2022 + VLESS-ENC' ;;
        enc-split) printf 'XHTTP + VLESS-ENC 上下行分离' ;;
        *) printf '%s' "$1" ;;
    esac
}

scheme_has_reality() { [[ $1 == reality-* || $1 == triple ]]; }

scheme_has_hy2() { [[ $1 == hy2 || $1 == reality-hy2 ]]; }

scheme_has_ss() { [[ $1 == ss || $1 == dual || $1 == triple ]]; }

scheme_has_enc_inbound() { [[ $1 == enc || $1 == dual || $1 == triple || $1 == enc-split ]]; }

scheme_is_split() { [[ $1 == reality-split || $1 == enc-split ]]; }

scheme_transport() {
    case $1 in
        reality-xhttp|reality-split|enc-split) printf 'xhttp' ;;
        *) printf 'raw' ;;
    esac
}

can_attach_v6_link() {
    local v4
    v4=$(st .net.v4) || return 1
    [[ -n $v4 && -n $(st .net.v6) && $(st .net.host) == "$v4" ]]
}

v6_links_on() {
    can_attach_v6_link && [[ $(st '.net.v6_link // 1') == 1 ]]
}

choose_scheme() {
    local __cs_var=$1
    CS_DEF=${2:-1} CS_MARK=${3:-0}
    tui_menu cs_build $(( CS_DEF - 1 )) ''
    if [[ $TUI_KEY == ENTER ]]; then printf -v "$__cs_var" '%s' "${SCHEMES[$TUI_CUR]}"
    else printf -v "$__cs_var" '%s' ''; fi
}

scheme_index() {
    local i
    for i in "${!SCHEMES[@]}"; do
        if [[ ${SCHEMES[$i]} == "$1" ]]; then printf '%d' $(( i + 1 )); return 0; fi
    done
    printf '1'
}
