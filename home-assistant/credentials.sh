#!/usr/bin/env bash
# home-assistant/credentials.sh
# Home Assistant credentials (ha_url/ha_token in pass) and connection checks.
#
# Source this script to use its functions, or invoke directly:
#   ./credentials.sh --ha        prompt for URL/token if missing; test access
#   ./credentials.sh --load-ha   load from pass without prompting
#
# Exports: HA_URL, HA_TOKEN

set -euo pipefail

_HA_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# Generic pass/prompt helpers (_ies_*, ensure_pass_secret, is_unconfigured, ...).
# shellcheck source=scripts/ensure-integration-secrets.sh
source "${_HA_DIR}/../scripts/ensure-integration-secrets.sh"

is_ha_token_auth_failure() {
  # True when HA rejected the long-lived access token (not a network/URL failure).
  local output="$1"
  grep -qiE 'Home Assistant authentication failed|invalid access token|invalid auth' <<<"$output"
}

invalidate_ha_token() {
  if ! command -v pass &>/dev/null; then
    _ies_warn "pass not available; cannot invalidate Home Assistant token in pass store"
    HA_TOKEN=""
    export HA_TOKEN
    return 0
  fi
  local ha_token_path
  ha_token_path="$(iotstack_pass_common_path ha_token)"
  store_pass_secret "$ha_token_path" "$PLACEHOLDER_VALUE"
  HA_TOKEN=""
  export HA_TOKEN
  _ies_info "Invalidated ${ha_token_path} in pass (set to ${PLACEHOLDER_VALUE})"
}

invalidate_ha_token_if_auth_failure() {
  # If $1 (a failed command's output) shows Home Assistant rejected the token,
  # invalidate the stored token and return 0; otherwise leave it and return 1.
  # Lets callers reset a bad token while keeping a network/timeout failure benign.
  local output="${1:-}"
  is_ha_token_auth_failure "$output" || return 1
  invalidate_ha_token
  return 0
}

verify_ha_websocket_or_reprompt() {
  # Verify HA WebSocket auth with the current $HA_URL/$HA_TOKEN. On a rejected
  # token, invalidate the stored one and prompt for a new token in-place. On a
  # connection failure (unreachable host, DNS typo, etc.), invalidate the
  # stored URL and prompt for a corrected one in-place -- a bad URL is at
  # least as likely to be a typo as a bad token, so both should be
  # recoverable without aborting setup. Only a missing dependency still
  # aborts, since no amount of re-prompting fixes that. On success, $HA_URL
  # and $HA_TOKEN hold the working values and are exported.
  local max_attempts="${1:-3}"
  local attempt=1
  local test_output=""

  while true; do
    local resolved
    if resolved="$(resolve_ha_url_scheme "$HA_URL")" && [[ -n "$resolved" && "$resolved" != "$HA_URL" ]]; then
      _ies_info_v "Resolved ${HA_URL} -> ${resolved} (redirect)"
      HA_URL="$resolved"
      store_pass_secret "$(iotstack_pass_common_path ha_url)" "$(strip_ha_url_scheme "$HA_URL")"
      export HA_URL
    fi
    _ies_info_v "Testing Home Assistant WebSocket connection to ${HA_URL}..."
    if test_output="$(test_ha_websocket "$HA_URL" "$HA_TOKEN" 2>&1)"; then
      _ies_ok_v "Home Assistant connection verified (${test_output})"
      export HA_URL HA_TOKEN
      return 0
    fi

    echo "$test_output" >&2
    if grep -qi "websocket-client is required" <<<"$test_output"; then
      _ies_err "Home Assistant WebSocket dependency missing (see above)"
    fi

    if (( attempt >= max_attempts )); then
      _ies_err "Could not verify Home Assistant connection after ${max_attempts} attempt(s). Check URL, token, and network access."
    fi

    if is_ha_token_auth_failure "$test_output"; then
      # Rejected token: drop it from the store, then ask for a replacement.
      invalidate_ha_token
      _ies_warn "Home Assistant rejected the access token (attempt ${attempt}/${max_attempts}); enter a new long-lived access token."
      HA_TOKEN="$(ensure_pass_secret \
        "ha_token" \
        "Home Assistant long-lived access token" \
        "true" \
        "true")"
      export HA_TOKEN
    else
      # Could not reach the host at all: most likely a typo'd URL. Drop it
      # from the store, then ask for a corrected one.
      store_pass_secret "$(iotstack_pass_common_path ha_url)" "$PLACEHOLDER_VALUE"
      _ies_warn "Could not reach Home Assistant at ${HA_URL} (attempt ${attempt}/${max_attempts}); enter a corrected URL."
      HA_URL="$(ensure_pass_secret \
        "ha_url" \
        "Home Assistant URL (e.g. homeassistant.ancapistan.io:8123)" \
        "false" \
        "true" \
        "_ha_url_for_storage")"
      HA_URL="$(normalize_ha_url "$HA_URL")"
      validate_ha_url "$HA_URL"
      export HA_URL
    fi
    attempt=$((attempt + 1))
  done
}

