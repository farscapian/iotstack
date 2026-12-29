#!/usr/bin/env bash
# home-assistant/entities.sh
# Home Assistant entity/registry steps for scripts/update_devices.sh.
# Sourced by update_devices.sh, whose log/ok/warn/dim helpers it uses.

_HA_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=home-assistant/credentials.sh
source "${_HA_DIR}/credentials.sh"

# -- Report discovered ESPHome config flows via WebSocket API ----------------
# Home Assistant exposes discovery flows over WebSocket (config_entries/flow/progress).
# Completing a config flow step is not available via the public WebSocket API, so this
# function only detects pending ESPHome discoveries and reports them.
auto_configure_discovered_esphome() {
  local ha_url="$1"
  local ha_token="$2"
  local api_key="$3"

  if [[ -z "$ha_url" || -z "$ha_token" || -z "$api_key" ]]; then
    return 0
  fi

  local ha_ws_script="${_HA_DIR}/ha_websocket.py"
  [[ -f "$ha_ws_script" ]] || return 0

  python3 - "$ha_url" "$ha_token" "$ha_ws_script" <<'PYEOF'
import json
import subprocess
import sys

ha_url = sys.argv[1].rstrip("/")
token = sys.argv[2]
ha_ws_script = sys.argv[3]


def ws_query(msg_type: str, data: dict | None = None):
    cmd = [
        sys.executable,
        ha_ws_script,
        "--ha-url",
        ha_url,
        "--ha-token",
        token,
        "query",
        "--type",
        msg_type,
        "--data",
        json.dumps(data or {}),
    ]
    result = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if result.returncode != 0:
        return None
    return json.loads(result.stdout)


flows = ws_query("config_entries/flow/progress")
if not flows:
    sys.exit(0)

for flow in flows:
    if flow.get("handler") != "esphome":
        continue
    title = flow.get("context", {}).get("title") or flow.get("flow_id", "unknown")
    print(f"Discovered ESPHome device pending in Home Assistant: {title}")
    print("  Complete in HA: Settings -> Devices & Services -> Discovered")

sys.exit(0)
PYEOF
}

# -- Verify entity ID consistency with device name ------------------------------
# Thin wrapper over ha_websocket.py's verify-entities: the actual WebSocket
# connect/auth/retry/lookup logic lives there (shared with recreate_entity_ids
# below and with iotstack.sh's finalize-esphome) instead of being duplicated
# here as its own standalone connection per call site.
verify_entity_id_consistency() {
  local ha_url="$1"
  local ha_token="$2"
  local yaml_file="$3"
  local hostnames="$4"  # space-separated list of device hostnames

  if [[ -z "$ha_url" || -z "$ha_token" || -z "$hostnames" || -z "$yaml_file" ]]; then
    return 0
  fi
  ensure_websocket_client || return 0

  local entity_slug friendly_name
  entity_slug=$(yaml_entity_slug_from_file "$yaml_file") || return 0
  friendly_name=$(yaml_friendly_name_from_file "$yaml_file") || friendly_name="$entity_slug"

  # Best-effort/cosmetic: a connection failure here must never abort the
  # caller under this script's `set -e` -- explicitly swallow a nonzero exit
  # rather than letting it propagate.
  python3 "${_HA_DIR}/ha_websocket.py" \
    --ha-url "$ha_url" --ha-token "$ha_token" \
    verify-entities --hostnames "$hostnames" \
    --entity-slug "$entity_slug" --friendly-name "$friendly_name" || true
}

# -- Recreate entity IDs for renamed devices --------------------------------
# Thin wrapper over ha_websocket.py's recreate-entities -- see
# verify_entity_id_consistency above.
recreate_entity_ids() {
  local ha_url="$1"
  local ha_token="$2"
  local hostnames="$3"  # space-separated list of device hostnames
  local yaml_file="${4:-}"  # optional: source of friendly_name for area-prefixed naming

  if [[ -z "$ha_url" || -z "$ha_token" || -z "$hostnames" ]]; then
    return 0
  fi
  ensure_websocket_client || return 0

  local friendly_name=""
  if [[ -n "$yaml_file" && -f "$yaml_file" ]]; then
    friendly_name=$(yaml_friendly_name_from_file "$yaml_file") || friendly_name=""
  fi

  ok "Updating device names and entity IDs..."
  # Best-effort/cosmetic: see the note in verify_entity_id_consistency above.
  python3 "${_HA_DIR}/ha_websocket.py" \
    --ha-url "$ha_url" --ha-token "$ha_token" \
    recreate-entities --hostnames "$hostnames" --friendly-name "$friendly_name" || true
}

