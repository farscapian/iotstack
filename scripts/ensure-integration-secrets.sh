#!/usr/bin/env bash
# ensure-integration-secrets.sh
# Generic helpers to prompt for, validate, and store pass credentials, plus the
# Thread TLV. Contains no Home Assistant code: that lives in
# home-assistant/credentials.sh, which builds on this file.
#
# Source this script to use its functions, or invoke directly:
#   ./ensure-integration-secrets.sh --thread
#   ./ensure-integration-secrets.sh --thread-optional
#
# Exports: THREAD_TLV (when applicable)

set -euo pipefail

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/config.sh
source "${_SCRIPT_DIR}/config.sh"

PLACEHOLDER_VALUE="CONFIGURE_ME"

# Avoid re-defining helpers when sourced multiple times.
if [[ -z "${_IOTSTACK_ENSURE_SECRETS_LOADED:-}" ]]; then
  _IOTSTACK_ENSURE_SECRETS_LOADED=1

  RED=$'\033[0;31m'
  GRN=$'\033[0;32m'
  YLW=$'\033[0;33m'
  BLU=$'\033[0;34m'
  RST=$'\033[0m'

  # Namespaced so sourcing from iotstack.sh does not clobber its logging helpers.
  #
  # _ies_log mirrors each line into the session log. Without it these helpers echo
  # only to the terminal, so whole credential flows (token prompts, connection
  # tests, invalidation) left no trace in
  # the session log and carried no timestamp. _iotstack_log_plain writes the
  # timestamped log line only (console output stays the echo below), and is absent
  # when this script runs standalone, hence the guard.
  _ies_log() {
    local tag="$1"
    shift
    declare -F _iotstack_log_plain &>/dev/null || return 0
    _iotstack_log_plain "$tag" "$@"
  }
  _ies_err()  { _ies_log "ERROR" "$*"; echo -e "${RED}[ERROR]${RST} $*" >&2; exit 1; }
  _ies_ok()   { _ies_log "OK"    "$*"; echo -e "${GRN}[OK]${RST} $*" >&2; }
  _ies_info() { _ies_log "INFO"  "$*"; echo -e "${BLU}[INFO]${RST} $*" >&2; }
  _ies_warn() { _ies_log "WARN"  "$*"; echo -e "${YLW}[WARN]${RST} $*" >&2; }

  # Same as _ies_info/_ies_ok, but only echoed to the terminal when --verbose
  # is set -- the session log still gets the line unconditionally. Used for
  # routine "everything is fine" status (URL redirect resolution, connection
  # test start/success) that would otherwise print ahead of every
  # subcommand's own output on every run, verbose or not.
  _ies_info_v() { _ies_log "INFO" "$*"; [[ "${VERBOSE:-0}" -eq 1 ]] && echo -e "${BLU}[INFO]${RST} $*" >&2; return 0; }
  _ies_ok_v()   { _ies_log "OK"   "$*"; [[ "${VERBOSE:-0}" -eq 1 ]] && echo -e "${GRN}[OK]${RST} $*" >&2; return 0; }

  is_unconfigured() {
    local value="${1:-}"
    value="$(printf '%s' "$value" | xargs)"
    [[ -z "$value" || "$value" == "$PLACEHOLDER_VALUE" ]]
  }

  get_pass_secret() {
    pass show "$1" 2>/dev/null | head -n1 || true
  }

  store_pass_secret() {
    local pass_path="$1"
    local value="$2"
    { echo "$value"; echo "$value"; } | pass insert -f "$pass_path" >/dev/null 2>&1 \
      || _ies_err "Failed to store credential in pass: $pass_path"
  }

  prompt_value() {
    local prompt_text="$1"
    local is_secret="${2:-false}"
    local value=""
    local rc=0

    # Record that a prompt happened (never the value) -- an interactive prompt is
    # otherwise invisible in the session log, which is what made a double-prompt
    # impossible to diagnose after the fact.
    _ies_log "INFO" "Prompting for credential: ${prompt_text}"

    echo "" >&2
    echo -ne "${YLW}[PROMPT]${RST} ${prompt_text}: " >&2
    if [[ "$is_secret" == "true" ]]; then
      read -rs value </dev/tty 2>/dev/null && rc=0 || rc=$?
      echo >&2
    else
      read -r value </dev/tty 2>/dev/null && rc=0 || rc=$?
    fi
    # rc is 0 whenever /dev/tty was readable, even for a blank Enter -- read
    # only fails (rc != 0) when there is no controlling terminal to read from
    # at all. Callers use this to tell "user submitted nothing" (retry) apart
    # from "can't prompt here" (fail fast) instead of treating both the same.
    printf '%s' "$value" | xargs
    return "$rc"
  }

  ensure_pass_secret() {
    # $1 is the bare common-secret key (e.g. "wifi_ssid"), not a full pass path --
    # the env-scoped path is built internally so every caller automatically
    # stays scoped to the active -env= environment.
    # $5 (optional) names a function that validates/normalizes a newly entered
    # value; what it prints is what gets stored.
    local key="$1"
    local prompt_text="$2"
    local is_secret="${3:-false}"
    local required="${4:-true}"
    local filter_fn="${5:-}"

    local pass_path
    pass_path="$(iotstack_pass_common_path "$key")"

    local value
    value="$(iotstack_pass_common_read "$key")" || value=""

    if is_unconfigured "$value"; then
      local attempt=1
      local max_attempts=3
      local rc=0
      while :; do
        value="$(prompt_value "$prompt_text" "$is_secret")"
        rc=$?
        if [[ $rc -ne 0 ]]; then
          _ies_err "Credential required: $pass_path (no controlling terminal available to prompt for it)"
        fi
        if [[ -n "$value" ]]; then
          break
        fi
        if [[ "$required" != "true" ]]; then
          echo ""
          return 0
        fi
        if (( attempt >= max_attempts )); then
          _ies_err "Credential required: $pass_path (left blank after ${max_attempts} attempts)"
        fi
        attempt=$((attempt + 1))
        _ies_warn "Value cannot be blank -- try again (attempt ${attempt}/${max_attempts})"
      done
      if [[ -n "$filter_fn" ]]; then
        value="$("$filter_fn" "$value")" || return 1
      fi
      store_pass_secret "$pass_path" "$value"
      _ies_info "Stored credential: $pass_path"
    fi

    echo "$value"
  }

  ensure_thread_tlv() {
    local optional="${1:-false}"
    local required="true"
    local prompt="Thread operational dataset TLV (hex string from HA Settings -> Thread)"

    if [[ "$optional" == "true" ]]; then
      required="false"
      prompt="Thread operational dataset TLV (optional, press Enter to skip)"
    fi

    command -v pass &>/dev/null || _ies_err "pass is required but not installed"

    THREAD_TLV="$(ensure_pass_secret \
      "thread_tlv" \
      "$prompt" \
      "true" \
      "$required")"

    if [[ "$optional" != "true" && -z "$THREAD_TLV" ]]; then
      _ies_err "Thread TLV is required"
    fi

    export THREAD_TLV
  }
fi

_ies_usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Ensure the Thread TLV is configured in pass.

Options:
  --thread           Prompt for Thread TLV if missing (required)
  --thread-optional  Prompt for Thread TLV; allow skip
  -h, --help         Show this help
EOF
}

_ies_main() {
  local mode=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --thread)          mode="required" ;;
      --thread-optional) [[ -n "$mode" ]] || mode="optional" ;;
      -h|--help)         _ies_usage; return 0 ;;
      *)                 _ies_err "Unknown option: $1" ;;
    esac
    shift
  done

  case "$mode" in
    required) ensure_thread_tlv "false" ;;
    optional) ensure_thread_tlv "true" ;;
    *)        _ies_usage >&2; return 1 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  _ies_main "$@"
fi
