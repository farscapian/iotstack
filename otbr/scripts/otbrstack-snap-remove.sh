#!/usr/bin/env bash
# otbrstack-snap-remove.sh
# Removes the local OTBR snap together with its data ('snap remove --purge',
# so no snapshot of the snap's data is kept) and the systemd drop-in that
# 'iotstack otbr snap start' installed for it.
# Run as normal user -- sudo is invoked only when needed for snap/systemd.
# Does not detach from the Thread network: stop the snap first (see
# otbrstack-snap-stop.sh); 'iotstack otbr snap purge' does both.

set -euo pipefail

SNAP_NAME="openthread-border-router"
DROPIN_DIR="${OTBR_AGENT_DROPIN_DIR:-/etc/systemd/system/snap.${SNAP_NAME}.otbr-agent.service.d}"
DROPIN_FILE="${DROPIN_DIR}/20-retry-forever.conf"

log()  { echo "[INFO]  $*"; }
warn() { echo "[WARN]  $*" >&2; }
die()  { echo "[ERROR] $*" >&2; exit 1; }

remove_snap() {
    if ! snap list "$SNAP_NAME" &>/dev/null; then
        log "OTBR snap not installed -- nothing to remove."
        return 0
    fi

    log "Removing OTBR snap and its data (snap remove --purge)..."
    sudo snap remove --purge "$SNAP_NAME"

    if snap list "$SNAP_NAME" &>/dev/null; then
        die "OTBR snap is still installed after 'snap remove --purge'."
    fi
    log "OTBR snap removed."
}

# The retry-forever drop-in belongs to the snap's otbr-agent unit, which no
# longer exists; leaving it would only clutter /etc/systemd/system.
remove_agent_dropin() {
    [[ -e "$DROPIN_FILE" || -d "$DROPIN_DIR" ]] || return 0

    log "Removing the otbr-agent systemd drop-in..."
    sudo rm -f "$DROPIN_FILE"
    sudo rmdir "$DROPIN_DIR" 2>/dev/null \
        || { [[ ! -d "$DROPIN_DIR" ]] || warn "Left $DROPIN_DIR in place (it holds other files)."; }
    sudo systemctl daemon-reload
}

main() {
    [[ "$EUID" -eq 0 ]] && die "Do not run as root. Run as your normal user -- sudo will be invoked as needed."
    command -v snap &>/dev/null || die "Required command not found: snap"

    remove_snap
    remove_agent_dropin
}

main "$@"
