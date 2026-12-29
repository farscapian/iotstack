#!/usr/bin/env bash
# home-assistant/ha.sh
# Home Assistant integration for the iotstack CLI: setup preflight, area
# lookups, device registration and 'iotstack query'.
# Sourced by iotstack.sh -- do not execute directly.

_HA_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

# Batch HA registration: when set to 1, _ota_via_bootstrap defers Home
# Assistant registration/restart to IOTSTACK_PENDING_HA_HOSTNAMES instead of
# running it inline, so a loop that OTAs several devices in one command
# (iotstack update <role>, iotstack reassign, iotstack rotate-secrets) can run
# HA work only after every device in the batch has finished flashing --
# otherwise device 1's HA restart happens while devices 2..N are still mid-OTA.
IOTSTACK_DEFER_HA_REGISTRATION=0
declare -a IOTSTACK_PENDING_HA_HOSTNAMES=()

ha_preflight() {
  # Settle whether this environment uses Home Assistant and, if so, make sure
  # the URL/token work before any build/flash starts. Called from main().
  command -v pass &>/dev/null || err "pass is required but not installed"

  # shellcheck source=home-assistant/credentials.sh
  source "${_HA_DIR}/credentials.sh"

  # PERFORM_HA_DEVICE_REGISTRATION is the single answer to "does this setup
  # use Home Assistant at all" -- ask once, up front, only when .env doesn't
  # already have an explicit line for it (the shipped default in .env.example
  # already answers "no" for every fresh install). Check the file directly,
  # not the shell variable: config.sh defaults an unset var to 0, which would
  # otherwise be indistinguishable from an explicit prior "no" and skip the
  # prompt for everyone. Edit/remove the line in .env to be asked again.
  if [[ -n "${ENV_FILE:-}" ]] && ! grep -qE '^PERFORM_HA_DEVICE_REGISTRATION=' "$ENV_FILE" 2>/dev/null; then
    local answer
    answer="$(prompt_value "Do you want to integrate this device with Home Assistant? (y/n)" false)"
    if [[ "$answer" =~ ^[Yy] ]]; then
      PERFORM_HA_DEVICE_REGISTRATION=1
    else
      PERFORM_HA_DEVICE_REGISTRATION=0
    fi
    # .env files hold values only -- comments belong in .env.example. See
    # PERFORM_HA_DEVICE_REGISTRATION in .env.example for what this controls.
    echo "PERFORM_HA_DEVICE_REGISTRATION=${PERFORM_HA_DEVICE_REGISTRATION}" >> "$ENV_FILE"
    ok "Set PERFORM_HA_DEVICE_REGISTRATION=${PERFORM_HA_DEVICE_REGISTRATION} in $ENV_FILE"
    export PERFORM_HA_DEVICE_REGISTRATION
  fi

  if [[ "${PERFORM_HA_DEVICE_REGISTRATION:-0}" == "1" ]]; then
    # Prompts for token then URL (if unset) and live-tests the WebSocket
    # connection right here, reprompting for a bad URL/token in place --
    # fail fast, before any build/flash work starts, instead of surfacing a
    # raw connection error deep into the run once HA is actually used.
    ensure_ha_integration
  else
    HA_URL=""
    HA_TOKEN=""
    export HA_URL HA_TOKEN
  fi

  # Leave placeholders behind so the entries show up in `pass ls`/`pass edit`.
  local key path
  for key in ha_url ha_token; do
    path="$(iotstack_pass_common_path "$key")"
    pass show "$path" >/dev/null 2>&1 || store_pass_secret "$path" "$PLACEHOLDER_VALUE"
  done
}

_load_ha_credentials_optional() {
  # shellcheck source=home-assistant/credentials.sh
  source "${_HA_DIR}/credentials.sh"
  load_ha_credentials_optional
}

_require_websocat() {
  command -v websocat &>/dev/null && return 0
  warn "websocat not found (required for Home Assistant device/area lookups). Re-run setup.sh to install it."
  return 1
}

_ha_websocket_call_service() {
  local domain="$1"
  local service="$2"
  local target_json="$3"

  python3 "${_HA_DIR}/ha_websocket.py" \
    --ha-url "$HA_URL" \
    --ha-token "$HA_TOKEN" \
    call-service "$domain" "$service" \
    --target "$target_json" \
    >/dev/null 2>&1
}

