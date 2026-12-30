# Screens, menus and keyboard input.

ui_setup_locale() {
    local loc current=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
    local -a candidates=("$current" C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8)
    unset LANGUAGE
    while IFS= read -r loc; do
        case ${loc,,} in *utf8*|*utf-8*) candidates+=("$loc") ;; esac
    done < <(locale -a 2>/dev/null || true)
    for loc in "${candidates[@]}"; do
        [[ -n $loc ]] || continue
        if LC_ALL=$loc bash -c 's="端口"; [[ ${#s} == 2 ]]' 2>/dev/null; then
            unset LC_ALL
            export LANG=$loc LC_CTYPE=$loc LC_COLLATE=C LC_MESSAGES=C LC_NUMERIC=C
            UI_UTF8=1
            return 0
        fi
    done
    export LC_ALL=C
    UI_UTF8=0 TUI=0
}

ui_measure() {
    local sz=''
    if input_is_tty; then sz=$(stty size <&"$INPUT_FD" 2>/dev/null || true); fi
    if [[ ! $sz =~ ^[0-9]+\ [0-9]+$ && -t 1 ]]; then sz="$(tput lines 2>/dev/null || true) $(tput cols 2>/dev/null || true)"; fi
    [[ $sz =~ ^([0-9]+)\ ([0-9]+)$ ]] || return 0
    (( BASH_REMATCH[1] > 0 && BASH_REMATCH[2] > 0 )) || return 0
    UI_H=${BASH_REMATCH[1]}
    UI_W=${BASH_REMATCH[2]}
    (( UI_W <= 60 )) || UI_W=60
    # Small terminals use the plain menu instead of drawing outside the viewport.
    (( UI_W >= 20 )) || UI_W=20
    (( UI_H >= 3 )) || UI_H=3
}

ui_ansi_tty() { [[ -t 1 && ${TERM:-dumb} != dumb ]]; }

ui_menu_tty() { (( UI_UTF8 && ! ASSUME_YES )) && ui_ansi_tty && input_is_tty; }

ui_setup() {
    ui_setup_locale
    ui_measure
    if ui_ansi_tty && [[ -z ${NO_COLOR:-} ]]; then
        C_KEY=$'\e[36m'
        C_GROUP=$'\e[1;36m'
        C_RULE=$'\e[90m'
        C_DIM=$'\e[90m'
        C_BOLD=$'\e[1m'
        C_GREEN=$'\e[32m'
        C_YELLOW=$'\e[33m'
        C_RED=$'\e[31m'
        C_RESET=$'\e[0m'
        C_TITLE=$'\e[1;36m'
        C_TITLE_OK=$'\e[1;92m'
        C_BRAND=$'\e[1;93m'
    fi
    if (( UI_W >= 40 && UI_H >= 12 )) && ui_menu_tty; then TUI=1; fi
    return 0
}

byte_len() { local LC_ALL=C; printf -v "$2" '%d' "${#1}"; }

strip_ansi() {
    local __sa_s=$1
    if [[ $__sa_s != *$'\e'* ]]; then printf -v "$2" '%s' "$__sa_s"; return 0; fi
    while [[ $__sa_s =~ $'\e'\[[0-9\;]*m ]]; do __sa_s=${__sa_s/"${BASH_REMATCH[0]}"/}; done
    printf -v "$2" '%s' "$__sa_s"
}

# A fast, no-fork width path for ASCII + common wide CJK/fullwidth characters.
# Other Unicode (including emoji, narrow accented letters and combining sequences)
# deliberately falls back to wc -L rather than applying an incorrect byte heuristic.
ui_fast_wide() {
    local __uw_s=$1 __uw_tail __uw_b
    case $__uw_s in
        *$'\u200d'*|*$'\ufe0e'*|*$'\ufe0f'*|*$'\u20e3'*|*$'\u3099'*|*$'\u309a'*) return 1 ;;
    esac
    local LC_ALL=C
    # Only shortcut known double-width ranges; defer mixed scripts to wc -L.
    [[ $__uw_s != *[$'\xc2'-$'\xe2'$'\xea'-$'\xee'$'\xf0'-$'\xf4']* &&
       $__uw_s != *$'\xe4'[$'\x80'-$'\xb7']* ]] || return 1
    __uw_tail=$__uw_s
    while [[ $__uw_tail == *$'\xe3'* ]]; do
        __uw_tail=${__uw_tail#*$'\xe3'}
        [[ ${__uw_tail:0:2} == $'\x80'[$'\x80'-$'\xa9'] ]] || return 1
    done
    # EF also contains narrow halfwidth/format code points; whitelist only
    # fullwidth forms in EF BC, part of EF BD, and currency forms EF BF A0-A6.
    __uw_tail=$__uw_s
    while [[ $__uw_tail == *$'\xef'* ]]; do
        __uw_tail=${__uw_tail#*$'\xef'}
        [[ ${#__uw_tail} -ge 2 ]] || return 1
        __uw_b=${__uw_tail:1:1}
        case ${__uw_tail:0:1} in
            $'\xbc') [[ $__uw_b != $'\x80' ]] || return 1 ;;
            $'\xbd') [[ $__uw_b < $'\xa1' ]] || return 1 ;;
            $'\xbf') [[ $__uw_b == [$'\xa0'-$'\xa6'] ]] || return 1 ;;
            *) return 1 ;;
        esac
    done
    return 0
}

str_width() {
    local __sw_s __sw_chars __sw_bytes __sw_w __sw_joined=0
    strip_ansi "$1" __sw_s
    __sw_chars=${#__sw_s}
    byte_len "$__sw_s" __sw_bytes
    if (( __sw_chars == __sw_bytes )); then
        printf -v "$2" '%d' "$__sw_chars"
        return 0
    fi
    if ui_fast_wide "$__sw_s"; then
        printf -v "$2" '%d' $(( __sw_chars + (__sw_bytes - __sw_chars) / 2 ))
        return 0
    fi
    if [[ $__sw_s == *$'\u200d'* ]]; then
        local __sw_unit
        local -a __sw_units=()
        mapfile -t __sw_units < <(display_units "$__sw_s")
        # Measure the remaining text together. Starting wc for each ordinary
        # character made one joined emoji stall a whole log line.
        __sw_s=''
        for __sw_unit in "${__sw_units[@]}"; do
            case $__sw_unit in
                $'\u200d') ;;
                *$'\u200d'*) __sw_joined=$(( __sw_joined + 2 )) ;;
                $'\t') __sw_s+='        ' ;;
                $'\r'|$'\f') ;;
                *) __sw_s+=$__sw_unit ;;
            esac
        done
        __sw_chars=${#__sw_s}
        byte_len "$__sw_s" __sw_bytes
    fi
    __sw_w=$(printf '%s\n' "$__sw_s" | wc -L 2>/dev/null) || __sw_w=$(( __sw_chars + (__sw_bytes - __sw_chars) / 2 ))
    [[ $__sw_w =~ ^[[:space:]]*[0-9]+[[:space:]]*$ ]] || __sw_w=$(( __sw_chars + (__sw_bytes - __sw_chars) / 2 ))
    printf -v "$2" '%d' "$(( __sw_w + __sw_joined ))"
}

display_units() {
    local s=$1 i=0 n=${#1} unit ch after
    local flags='🇦🇧🇨🇩🇪🇫🇬🇭🇮🇯🇰🇱🇲🇳🇴🇵🇶🇷🇸🇹🇺🇻🇼🇽🇾🇿'
    local tones='🏻🏼🏽🏾🏿'
    while (( i < n )); do
        unit=${s:i:1}
        i=$(( i + 1 ))
        if [[ $flags == *"$unit"* && $i -lt $n ]]; then
            after=${s:i:1}
            if [[ $flags == *"$after"* ]]; then unit+=$after; i=$(( i + 1 )); fi
        fi
        while (( i < n )); do
            ch=${s:i:1}
            case $ch in
                $'\ufe0e'|$'\ufe0f'|$'\u20e3') unit+=$ch; i=$(( i + 1 )) ;;
                $'\u200d')
                    unit+=$ch; i=$(( i + 1 ))
                    if (( i < n )); then unit+=${s:i:1}; i=$(( i + 1 )); fi ;;
                *)
                    if [[ $tones == *"$ch"* ]]; then unit+=$ch; i=$(( i + 1 ))
                    else break; fi ;;
            esac
        done
        printf '%s\n' "$unit"
    done
}

# Only multi-code-point emoji sequences need the subprocess-backed grapheme
# splitter. Ordinary CJK/ASCII text is split directly in the calling shell.
ui_complex_clusters() {
    local __uc_s=$1
    case $__uc_s in
        *$'\u200d'*|*$'\ufe0e'*|*$'\ufe0f'*|*$'\u20e3'*) return 0 ;;
    esac
    local LC_ALL=C
    [[ $__uc_s == *[$'\xf0'-$'\xf4']* ]]
}

