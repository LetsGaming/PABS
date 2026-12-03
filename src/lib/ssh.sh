#!/bin/bash
# =============================================================================
# lib/ssh.sh: SSH options for the VM agent connections
# =============================================================================

# vm_ssh_opts LABEL
# Fills the array VM_SSH_OPTS with the ssh options for that agent.
vm_ssh_opts() {
    # Shell variable names allow neither "-" nor ".", both valid in a label.
    local key_var="VM_SSH_KEY_${1//[^A-Za-z0-9_]/_}"
    local key="${!key_var:-${VM_SSH_KEY:-}}"

    if [[ -n "${VM_AGENT_SSH_OPTS[*]:-}" ]]; then
        VM_SSH_OPTS=("${VM_AGENT_SSH_OPTS[@]}")
    else
        VM_SSH_OPTS=(
            -o BatchMode=yes
            -o ConnectTimeout=10
            -o StrictHostKeyChecking=yes
            -o UserKnownHostsFile=/root/.ssh/pabs_known_hosts
        )
    fi
    if [[ -n "$key" ]]; then
        VM_SSH_OPTS+=(-i "$key")
    fi

    # First value wins in ssh, so the port of one VM goes before the shared options.
    local port_var="VM_SSH_PORT_${1//[^A-Za-z0-9_]/_}"
    local port="${!port_var:-}"
    if [[ -n "$port" ]]; then
        VM_SSH_OPTS=(-o "Port=$port" "${VM_SSH_OPTS[@]}")
    fi
}

# vm_scp_opts
# Fills the array VM_SCP_OPTS from VM_SSH_OPTS. scp reads -p as "preserve
# times", so a port given that way becomes -o Port=N.
vm_scp_opts() {
    local i opt
    VM_SCP_OPTS=()
    for (( i = 0; i < ${#VM_SSH_OPTS[@]}; i++ )); do
        opt="${VM_SSH_OPTS[i]}"
        case "$opt" in
            -p)       i=$(( i + 1 )); VM_SCP_OPTS+=(-o "Port=${VM_SSH_OPTS[i]:-}") ;;
            -p[0-9]*) VM_SCP_OPTS+=(-o "Port=${opt#-p}") ;;
            *)        VM_SCP_OPTS+=("$opt") ;;
        esac
    done
}
