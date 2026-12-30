# User IDs of the VLESS entrances.

readonly VLESS_UUID_RE='^[[:xdigit:]]{8}-?[[:xdigit:]]{4}-?[[:xdigit:]]{4}-?[[:xdigit:]]{4}-?[[:xdigit:]]{12}$'

valid_vless_id() {
    local LC_ALL=C value=$1
    valid_text_value "$value" || return 1
    [[ ${#value} -ge 1 && ${#value} -le 30 ]] && return 0
    [[ $value =~ $VLESS_UUID_RE ]]
}

# Compare the UUID bytes used on the wire. Short names use UUIDv5 in the nil namespace.
check_local_uuids() {
    local LC_ALL=C candidate=$1 skip=$2 rows id key digest
    local -A seen=()
    rows=$(jq -r --arg skip "$skip" '((.users[] | select((.port // 0) == 0 and .name != $skip) | .id), ((.homes // [])[] | .key)) |
        if . == null or . == "" then empty
        elif type == "string" and (test("[[:cntrl:]]") | not) then .
        else error("invalid local identity") end' "$DRAFT") || return 2
    [[ -n $rows ]] || return 0
    while IFS= read -r id; do
        if [[ $id =~ $VLESS_UUID_RE ]]; then
            key=${id//-/}; key=${key,,}
        else
            (( ${#id} >= 1 && ${#id} <= 30 )) || return 2
            digest=$({ printf '\0%.0s' {1..16}; printf '%s' "$id"; } | sha1sum) || return 2
            digest=${digest%% *}
            [[ $digest =~ ^[0-9a-f]{40}$ ]] || return 2
            printf -v key '%s5%s%x%s' "${digest:0:12}" "${digest:13:3}" "$((8 | (16#${digest:16:1} & 3)))" "${digest:17:15}"
        fi
        if [[ -n $candidate ]]; then
            [[ $key != "$candidate" ]] || return 1
        else
            [[ -z ${seen[$key]+x} ]] || return 1
            seen[$key]=1
        fi
    done <<< "$rows"
    return 0
}

# Locally assigned IDs use canonical UUID spelling. Landing links also allow
# Xray's short string IDs, so keep their more permissive parser separate.
write_custom_uuid() {
    local mode=$1 id=${2,,} target=${3:-direct} rc=0
    CREDENTIAL_ERR=''
    if [[ $(scheme) == ss ]]; then CREDENTIAL_ERR='SS2022 使用密码，不使用 UUID。'; return 1; fi
    if [[ ! $id =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        CREDENTIAL_ERR='UUID 格式不正确，请按 8-4-4-4-12 输入十六进制字符。'
        return 1
    fi
    case $mode in
        primary) target=direct ;;
        landing) [[ $target != direct && -n $target ]] || { CREDENTIAL_ERR='未选择落地入口。'; return 1; } ;;
        add) ;;
        *) CREDENTIAL_ERR='无法识别 UUID 操作。'; return 1 ;;
    esac
    local skip=''
    [[ $mode == add ]] || skip=$target
    check_local_uuids "${id//-/}" "$skip" || rc=$?
    case $rc in
        0) ;;
        1) CREDENTIAL_ERR='这个 UUID 已被其他入口使用。'; return 1 ;;
        *) CREDENTIAL_ERR='读取草稿中的 UUID 失败。'; return 1 ;;
    esac
    if [[ $mode != add ]]; then
        st_filter --rawfile id <(printf '%s' "$id") --arg t "$target" '
            def matches: .name == $t and (.port // 0) == 0 and (if $t == "direct" then .out == "direct" else .out != "direct" end);
            if ([.users[] | select(matches)] | length) == 1 then (.users[] | select(matches) | .id) = $id
            else error("ambiguous user") end' || { CREDENTIAL_ERR='找不到唯一匹配的入口，请重新选择。'; return 1; }
    else
        st_filter --rawfile id <(printf '%s' "$id") '([.users[].name | select(test("^uuid[0-9]+$")) | ltrimstr("uuid") | tonumber] | (max // 0) + 1) as $n
            | .users += [{name:("uuid" + ($n | tostring)), id:$id, out:"direct"}]'
    fi
}

set_primary_uuid() { write_custom_uuid primary "$1"; }

add_custom_uuid() { write_custom_uuid add "$1"; }

# Hysteria 2 alone has no use for the UUID itself, only for the user it names.
edit_hy2_users() {
    local c name
    local -a extra=() opts=('新增身份|多一个直出节点，使用自己的密码')
    mapfile -t extra < <(jq -r '.users[] | select(.out == "direct" and (.name | test("^uuid[0-9]+$"))) | .name' "$DRAFT")
    for name in "${extra[@]}"; do opts+=("删除 ${name^^}|应用修改后，对应节点失效"); done
    option_page c 0 '附加身份' '' "${opts[@]}"
    [[ -n $c ]] || return 0
    if (( c == 1 )); then
        if add_custom_uuid "$(new_uuid)"; then TUI_MSG='已新增身份，密码在应用时生成。'; else TUI_MSG=$CREDENTIAL_ERR; fi
        return 0
    fi
    name=${extra[c-2]}
    ask_no "删除 ${name^^}？应用修改后，对应节点将失效。" || return 0
    st_filter --arg n "$name" 'del(.users[] | select(.name == $n and .out == "direct"))'
}

edit_uuid() {
    if [[ $(scheme) == hy2 ]]; then edit_hy2_users; return; fi
    local choice value title primary row name mode target=direct tag rows
    local -a actions=(add primary) targets=() landing_options=() extra=() opts=('新增 UUID|为本机直出添加身份，保留原身份' '修改主 UUID|指定主节点使用的 UUID')
    mapfile -t extra < <(jq -r '.users[] | select(.out == "direct" and (.name | test("^uuid[0-9]+$")))
        | "\(.name)|\(.id)"' "$DRAFT")
    if (( ${#extra[@]} )); then actions+=(manage); opts+=('管理附加 UUID|查看或删除已添加的身份'); fi
    rows=$(jq -r '.users[] | select(.out != "direct" and (.port // 0) == 0) | [.name, .out] | @tsv' "$DRAFT") || return 1
    while IFS=$'\t' read -r name tag; do
        [[ -n $name && -n $tag ]] || continue
        targets+=("$name")
        landing_options+=("$(landing_label "$tag")|入口身份 $name")
    done <<< "$rows"
    if (( ${#targets[@]} )); then actions+=(landing); opts+=('修改落地入口 UUID|复用此入口的客户端身份'); fi
    local hint=''
    [[ $(scheme) != triple ]] || hint='REALITY 和 VLESS-ENC 共用直出 UUID。修改主 UUID 后，请更新这两个节点。'
    [[ $(scheme) != reality-hy2 ]] || hint='UUID 只用于 REALITY 节点。HY2 节点使用自己的密码。'
    option_page choice 0 'UUID' "$hint" "${opts[@]}"
    [[ -n $choice ]] || return 0
    mode=${actions[choice-1]}
    case $mode in
        add) title='新增 UUID' ;;
        primary) title='修改主 UUID' ;;
        landing)
            option_page choice 0 '落地入口 UUID' '选择客户端连接本机时使用的入口。远端落地凭据单独保存在落地链接中。' "${landing_options[@]}"
            [[ -n $choice ]] || return 0
            target=${targets[choice-1]}
            title="修改 $target 入口 UUID" ;;
        manage)
            option_page choice 0 '附加 UUID' '选择身份可查看完整 UUID 或删除。' "${extra[@]}"
            [[ -n $choice ]] || return 0
            row=${extra[$(( choice - 1 ))]}
            name=${row%%|*} value=${row#*|}
            ui_page '附加 UUID' "$name"
            ui_line "$value"
            ask_no '删除此身份？应用修改后，对应节点将失效。' || return 0
            st_filter --arg name "$name" --rawfile id <(printf '%s' "$value") 'del(.users[] | select(
                .out == "direct" and (.name | test("^uuid[0-9]+$")) and .name == $name and .id == $id))' || return 1
            TUI_MSG="$name 已从草稿移除。"
            return 0 ;;
        *) return 0 ;;
    esac
    if [[ $mode != add ]]; then
        primary=$(jq -r --arg t "$target" '.users[] | select(.name == $t) | .id // ""' "$DRAFT") || return 1
        input_page "$title" '' '填写 8-4-4-4-12 格式的十六进制 UUID。' '当前 UUID' "${primary:-应用时自动生成}"
    else
        input_page "$title" '' '填写 8-4-4-4-12 格式的十六进制 UUID。'
    fi
    while :; do
        read_line 'UUID：' value || return 0
        [[ -n $value ]] || return 0
        case $mode in
            add) if add_custom_uuid "$value"; then TUI_MSG='新 UUID 已加入草稿。'; return 0; fi ;;
            primary) if set_primary_uuid "$value"; then TUI_MSG='主 UUID 已写入草稿。'; return 0; fi ;;
            landing) if write_custom_uuid landing "$value" "$target"; then TUI_MSG="$target 的 UUID 已写入草稿。"; return 0; fi ;;
        esac
        ui_warn "$CREDENTIAL_ERR"
    done
}
