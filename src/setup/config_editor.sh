#!/bin/bash
# =============================================================================
# setup/config_editor.sh — config.sh read / write helpers
#
# Sourced by setup.sh and install-agent.sh. All functions operate on the
# $CONFIG path exported by the caller.
# Nothing here produces user-visible output — callers handle that, and they
# must check the return status of every write.
#
# Functions:
#   _cfg_get KEY               → print the value a script that sources it sees
#   _cfg_set KEY VALUE         → set a string value, taken literally
#   _cfg_set_raw KEY VALUE     → set an unquoted value (integers, booleans)
#   _cfg_vm_agents             → print the VM_AGENTS entries, one per line
#   _cfg_append_vm_agent ENTRY → append one agent entry to VM_AGENTS array
#
# _cfg_quote, _cfg_read, _cfg_print_lines and _cfg_write are also sent to
# guests by install-agent.sh, so they must not depend on anything else here.
# =============================================================================

# _cfg_quote VALUE: VALUE as a single-quoted shell word.
_cfg_quote() {
    local quote="'\\''" escaped
    escaped=${1//\'/"$quote"}
    printf "'%s'" "$escaped"
}

# _cfg_read FILE KEY: the value of KEY after sourcing FILE in a clean shell.
_cfg_read() {
    bash -c 'unset "$2"; . "$1" >/dev/null 2>&1; printf "%s" "${!2-}"' _ "$1" "$2" </dev/null
}

# _cfg_print_lines FILE LINE...
# Prints the lines, ending the last one the way FILE ends.
_cfg_print_lines() {
    local file="$1" content
    shift
    printf -v content '%s\n' "$@"
    if [[ -s "$file" && -n "$(tail -c 1 "$file")" ]]; then content=${content%$'\n'}; fi
    printf '%s' "$content"
}

# _cfg_write FILE KEY LITERAL VALUE
# Writes KEY=LITERAL in place of the last active assignment of KEY, else of a
# directly commented one (at most one space after the #, which leaves indented
# examples and prose alone), else before the INTERNAL VARS sentinel, else at the
# end. No other line changes. FILE is replaced only if the result parses and
# KEY reads back as VALUE.
_cfg_write() {
    local file="$1" key="$2" literal="$3" value="$4"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ && "$value" != *$'\n'* ]] || return 1

    local -a lines=()
    if [[ -f "$file" ]]; then mapfile -t lines < "$file"; fi

    local count=${#lines[@]} i at=-1
    for (( i = 0; i < count; i++ )); do
        if [[ ${lines[i]} =~ ^[[:space:]]*${key}= ]]; then at=$i; fi
    done
    for (( i = 0; i < count && at < 0; i++ )); do
        if [[ ${lines[i]} =~ ^#[[:space:]]?${key}= ]]; then at=$i; fi
    done

    if (( at >= 0 )); then
        lines[at]="$key=$literal"
    else
        at=$count
        for (( i = 0; i < count; i++ )); do
            if [[ ${lines[i]} =~ ^#\ =*.*INTERNAL\ VARS ]]; then at=$i; break; fi
        done
        lines=( "${lines[@]:0:at}" "$key=$literal" "${lines[@]:at}" )
    fi

    local candidate="$file.new.$$"
    ( umask 077; : > "$candidate" ) || return 1
    if [[ -f "$file" ]]; then cp -p "$file" "$candidate" || return 1; fi
    if _cfg_print_lines "$file" "${lines[@]}" > "$candidate" \
        && bash -n "$candidate" 2>/dev/null \
        && [[ "$(_cfg_read "$candidate" "$key")" == "$value" ]]; then
        mv "$candidate" "$file"
    else
        rm -f "$candidate"
        return 1
    fi
}

# _cfg_is_secret KEY: true if the value of KEY must not be shown.
_cfg_is_secret() {
    [[ "$1" =~ (PASSWORD|PASSPHRASE|SECRET|TOKEN|WEBHOOK|_KEY$) ]]
}

# ---------------------------------------------------------------------------
# _cfg_get KEY
# Returns empty string if the key is missing or commented out.
# ---------------------------------------------------------------------------
_cfg_get() {
    _cfg_read "$CONFIG" "$1"
}

# ---------------------------------------------------------------------------
# _cfg_set KEY VALUE
# Sets KEY='VALUE' in $CONFIG. See _cfg_write for which line changes.
# ---------------------------------------------------------------------------
_cfg_set() {
    _cfg_write "$CONFIG" "$1" "$(_cfg_quote "$2")" "$2" || return 1
    # CHANGED is initialised and exported by setup.sh; in install-agent.sh context
    # it is set but never read — harmless dead assignment there (SC2034).
    CHANGED=true
}

# ---------------------------------------------------------------------------
# _cfg_set_raw KEY VALUE
# Like _cfg_set but writes the value without quotes.
# Use for integers (KEEP_BACKUPS=4) and booleans (BACKUP_ZFS=true).
# ---------------------------------------------------------------------------
_cfg_set_raw() {
    [[ "$2" =~ ^[A-Za-z0-9_./-]*$ ]] || return 1
    _cfg_write "$CONFIG" "$1" "$2" "$2" || return 1
    CHANGED=true
}

# _cfg_vm_agents [FILE]: the entries a script that sources FILE sees.
_cfg_vm_agents() {
    bash -c 'unset VM_AGENTS; . "$1" >/dev/null 2>&1
             for entry in ${VM_AGENTS[@]+"${VM_AGENTS[@]}"}; do printf "%s\n" "$entry"; done' \
        _ "${1:-$CONFIG}" </dev/null
}

# ---------------------------------------------------------------------------
# _cfg_append_vm_agent ENTRY
# Appends one "label  host  user  path" entry to the VM_AGENTS array.
# $CONFIG is replaced only if the array then holds the old entries plus ENTRY.
# ---------------------------------------------------------------------------
_cfg_append_vm_agent() {
    local entry="$1"
    [[ "$entry" != *[\"\$\`\\]* && "$entry" != *$'\n'* ]] || return 1

    local -a lines=() out=()
    mapfile -t lines < "$CONFIG"

    local line in_array=false done_=false
    for line in "${lines[@]}"; do
        if ! $done_ && ! $in_array && [[ "$line" =~ ^VM_AGENTS=\(\)(.*)$ ]]; then
            out+=("VM_AGENTS=(" "    \"$entry\"" ")${BASH_REMATCH[1]}")
            done_=true
        elif ! $done_ && ! $in_array && [[ "$line" =~ ^VM_AGENTS=\( ]]; then
            if [[ "$line" =~ \)[[:space:]]*(#.*)?$ ]]; then
                out+=("$line" "VM_AGENTS+=(\"$entry\")")
                done_=true
            else
                out+=("$line")
                in_array=true
            fi
        elif $in_array && [[ "$line" =~ ^[[:space:]]*\) ]]; then
            out+=("    \"$entry\"" "$line")
            in_array=false
            done_=true
        else
            out+=("$line")
        fi
    done
    $done_ || return 1

    local candidate="$CONFIG.new.$$" want
    want="$(_cfg_vm_agents "$CONFIG")"
    want="${want:+$want$'\n'}$entry"
    ( umask 077; : > "$candidate" ) || return 1
    cp -p "$CONFIG" "$candidate" || return 1
    if _cfg_print_lines "$CONFIG" "${out[@]}" > "$candidate" \
        && bash -n "$candidate" 2>/dev/null \
        && [[ "$(_cfg_vm_agents "$candidate")" == "$want" ]]; then
        mv "$candidate" "$CONFIG"
        CHANGED=true
    else
        rm -f "$candidate"
        return 1
    fi
}