strip_ha_url_scheme() {
  # Bare FQDN:port only -- what actually gets persisted to pass. The
  # scheme is a runtime concern (see normalize_ha_url/resolve_ha_url_scheme)
  # and is never stored, so a later http->https migration on the HA side
  # doesn't leave a stale scheme baked into the credential.
  local url="$1"
  url="${url#http://}"
  url="${url#https://}"
  printf '%s' "$url"
}

normalize_ha_url() {
  local url="$1"
  url="$(printf '%s' "$url" | xargs)"
  url="${url%/}"

  # The prompt only ever asks for bare host:port (e.g. homeassistant.ancapistan.io:8123).
  # Don't guess http vs https from the hostname -- strip whatever scheme the
  # user typed and always start on http://. The real scheme is discovered
  # empirically by resolve_ha_url_scheme() following redirects when the
  # connection is actually tested, not assumed here.
  url="${url#http://}"
  url="${url#https://}"
  url="http://${url}"

  # Base URL only -- strip any path the user may have pasted.
  if [[ "$url" =~ ^(https?://[^/?#]+) ]]; then
    url="${BASH_REMATCH[1]}"
  fi

  printf '%s' "$url"
}

resolve_ha_url_scheme() {
  # Probe a base URL with a plain HTTP request, following any redirects,
  # and print the scheme+host:port it lands on. A Home Assistant instance
  # behind a TLS-terminating reverse proxy commonly redirects a plain
  # http:// request straight to https:// on the same host -- this finds
  # that empirically instead of guessing from the hostname. If nothing
  # answers on http at all (e.g. HA's own SSL is configured directly on
  # the port, with no plain-http listener), fall back to probing https
  # directly. -k: this step is only for locating the right scheme/host,
  # not for validating certificate trust -- the actual WebSocket
  # connection is still made (and TLS handled) afterward.
  local base_url="$1"
  local host_port="${base_url#*://}"
  local effective rc=0

  effective="$(curl -s -o /dev/null -w '%{url_effective}' -L -k \
      --max-redirs 10 --connect-timeout 5 --max-time 10 \
      "http://${host_port}" 2>/dev/null)" || rc=$?
  if [[ $rc -ne 0 || -z "$effective" ]]; then
    rc=0
    effective="$(curl -s -o /dev/null -w '%{url_effective}' -L -k \
        --max-redirs 10 --connect-timeout 5 --max-time 10 \
        "https://${host_port}" 2>/dev/null)" || rc=$?
  fi
  [[ $rc -eq 0 && "$effective" =~ ^(https?://[^/?#]+) ]] || return 1
  printf '%s' "${BASH_REMATCH[1]}"
}

validate_ha_url() {
  local url="$1"
  if [[ ! "$url" =~ ^https?://[^/[:space:]]+ ]]; then
    _ies_err "Invalid Home Assistant URL: $url (expected host:8123 or http(s)://host:8123)"
  fi
}

ha_url_to_ws_url() {
  local ha_url="$1"
  local ws_url="${ha_url//http:\/\//ws://}"
  ws_url="${ws_url//https:\/\//wss://}"
  printf '%s/api/websocket' "$ws_url"
}

_ha_url_for_storage() {
  # ensure_pass_secret filter: validate what the user typed, store host:port.
  local url
  url="$(normalize_ha_url "$1")"
  validate_ha_url "$url"
  strip_ha_url_scheme "$url"
}

ensure_websocket_client() {
  if python3 -c "import websocket" 2>/dev/null; then
    return 0
  fi

  _ies_err "python3 websocket-client is required for Home Assistant integration. Re-run setup.sh to install it."
}

ha_ws_print_result_lines() {
  # Route each line of a ha_websocket.py subcommand's combined stdout+stderr
  # through the caller's own ok/warn/info logging, so the several call sites
  # that run one of these subcommands (finalize-esphome, recreate-entities,
  # verify-entities) don't each duplicate this same classify-by-prefix loop.
  local output="$1"
  local line
  while IFS= read -r line; do
    case "$line" in
      '') ;;
      '[OK]'*)    ok   "${line#"[OK] "}" ;;
      WARNING:*)  warn "  ${line#"WARNING: "}" ;;
      '[warn]'*)  warn "  ${line#"[warn] "}" ;;
      '[error]'*) warn "  ${line#"[error] "}" ;;
      *)          info "  ${line}" ;;
    esac
  done <<< "$output"
}

test_ha_websocket() {
  local ha_url="$1"
  local ha_token="$2"
  ensure_websocket_client
  python3 "${_HA_DIR}/ha_websocket.py" \
    --ha-url "$ha_url" \
    --ha-token "$ha_token" \
    auth-test
}

ha_websocket_query() {
  local msg_type="$1"
  local extra_data="${2:-{}}"
  python3 "${_HA_DIR}/ha_websocket.py" \
    --ha-url "$HA_URL" \
    --ha-token "$HA_TOKEN" \
    query --type "$msg_type" --data "$extra_data"
}

ha_websocket_call_service() {
  local domain="$1"
  local service="$2"
  local service_data="${3:-{}}"
  local target="${4:-}"
  local args=(
    --ha-url "$HA_URL"
    --ha-token "$HA_TOKEN"
    call-service "$domain" "$service"
    --data "$service_data"
  )
  if [[ -n "$target" ]]; then
    args+=(--target "$target")
  fi
  python3 "${_HA_DIR}/ha_websocket.py" "${args[@]}"
}

load_ha_credentials_from_pass() {
  # Read ha_url/ha_token from pass into $HA_URL/$HA_TOKEN (exported), never
  # prompting and never consulting PERFORM_HA_DEVICE_REGISTRATION. Returns 0
  # only when BOTH hold a real value (not empty, not CONFIGURE_ME); a missing
  # one is left as "". For callers that act on whatever is on file rather
  # than on the device-registration opt-in (e.g. the otbr Thread dataset
  # check).
  HA_URL="$(iotstack_pass_common_read "ha_url")" || HA_URL=""
  HA_TOKEN="$(iotstack_pass_common_read "ha_token")" || HA_TOKEN=""

  if is_unconfigured "$HA_URL"; then
    HA_URL=""
  else
    HA_URL="$(normalize_ha_url "$HA_URL")"
    # normalize_ha_url always starts on http:// (the scheme is never
    # persisted -- see strip_ha_url_scheme). Probe for the real scheme the
    # same way setup does; a TLS-terminating reverse proxy that only
    # answers on https would otherwise silently fail every ws:// call
    # this credential is used for (HA area lookups, entity registration,
    # rotate-secrets), leaving e.g. the devices table's "HA area" column
    # blank with no error.
    local resolved_url
    if resolved_url="$(resolve_ha_url_scheme "$HA_URL")" && [[ -n "$resolved_url" ]]; then
      HA_URL="$resolved_url"
    fi
  fi

  if is_unconfigured "$HA_TOKEN"; then
    HA_TOKEN=""
  fi

  export HA_URL HA_TOKEN

  [[ -n "$HA_URL" && -n "$HA_TOKEN" ]]
}

load_ha_credentials_optional() {
  # PERFORM_HA_DEVICE_REGISTRATION=0 (the default, and what "no" to the
  # verify_common_pass_secrets prompt writes to .env) is authoritative:
  # don't let a stale ha_url/ha_token left over from before the user opted
  # out get picked up by a later best-effort HA step in the same run
  # (device registration, entity ID recreation, etc.).
  if [[ "${PERFORM_HA_DEVICE_REGISTRATION:-0}" != "1" ]]; then
    HA_URL=""
    HA_TOKEN=""
    export HA_URL HA_TOKEN
    return 1
  fi

  if load_ha_credentials_from_pass; then
    return 0
  fi

  # Registration is on and exactly one of the two credentials is on file --
  # a broken/partial setup, not a deliberate opt-out (that's the branch
  # above, which clears both and returns before reaching here). The
  # mandatory path (ensure_ha_integration, run once per iotstack
  # invocation ahead of these best-effort lookups) is what normally fixes
  # this by prompting; if a caller still finds it broken, say so once
  # instead of silently skipping the way a genuine opt-out would.
  if [[ -z "${_IOTSTACK_HA_PARTIAL_WARNED:-}" && ( -n "$HA_URL" || -n "$HA_TOKEN" ) ]]; then
    _IOTSTACK_HA_PARTIAL_WARNED=1
    if [[ -z "$HA_URL" ]]; then
      _ies_warn "PERFORM_HA_DEVICE_REGISTRATION=1 and ha_token is set, but ha_url is missing -- skipping this HA step. Run 'pass insert iotstack/default/common/ha_url' or re-run flash to be prompted."
    else
      _ies_warn "PERFORM_HA_DEVICE_REGISTRATION=1 and ha_url is set, but ha_token is missing -- skipping this HA step. Run 'pass insert iotstack/default/common/ha_token' or re-run flash to be prompted."
    fi
  fi

  return 1
}

ensure_ha_integration() {
  local skip_test="${1:-false}"

  command -v pass &>/dev/null || _ies_err "pass is required but not installed"

  # Token first: verify_ha_websocket_or_reprompt below needs a token on hand
  # to actually test the connection as soon as the URL is entered.
  HA_TOKEN="$(ensure_pass_secret \
    "ha_token" \
    "Home Assistant long-lived access token" \
    "true" \
    "true")"
  HA_URL="$(ensure_pass_secret \
    "ha_url" \
    "Home Assistant URL (e.g. homeassistant.ancapistan.io:8123)" \
    "false" \
    "true" \
    "_ha_url_for_storage")"

  HA_URL="$(normalize_ha_url "$HA_URL")"
  validate_ha_url "$HA_URL"

  if [[ "$skip_test" != "true" ]]; then
    verify_ha_websocket_or_reprompt
  fi

  export HA_URL HA_TOKEN
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  case "${1:-}" in
    --ha)      ensure_ha_integration ;;
    --load-ha) load_ha_credentials_optional ;;
    *)         echo "Usage: $(basename "$0") --ha | --load-ha" >&2; exit 1 ;;
  esac
fi