ui_split_units() {
    local __us_s=$1 __us_dest=$2 __us_i __us_len=${#1}
    local -n __us_array=$__us_dest
    __us_array=()
    if ui_complex_clusters "$__us_s"; then
        mapfile -t __us_array < <(display_units "$__us_s")
    else
        for (( __us_i=0; __us_i < __us_len; __us_i++ )); do
            __us_array+=("${__us_s:__us_i:1}")
        done
    fi
}

fit_width() {
    local __fw_s=$1 __fw_max=$2 __fw_cur __fw_out __fw_head __fw_tail __fw_i __fw_ch __fw_w __fw_acc
    # A byte-only locale cannot safely truncate Chinese or emoji.
    if (( ! UI_UTF8 )); then printf -v "$3" '%s' "$__fw_s"; return 0; fi
    str_width "$__fw_s" __fw_cur
    if (( __fw_cur <= __fw_max )); then
        printf -v "$3" '%s' "$__fw_s"
        return 0
    fi
    strip_ansi "$__fw_s" __fw_s
    if (( __fw_max > 0 )) && [[ $__fw_s != *[!$'\x20'-$'\x7e']* ]]; then
        # Links and keys run to thousands of ASCII characters. Cut them by offset.
        if (( __fw_max < 8 )); then printf -v "$3" '%s' "${__fw_s:0:__fw_max}"; return 0; fi
        __fw_tail=$(( (__fw_max - 3) - (__fw_max - 3) * 3 / 5 ))
        [[ ${4:-} != end ]] || __fw_tail=0
        __fw_head=$(( __fw_max - 3 - __fw_tail ))
        printf -v "$3" '%s...%s' "${__fw_s:0:__fw_head}" "${__fw_s:${#__fw_s}-__fw_tail}"
        return 0
    fi
    local -a __fw_units=()
    ui_split_units "$__fw_s" __fw_units
    if (( __fw_max < 8 )); then
        __fw_out='' __fw_acc=0
        for (( __fw_i = 0; __fw_i < ${#__fw_units[@]}; __fw_i++ )); do
            __fw_ch=${__fw_units[$__fw_i]}
            str_width "$__fw_ch" __fw_w
            (( __fw_acc + __fw_w <= __fw_max )) || break
            __fw_out+=$__fw_ch
            __fw_acc=$(( __fw_acc + __fw_w ))
        done
        printf -v "$3" '%s' "$__fw_out"
        return 0
    fi
    __fw_head=$(( (__fw_max - 3) * 3 / 5 ))
    [[ ${4:-} != end ]] || __fw_head=$(( __fw_max - 3 ))
    __fw_tail=$(( __fw_max - 3 - __fw_head ))
    __fw_out='' __fw_acc=0
    for (( __fw_i = 0; __fw_i < ${#__fw_units[@]}; __fw_i++ )); do
        __fw_ch=${__fw_units[$__fw_i]}
        str_width "$__fw_ch" __fw_w
        (( __fw_acc + __fw_w <= __fw_head )) || break
        __fw_out+=$__fw_ch
        __fw_acc=$(( __fw_acc + __fw_w ))
    done
    local __fw_back='' __fw_bacc=0
    for (( __fw_i = ${#__fw_units[@]} - 1; __fw_i >= 0; __fw_i-- )); do
        __fw_ch=${__fw_units[$__fw_i]}
        str_width "$__fw_ch" __fw_w
        (( __fw_bacc + __fw_w <= __fw_tail )) || break
        __fw_back=$__fw_ch$__fw_back
        __fw_bacc=$(( __fw_bacc + __fw_w ))
    done
    printf -v "$3" '%s...%s' "$__fw_out" "$__fw_back"
}

# Continuation lines align with the first visible character after the prefix.
ui_text_row() {
    local prefix=$1 body=$2 color=${3:-} reset='' indent w line
    str_width "$prefix" w
    printf -v indent '%*s' "$w" ''
    [[ -z $color ]] || reset=$C_RESET
    wrap_text "$body" $(( UI_W - w )) body
    while IFS= read -r line; do
        ui_emit "$prefix$color$line$reset"
        prefix=$indent
    done <<< "$body"
}

ui_emit() {
    if (( UI_BUF_ON )); then UI_BUF+=("$1"); else printf '%s\n' "$1" >&4; fi
}

rule_line() {
    local __rl_l __rl_char=${2:--}
    if (( TUI )); then
        case $__rl_char in -) __rl_char='─' ;; =) __rl_char='═' ;; esac
    fi
    printf -v __rl_l '%*s' "$UI_W" ''
    printf -v "$1" '%s%s%s' "$C_RULE" "${__rl_l// /$__rl_char}" "$C_RESET"
}

ui_rule() { local l; rule_line l; ui_emit "$l"; }

ui_rule_thick() { local l; rule_line l '='; ui_emit "$l"; }

ui_line() { ui_colored '' 4 "$*"; }

ui_code() { step_break; ui_emit "  $*"; }

ui_blank() { step_break; ui_emit ''; }

ui_colored() {
    local c=$1 fd=$2 t=$3 l r=$C_RESET
    step_break
    [[ -n $c ]] || r=''
    wrap_text "$t" $(( UI_W - 2 )) t
    while IFS= read -r l; do
        if (( UI_BUF_ON )); then UI_BUF+=("  $c$l$r"); else printf '  %s%s%s\n' "$c" "$l" "$r" >&"$fd"; fi
    done <<< "$t"
}

ui_note() { ui_colored "$C_DIM" 4 "$*"; }

ui_ok() { ui_colored "$C_GREEN" 4 "$*"; }

ui_warn() { ui_colored "$C_YELLOW" 5 "$*"; }

ui_err() { ui_colored "$C_RED" 5 "$*"; }

ui_hint() {
    local l
    while IFS= read -r l; do ui_note "$l"; done <<< "$1"
}

die() {
    local m
    ui_step_fail
    for m in "$@"; do ui_err "$m"; done
    DIE_SHOWN=1
    [[ -z $STAGE || ! -d $STAGE ]] || : > "$STAGE/.died"
    return 1
}

fatal() { ui_err "$*"; exit 1; }

ui_banner() {
    local t='XRAY MANAGER' v="  v$SCRIPT_VERSION" w l line
    if (( TUI && UI_H <= 14 )); then
        fit_width "$t$v" $(( UI_W - 2 )) line end
        ui_emit "  $C_BRAND$line$C_RESET"
        ui_rule
        (( ! UI_BUF_ON )) || TUI_HEAD=${#UI_BUF[@]}
        return 0
    fi
    str_width "$t$v" w
    l=$(( (UI_W - w) / 2 ))
    ui_rule_thick
    printf -v line '%*s%s%s%s%s%s%s' "$l" '' "$C_BRAND" "$t" "$C_RESET" "$C_DIM" "$v" "$C_RESET"
    ui_emit "$line"
    ui_rule_thick
    (( ! UI_BUF_ON )) || TUI_HEAD=${#UI_BUF[@]}
}

ui_title() {
    local text=$1 sub=${2:-} c=$C_TITLE h0=${#UI_BUF[@]} w
    [[ ${3:-} != ok ]] || c=$C_TITLE_OK
    ui_rule_thick
    str_width "$text    $sub" w
    if [[ -n $sub ]] && (( w <= UI_W - 2 )); then
        ui_emit "  $c$text$C_RESET    $C_DIM$sub$C_RESET"
    else
        ui_text_row '  ' "$text" "$c"
        [[ -z $sub ]] || ui_text_row '  ' "$sub" "$C_DIM"
    fi
    ui_rule
    (( ! UI_BUF_ON || h0 > 0 )) || TUI_HEAD=${#UI_BUF[@]}
}

ui_page() {
    KEY_W=1
    ui_clear
    ui_title "$@"
}

ui_group() { ui_text_row '  ' "$1" "$C_GROUP"; }

ui_field() {
    local prefix=$1 label=$2 col=$3 value=$4 note=$5 pad indent lw pw w body
    if [[ -z $value && -z $note ]]; then
        ui_text_row "$prefix" "$label"
        return 0
    fi
    str_width "$prefix" pw
    str_width "$label" lw
    (( col > lw + 1 )) || col=$(( lw + 2 ))
    if (( UI_W - pw - col >= 12 )); then
        printf -v pad '%*s' $(( col - lw )) ''
        printf -v indent '%*s' $(( pw + col )) ''
        prefix+="$label$pad"
    else
        [[ -z $label ]] || ui_text_row "$prefix" "$label"
        printf -v indent '%*s' $(( pw + 2 )) ''
        prefix=$indent
    fi
    if [[ -n $note && -n $value ]]; then
        body="$value  $C_DIM$note$C_RESET"
        str_width "$prefix$body" w
        if [[ $body != *$'\n'* ]] && (( w <= UI_W )); then ui_emit "$prefix$body"; return 0; fi
        ui_text_row "$prefix" "$value"
        prefix=$indent
    elif [[ -z $note ]]; then
        ui_text_row "$prefix" "$value"
        return 0
    fi
    ui_text_row "$prefix" "$note" "$C_DIM"
}

ui_item() {
    local key
    printf -v key '%*s' "$KEY_W" "$1"
    ui_field "   $C_KEY$key$C_RESET  " "$2" "$LABEL_W" "${3:-}" "${4:-}"
}

ui_cont() {
    local prefix
    printf -v prefix '%*s' $(( KEY_W + 5 )) ''
    ui_field "$prefix" '' "$LABEL_W" "$1" "${2:-}"
    if (( UI_BUF_ON && ${#TUI_ITEMS[@]} )); then menu_item_end[-1]=$(( ${#UI_BUF[@]} - 1 )); fi
}

ui_kv() { ui_field '  ' "$1" "$LABEL_W" "${2:-}" "${3:-}"; }

ui_kv_words() {
    local label=$1 word line='' w
    shift
    for word in "$@"; do
        str_width "$line  $word" w
        if [[ -n $line ]] && (( w > UI_W - 2 - LABEL_W )); then
            ui_kv "$label" "$line"
            label='' line=''
        fi
        line+=${line:+  }$word
    done
    ui_kv "$label" "$line"
}

ui_option() {
    local key label=$2 desc=$3 cur=$4 col=$5 prefix lw w pad
    printf -v key '%*s' "$KEY_W" "$1"
    prefix="   $C_KEY$key$C_RESET  "
    str_width "$label" lw
    (( col > lw + 1 )) || col=$(( lw + 2 ))
    if (( cur )); then
        str_width "$desc" w
        w=$(( UI_W - 5 - KEY_W - col - w - 4 ))
        if [[ $desc != *$'\n'* ]] && (( w >= 2 )); then
            printf -v pad '%*s' "$w" ''
            ui_field "$prefix" "$label" "$col" "$C_DIM$desc$C_RESET$pad${C_GREEN}当前$C_RESET" ''
            return 0
        fi
        label+="  ${C_GREEN}当前$C_RESET"
    fi
    ui_field "$prefix" "$label" "$col" '' "$desc"
}

footer_lines() {
    local text=$1 seg key row='' part wrapped w used=0
    local -n footer_out=$2
    footer_out=()
    if [[ $ACTION == menu && -n $ACTION_PID ]]; then text+='   b 主页'; fi
    if (( TUI )); then text=${text//上下键/↑↓}; fi
    while [[ -n $text ]]; do
        seg=${text%%   *}
        if [[ $text == *'   '* ]]; then text=${text#*   }; else text=''; fi
        [[ -n $seg ]] || continue
        key=${seg%% *}
        case $key in Esc|q|Q) seg="q/Esc${seg#"$key"}"; key=q/Esc ;; esac
        str_width "$seg" w
        if [[ -n $row ]] && (( used + 2 + w > UI_W - 2 )); then
            footer_out+=("  $row"); row='' used=0
        fi
        if (( w > UI_W - 2 )); then
            wrap_text "$seg" "$(( UI_W - 2 ))" wrapped
            while IFS= read -r part; do footer_out+=("  $part"); done <<< "$wrapped"
            continue
        fi
        if [[ -n $row ]]; then row+='  '; used=$(( used + 2 )); fi
        row+="$C_KEY$key$C_RESET${seg#"$key"}"
        used=$(( used + w ))
    done
    if [[ -n $row ]]; then footer_out+=("  $row"); fi
}

ui_footer() {
    local line
    local -a lines=()
    ui_rule_thick
    footer_lines "$*" lines
    for line in "${lines[@]}"; do ui_emit "$line"; done
}

step_mark() { [[ -z $STAGE || ! -d $STAGE ]] || : > "$STAGE/.step$STEP_NO-$1"; }

step_has() { [[ -n $STAGE && -e $STAGE/.step$STEP_NO-$1 ]]; }

step_prefix() {
    local w d dots col n
    str_width "$STEP_LABEL" w
    col=$(( UI_W - 18 ))
    (( col <= 28 )) || col=28
    dots=$(( col - w - 1 ))
    (( dots >= 3 )) || dots=3
    printf -v d '%*s' "$dots" ''
    n="[$STEP_NO/$STEP_TOTAL]"
    STEP_PW=$(( 2 + ${#n} + 1 + w + 1 + dots + 1 ))
    if (( STEP_PW + 4 > UI_W )); then
        ui_text_row '  ' "$C_KEY$n$C_RESET $STEP_LABEL"
        STEP_PW=2
        printf '  ' >&4
        return 0
    fi
    printf '  %s%s%s %s %s%s%s ' "$C_KEY" "$n" "$C_RESET" "$STEP_LABEL" "$C_RULE" "${d// /.}" "$C_RESET" >&4
}

spin_start() {
    (( TUI )) || return 0
    local owner=$BASHPID room=$(( UI_W - STEP_PW ))
    (( room >= 2 )) || return 0
    (
        trap - ERR INT TERM HUP EXIT TSTP
        set +e
        i=0 t0=$SECONDS
        f=('|' '/' '-' '\')
        while sleep 0.25; do
            kill -0 "$owner" 2>/dev/null || exit 0
            i=$(( i + 1 ))
            e=$(( SECONDS - t0 ))
            if (( e >= 2 && room >= 7 )); then printf '\e7%s %ds\e8' "${f[i % 4]}" "$e"
            else printf '\e7%s\e8' "${f[i % 4]}"; fi
        done
    ) >&4 2>/dev/null 3>&- 4>&- 5>&- 8>&- 9>&- &
    SPIN_PID=$!
}

spin_stop() {
    [[ -n $SPIN_PID ]] || return 0
    kill "$SPIN_PID" 2>/dev/null || true
    wait "$SPIN_PID" 2>/dev/null || true
    SPIN_PID=''
    printf '\e[K' >&4
}

step_break() {
    (( STEP_OPEN == 1 )) || return 0
    spin_stop
    step_has break || printf '\n' >&4
    STEP_OPEN=2
    step_mark break
}

step_end() {
    (( STEP_OPEN )) || return 0
    spin_stop
    if step_has end; then STEP_OPEN=0; return 0; fi
    if (( STEP_OPEN == 2 )) || step_has break; then step_prefix; fi
    local r=$1 w
    str_width "$r" w
    if (( w <= UI_W - STEP_PW )); then
        printf '%s\n' "$r" >&4
    else
        printf '\n' >&4
        ui_text_row '  ' "$r"
    fi
    STEP_OPEN=0
    step_mark end
}

ui_step() {
    tty_echo -echo
    INPUT_DIRTY=1
    STEP_NO=$(( STEP_NO + 1 ))
    [[ -z $STAGE || ! -d $STAGE ]] || rm -f -- "$STAGE/.step$STEP_NO-break" "$STAGE/.step$STEP_NO-end"
    STEP_LABEL=$1
    step_prefix
    STEP_OPEN=1
    spin_start
}

ui_step_done() { step_end "${C_GREEN}完成${C_RESET}"; }

ui_step_fail() { step_end "${C_RED}失败${C_RESET}"; }

ui_step_skip() { step_end "${C_DIM}${1:-跳过}${C_RESET}"; }

ui_clear() {
    (( ! UI_BUF_ON )) || return 0
    if ui_ansi_tty; then printf '\e[H\e[2J' >&4; fi
}

tui_cursor() {
    ui_ansi_tty || return 0
    if [[ $1 == on ]]; then printf '\e[?25h' >&4; else printf '\e[?25l' >&4; fi
}

input_setup() {
    if [[ -t 0 ]]; then
        INPUT_FD=0
    elif [[ -r /dev/tty && -w /dev/tty ]] && { : < /dev/tty; } 2>/dev/null; then
        exec 3<> /dev/tty
        INPUT_FD=3
    else
        INPUT_FD=0
    fi
    if input_is_tty; then INPUT_TTY_STATE=$(stty -g <&"$INPUT_FD" 2>/dev/null || true); fi
}

input_is_tty() { [[ -t $INPUT_FD ]]; }

tty_echo() {
    input_is_tty || return 0
    stty "$1" <&"$INPUT_FD" 2>/dev/null || true
}

ui_flush() {
    INPUT_DIRTY=0
    input_is_tty || return 0
    local _f _i
    # A share link can hold several thousand characters. Drain all of it.
    for (( _i=0; _i<64; _i++ )); do
        IFS= read -r -s -d '' -n 1024 -t 0.02 -u "$INPUT_FD" _f 2>/dev/null || break
    done
    return 0
}

# Ask the terminal to mark pasted text. A newline copied along with it can then
# be told apart from the Enter key.
tty_paste_marks() {
    input_is_tty && ui_ansi_tty || return 0
    if [[ $1 == on ]]; then printf '\e[?2004h' >&4; else printf '\e[?2004l' >&4; fi
}

# Read one marked paste in bulk, up to the end mark, and make it a single line.
tty_read_paste() {
    local __tp_text='' __tp_part __tp_rc __tp_idle=0 __tp_end=$'\e[201~'
    while :; do
        __tp_part='' __tp_rc=0
        IFS= read -r -s -d '~' -t 1 -u "$INPUT_FD" __tp_part || __tp_rc=$?
        (( __tp_rc == 0 || __tp_rc > 128 )) || input_eof
        # Far beyond any valid value: keep reading for the end mark, stop storing.
        (( ${#__tp_text} < 65536 )) || __tp_text=${__tp_text:0:32768}
        __tp_text+=$__tp_part
        if (( __tp_rc == 0 )); then
            __tp_text+='~' __tp_idle=0
            [[ $__tp_text != *"$__tp_end" ]] || { __tp_text=${__tp_text%"$__tp_end"}; break; }
            continue
        fi
        check_input_session
        # The end mark can be lost with the connection, or its last character with the
        # timeout. Do not wait for it forever.
        if [[ -n $__tp_part ]]; then __tp_idle=0
        else
            __tp_idle=$(( __tp_idle + 1 ))
            if [[ $__tp_text == *"${__tp_end%?}" ]]; then __tp_text=${__tp_text%"${__tp_end%?}"}; break; fi
            (( __tp_idle < 3 )) || break
        fi
    done
    # Chat windows and terminals wrap long values. Links and keys hold no spaces,
    # except in the name after #.
    case ${2:-} in
        link)
            __tp_text=${__tp_text//[$'\r\n\t']/}
            __tp_part=${__tp_text%%#*}
            __tp_text=${__tp_part//[[:space:]]/}${__tp_text:${#__tp_part}} ;;
        long|secret) __tp_text=${__tp_text//[[:space:]]/} ;;
        *) __tp_text=${__tp_text//[$'\r\n\t']/ } ;;
    esac
    printf -v "$1" '%s' "${__tp_text//[[:cntrl:]]/}"
}

on_tstp() {
    local pid=$BASHPID pgrp sid
    read -r pgrp sid < <(awk '{sub(/^.*\) /, ""); print $3, $4}' "/proc/$pid/stat" 2>/dev/null) || return 0
    [[ $pgrp =~ ^[0-9]+$ && $sid =~ ^[0-9]+$ ]] && (( pgrp > 1 && pgrp != sid )) || return 0
    tui_cursor on
    tty_paste_marks off
    tty_echo "${INPUT_TTY_STATE:-echo}"
    if [[ ${LOG_VIEW_ACTIVE:-0} == 1 ]]; then printf '\e[0m\e[?1049l' >&4; fi
    printf '\n  %s\n' 'zxray 将暂停。在本终端运行 jobs -l 查看作业，用 fg %作业号 恢复。' >&4
    trap - TSTP
    # Suspend the whole job only after the active view has restored the terminal.
    # SIGTSTP preserves the kernel's orphaned process-group protection.
    kill -TSTP -- "-$pgrp" 2>/dev/null || true
    trap on_tstp TSTP
    if [[ ${LOG_VIEW_ACTIVE:-0} == 1 ]]; then printf '\e[?1049h\e[H\e[2J' >&4; fi
    tty_echo -echo
    tui_cursor off
    tty_paste_marks on
    TUI_PREV_OK=0
    TUI_RESIZED=1
}

check_input_session() {
    (( ${#INPUT_SUPERVISORS[@]} )) || return 0
    # Each asynchronous action has a waiting parent. A plain kill -0 on the
    # top manager would miss a missing intermediate parent or a recycled PID.
    local pid=$BASHPID stat state ppid pgrp sid tty fg i
    local -a chain=("${INPUT_SUPERVISORS[@]}" "$ACTION_PID")
    [[ $pid == "$ACTION_PID" ]] || chain+=("$pid")  # log viewer subshell
    for (( i=${#chain[@]}-1; i>0; i-- )); do
        stat=$(< "/proc/${chain[i]}/stat") 2>/dev/null || stat=''
        stat=${stat##*) }; stat=${stat#* }
        [[ ${stat%% *} == "${chain[i-1]}" ]] && continue
        # Exit through the action's cleanup trap. Restore a live terminal only
        # while this process group still owns its foreground.
        trap '' PIPE TTOU
        stat=$(< "/proc/$pid/stat") || stat=''
        read -r state ppid pgrp sid tty fg _ <<< "${stat##*) }"
        if [[ ${LOG_VIEW_ACTIVE:-0} == 1 && $pid != "$ACTION_PID" ]]; then
            # The viewer's EXIT handler restores a menu-local raw mode. Its
            # caller may be gone; restore only the original foreground state.
            trap - EXIT
        fi
        if [[ -n $INPUT_TTY_STATE && $pgrp == "$fg" && $fg =~ ^[1-9][0-9]*$ ]]; then
            if [[ ${LOG_VIEW_ACTIVE:-0} == 1 ]]; then printf '\e[0m\e[?1049l' >&4 || :; fi
            tty_echo "$INPUT_TTY_STATE"
            tui_cursor on || :
            tty_paste_marks off || :
        fi
        exit 143
    done
}

input_eof() {
    # A disconnected client can close output and input together.
    trap '' PIPE
    printf '\n' >&4 2>/dev/null || :
    if [[ -n $ACTION_PID ]]; then
        exit 130
    fi
    exit 0
}

confirm_discard() {
    (( DRAFT_WATCH )) && draft_changed || return 0
    # Plain-mode confirmations also use read_line. A second b is not consent.
    local confirming_discard=1
    ask_no "$1"
}

go_home_if_b() {
    [[ ( $1 == b || $1 == B ) && $ACTION == menu && -n $ACTION_PID && ${confirming_discard:-0} == 0 ]] || return 0
    confirm_discard '放弃未应用的修改并回主页？' || return 1
    exit 130
}

input_prompt() {
    local width
    str_width "$1" width
    if (( width <= UI_W - 8 )); then
        printf -v "$2" '%s' "$1"
    else
        ui_text_row '  ' "$1"
        printf -v "$2" '%s' '> '
    fi
}

# Fit the text around the cursor into one row. Dots stand for a hidden beginning.
edit_view() {
    local __ev_room=$1 __ev_left=$2 __ev_right=$3 __ev_w
    str_width "$__ev_left" __ev_w
    if (( __ev_w > __ev_room )); then
        # Every character takes at least one column, so cut by count before measuring.
        (( ${#__ev_left} <= __ev_room )) || __ev_left=${__ev_left: -__ev_room}
        str_width "$__ev_left" __ev_w
        while (( __ev_w > __ev_room - 3 )); do __ev_left=${__ev_left:1}; str_width "$__ev_left" __ev_w; done
        __ev_left=...$__ev_left __ev_w=$(( __ev_w + 3 ))
    fi
    __ev_right=${__ev_right:0:__ev_room-__ev_w}
    str_width "$__ev_left$__ev_right" __ev_w
    while (( __ev_w > __ev_room )); do __ev_right=${__ev_right%?}; str_width "$__ev_left$__ev_right" __ev_w; done
    printf -v "$4" '%s' "$__ev_left"
    printf -v "$5" '%s' "$__ev_right"
}

# Shorten a link to one row. Its start and its name say more than the raw last characters,
# which are usually percent codes.
link_view() {
    local __lv_s=$1 __lv_max=$2 __lv_name='' __lv_w
    str_width "$__lv_s" __lv_w
    if (( __lv_w > __lv_max )) && [[ $__lv_s == *'#'?* ]]; then
        __lv_name=${__lv_s#*'#'}
        if [[ $__lv_name == *%* && ! $__lv_name =~ %([^0-9A-Fa-f]|.[^0-9A-Fa-f]|.?$) ]]; then
            __lv_name=${__lv_name//\\/\\\\}
            printf -v __lv_name '%b' "${__lv_name//%/\\x}"
        fi
        __lv_name=${__lv_name//[[:cntrl:]]/}
        fit_width "$__lv_name" $(( __lv_max / 3 )) __lv_name end
    fi
    if [[ -z $__lv_name ]]; then fit_width "$__lv_s" "$__lv_max" "$3"; return 0; fi
    str_width "$__lv_name" __lv_w
    __lv_s=${__lv_s%%'#'*}
    __lv_max=$(( __lv_max - __lv_w - 1 ))
    str_width "$__lv_s" __lv_w
    if (( __lv_w > __lv_max )); then
        fit_width "$__lv_s" "$__lv_max" __lv_s end
        [[ $__lv_s != *... ]] || __lv_s=${__lv_s%...}$C_DIM...$C_RESET
    fi
    printf -v "$3" '%s#%s' "$__lv_s" "$__lv_name"
}

# What the box below a long value says. Fails when the text cannot be one usable link.
paste_note() {
    local __pn_s=$1 __pn_kind='' __pn_rest
    printf -v "$3" '%s' ''
    [[ -n $__pn_s ]] || return 0
    if [[ $2 != link ]]; then printf -v "$3" '共 %d 个字符，按回车确认' "${#__pn_s}"; return 0; fi
    case $__pn_s in
        vless://?*) __pn_kind=VLESS ;;
        ss://?*) __pn_kind=SS ;;
        # Someone may be typing the first few characters by hand.
        v|vl|vle|vles|vless|vless:|vless:/|vless://|s|ss|ss:|ss:/|ss://|q|Q|b|B) return 0 ;;
        *) printf -v "$3" '%s' '开头应为 ss:// 或 vless://，请重新粘贴'; return 1 ;;
    esac
    # "vless://" ends in "ss://", so one search finds both kinds.
    __pn_rest=${__pn_s#*ss://}
    if [[ $__pn_rest == *ss://* ]]; then
        printf -v "$3" '%s' '这里有多条链接，请一次粘贴一条'; return 1
    fi
    printf -v "$3" '%s 链接，共 %d 个字符。按回车核对节点' "$__pn_kind" "${#__pn_s}"
}

draw_input_line() {
    local prompt=$1 left=$2 right=$3 mode=${4:-text} w room note='' color=$C_DIM count
    str_width "$prompt" w
    w=$(( w + 2 ))
    room=$(( UI_W - w - 1 ))
    case $mode in
        secret)
            # Show that something arrived, never the characters themselves.
            count=$(( ${#left} + ${#right} )) left='' right=''
            if (( count )); then
                printf -v left '%*s' "$(( count < 8 ? count : 8 ))" ''
                left=${left// /*} right="  ${C_DIM}共 $count 个字符$C_RESET"
            fi ;;
        link|long)
            paste_note "$left$right" "$mode" note || color=$C_YELLOW
            # Leave the middle out, unless the cursor is there.
            if [[ -n $right ]]; then edit_view "$room" "$left" "$right" left right
            elif [[ $mode == link ]]; then link_view "$left" "$room" left
            else fit_width "$left" "$room" left; fi
            str_width "$left" room
            room=$(( w + room ))
            str_width "$note" count
            (( w + count <= UI_W )) || w=2
            fit_width "$note" $(( UI_W - w )) note end
            # Relative moves stay correct when the second row scrolls the screen.
            printf '\r\e[2K  %s%s%s\n\r\e[2K%*s%s%s%s\e[1A\r\e[%dC' "$prompt" "$left" "$right" \
                "$w" '' "$color" "$note" "$C_RESET" "$room" >&4
            return 0 ;;
        *) edit_view "$room" "$left" "$right" left right ;;
    esac
    printf '\r\e[2K  %s%s\e7%s\e8' "$prompt" "$left" "$right" >&4
}

tty_edit_line() {
    local prompt=$1 mode=$4 left=$3 right='' key saved rc=0 pasted='' queued=0
    saved=$(stty -g <&"$INPUT_FD") || return 1
    stty -echo -icanon min 1 time 0 susp undef <&"$INPUT_FD" || return 1
    trap on_tstp TSTP
    tui_cursor on
    tty_paste_marks on
    input_prompt "$1" prompt
    draw_input_line "$prompt" "$left" "$right" "$mode"
    while :; do
        tui_read_key key edit
        case $key in
            ENTER)
                # Without paste marks a copied newline is already waiting behind the text.
                # Keep the value on screen until Enter is pressed on its own.
                [[ $mode == @(link|long|secret) && $queued == 1 && $(( ${#left} + ${#right} )) -ge 16 ]] || {
                    # The rest of a burst has not been drawn yet. Leave the final value on screen.
                    (( ! queued )) || draw_input_line "$prompt" "$left" "$right" "$mode"
                    break
                } ;;
            PASTE) tty_read_paste pasted "$mode"; left+=$pasted ;;
            ESC) rc=1; break ;;
            q|Q) if [[ $mode == numeric ]]; then rc=1; break; fi; left+=$key ;;
            LEFT|$'\x02') right=${left: -1}$right; left=${left%?} ;;
            RIGHT|$'\x06') left+=${right:0:1}; right=${right:1} ;;
            HOME|$'\x01') right=$left$right; left='' ;;
            END|$'\x05') left+=$right; right='' ;;
            BACKSPACE) left=${left%?} ;;
            DELETE) right=${right:1} ;;
            $'\x15') left=''; [[ $mode != link && $mode != long ]] || right='' ;;
            $'\x0b') right='' ;;
            RESIZE)
                ui_measure
                printf '\r\e[J' >&4
                input_prompt "$1" prompt
                stty -echo -icanon min 1 time 0 susp undef <&"$INPUT_FD"
                tui_cursor on ;;
            ' ')
                # Blanks from a wrapped line are not part of a link or key. A link's name may hold some.
                [[ $mode == long || ( $mode == link && $left != *'#'* ) ]] || left+=$key ;;
            *) [[ ${#key} != 1 || $key == [[:cntrl:]] ]] || left+=$key ;;
        esac
        # Redraw once at the end of a burst of keys.
        if IFS= read -r -t 0 -u "$INPUT_FD"; then queued=1
        else queued=0; draw_input_line "$prompt" "$left" "$right" "$mode"; fi
    done
    trap - TSTP
    tty_echo "$saved"
    # Continue below the value. A long value also has a note row to clear.
    printf '\n' >&4
    [[ $mode != link && $mode != long ]] || printf '\r\e[2K' >&4
    if (( rc )); then INPUT_DIRTY=1; return 1; fi
    printf -v "$2" '%s' "$left$right"
}

read_line() {
    local __rl_p=$1 __rl_v='' __rl_pre=${3:-} __rl_mode=${4:-text}
    local __rl_part __rl_rc __rl_tty=''
    local -a __rl_options=(-r -u "$INPUT_FD")
    (( ! ${#INPUT_SUPERVISORS[@]} )) || __rl_options+=(-t 1)
    [[ $__rl_mode != secret ]] || __rl_options+=(-s)
    ui_flush
    while :; do
        printf -v "$2" '%s' ''
        if input_is_tty && ui_ansi_tty && (( UI_UTF8 )); then
            tty_edit_line "$__rl_p" __rl_v "$__rl_pre" "$__rl_mode" || return 1
        else
            if [[ -n $__rl_pre && $__rl_mode != secret ]]; then
                ui_note "回车保留当前值 $__rl_pre"
            fi
            printf '  %s' "$__rl_p" >&4
            if [[ $__rl_mode == secret ]]; then
                if input_is_tty; then
                    __rl_tty=$(stty -g <&"$INPUT_FD") || return 1
                    stty -echo <&"$INPUT_FD" || return 1
                fi
            else
                tty_echo echo
            fi
            __rl_v=''
            while :; do
                check_input_session
                __rl_part='' __rl_rc=0
                IFS= read "${__rl_options[@]}" __rl_part || __rl_rc=$?
                __rl_v+=$__rl_part
                (( __rl_rc > 128 )) || break
            done
            # A copied key pair spans several lines. Take those that arrived together.
            while [[ -n $__rl_tty && -n $__rl_v ]] && IFS= read -r -s -t 0.2 -u "$INPUT_FD" __rl_part; do
                __rl_v+=$__rl_part
            done
            [[ -z $__rl_tty ]] || tty_echo "$__rl_tty"
            (( __rl_rc == 0 )) || input_eof
            check_input_session
            if [[ $__rl_mode == secret ]]; then printf '\n' >&4
            elif [[ -z $__rl_v ]]; then __rl_v=$__rl_pre
            elif [[ $__rl_mode == link ]] && input_is_tty; then
                plain_link_check "$__rl_v" || continue
            fi
        fi
        __rl_v=${__rl_v#"${__rl_v%%[![:space:]]*}"}
        __rl_v=${__rl_v%"${__rl_v##*[![:space:]]}"}
        if [[ $__rl_mode == literal ]]; then
            case $__rl_v in /cancel|$'\e') return 1 ;; esac
        else
            case $__rl_v in q|Q|$'\e') return 1 ;; esac
            # Declining to leave means retry this prompt, never synthesize Enter.
            go_home_if_b "$__rl_v" || continue
        fi
        printf -v "$2" '%s' "$__rl_v"
        return 0
    done
}

read_secret_line() { read_line "$1" "$2" '' secret; }

# Without cursor control the link cannot be edited in place. Repeat its ends and size,
# and go on only after another Enter.
plain_link_check() {
    local shown note answer
    case $1 in q|Q|b|B) return 0 ;; esac
    link_view "$1" $(( UI_W - 2 )) shown
    if paste_note "$1" link note; then ui_note "$shown"
    else ui_warn "$note"; return 1; fi
    # The terminal driver itself cuts lines at 4095 bytes.
    if (( ${#1} >= 4095 )); then ui_warn '链接达到终端单行上限，可能没有粘贴完整。'; fi
    read_line "共 ${#1} 个字符。回车核对节点，n 重新粘贴：" answer '' numeric && [[ -z $answer || $answer == [yY] ]]
}

tui_read_key() {
    local __k='' __c='' __seq='' __rc __tty_state=''
    # The line editor and menus already own the terminal mode while reading.
    if [[ ${2:-} != edit ]]; then
        if [[ ${2:-} != menu ]] && input_is_tty; then __tty_state=$(stty -g <&"$INPUT_FD" 2>/dev/null || true); fi
        trap on_tstp TSTP
        [[ -z $__tty_state ]] || stty susp undef <&"$INPUT_FD" 2>/dev/null || true
    fi
    while :; do
        # The check starts processes. While typed or pasted text is queued in the line
        # editor, run it only before waiting and before acting on a control key.
        [[ ${2:-} == edit ]] && IFS= read -r -t 0 -u "$INPUT_FD" || check_input_session
        if (( TUI_RESIZED )); then TUI_RESIZED=0; __k=RESIZE; break; fi
        __rc=0 __k=''
        # A key that lands just as the wait runs out is delivered together with the timeout
        # status. -N also hands over a newline as data, so that Enter can be told from nothing.
        IFS= read -rsN1 -t 1 -u "$INPUT_FD" __k || __rc=$?
        (( __rc <= 128 )) || [[ -z $__k ]] || __rc=0
        [[ ${2:-} == edit && $__rc == 0 && $__k == [[:print:]] ]] || check_input_session
        if (( __rc > 128 )); then
            if (( ! TUI_RESIZED )) && [[ ${2:-} == timed ]]; then __k=TICK; break; fi
            continue
        fi
        (( __rc == 0 )) || { [[ -z $__tty_state ]] || tty_echo "$__tty_state"; input_eof; }
        break
    done
    [[ -z $__tty_state ]] || tty_echo "$__tty_state"
    case $__k in
        $'\x1a') on_tstp; [[ -z $__tty_state ]] || tty_echo "$__tty_state"; TUI_RESIZED=0; __k=RESIZE ;;
        $'\e')
            IFS= read -rsN1 -t 0.1 -u "$INPUT_FD" __c || true
            if [[ $__c == '[' || $__c == O ]]; then
                while __c=''; IFS= read -rsN1 -t 0.05 -u "$INPUT_FD" __c || [[ -n $__c ]]; do
                    __seq+=$__c
                    (( ${#__seq} < 16 )) || break
                    [[ $__c != [A-Za-z~] ]] || break
                done
                case $__seq in
                    A) __k=UP ;; B) __k=DOWN ;; C) __k=RIGHT ;; D) __k=LEFT ;;
                    H|1~|7~) __k=HOME ;; F|4~|8~) __k=END ;; 5~) __k=PGUP ;; 6~) __k=PGDN ;; 3~) __k=DELETE ;;
                    200~)
                        # Letters of a pasted text must not act as menu keys.
                        if [[ ${2:-} == edit ]]; then __k=PASTE; else tty_read_paste __c; __k=NONE; fi ;;
                    *) __k=NONE ;;
                esac
            else
                __k=ESC
            fi ;;
        ''|$'\r'|$'\n') __k=ENTER ;;
        $'\x04') input_eof ;;
        $'\t') __k=TAB ;;
        $'\x7f'|$'\b') if [[ ${2:-} == edit ]]; then __k=BACKSPACE; else __k=ESC; fi ;;
    esac
    [[ ${2:-} == edit ]] || trap - TSTP
    printf -v "$1" '%s' "$__k"
}

tui_hl() {
    local __h_s __h_w
    strip_ansi "$1" __h_s
    [[ ${__h_s:0:2} != '  ' ]] || __h_s=" >${__h_s:2}"
    str_width "$__h_s" __h_w
    (( __h_w >= UI_W )) || printf -v __h_s '%s%*s' "$__h_s" $(( UI_W - __h_w )) ''
    printf -v "$2" '\e[7m%s\e[0m' "$__h_s"
}

tui_item() {
    TUI_ITEMS+=("${#UI_BUF[@]}")
    TUI_IKEYS+=("$1")
    TUI_HELPS+=("${5:-}")
    ui_item "$1" "$2" "${3:-}" "${4:-}"
    if (( UI_BUF_ON )); then menu_item_end+=("$(( ${#UI_BUF[@]} - 1 ))")
    elif [[ -n ${5:-} && -z ${3:-}${4:-} ]]; then ui_note "$5"; fi
}

tui_opt() {
    TUI_ITEMS+=("${#UI_BUF[@]}")
    TUI_IKEYS+=("$1")
    TUI_HELPS+=("${6:-}")
    ui_option "$1" "$2" "$3" "$4" "$5"
    if (( UI_BUF_ON )); then menu_item_end+=("$(( ${#UI_BUF[@]} - 1 ))")
    elif [[ -n ${6:-} && -z $3 ]]; then ui_note "$6"; fi
}

tui_build() {
    local __tb_fn=$1 __tb_i __tb_w __tb_n __tb_item=0 __tb_space __tb_line __tb_status
    shift
    UI_BUF=() TUI_ITEMS=() TUI_IKEYS=() TUI_HELPS=() TUI_FOOT='' TUI_FOOT_PLAIN='' TUI_HELP_H=0 KEY_W=1 TUI_HEAD=0
    menu_item_end=()
    UI_BUF_ON=1
    "$__tb_fn" "$@"
    __tb_status=$?
    UI_BUF_ON=0
    (( __tb_status == 0 )) || return "$__tb_status"
    for __tb_i in "${!UI_BUF[@]}"; do
        str_width "${UI_BUF[$__tb_i]}" __tb_n
        (( __tb_n <= UI_W )) || { fit_width "${UI_BUF[$__tb_i]}" "$UI_W" __tb_w; UI_BUF[__tb_i]=$__tb_w; }
    done
    footer_lines "${TUI_FOOT:-上下键 移动   回车 选择   Esc 返回}" menu_footer
    menu_notice=()
    if [[ -n $TUI_MSG ]]; then
        wrap_text "$TUI_MSG" "$(( UI_W - 2 ))" __tb_w
        mapfile -t menu_notice <<< "$__tb_w"
    fi
    # Keep at least three body rows, a footer rule and one spare cursor row.
    __tb_space=$(( UI_H - ${#menu_footer[@]} - 5 ))
    if (( ${#menu_notice[@]} > __tb_space )); then
        UI_BUF+=('')
        for __tb_line in "${menu_notice[@]}"; do UI_BUF+=("  $C_YELLOW$__tb_line$C_RESET"); done
        menu_notice=('PgDn 查看完整提示')
    fi
    (( TUI_HELP_H > 0 )) || return 0
    TUI_HELP_H=0
    for __tb_i in "${!TUI_HELPS[@]}"; do
        wrap_text "${TUI_HELPS[$__tb_i]}" $(( UI_W - 2 )) __tb_w
        TUI_HELPS[__tb_i]=$__tb_w
        [[ -n $__tb_w ]] || continue
        __tb_n=1
        while [[ $__tb_w == *$'\n'* ]]; do __tb_w=${__tb_w#*$'\n'}; __tb_n=$(( __tb_n + 1 )); done
        (( __tb_n <= TUI_HELP_H )) || TUI_HELP_H=$__tb_n
    done
    __tb_space=$(( __tb_space - ${#menu_notice[@]} ))
    if (( TUI_HEAD <= __tb_space )); then __tb_space=$(( __tb_space - TUI_HEAD )); fi
    if (( TUI_HELP_H && TUI_HELP_H + 1 > __tb_space )); then
        # Short windows keep the complete help with its option in the scrollable body.
        local -a __tb_old=("${UI_BUF[@]}") __tb_starts=("${TUI_ITEMS[@]}")
        UI_BUF=() TUI_HELP_H=0
        for __tb_i in "${!__tb_old[@]}"; do
            UI_BUF+=("${__tb_old[__tb_i]}")
            if [[ ${__tb_starts[__tb_item]:-} == "$__tb_i" ]]; then TUI_ITEMS[__tb_item]=$(( ${#UI_BUF[@]} - 1 )); fi
            [[ ${menu_item_end[__tb_item]:-} == "$__tb_i" ]] || continue
            if [[ -n ${TUI_HELPS[__tb_item]} ]]; then
                while IFS= read -r __tb_line; do UI_BUF+=("  $C_DIM$__tb_line$C_RESET"); done <<< "${TUI_HELPS[__tb_item]}"
            fi
            menu_item_end[__tb_item]=$(( ${#UI_BUF[@]} - 1 ))
            __tb_item=$(( __tb_item + 1 ))
        done
    fi
}

wrap_text() {
    local __wt_in=$1 __wt_max=$2 __wt_out='' __wt_line __wt_w __wt_cur __wt_acc __wt_i __wt_ch __wt_hold __wt_hw __wt_lines_out=0
    if (( ! UI_UTF8 )); then printf -v "$3" '%s' "$__wt_in"; return 0; fi
    local -a __wt_lines=()
    mapfile -t __wt_lines <<< "$__wt_in"
    for __wt_line in "${__wt_lines[@]}"; do
        str_width "$__wt_line" __wt_w
        if (( __wt_w <= __wt_max )); then
            (( ! __wt_lines_out )) || __wt_out+=$'\n'
            __wt_out+=$__wt_line; __wt_lines_out=$(( __wt_lines_out + 1 )); continue
        fi
        # Do not split a colour escape between display lines.
        strip_ansi "$__wt_line" __wt_line
        # Plain ASCII records can be divided a row at a time using byte offsets.
        # Keep the same word-boundary and trailing-space rules as the Unicode path.
        if (( __wt_max > 0 )) && [[ $__wt_line != *[!$'\x20'-$'\x7e']* ]]; then
            local __wt_pos=0 __wt_take __wt_len=${#__wt_line}
            while (( __wt_len - __wt_pos > __wt_max )); do
                __wt_take=$__wt_max
                __wt_cur=${__wt_line:__wt_pos:__wt_take}
                __wt_ch=${__wt_line:__wt_pos+__wt_take:1}
                if [[ $__wt_ch == [A-Za-z0-9._/:-] && $__wt_cur =~ [A-Za-z0-9._/:-]+$ ]] &&
                    (( ${#BASH_REMATCH[0]} < __wt_take )); then
                    __wt_take=$(( __wt_take - ${#BASH_REMATCH[0]} ))
                    __wt_cur=${__wt_cur:0:__wt_take}
                fi
                (( ! __wt_lines_out )) || __wt_out+=$'\n'
                __wt_out+=${__wt_cur%' '}; __wt_lines_out=$(( __wt_lines_out + 1 ))
                __wt_pos=$(( __wt_pos + __wt_take ))
                [[ $__wt_ch != ' ' ]] || __wt_pos=$(( __wt_pos + 1 ))
            done
            (( ! __wt_lines_out )) || __wt_out+=$'\n'
            __wt_out+=${__wt_line:__wt_pos}; __wt_lines_out=$(( __wt_lines_out + 1 ))
            continue
        fi
        __wt_cur='' __wt_acc=0
        local -a __wt_units=()
        ui_split_units "$__wt_line" __wt_units
        for (( __wt_i = 0; __wt_i < ${#__wt_units[@]}; __wt_i++ )); do
            __wt_ch=${__wt_units[$__wt_i]}
            str_width "$__wt_ch" __wt_w
            if (( __wt_acc + __wt_w > __wt_max )); then
                __wt_hold=''
                if [[ $__wt_ch == [A-Za-z0-9._/:-] || $__wt_ch == [，。；：、）！？」] ]]; then
                    if [[ $__wt_cur =~ [A-Za-z0-9._/:-]+$ ]]; then __wt_hold=${BASH_REMATCH[0]}
                    elif [[ $__wt_ch != [A-Za-z0-9._/:-] && $__wt_i -gt 0 ]]; then __wt_hold=${__wt_units[$(( __wt_i - 1 ))]}; fi
                    str_width "$__wt_hold" __wt_hw
                    (( ${#__wt_hold} < ${#__wt_cur} && __wt_hw + __wt_w <= __wt_max )) || __wt_hold=''
                    __wt_cur=${__wt_cur:0:${#__wt_cur}-${#__wt_hold}}
                fi
                (( ! __wt_lines_out )) || __wt_out+=$'\n'
                __wt_out+=${__wt_cur%' '}; __wt_lines_out=$(( __wt_lines_out + 1 ))
                __wt_cur=$__wt_hold
                str_width "$__wt_hold" __wt_acc
                [[ $__wt_ch != ' ' ]] || continue
            fi
            __wt_cur+=$__wt_ch
            __wt_acc=$(( __wt_acc + __wt_w ))
        done
        (( ! __wt_lines_out )) || __wt_out+=$'\n'
        __wt_out+=$__wt_cur; __wt_lines_out=$(( __wt_lines_out + 1 ))
    done
    printf -v "$3" '%s' "$__wt_out"
}

tui_draw() {
    local i line sel=-1 se n avail top end rl rt h hd=$TUI_HEAD scroll=0 ind out='' mv help_h=$TUI_HELP_H
    local -a help=() F=()
    n=${#UI_BUF[@]}
    (( ${#TUI_ITEMS[@]} == 0 )) || sel=${TUI_ITEMS[$TUI_CUR]}
    avail=$(( UI_H - 2 - ${#menu_footer[@]} - ${#menu_notice[@]} ))
    if (( help_h > 0 )); then avail=$(( avail - help_h - 1 )); fi
    (( hd + 3 <= avail )) || hd=0
    for (( i = 0; i < hd; i++ )); do F+=("${UI_BUF[$i]}"); done
    avail=$(( avail - hd ))
    (( avail >= 3 )) || avail=3
    top=$hd
    if (( n - hd > avail )); then
        scroll=1
        avail=$(( avail - 1 ))
        se=$sel
        if (( sel >= 0 )); then
            se=${menu_item_end[TUI_CUR]:-$sel}
        fi
        (( se - sel < avail )) || se=$(( sel + avail - 1 ))
        top=$TUI_TOP
        (( top >= hd )) || top=$hd
        if (( ! ${page_browse:-0} )); then
            (( TUI_CUR > 0 || ${#TUI_ITEMS[@]} == 0 )) || top=$hd
            (( sel < 0 || sel >= top )) || top=$sel
            (( se < top + avail )) || top=$(( se - avail + 1 ))
        fi
        (( top + avail <= n )) || top=$(( n - avail ))
        (( top >= hd )) || top=$hd
    fi
    TUI_TOP=$top
    end=$(( top + avail ))
    (( end <= n )) || end=$n
    page_rows=$avail
    selected_visible=$(( sel >= 0 && (sel < hd || (sel >= top && sel < end)) ))
    for (( i = top; i < end; i++ )); do
        line=${UI_BUF[$i]}
        (( i != sel )) || tui_hl "$line" line
        F+=("$line")
    done
    if (( scroll )); then
        if (( top > hd && end < n )); then ind='PgUp/PgDn 翻页'
        elif (( end < n )); then ind='PgDn 下一页'
        else ind='PgUp 上一页'; fi
        if (( ${page_browse:-0} && ! selected_visible && ! help_h )); then ind+='   回车定位选项'; fi
        F+=("  $C_DIM$ind$C_RESET")
    fi
    rule_line rl
    rule_line rt '='
    if (( help_h > 0 )); then
        F+=("$rl")
        if (( ${page_browse:-0} && ! selected_visible )); then help=('回车定位当前选项')
        else mapfile -t help <<< "${TUI_HELPS[$TUI_CUR]:-}"; fi
        for (( h = 0; h < help_h; h++ )); do
            line=${help[$h]:-}
            F+=("  $C_DIM$line$C_RESET")
        done
    fi
    for line in "${menu_notice[@]}"; do F+=("  $C_YELLOW$line$C_RESET"); done
    F+=("$rt" "${menu_footer[@]}")
    # Address each row explicitly, including the first frame and a resize.
    # SSH terminals can keep OPOST enabled with ONLCR disabled.
    for i in "${!F[@]}"; do
        if (( TUI_PREV_OK && i < ${#TUI_PREV[@]} )) && [[ ${F[$i]} == "${TUI_PREV[$i]}" ]]; then continue; fi
        printf -v mv '\e[%d;1H\e[2K' $(( i + 1 ))
        out+=$mv${F[$i]}
    done
    printf -v mv '\e[%d;1H' $(( ${#F[@]} + 1 ))
    out+=$mv
    if (( ! TUI_PREV_OK || ${#F[@]} < ${#TUI_PREV[@]} )); then out+=$'\e[J'; fi
    TUI_PREV=("${F[@]}")
    TUI_PREV_OK=1
    printf '%s' "$out" >&4
}

tui_jump() {
    local __j_k=$1 __j_i
    for __j_i in "${!TUI_IKEYS[@]}"; do
        [[ ${TUI_IKEYS[$__j_i],,} == "${__j_k,,}" ]] || continue
        TUI_CUR=$__j_i
        return 0
    done
    return 1
}

tui_menu() {
    local __tm_fn=$1 __tm_keys=${3:-} __tm_k __tm_n __tm_dg='' __tm_dt=0 __tm_now __tm_tty_state='' __tm_read_mode=''
    local __tm_build=1 __tm_status=0
    local page_browse=${TUI_REVIEW_FIRST:-0} page_rows=1 selected_visible=0
    local -a menu_footer=() menu_notice=() menu_item_end=()
    TUI_CUR=${2:-0}
    shift $(( $# < 3 ? $# : 3 ))
    TUI_KEY=''
    if (( ! TUI )); then
        if ui_menu_tty; then
            ui_measure
            if (( UI_W >= 40 && UI_H >= 12 )); then TUI=1; fi
        fi
        if (( ! TUI )); then tui_plain "$__tm_fn" "$__tm_keys" "$@"; return; fi
    fi
    __tm_tty_state=$(stty -g <&"$INPUT_FD" 2>/dev/null || true)
    if [[ -n $__tm_tty_state ]] && stty susp undef <&"$INPUT_FD" 2>/dev/null; then __tm_read_mode=menu; fi
    ui_measure
    if (( UI_W < 40 || UI_H < 12 )); then
        [[ -z $__tm_tty_state ]] || tty_echo "$__tm_tty_state"
        tui_cursor on
        TUI=0
        ui_clear
        tui_plain "$__tm_fn" "$__tm_keys" "$@"
        return
    fi
    TUI_RESIZED=0
    (( ! INPUT_DIRTY )) || ui_flush
    TUI_TOP=0
    tty_echo -echo
    tui_cursor off
    tty_paste_marks on
    while :; do
        if (( __tm_build )); then
            # A confirmation caller can test this menu in a conditional, where
            # Bash suppresses errexit. Do not draw or dispatch a partial menu.
            tui_build "$__tm_fn" "$@"
            __tm_status=$?
            (( __tm_status == 0 )) || break
            __tm_n=${#TUI_ITEMS[@]}
            (( TUI_CUR >= 0 && TUI_CUR < __tm_n )) || TUI_CUR=0
            __tm_build=0 TUI_PREV_OK=0
        fi
        tui_draw
        tui_read_key __tm_k "$__tm_read_mode"
        [[ $__tm_k == [0-9] ]] || __tm_dg=''
        if (( page_browse && ! selected_visible )) &&
            [[ $__tm_k == ENTER || ( $__tm_k == c && $__tm_keys == *c* ) ]]; then
            page_browse=0
            continue
        fi
        case $__tm_k in UP|DOWN|TAB|HOME|END) page_browse=0 ;; esac
        case $__tm_k in
            RESIZE)
                ui_measure
                if (( UI_W < 40 || UI_H < 12 )); then
                    [[ -z $__tm_tty_state ]] || tty_echo "$__tm_tty_state"
                    tui_cursor on
                    TUI=0
                    ui_clear
                    tui_plain "$__tm_fn" "$__tm_keys" "$@"
                    return
                fi
                # A suspended job restores the login tty before it stops.
                if [[ $__tm_read_mode == menu ]]; then stty susp undef <&"$INPUT_FD" 2>/dev/null || __tm_read_mode=''; fi
                __tm_build=1 ;;
            UP) (( __tm_n == 0 )) || TUI_CUR=$(( (TUI_CUR + __tm_n - 1) % __tm_n )) ;;
            DOWN|TAB) (( __tm_n == 0 )) || TUI_CUR=$(( (TUI_CUR + 1) % __tm_n )) ;;
            HOME) TUI_CUR=0 ;;
            END) (( __tm_n == 0 )) || TUI_CUR=$(( __tm_n - 1 )) ;;
            PGUP) page_browse=1; TUI_TOP=$(( TUI_TOP - page_rows )) ;;
            PGDN) page_browse=1; TUI_TOP=$(( TUI_TOP + page_rows )) ;;
            ENTER) (( __tm_n == 0 )) || { TUI_KEY=ENTER; break; } ;;
            ESC|q|Q)
                if [[ $__tm_keys == *q* ]]; then TUI_KEY=q; else TUI_KEY=ESC; fi
                break ;;
            LEFT) TUI_KEY=ESC; break ;;
            b|B)
                if [[ -n $ACTION_PID ]]; then
                    go_home_if_b b || true
                    tty_echo -echo
                    tui_cursor off
                    TUI_PREV_OK=0
                fi ;;
            *)
                if [[ ${#__tm_k} == 1 && -n $__tm_keys && $__tm_keys == *"$__tm_k"* ]]; then TUI_KEY=$__tm_k; break; fi
                if [[ $__tm_k == [0-9] ]]; then
                    __tm_now=$(now_ms) || __tm_now=$(( (SECONDS % 100000) * 1000 ))
                    # Modular delta remains correct when the 100000-second counter wraps.
                    if [[ -n $__tm_dg ]] && (( (__tm_now - __tm_dt + 100000000) % 100000000 < 1000 )) \
                        && tui_jump "$__tm_dg$__tm_k"; then
                        __tm_dg+=$__tm_k; page_browse=0
                    else
                        if tui_jump "$__tm_k"; then page_browse=0; fi
                        __tm_dg=$__tm_k
                    fi
                    __tm_dt=$__tm_now
                elif [[ ${#__tm_k} == 1 ]] && tui_jump "$__tm_k"; then
                    page_browse=0
                fi ;;
        esac
    done
    [[ -z $__tm_tty_state ]] || tty_echo "$__tm_tty_state"
    if (( __tm_status )); then
        tui_cursor on
        TUI_KEY='' TUI_MSG='菜单读取失败，请重试。'
        return "$__tm_status"
    fi
    TUI_MSG=''
    return 0
}

tui_plain() {
    local __tp_fn=$1 __tp_keys=$2 __tp_k __tp_hint __tp_action __tp_exit __tp_status
    shift 2
    UI_BUF_ON=0 TUI_ITEMS=() TUI_IKEYS=() TUI_HELPS=() TUI_FOOT='' TUI_FOOT_PLAIN='' TUI_HELP_H=0 KEY_W=1
    "$__tp_fn" "$@"
    __tp_status=$?
    if (( __tp_status )); then TUI_KEY='' TUI_MSG='菜单读取失败，请重试。'; return "$__tp_status"; fi
    # Render notices after the builder clears the screen, including resize fallback.
    if [[ -n $TUI_MSG ]]; then ui_colored "$C_YELLOW" 4 "$TUI_MSG"; TUI_MSG=''; fi
    __tp_hint=${TUI_FOOT_PLAIN:-"输入选项键，回车确认"}
    __tp_action=${TUI_FOOT##* }
    case $__tp_hint in
        *"   0 $__tp_action") __tp_hint=${__tp_hint%"   0 $__tp_action"}; __tp_exit=0/q/Esc ;;
        *"   回车 $__tp_action") __tp_hint=${__tp_hint%"   回车 $__tp_action"}; __tp_exit=回车/q/Esc ;;
        *) __tp_exit=回车/q/Esc ;;
    esac
    ui_footer "$__tp_hint   $__tp_exit $__tp_action"
    while :; do
        if ! read_line '请选择：' __tp_k '' numeric; then
            if [[ $__tp_keys == *q* ]]; then TUI_KEY=q; else TUI_KEY=ESC; fi
            return 0
        fi
        if [[ -z $__tp_k ]]; then TUI_KEY=ESC; return 0; fi
        if tui_jump "$__tp_k"; then TUI_KEY=ENTER; return 0; fi
        if [[ ${#__tp_k} == 1 && -n $__tp_keys && $__tp_keys == *"$__tp_k"* ]]; then TUI_KEY=$__tp_k; return 0; fi
        if [[ $__tp_k == 0 ]]; then TUI_KEY=ESC; return 0; fi
        ui_warn '没有这个选项，请重新输入。'
    done
}

key_range() {
    local n=$1 k lo='' hi=''
    for k in "${TUI_IKEYS[@]}"; do
        [[ $k =~ ^[0-9]+$ ]] || continue
        if [[ -z $lo ]] || (( k < lo )); then lo=$k; fi
        if [[ -z $hi ]] || (( k > hi )); then hi=$k; fi
    done
    if [[ -z $lo ]]; then lo=1 hi=$n; fi
    if [[ $lo == "$hi" ]]; then printf '%s' "$lo"; else printf '%s-%s' "$lo" "$hi"; fi
}

tui_confirm() {
    local p=$1 sel=$2 k yes no line wrapped saved_tty='' redraw=1
    local hint='方向键或 y/n 选择，回车确认，q/Esc 取消'
    if input_is_tty; then saved_tty=$(stty -g <&"$INPUT_FD" 2>/dev/null || true); fi
    ui_flush
    if [[ $ACTION == menu && -n $ACTION_PID && ${confirming_discard:-0} == 0 ]]; then hint+='，b 主页'; fi
    while :; do
        if (( redraw )); then
            tty_echo -echo
            tui_cursor off
            tty_paste_marks on
            wrap_text "$p" "$(( UI_W - 2 ))" wrapped
            while IFS= read -r line; do printf '\r\e[2K  %s\n' "$line" >&4; done <<< "$wrapped"
            wrap_text "$hint" "$(( UI_W - 2 ))" wrapped
            while IFS= read -r line; do printf '\r\e[2K  %s%s%s\n' "$C_DIM" "$line" "$C_RESET" >&4; done <<< "$wrapped"
            redraw=0
        fi
        if (( sel )); then yes=$'\e[7m 是 \e[0m' no=' 否 '; else yes=' 是 ' no=$'\e[7m 否 \e[0m'; fi
        printf '\r\e[2K  %s  %s' "$yes" "$no" >&4
        tui_read_key k
        case $k in
            LEFT|RIGHT|UP|DOWN|TAB) sel=$(( 1 - sel )) ;;
            y|Y) sel=1 ;;
            n|N) sel=0 ;;
            ENTER) break ;;
            b|B)
                if [[ $ACTION == menu && -n $ACTION_PID && ${confirming_discard:-0} == 0 ]]; then
                    printf '\n' >&4
                    go_home_if_b b || redraw=1
                fi ;;
            RESIZE) printf '\n' >&4; ui_measure; redraw=1 ;;
            ESC|q|Q) sel=0; break ;;
        esac
    done
    printf '\n' >&4
    tty_echo "${saved_tty:-echo}"
    tui_cursor on
    (( sel ))
}

# A question too long for one line breaks between its sentences, not inside one.
ask_lines() {
    local __al_text=$1 __al_w
    str_width "$__al_text" __al_w
    if (( __al_w > UI_W - 2 )); then
        __al_text=${__al_text//。/。$'\n'}
        __al_text=${__al_text//？/？$'\n'}
        __al_text=${__al_text%$'\n'}
    fi
    printf -v "$2" '%s' "$__al_text"
}

ask_yes() {
    local a question
    (( ASSUME_YES )) && return 0
    ask_lines "$1" question
    if (( TUI && UI_W >= 40 && UI_H >= 12 )); then tui_confirm "$question" 1; return; fi
    ui_line "$question"
    ui_note '回车选「是」，q/Esc 取消。'
    while :; do
        read_line '[Y/n]：' a '' numeric || return 1
        case $a in
            ''|y|Y) return 0 ;;
            n|N) return 1 ;;
        esac
        ui_warn '请输入 y 或 n。'
    done
}

ask_no() {
    local a question
    (( ASSUME_YES )) && return 0
    ask_lines "$1" question
    if (( TUI && UI_W >= 40 && UI_H >= 12 )); then tui_confirm "$question" 0; return; fi
    ui_line "$question"
    ui_note '回车选「否」，q/Esc 取消。'
    while :; do
        read_line '[y/N]：' a '' numeric || return 1
        case $a in
            y|Y) return 0 ;;
            ''|n|N) return 1 ;;
        esac
        ui_warn '请输入 y 或 n。'
    done
}

ask_number() {
    local __an_pr=$1 __an_min=$2 __an_max=$3 __an_def=${4:-} __an_n
    while :; do
        read_line "$__an_pr（回车保留 ${__an_def:-默认值}，q/Esc 取消）：" __an_n '' numeric || return 1
        [[ -n $__an_n ]] || __an_n=$__an_def
        if [[ $__an_n =~ ^[0-9]{1,9}$ ]] && (( 10#$__an_n >= __an_min && 10#$__an_n <= __an_max )); then
            printf -v "$5" '%d' $(( 10#$__an_n ))
            return 0
        fi
        ui_warn "请输入 $__an_min-$__an_max 之间的整数。"
    done
}

OP_TITLE='' OP_SUB='' OP_HINT='' OP_CUR=0
OP_OPTS=()

op_build() {
    local i opt w lw=8 desc max_label
    KEY_W=${#OP_OPTS[@]}; KEY_W=${#KEY_W}
    for opt in "${OP_OPTS[@]}"; do
        str_width "${opt%%|*}" w
        (( w + 2 <= lw )) || lw=$(( w + 2 ))
    done
    (( lw >= 12 )) || lw=12
    max_label=$(( (UI_W - 5 - KEY_W - 6) / 2 ))
    (( max_label >= 4 )) || max_label=4
    (( lw <= max_label )) || lw=$max_label
    ui_page "$OP_TITLE" "$OP_SUB"
    KEY_W=${#OP_OPTS[@]}; KEY_W=${#KEY_W}
    if [[ -n $OP_HINT ]]; then ui_hint "$OP_HINT"; ui_blank; fi
    for i in "${!OP_OPTS[@]}"; do
        opt=${OP_OPTS[$i]}
        [[ $opt == *'|'* ]] || opt+='|'
        desc=${opt#*|}
        tui_opt "$(( i + 1 ))" "${opt%%|*}" "$desc" $(( i + 1 == OP_CUR )) "$lw"
    done
    if (( OP_CUR > 0 )); then
        TUI_FOOT='上下键 移动   回车 选择   Esc 不改'
        TUI_FOOT_PLAIN="$(key_range ${#OP_OPTS[@]}) 选择   回车 不改"
    else
        TUI_FOOT='上下键 移动   回车 选择   Esc 返回'
    fi
}

option_page() {
    local __op_var=$1
    OP_CUR=$2 OP_TITLE=$3 OP_HINT=$4 OP_SUB=''
    shift 4
    OP_OPTS=("$@")
    tui_menu op_build $(( OP_CUR > 0 ? OP_CUR - 1 : 0 )) ''
    if [[ $TUI_KEY == ENTER ]]; then printf -v "$__op_var" '%d' $(( TUI_CUR + 1 ))
    else printf -v "$__op_var" '%s' ''; fi
}

in_list() {
    local x n=$1
    shift
    for x in "$@"; do [[ $x != "$n" ]] || return 0; done
    return 1
}

join_by() {
    local sep=$1 out='' x
    shift
    for x in "$@"; do out+=${out:+$sep}$x; done
    printf '%s' "$out"
}

index_of() {
    local __ix_var=$1 __ix_cur=$2 __ix_i=0 __ix_n=1 __ix_v
    shift 2
    for __ix_v in "$@"; do
        __ix_i=$(( __ix_i + 1 ))
        if [[ $__ix_v == "$__ix_cur" ]]; then __ix_n=$__ix_i; break; fi
    done
    printf -v "$__ix_var" '%d' "$__ix_n"
}

ui_pause() {
    local k saved_tty=''
    if (( TUI )); then
        if input_is_tty; then saved_tty=$(stty -g <&"$INPUT_FD" 2>/dev/null || true); fi
        ui_flush
        tty_echo -echo
        tui_cursor off
        while :; do
            printf '\r\e[2K  %s回车或 q/Esc 返回%s' "$C_DIM" "$C_RESET" >&4
            tui_read_key k
            case $k in ENTER|ESC|q|Q) break ;; b|B) go_home_if_b b || true ;; esac
        done
        printf '\n' >&4
        tty_echo "${saved_tty:-echo}"
        tui_cursor on
        return 0
    fi
    read_line '回车或 q/Esc 返回：' k '' numeric || return 0
}

json_words() { tr -s ' ' '\n' <<< "$1" | jq -R . | jq -cs 'map(select(. != ""))'; }

terminal_text() {
    # Logs are line-oriented: a broken control sequence must not hide later
    # records. Mark and reset an unfinished sequence at each line boundary.
    # Work on bytes so ordinary UTF-8 survives even with a byte-only locale.
    LC_ALL=C awk -v preview_bytes="${1:-0}" '
      function utf8_width(line, pos, lead,    size, j, b) {
        if (lead <= "\337") size=2
        else if (lead <= "\357") size=3
        else size=4
        if (pos+size-1 > length(line)) return 1
        for (j=1; j<size; j++) {
          b=substr(line,pos+j,1)
          if (b < "\200" || b > "\277") return 1
          if (j == 1 && ((lead == "\340" && b < "\240") || (lead == "\355" && b > "\237") ||
                         (lead == "\360" && b < "\220") || (lead == "\364" && b > "\217"))) return 1
        }
        return size
      }
      BEGIN { esc=sprintf("%c",27); bel=sprintf("%c",7); del=sprintf("%c",127) }
      {
        end=length($0)
        if (preview_bytes && end > preview_bytes) end=preview_bytes
        # Plain ASCII has no terminal escapes. Emit the whole preview in one write.
        preview=(end < length($0) ? substr($0,1,end) : $0)
        if (preview !~ /[^\t -~]/) {
          print preview (end < length($0) ? " …（长日志已截断）" : "")
          next
        }
        for (i=1; i<=end; i++) {
          c=substr($0,i,1)
          # Consume complete UTF-8 characters before classifying standalone C1 bytes.
          if (c >= "\302" && c <= "\364") {
            size=utf8_width($0,i,c)
            if (size > 1) {
              c=substr($0,i,size); i+=size-1
              if (size == 2 && substr(c,1,1) == "\302" && substr(c,2,1) <= "\237") c=substr(c,2,1)
            }
          }
          if (length(c) == 1 && c >= "\200" && c <= "\237") {
            if (c == "\234") state=""
            else if (state == "string" || state == "string-esc") state="string"
            else if (c == "\233") state="csi"
            else if (c == "\235") { state="string"; osc=1 }
            else if (c == "\220" || c == "\230" || c == "\236" || c == "\237") { state="string"; osc=0 }
            continue
          }
          if (state == "string" || state == "string-esc") {
            if ((state == "string-esc" && c == "\\") || (osc && c == bel)) state=""
            else if (c == esc) state="string-esc"
            else state="string"
            continue
          }
          if (c == esc) { state="escape"; continue }
          if (state == "csi") {
            if (c >= "@" && c <= "~") state=""
            continue
          }
          if (state == "escape") {
            if (c == "[") state="csi"
            else if (c == "]") { state="string"; osc=1 }
            else if (c == "P" || c == "X" || c == "^" || c == "_") { state="string"; osc=0 }
            else if (!(c >= " " && c <= "/")) state=""
            continue
          }
          if (c == "\t" || (c >= " " && c != del)) printf "%s", c
        }
        if (i<=length($0)) printf " …（长日志已截断）"
        else if (state != "") printf " [已截断控制序列]"
        state=""; osc=0
        printf "\n"
      }'
}

input_page() {
    local literal=0
    if [[ $1 == --literal ]]; then literal=1; shift; fi
    local title=$1 sub=$2 hint=$3 width
    shift 3
    ui_page "$title" "$sub"
    [[ -z $hint ]] || ui_hint "$hint"
    ui_blank
    while (( $# >= 2 )); do
        str_width "$2" width
        if (( width <= UI_W - 2 - LABEL_W )); then
            ui_kv "$1" "$2"
        else
            ui_line "$1"
            ui_line "$2"
        fi
        shift 2
    done
    if (( literal )); then
        ACTION_PID='' ui_footer '回车 保存   Esc或/cancel 取消'
    else
        ui_footer "${INPUT_FOOT:-回车 确认   q/Esc 取消}"
    fi
    # Set the input row apart from the key list where there is room.
    (( UI_H < 16 )) || ui_blank
}