# Query Home Assistant for device areas via WebSocket
# Returns a JSON object keyed by MAC suffix, hostname, and device name -> area name
get_ha_device_areas() {
  _load_ha_credentials_optional || return 1
  _require_websocat || return 1

  local ha_token="$HA_TOKEN"
  local ha_url="$HA_URL"

  # Convert HTTP/HTTPS to WS/WSS
  local ws_url="${ha_url//http:/ws:}"
  ws_url="${ws_url//https:/wss:}"
  ws_url="${ws_url}/api/websocket"

  # Query device registry and area registry via WebSocket (with timeout).
  # -B: the device registry is far larger than websocat's default 64KB buffer,
  # which would chop the reply into newline-separated chunks and break the JSON.
  timeout 10 bash -c "{
    echo '{\"type\": \"auth\", \"access_token\": \"'$ha_token'\"}'
    sleep 0.5
    echo '{\"id\": 1, \"type\": \"config/device_registry/list\"}'
    sleep 0.5
    echo '{\"id\": 2, \"type\": \"config/area_registry/list\"}'
    sleep 2
  } | websocat -B '$IOTSTACK_WEBSOCAT_BUFFER_BYTES' -n '$ws_url' 2>/dev/null" | jq -s '
    # Handle case where responses might not be in expected order
    map(select(.result != null)) |
    # Find device and area registries
    (map(select(.id == 1) | .result) | .[0] // []) as $devices |
    (map(select(.id == 2) | .result) | .[0] // []) as $areas |
    # Build area lookup map (area_id -> name)
    ($areas | map({(.area_id): .name}) | add // {}) as $area_map |
    # Only devices with an area contribute keys: a device without one would
    # otherwise map a shared name (e.g. the Music Assistant twin of a speaker)
    # to "-" and shadow the ESPHome device that does have an area.
    ($devices
      | map(select(.area_id != null and ($area_map[.area_id] != null)))
      | map(
          $area_map[.area_id] as $area |
          # ESPHome devices carry no identifiers; the MAC in .connections is the
          # only stable key, and HA names them "<Area> <Friendly Name>".
          ([.connections[]? | select(.[0] == "mac") | .[1] | ascii_downcase | gsub(":"; "")
            | select(length >= 6) | .[length - 6:]]) as $macs |
          ([.name, .name_by_user] | map(select(. != null and . != ""))) as $names |
          ($names | map(sub("[ -][0-9a-fA-F]{6}$"; ""))) as $name_bases |
          (($macs + $names + $name_bases) | map({(.): $area}) | add // {})
        )
      | add // {})
  ' 2>/dev/null || echo '{}'
}

_ota_via_bootstrap_register_ha() {
  # Run HA registration/restart for a just-OTA'd device now, or defer it to
  # IOTSTACK_PENDING_HA_HOSTNAMES for the caller's loop to flush once every
  # device in the batch is done -- see IOTSTACK_DEFER_HA_REGISTRATION above.
  local yaml_file="$1"
  local hostname="$2"
  if [[ "$IOTSTACK_DEFER_HA_REGISTRATION" == "1" ]]; then
    IOTSTACK_PENDING_HA_HOSTNAMES+=("$hostname")
    return 0
  fi
  _ha_after_production_online "$yaml_file" "$hostname"
}

_ota_via_bootstrap_flush_ha() {
  # Run deferred HA registration/restart for every device that finished OTA
  # in this batch. Call once after a multi-device loop over _ota_via_bootstrap
  # completes, with IOTSTACK_DEFER_HA_REGISTRATION set for that loop.
  local yaml_file="$1"
  local hostname
  for hostname in ${IOTSTACK_PENDING_HA_HOSTNAMES[@]+"${IOTSTACK_PENDING_HA_HOSTNAMES[@]}"}; do
    _ha_after_production_online "$yaml_file" "$hostname"
  done
  IOTSTACK_PENDING_HA_HOSTNAMES=()
}

_ha_after_production_online() {
  # Home Assistant work runs only after production firmware is online -- never
  # while the device is still advertising as bootstrap-*.
  local yaml_path="$1"
  local prod_hostname="$2"

  if [[ "${PERFORM_HA_DEVICE_REGISTRATION:-0}" == "1" ]]; then
    # Registration is mandatory: prompt for and verify HA URL/token instead of
    # silently skipping, so ha_token=CONFIGURE_ME triggers the token flow rather
    # than a no-op. ensure_ha_integration re-prompts on a rejected token and
    # aborts on unrecoverable failure -- correct when HA work is required.
    # shellcheck source=home-assistant/credentials.sh
    source "${_HA_DIR}/credentials.sh"
    ensure_ha_integration
  else
    # HA is an optional integration here; skip quietly when unconfigured.
    _load_ha_credentials_optional || return 0
    [[ -z "$HA_URL" || -z "$HA_TOKEN" ]] && return 0
  fi

  # HA registration failure is non-fatal (device is flashed and running).
  # _ha_register_esphome_device does registration, entity-ID recreation, and
  # consistency verification together (ha_websocket.py finalize-esphome) --
  # there is no separate ha-finalize step to run afterward. Always return 0 so
  # a failed/optional HA step never aborts the flash under set -e.
  _ha_register_esphome_device "$prod_hostname" "$yaml_path" || true
  return 0
}

_ha_register_esphome_device() {
  # Register production device in Home Assistant when PERFORM_HA_DEVICE_REGISTRATION=1.
  # Uses WebSocket API to find the zeroconf flow and the device api_encryption_key
  # (derived from pass + MAC) to complete the ESPHome config flow.
  #
  # Usage: _ha_register_esphome_device <hostname> <yaml_path>
  local hostname="$1"
  local yaml_path="$2"

  # shellcheck source=home-assistant/credentials.sh
  source "${_HA_DIR}/credentials.sh"
  # shellcheck source=scripts/yaml-info.sh
  source "${SCRIPT_DIR}/scripts/yaml-info.sh"

  if [[ "${PERFORM_HA_DEVICE_REGISTRATION:-0}" != "1" ]]; then
    return 0
  fi

  local mac role api_key_hex noise_psk_b64 friendly_name entity_slug
  mac=$(echo "$hostname" | grep -oE '[0-9a-f]{6}$' | tr '[:upper:]' '[:lower:]')
  role=$(_yaml_device_role "$yaml_path")
  if [[ -z "$mac" || -z "$role" ]]; then
    err "Cannot derive role/MAC for HA registration of $hostname"
  fi

  api_key_hex=$(_derive_device_api_encryption_key "$role" "$mac") || {
    err "API encryption key not found in pass for role: $role"
  }

  noise_psk_b64=$(python3 -c "import binascii,base64,sys; print(base64.b64encode(binascii.unhexlify(sys.argv[1])).decode())" "$api_key_hex")

  friendly_name=""
  entity_slug=""
  if [[ -f "$yaml_path" ]]; then
    friendly_name=$(yaml_friendly_name_from_file "$yaml_path") || friendly_name=""
    entity_slug=$(yaml_entity_slug_from_file "$yaml_path") || entity_slug=""
  fi

  info "Registering $hostname in Home Assistant (PERFORM_HA_DEVICE_REGISTRATION=1)..."
  # finalize-esphome does registration/reconfigure, entity-ID recreation, AND
  # consistency verification over one shared WebSocket connection, opened
  # before HA reloads the config entry -- a fresh connection made right after
  # that reload starts (the old separate register-esphome + update_devices.sh
  # recreate_entity_ids/verify_entity_id_consistency calls) was observed being
  # refused for 20+ seconds while the reload was in flight.
  local reg_out reg_rc=0
  reg_out=$(python3 "${_HA_DIR}/ha_websocket.py" \
      --ha-url "$HA_URL" \
      --ha-token "$HA_TOKEN" \
      finalize-esphome \
      --hostname "$hostname" \
      --noise-psk "$noise_psk_b64" \
      --friendly-name "$friendly_name" \
      --entity-slug "$entity_slug" \
      --role "$role" 2>&1) || reg_rc=$?
  if [[ $reg_rc -eq 0 ]]; then
    ha_ws_print_result_lines "$reg_out"
    return 0
  fi

  # Log the failure reason into the session log (ha_websocket.py prints a clean
  # one-line "[error] ..." on failure) rather than only echoing to the console, so
  # the log shows WHY registration did not complete.
  if [[ -n "$reg_out" ]]; then
    while IFS= read -r _reg_line; do
      [[ -n "$_reg_line" ]] && warn "  ${_reg_line}"
    done <<< "$reg_out"
  fi
  # Registration failing is not fatal to the flash: the device is already
  # flashed, running, and reachable -- only the optional HA auto-registration did
  # not complete (e.g. a Thread device whose SRP service has not propagated to HA
  # yet). Warn instead of err/exit so the flash finishes cleanly; the human can
  # finish from the HA dashboard.
  if invalidate_ha_token_if_auth_failure "$reg_out"; then
    warn "Home Assistant access token is invalid -- $(iotstack_pass_common_path ha_token) reset to CONFIGURE_ME. Configure a new token and re-run to register $hostname."
    return 1
  fi
  warn "Home Assistant registration for $hostname did not complete -- finish manually: ${HA_URL}/config/integrations/dashboard"
  return 1
}

cmd_query() {
  # Handle help request
  if [[ "${1:-}" == "help" ]]; then
    help_query
    return 0
  fi

  # Query Home Assistant device/entity registry via WebSocket
  local query_script="${_HA_DIR}/ha-websocket-query.sh"

  if [[ ! -f "$query_script" ]]; then
    err "Query script not found: $query_script"
  fi

  # Delegate to WebSocket query script (with env vars already set)
  "$query_script" "$@"
}
