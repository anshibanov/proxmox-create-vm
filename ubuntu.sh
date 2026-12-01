#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Notification settings (optional): the environment wins, otherwise NTFY comes
# from the same .env that proxmox-cloudinit.sh reads
NTFY="${NTFY:-}"
if [ -z "$NTFY" ]; then
    for ENV_FILE in "${SCRIPT_DIR}/.env" "./.env"; do
        if [ -f "$ENV_FILE" ]; then
            # Sourced in a subshell so the rest of .env (passwords) stays out of this shell
            # shellcheck disable=SC1090
            NTFY=$(source "$ENV_FILE" >/dev/null 2>&1; printf '%s' "${NTFY:-}")
            break
        fi
    done
fi

# Execute the cloudinit script and capture the exit code.
# `|| EXIT_CODE=$?` keeps `set -e` from ending this script before the failure
# notification is sent.
EXIT_CODE=0
"${SCRIPT_DIR}/proxmox-cloudinit.sh" \
    resolute-server-cloudimg-amd64.img \
    https://cloud-images.ubuntu.com/resolute/current \
    ubuntu-2604-cloudinit-template \
    9001 || EXIT_CODE=$?

# Send notification if NTFY is configured
if [ -n "$NTFY" ]; then
    if [ $EXIT_CODE -eq 0 ]; then
        STATUS="Finished ubuntu processing"
        TAG="heavy_check_mark"
    else
        STATUS="Ubuntu processing failed with exit code $EXIT_CODE"
        TAG="x"
    fi

    # Collect hypervisor details
    HV_HOSTNAME=$(hostname -f 2>/dev/null || hostname)
    HV_EXTERNAL_IP=$(curl -s --max-time 5 ifconfig.me 2>/dev/null || echo "n/a")
    HV_LOCAL_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || echo "n/a")
    HV_WG0_IP=$(ip -4 addr show wg0 2>/dev/null | grep -oP 'inet \K[0-9.]+' || echo "")

    HV_INFO="Hypervisor: ${HV_HOSTNAME}
External IP: ${HV_EXTERNAL_IP}
Local IP: ${HV_LOCAL_IP}"
    [ -n "$HV_WG0_IP" ] && HV_INFO="${HV_INFO}
WireGuard IP: ${HV_WG0_IP}"

    curl -s -H "X-Tags: $TAG" \
         -d "${STATUS}

${HV_INFO}" \
         "$NTFY" || true
fi

exit $EXIT_CODE