# -- Compare devices registered in HA with $HOSTNAMES seen via mDNS ----------
# No-op when HA is not configured. Body is unindented because of its heredoc.
ha_registry_check() {
if [[ -n "$HA_URL" && -n "$HA_TOKEN" ]]; then
  log "Querying Home Assistant: ${HA_URL}..."
  HA_DEVICE_LIST=$(
    HA_URL="$HA_URL" HA_TOKEN="$HA_TOKEN" HOSTNAMES="$HOSTNAMES" \
    python3 - <<'PYEOF'
import json, os, sys, ssl, re
try:
    import websocket
except ImportError:
    sys.exit(0)

ha_url = os.environ['HA_URL'].rstrip('/')
token = os.environ['HA_TOKEN']
mdns_devices = os.environ['HOSTNAMES'].strip().split('\n')

# Connect to WebSocket
ws_url = ha_url.replace('http://', 'ws://').replace('https://', 'wss://') + '/api/websocket'
import warnings
warnings.filterwarnings('ignore')

try:
    ws = websocket.create_connection(
        ws_url,
        sslopt={"cert_reqs": ssl.CERT_NONE},
        timeout=10
    )
except Exception as e:
    sys.exit(0)

msg_id = 1

# Authenticate
try:
    init_msg = json.loads(ws.recv())
    if init_msg.get('type') != 'auth_required':
        ws.close()
        sys.exit(0)
    ws.send(json.dumps({'type': 'auth', 'access_token': token}))
    auth_result = json.loads(ws.recv())
    if auth_result.get('type') != 'auth_ok':
        ws.close()
        sys.exit(0)
except Exception:
    ws.close()
    sys.exit(0)

# Get device registry. The device's Label (name_by_user, falling back to the
# ESPHome-assigned name) reliably carries the mDNS hostname's MAC suffix even
# after entities have been renamed/customized, unlike entity_id -- matching on
# entity_id undercounts registered devices once a user has given entities
# friendly names that no longer contain the MAC.
try:
    msg_id += 1
    ws.send(json.dumps({'id': msg_id, 'type': 'config/device_registry/list'}))
    devices_msg = json.loads(ws.recv())
    if not devices_msg.get('success'):
        ws.close()
        sys.exit(0)
    all_devices = devices_msg.get('result', [])
except Exception:
    ws.close()
    sys.exit(0)

ws.close()

# Extract MAC suffixes from mDNS devices (last 6 hex chars, e.g., c6-wifi-bleproxy-0f4df4 -> 0f4df4)
mac_to_device = {}
for dev in mdns_devices:
    m = re.search(r'([0-9a-f]{6})$', dev, re.IGNORECASE)
    if m:
        mac = m.group(1).lower()
        mac_to_device[mac] = dev

# Find ESPHome-integrated devices whose Label (name_by_user or name) contains
# any of these MAC suffixes.
registered_devices = set()
for device in all_devices:
    identifiers = device.get('identifiers', [])
    is_esphome = any(
        isinstance(ident, (list, tuple)) and ident and str(ident[0]).lower() == 'esphome'
        for ident in identifiers
    )
    if not is_esphome:
        continue

    label = (device.get('name_by_user') or device.get('name') or '').lower()

    for mac, device_name in mac_to_device.items():
        if mac in label:
            registered_devices.add(device_name)
            break

for d in sorted(registered_devices):
    print(d)
PYEOF
  ) || { warn "Home Assistant query failed -- skipping registry check."; HA_DEVICE_LIST=""; }

  echo
  echo "========================================================"
  if [[ -z "$HA_DEVICE_LIST" ]]; then
    printf " %-22s  %s\n" "HA registered" "0 device(s)"
    printf " %-22s  %s\n" "Seen on network" "$(echo "$HOSTNAMES" | wc -l | tr -d ' ') device(s)"
    echo "========================================================"
    ok "No devices of this type registered in HA yet."
  else
    HA_COUNT=$(echo "$HA_DEVICE_LIST" | wc -l | tr -d ' ')
    MDNS_COUNT=$(echo "$HOSTNAMES"    | wc -l | tr -d ' ')

    OFFLINE=()
    while IFS= read -r ha_dev; do
      echo "$HOSTNAMES" | grep -qxF "$ha_dev" || OFFLINE+=("$ha_dev")
    done <<< "$HA_DEVICE_LIST"

    printf " %-22s  %s\n" "HA registered" "${HA_COUNT} device(s)"
    printf " %-22s  %s\n" "Seen on network" "${MDNS_COUNT} device(s)"
    echo "========================================================"
    if [[ ${#OFFLINE[@]} -gt 0 ]]; then
      warn "Registered in HA but not found on network (${#OFFLINE[@]}):"
      for d in "${OFFLINE[@]}"; do
        dim "    ${d}"
      done
    else
      ok "All ${HA_COUNT} Home Assistant-registered device(s) accounted for."
    fi
  fi
  echo
fi
}
