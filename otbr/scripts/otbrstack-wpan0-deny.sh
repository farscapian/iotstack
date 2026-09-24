#!/usr/bin/env bash
# otbrstack-wpan0-deny.sh
# Adds explicit ufw DENY rules that block all traffic in and out of the Thread
# interface (wpan0). Run as normal user -- sudo is invoked only for ufw.
#
# Usage: otbrstack-wpan0-deny.sh [apply]
#
# This is the only firewall change 'iotstack otbr' makes. It adds no allow
# rules of any kind; it only adds denies:
#   deny in  on wpan0            (traffic arriving from the mesh, to this host)
#   deny out on wpan0            (traffic from this host into the mesh)
#   route deny in  on wpan0      (forwarded traffic arriving from the mesh)
#   route deny out on wpan0      (forwarded traffic going into the mesh)
#
# Each run also removes the allow rules (and the ICMPv6 block in before6.rules)
# that earlier versions of iotstack added, so no iotstack allow outlives an
# upgrade. Rules are idempotent: re-running does not duplicate them.

set -euo pipefail

THREAD_IF="${THREAD_IF:-wpan0}"
UFW_BEFORE6="${UFW_BEFORE6:-/etc/ufw/before6.rules}"
UFW_TAG="iotstack otbr"

log()  { echo "[INFO]  $*"; }
warn() { echo "[WARN]  $*" >&2; }
die()  { echo "[ERROR] $*" >&2; exit 1; }

# Adds one deny rule at the top of its chain so no broader allow (e.g. SSH)
# can match first. 'ufw insert 1' fails on an empty rule list, so fall back to
# a plain add. Usage: _ufw_deny [route] <in|out>
_ufw_deny() {
    local route="" dir out
    if [[ "$1" == "route" ]]; then
        route="route"
        shift
    fi
    dir="$1"
    # shellcheck disable=SC2086  # $route is intentionally empty or one word
    out=$(sudo ufw $route insert 1 deny "$dir" on "$THREAD_IF" comment "${UFW_TAG}: deny ${route:+routed }${dir} ${THREAD_IF}" 2>&1) \
        || out=$(sudo ufw $route deny "$dir" on "$THREAD_IF" comment "${UFW_TAG}: deny ${route:+routed }${dir} ${THREAD_IF}" 2>&1) \
        || die "ufw ${route:+route }deny $dir on $THREAD_IF failed: $out"
}

# Deletes every allow rule earlier versions added: the ones tagged with a ufw
# comment (found via 'ufw show added', since 'ufw status' hides comments) and
# the untagged broad ones. ufw ignores deleting a missing rule.
_ufw_remove_legacy_allows() {
    local line
    local -a args
    while IFS= read -r line; do
        line=$(sed -E "s/ comment '[^']*'//" <<< "$line")
        read -ra args <<< "$line"
        if [[ "${args[1]:-}" == "route" ]]; then
            sudo ufw route delete "${args[@]:2}" &>/dev/null || warn "Could not delete old rule: $line"
        else
            sudo ufw delete "${args[@]:1}" &>/dev/null || warn "Could not delete old rule: $line"
        fi
    done < <(sudo ufw show added | grep -F "comment '${UFW_TAG}" | grep -E '^ufw (route )?allow ' || true)

    sudo ufw route delete allow in on "$THREAD_IF" &>/dev/null || true
    sudo ufw route delete allow out on "$THREAD_IF" &>/dev/null || true
    sudo ufw delete allow in on "$THREAD_IF" &>/dev/null || true
    sudo ufw delete allow 5353/udp &>/dev/null || true
}

# Drops the ICMPv6 accept block (and the older blanket accept) earlier versions
# wrote into before6.rules. Returns 0 if the file changed (caller reloads ufw),
# 1 if there was nothing to remove.
_ufw_remove_legacy_icmpv6() {
    local before6="$UFW_BEFORE6" tmp
    sudo test -f "$before6" || return 1
    tmp=$(mktemp)
    sudo cat "$before6" | awk '
        /^# OTBR ICMPv6/ { skip = 1; next }
        skip && /^-A ufw6-before-(input|forward) .*-p icmpv6/ { next }
        { skip = 0; print }
    ' > "$tmp"

    if sudo cmp -s "$tmp" "$before6"; then
        rm -f "$tmp"
        return 1
    fi
    if ! grep -q '^COMMIT$' "$tmp"; then
        rm -f "$tmp"
        die "Refusing to rewrite $before6: no COMMIT line left after removing the OTBR block."
    fi
    sudo cp "$tmp" "$before6"
    rm -f "$tmp"
    return 0
}

cmd_apply() {
    if ! command -v ufw &>/dev/null; then
        warn "ufw not found -- cannot add the $THREAD_IF deny rules. Install ufw and re-run."
        return 0
    fi

    log "Removing any allow rules earlier iotstack versions added..."
    _ufw_remove_legacy_allows
    if _ufw_remove_legacy_icmpv6; then
        log "Reloading UFW to drop the old ICMPv6 accept block..."
        sudo ufw reload >/dev/null || die "ufw reload failed"
    fi

    log "Denying all traffic in and out of $THREAD_IF..."
    _ufw_deny in
    _ufw_deny out
    _ufw_deny route in
    _ufw_deny route out

    if sudo ufw status | grep -q '^Status: inactive'; then
        warn "ufw is inactive -- the $THREAD_IF deny rules are stored but not enforced."
        warn "iotstack does not enable ufw (no allow rules, so enabling could cut off SSH)."
    fi
    log "$THREAD_IF deny rules in place."
}

usage() {
    cat << EOF
Usage: otbrstack-wpan0-deny.sh [apply]

  apply     Deny all traffic in and out of $THREAD_IF (default)
EOF
}

main() {
    [[ "$EUID" -eq 0 ]] && die "Do not run as root. Run as your normal user -- sudo will be invoked as needed."
    case "${1:-apply}" in
        apply) cmd_apply ;;
        -h|--help|help) usage ;;
        *) usage >&2; die "Unknown command: $1" ;;
    esac
}

main "$@"
