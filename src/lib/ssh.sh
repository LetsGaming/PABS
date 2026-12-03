#!/bin/bash
# =============================================================================
# lib/ssh.sh: SSH options for the VM agent connections
# =============================================================================

# vm_ssh_opts LABEL
# Fills the array VM_SSH_OPTS with the options for that agent. They are valid
# for both ssh and scp.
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
}
