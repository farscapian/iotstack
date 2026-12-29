#!/bin/bash
# setup.sh -- Add iotstack command to PATH
# This script sets up the iotstack CLI tool so you can run 'iotstack' from anywhere
#
# Can be executed or sourced:
#   ./setup.sh                  # Run setup
#   source setup.sh             # Just set environment variables

# Detect if being sourced or executed
_sourced=0
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  _sourced=1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source centralized configuration (resolves IOTSTACK_HOME, GNUPG_HOME,
# PASS_STORE_DIR, ENV_FILE and loads ~/.iotstack/environments/default.env)
# shellcheck source=scripts/config.sh
source "${SCRIPT_DIR}/scripts/config.sh"

# Early exit if sourced - config.sh (above) already exported GNUPGHOME/PASSWORD_STORE_DIR
if [[ $_sourced -eq 1 ]]; then
  return 0
fi

set -euo pipefail

IOTSTACK_SCRIPT="${SCRIPT_DIR}/iotstack.sh"
LOCAL_BIN="${HOME}/.local/bin"
IOTSTACK_LINK="${LOCAL_BIN}/iotstack"
BASHRC="${HOME}/.bashrc"

# Colors
RED='\033[0;31m'
GRN='\033[0;32m'
YLW='\033[0;33m'
RST='\033[0m'

err()  { echo -e "${RED}[ERROR]${RST} $*" >&2; exit 1; }
ok()   { echo -e "${GRN}[OK]${RST} $*"; }
warn() { echo -e "${YLW}[WARN]${RST} $*"; }
dim()  { echo -e "${YLW}$*${RST}"; }

# confirm_install PROMPT
# Explicit opt-in gate for every install. Returns 0 only when the user types
# y/yes; empty input, anything else, or no stdin (EOF / non-interactive) all
# count as "no". Nothing is ever installed by default.
confirm_install() {
  local reply
  read -r -p "$1 (y/N) " reply || { echo; return 1; }
  [[ $reply =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ensure_group_member GROUP REASON
# The ONLY place iotstack changes group membership. Every other script must
# only check membership and tell the user to run ./setup.sh -- never call
# usermod/gpasswd/adduser itself.
ensure_group_member() {
  local group="$1" reason="$2"

  if ! getent group "$group" &>/dev/null; then
    warn "Group '$group' does not exist on this system -- skipping ($reason)"
    return 0
  fi

  # `id -nG USER` reads the user database, so it sees membership that was
  # added but is not yet active in the current login session.
  if id -nG "$USER" | tr ' ' '\n' | grep -qx "$group"; then
    ok "User $USER is already a member of the $group group"
    return 0
  fi

  warn "User $USER is not a member of the $group group ($reason)"
  read -p "Add $USER to the $group group now? (y/N) " -n 1 -r
  echo
  if [[ $REPLY =~ ^[Yy]$ ]]; then
    sudo usermod -aG "$group" "$USER"
    ok "Added $USER to the $group group"
    warn "Log out and back in (or run: newgrp $group) for the group change to take effect"
  else
    dim "Skipping -- re-run ./setup.sh, or run manually:"
    echo "  sudo usermod -aG $group \$USER"
  fi
}

# Verify iotstack.sh exists
if [[ ! -f "$IOTSTACK_SCRIPT" ]]; then
  err "iotstack.sh not found at $IOTSTACK_SCRIPT"
fi

if [[ ! -x "$IOTSTACK_SCRIPT" ]]; then
  err "iotstack.sh is not executable. Run: chmod +x $IOTSTACK_SCRIPT"
fi

# -- Dialout Group Membership (required for /dev/ttyACM* access) -----------
echo
echo "========================================================"
echo "Checking dialout group membership"
echo "========================================================"
echo

ensure_group_member dialout "required for /dev/ttyACM* access (flashing, 'iotstack otbr snap')"

# -- avahi-utils (mDNS discovery CLI) ---------------------------------------
echo
echo "========================================================"
echo "Checking avahi-utils (mDNS discovery)"
echo "========================================================"
echo

# iotstack discovers devices (bootstrap and production) via avahi-browse.
# avahi-daemon (the mDNS service) is a separate package from avahi-utils (the
# CLI tools) and does not pull it in as a dependency, so a host can have
# working mDNS with no avahi-browse binary at all. Every call site redirects
# its stderr and swallows a nonzero exit, so a missing binary looks exactly
# like "no devices found yet" instead of failing loudly -- install it here so
# that never happens.
if command -v avahi-browse &>/dev/null; then
  ok "avahi-browse is already installed"
else
  warn "avahi-browse not found (required for iotstack device discovery)"
  if ! command -v apt &>/dev/null; then
    err "Could not install avahi-utils automatically. Please install manually:\n  Ubuntu/Debian: sudo apt install avahi-utils"
  elif confirm_install "Install avahi-utils via apt?"; then
    sudo apt update && sudo apt install -y avahi-utils
    ok "Installed avahi-utils"
  else
    warn "Skipping avahi-utils -- device discovery will find nothing until it is installed:"
    echo "  sudo apt install avahi-utils"
  fi
fi

# -- ESPHome Installation ---------------------------------------------------
echo
echo "========================================================"
echo "ESPHome"
echo "========================================================"
echo

ESPHOME_HOME="${HOME}/.local/esphome"
ESPHOME_VENV="${ESPHOME_HOME}/venv"
ESPHOME_BIN="${ESPHOME_VENV}/bin/esphome"

install_esphome() {
  if ! command -v python3 &>/dev/null; then
    err "python3 is required to install esphome"
  fi

  if [[ ! -x "${ESPHOME_VENV}/bin/python3" ]]; then
    # python3 -m venv exits non-zero (under set -e, kills the script) when
    # ensurepip fails, even though it still creates bin/python3. Don't let
    # that failure escape here -- the pip check below detects and recovers.
    python3 -m venv "$ESPHOME_VENV" || true
    ok "Created esphome virtualenv: $ESPHOME_VENV"
  fi

  # python3 -m venv can produce a venv with no pip if the distro's venv
  # package (e.g. python3.14-venv) isn't installed. Detect and fix that.
  if [[ ! -x "${ESPHOME_VENV}/bin/pip" ]]; then
    warn "esphome venv is missing pip -- ensurepip was unavailable"
    local py_venv_pkg
    py_venv_pkg="python$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')-venv"
    if command -v apt &>/dev/null && confirm_install "Install ${py_venv_pkg} via apt?"; then
      sudo apt update && sudo apt install -y "$py_venv_pkg"
      rm -rf "$ESPHOME_VENV"
      python3 -m venv "$ESPHOME_VENV"
      ok "Recreated esphome virtualenv: $ESPHOME_VENV"
    fi
    if [[ ! -x "${ESPHOME_VENV}/bin/pip" ]]; then
      err "esphome venv has no pip. Install manually: sudo apt install ${py_venv_pkg}"
    fi
  fi

  "${ESPHOME_VENV}/bin/pip" install --upgrade pip >/dev/null
  "${ESPHOME_VENV}/bin/pip" install --upgrade esphome

  local esphome_version
  esphome_version=$("$ESPHOME_BIN" version 2>/dev/null | head -1 || echo "unknown")
  ok "Installed esphome: ${esphome_version}"

  # esp-idf-nvs-partition-gen: standalone PyPI package (not part of the esphome
  # dependency tree). write-nvs-secrets.sh needs it to build the NVS partition
  # it writes to devices over USB. Installed here, into the same venv esptool
  # already lives in, so NVS writes work without ever needing the separate
  # ESP-IDF toolchain download (idf_tools.py, python_env under ~/.espressif) --
  # that download only happens on a real (non-cached) ESP-IDF compile and
  # requires its own internet access at that time.
  "${ESPHOME_VENV}/bin/pip" install --upgrade esp-idf-nvs-partition-gen >/dev/null
  ok "Installed esp-idf-nvs-partition-gen (for offline NVS partition writes)"
}

if [[ -x "$ESPHOME_BIN" ]]; then
  _esphome_prompt="ESPHome is already installed. Upgrade it (pip, in ${ESPHOME_VENV})?"
else
  _esphome_prompt="Install ESPHome (pip, into ${ESPHOME_VENV})?"
fi
if confirm_install "$_esphome_prompt"; then
  install_esphome
else
  dim "Skipping ESPHome -- 'iotstack' compile/flash needs it. Re-run ./setup.sh to install."
fi

# Git pre-commit hook: shellcheck on staged .sh files
if git -C "$SCRIPT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
  chmod +x "${SCRIPT_DIR}/.githooks/pre-commit" "${SCRIPT_DIR}/scripts/shellcheck-staged.sh"
  git -C "$SCRIPT_DIR" config core.hooksPath .githooks
  ok "Git hooks installed (pre-commit: shellcheck staged .sh files)"
else
  dim "Not a git repository -- skipping git hooks"
fi

# Create default environment file if it doesn't exist
# (IOTSTACK_HOME and ENV_FILE come from config.sh, which also created the dir)
ENV_TEMPLATE="${SCRIPT_DIR}/docs/.env.example"

if [[ ! -f "$ENV_FILE" ]]; then
  if [[ -f "$ENV_TEMPLATE" ]]; then
    cp "$ENV_TEMPLATE" "$ENV_FILE"
    ok "Created default environment file: $ENV_FILE"
  else
    # Fallback if template doesn't exist
    cat > "$ENV_FILE" << 'EOF'
# iotstack Environment Configuration
# Location: ~/.iotstack/environments/default.env (loaded by default on every invocation)

# Force recompilation of firmware on every build (disables compile skip)
# Values: 0 (default, use cache) or 1 (always recompile)
DISABLE_COMPILATION_CACHE=0
EOF
    ok "Created default environment file: $ENV_FILE (from fallback)"
  fi
else
  dim "$ENV_FILE already exists"
fi

# Create symlink from yamls/.iotstack -> ~/.iotstack for centralized artifacts
IOTSTACK_LINK_IN_YAMLS="${SCRIPT_DIR}/yamls/.iotstack"

# Remove old symlink if it exists
if [[ -L "$IOTSTACK_LINK_IN_YAMLS" ]]; then
  rm -f "$IOTSTACK_LINK_IN_YAMLS"
fi

# Create symlink (only if it doesn't exist and isn't already a directory)
if [[ ! -e "$IOTSTACK_LINK_IN_YAMLS" ]]; then
  ln -s "$IOTSTACK_HOME" "$IOTSTACK_LINK_IN_YAMLS"
  ok "Created symlink: yamls/.iotstack -> $IOTSTACK_HOME"
else
  dim "yamls/.iotstack already exists"
fi

# ESPHome's build cache is redirected via ESPHOME_DATA_DIR (see config.sh) to
# live under yamls/.iotstack/.esphome -- through the symlink above, not a
# second dedicated one. Clean up any leftover yamls/.esphome from before that
# redirect existed.
ESPHOME_LEGACY_IN_YAMLS="${SCRIPT_DIR}/yamls/.esphome"
if [[ -L "$ESPHOME_LEGACY_IN_YAMLS" ]]; then
  # Obsolete symlink from an earlier approach; the real data already lives
  # under $IOTSTACK_HOME/.esphome (reachable via yamls/.iotstack/.esphome).
  rm -f "$ESPHOME_LEGACY_IN_YAMLS"
elif [[ -d "$ESPHOME_LEGACY_IN_YAMLS" ]]; then
  # Real build cache predating any redirect -- migrate instead of discarding.
  ESPHOME_HOME="${IOTSTACK_HOME}/.esphome"
  mkdir -p "$(dirname "$ESPHOME_HOME")"
  if [[ ! -e "$ESPHOME_HOME" ]]; then
    mv "$ESPHOME_LEGACY_IN_YAMLS" "$ESPHOME_HOME"
    ok "Migrated existing yamls/.esphome build cache to $ESPHOME_HOME"
  else
    rm -rf "$ESPHOME_LEGACY_IN_YAMLS"
  fi
fi

# Create ~/.local/bin if needed
mkdir -p "$LOCAL_BIN"

# Remove old symlink/file if it exists
if [[ -e "$IOTSTACK_LINK" ]] || [[ -L "$IOTSTACK_LINK" ]]; then
  rm -f "$IOTSTACK_LINK"
fi

# Create symlink
ln -s "$IOTSTACK_SCRIPT" "$IOTSTACK_LINK"
ok "Created symlink: $IOTSTACK_LINK"

# Check if ~/.local/bin is in PATH
if [[ ":$PATH:" != *":$LOCAL_BIN:"* ]]; then
  if ! grep -q "export PATH=.*\.local/bin" "$BASHRC" 2>/dev/null; then
    {
      echo ""
      echo "# Add ~/.local/bin to PATH for iotstack command"
      echo "export PATH=\"\$HOME/.local/bin:\$PATH\""
    } >> "$BASHRC"
    ok "Added ~/.local/bin to PATH in $BASHRC"
  fi
fi

# Add iotstack environment variables to bashrc
if ! grep -q "GNUPGHOME=.*\.iotstack" "$BASHRC" 2>/dev/null; then
  {
    echo ""
    echo "# iotstack environment variables (for pass/GPG)"
    echo "export GNUPGHOME=\"\${HOME}/.iotstack/.gnupg\""
    echo "export PASSWORD_STORE_DIR=\"\${HOME}/.iotstack/.pass\""
  } >> "$BASHRC"
  ok "Added iotstack env vars to $BASHRC"
fi

# -- GPG Key Setup (required before pass) ----------------------------------
# -- Matter Commissioning Dependencies --------------------------------------
echo
echo "========================================================"
echo "Checking Matter commissioning and Home Assistant dependencies (optional)"
echo "========================================================"
echo

MISSING_DEPS=()

# Check for zbar-tools (zbarimg for QR decoding)
if ! command -v zbarimg &>/dev/null; then
  MISSING_DEPS+=("zbar-tools")
fi

# Check for chip-tool
if ! command -v chip-tool &>/dev/null; then
  MISSING_DEPS+=("chip-tool")
fi

# Check for curl and python3 (usually present)
if ! command -v curl &>/dev/null; then
  MISSING_DEPS+=("curl")
fi

if ! command -v python3 &>/dev/null; then
  MISSING_DEPS+=("python3")
fi

if command -v python3 &>/dev/null && ! python3 -c "import websocket" 2>/dev/null; then
  MISSING_DEPS+=("python3-websocket-client")
fi

# Check for websocat (Home Assistant device/area registry queries: 'iotstack
# devices' HA area column, 'iotstack query')
if ! command -v websocat &>/dev/null; then
  MISSING_DEPS+=("websocat")
fi

if [[ ${#MISSING_DEPS[@]} -gt 0 ]]; then
  echo "Missing dependencies for Matter commissioning / Home Assistant integration:"
  printf '  %s\n' "${MISSING_DEPS[@]}"
  echo
  echo "Each one is installed only if you say yes."
  echo

  for dep in "${MISSING_DEPS[@]}"; do
    case "$dep" in
      zbar-tools)
        if confirm_install "Install zbar-tools via apt (QR decoding)?"; then
          if ! (sudo apt update && sudo apt install -y zbar-tools); then
            warn "Failed to install zbar-tools"
          fi
        else
          dim "Skipping zbar-tools -- sudo apt install zbar-tools"
        fi
        ;;
      curl)
        if confirm_install "Install curl via apt?"; then
          sudo apt install -y curl || warn "Failed to install curl"
        else
          dim "Skipping curl -- sudo apt install curl"
        fi
        ;;
      python3)
        if confirm_install "Install python3 and python3-pip via apt?"; then
          sudo apt install -y python3 python3-pip || warn "Failed to install python3"
        else
          dim "Skipping python3 -- sudo apt install python3 python3-pip"
        fi
        ;;
      python3-websocket-client)
        # required for Home Assistant WebSocket API
        if confirm_install "Install websocket-client via pip3 (Home Assistant WebSocket API)?"; then
          pip3 install websocket-client >/dev/null 2>&1 || warn "Failed to install websocket-client Python library"
        else
          dim "Skipping websocket-client -- pip3 install websocket-client"
        fi
        ;;
      websocat)
        # required for Home Assistant device/area registry queries
        if confirm_install "Install websocat (Home Assistant device/area registry queries)?"; then
          # shellcheck source=home-assistant/ensure-websocat.sh
          source "${SCRIPT_DIR}/home-assistant/ensure-websocat.sh"
          ensure_websocat || warn "Failed to install websocat"
        else
          dim "Skipping websocat -- https://github.com/vi/websocat/releases"
        fi
        ;;
      chip-tool)
        # snap recommended on Ubuntu/Debian
        if ! confirm_install "Install chip-tool via snap (Matter commissioning)?"; then
          dim "Skipping chip-tool -- sudo snap install chip-tool  (or build from source)"
        elif command -v snap &>/dev/null; then
          # shellcheck source=scripts/ensure-chip-tool-storage.sh
          source "${SCRIPT_DIR}/scripts/ensure-chip-tool-storage.sh"
          setup_chip_tool_snap || warn "chip-tool snap setup incomplete -- see messages above"
        else
          warn "snap not found; install snapd (offered below), then re-run ./setup.sh, or install chip-tool manually:"
          echo "  https://github.com/project-chip/connectedhomeip/tree/master/examples/chip-tool"
        fi
        ;;
    esac
  done
else
  ok "All Matter commissioning and Home Assistant integration dependencies installed"
fi

# -- OTBR (OpenThread Border Router) dependencies ---------------------------
echo
echo "========================================================"
echo "OTBR (OpenThread Border Router) dependencies"
echo "========================================================"
echo

# shellcheck source=scripts/ensure-otbr-deps.sh
source "${SCRIPT_DIR}/scripts/ensure-otbr-deps.sh"

echo "Nothing below is installed unless you say yes."
echo

if confirm_install "Install OTBR helper apt packages (${OTBR_APT_PKGS[*]})?"; then
  install_otbr_apt_packages
else
  dim "Skipping OTBR apt packages -- 'iotstack otbr' commands may fail without them."
fi

if confirm_install "Install esptool into its own venv (ESP32-C6 RCP flashing for OTBR)?"; then
  install_otbr_esptool
else
  dim "Skipping esptool -- required to flash the OTBR RCP."
fi

if otbr_incus_is_installed; then
  ok "incus already installed"
fi
if confirm_install "Install/initialize incus (for 'iotstack otbr vm' test VMs)?"; then
  install_otbr_incus
else
  dim "Skipping incus -- 'iotstack otbr vm' will offer to install it when run."
fi

if command -v incus &>/dev/null; then
  ensure_group_member incus-admin "required to run 'iotstack otbr vm' without sudo"
fi

if otbr_docker_is_installed; then
  ok "Docker already installed"
elif confirm_install "Install Docker CE (for 'iotstack otbr docker')?"; then
  install_otbr_docker
else
  dim "Skipping Docker -- 'iotstack otbr docker' installs it automatically when run."
fi

if command -v snap &>/dev/null; then
  ok "snapd already installed"
elif confirm_install "snapd not found. Install it (for 'iotstack otbr snap' and chip-tool)?"; then
  ensure_otbr_snapd
else
  dim "Skipping snapd -- 'iotstack otbr snap' requires it."
fi

# -- chip-tool layout + snap interfaces -----------------------------------
# shellcheck source=scripts/ensure-chip-tool-storage.sh
source "${SCRIPT_DIR}/scripts/ensure-chip-tool-storage.sh"
if command -v snap &>/dev/null && chip_tool_snap_is_installed; then
  setup_chip_tool_snap_enabled || true
  setup_chip_tool_snap_interfaces || true
fi
if command -v chip-tool &>/dev/null; then
  setup_chip_tool_layout
  if chip_tool_is_snap; then
    ok "chip-tool layout: ~/.iotstack/chip-tool -> ~/snap/chip-tool"
  else
    ok "chip-tool layout: ~/.iotstack/chip-tool/{common,common/trust,paa-mirror}"
  fi
elif chip_tool_snap_is_installed && chip_tool_snap_is_disabled; then
  warn "chip-tool snap is still disabled -- run: sudo snap enable chip-tool"
elif chip_tool_snap_is_installed; then
  warn "chip-tool snap is installed but not on PATH -- try: hash -r && which chip-tool"
fi

echo

# -- GPG Key Setup (required before pass) ----------------------------------
echo
echo "========================================================"
echo "Setting up GPG key (required for pass)"
echo "========================================================"
echo

# Define GNUPGHOME early (needed for both import and generation paths)
GNUPGHOME="${IOTSTACK_HOME}/.gnupg"
export GNUPGHOME

# Check if user has existing GPG key in ~/.gnupg (use LONG format for pass compatibility)
parent_key=$(gpg --list-secret-keys --keyid-format LONG 2>/dev/null | grep -m1 "^sec" | awk '{print $2}' | cut -d'/' -f2 || echo "")

if [[ -n "$parent_key" ]]; then
  echo "Found existing GPG key in ~/.gnupg: $parent_key"
  echo "Importing parent key to iotstack GPG home..."

  # Export parent key from default GNUPGHOME and import to iotstack's GNUPGHOME
  mkdir -p "$GNUPGHOME"
  export_file=$(mktemp)
  gpg --export-secret-keys "$parent_key" > "$export_file"

  # Import to isolated GNUPGHOME
  gpg --import "$export_file" 2>&1 | grep -v "^gpg:" || true
  rm -f "$export_file"

  gpg_key="$parent_key"
  ok "Using parent GPG key: $gpg_key"
else
  echo "No existing GPG key found. Generating new key for iotstack..."

  # Create GNUPGHOME directory
  mkdir -p "$GNUPGHOME"

  gpg --batch --generate-key <<'EOF'
Key-Type: RSA
Key-Length: 2048
Name-Real: iotstack
Name-Email: iotstack@localhost
Expire-Date: 0
%no-protection
%commit
EOF
  sleep 3

  # Verify key was created (use LONG format for pass compatibility)
  gpg_key=$(GNUPGHOME="$GNUPGHOME" gpg --list-secret-keys --keyid-format LONG 2>/dev/null | grep -m1 "^sec" | awk '{print $2}' | cut -d'/' -f2 || echo "")
  if [[ -z "$gpg_key" ]]; then
    err "Failed to generate or locate GPG key"
  fi
  ok "Generated GPG key in ~/.iotstack/.gnupg: $gpg_key"
fi

# -- Pass Password Manager Setup --------------------------------------------
echo
echo "========================================================"
echo "Initializing pass password manager"
echo "========================================================"
echo

PASS_DIR="${IOTSTACK_HOME}/.pass"

# Check if pass is installed; installing it is opt-in
if ! command -v pass &>/dev/null; then
  if command -v apt &>/dev/null; then
    if confirm_install "pass not found. Install it via apt?"; then
      sudo apt update && sudo apt install -y pass
    fi
  elif command -v brew &>/dev/null; then
    if confirm_install "pass not found. Install it via brew?"; then
      brew install pass
    fi
  else
    err "Could not install pass automatically. Please install manually:\n  Ubuntu/Debian: sudo apt install pass\n  macOS: brew install pass"
  fi
fi

if command -v pass &>/dev/null; then
  ok "pass is installed"

  # Initialize pass repository
  if [[ -f "${PASS_DIR}/.gpg-id" ]]; then
    dim "pass repository already initialized at $PASS_DIR"
  else
    echo "Initializing pass repository at $PASS_DIR with GPG key $gpg_key..."
    rm -rf "$PASS_DIR"
    mkdir -p "$PASS_DIR"

    export GNUPGHOME="$GNUPGHOME"
    export PASSWORD_STORE_DIR="$PASS_DIR"
    pass init "$gpg_key" 2>&1 | grep -v "^mkdir:" || err "pass init failed"
    sleep 1

    if [[ -f "${PASS_DIR}/.gpg-id" ]]; then
      ok "Initialized pass repository with GPG key: $gpg_key"
    else
      err "pass init failed - no .gpg-id file created"
    fi
  fi
else
  warn "pass is not installed -- skipping pass repository init (role secrets need it)."
  echo "  Install it (sudo apt install pass) and re-run ./setup.sh"
fi

# -- Create Desktop Taskbar Application ------------------------------------
echo
echo "Creating taskbar application..."
APPLICATIONS_DIR="${HOME}/.local/share/applications"
ICONS_DIR="${HOME}/.local/share/icons"
DESKTOP_FILE="${APPLICATIONS_DIR}/iotstack.desktop"
LOGO_SRC="${SCRIPT_DIR}/docs/iotstack-logo.svg"
TERMINAL_LAUNCHER="${SCRIPT_DIR}/scripts/iotstack-terminal"

mkdir -p "$APPLICATIONS_DIR" "$ICONS_DIR"

# Copy logo to icons directory
if [[ -f "$LOGO_SRC" ]]; then
  cp "$LOGO_SRC" "$ICONS_DIR/iotstack.svg"
  ok "Installed logo to $ICONS_DIR/iotstack.svg"
else
  warn "Logo not found at $LOGO_SRC"
fi

# Ensure terminal launcher is executable
if [[ -f "$TERMINAL_LAUNCHER" ]]; then
  chmod +x "$TERMINAL_LAUNCHER"
fi

# Create .desktop file for taskbar (with pinning support)
# Opens a new terminal with iotstack styling when clicked
cat > "$DESKTOP_FILE" << EOF
[Desktop Entry]
Type=Application
Name=iotstack
Comment=ESP32 ESPHome Device Management
Icon=iotstack
Exec=$TERMINAL_LAUNCHER
Terminal=false
Categories=Development;System;Utility;
Keywords=esp32;esphome;iot;firmware;
StartupNotify=true
EOF

chmod 644 "$DESKTOP_FILE"
ok "Created taskbar application: $DESKTOP_FILE"
echo "   You can now search for 'iotstack' in Activities or pin to taskbar"

# Update desktop database
if command -v update-desktop-database &>/dev/null; then
  update-desktop-database "$APPLICATIONS_DIR" >/dev/null 2>&1 || true
  ok "Updated desktop database"
fi

# Update icon cache
if command -v gtk-update-icon-cache &>/dev/null; then
  gtk-update-icon-cache "$ICONS_DIR" >/dev/null 2>&1 || true
fi

echo
echo "========================================================"
echo "Setup Complete!"
echo "========================================================"
echo
echo "Next steps:"
echo
echo "1. Load environment:"
echo -e "  ${GRN}source $BASHRC${RST}"
echo
echo "2. Start using iotstack:"
echo -e "  ${GRN}iotstack update bleproxy${RST}"
echo -e "  ${GRN}iotstack flash bleproxy /dev/ttyACM0${RST}"
echo -e "  ${GRN}iotstack otbr setup${RST}   (optional -- OTBR / Raspberry Pi provisioning)"
echo
echo "Your role-based secrets are stored encrypted in:"
echo -e "  ${GRN}${PASS_DIR}${RST}"
echo
echo "For more information:"
echo -e "  ${GRN}iotstack help${RST}  (CLI commands)"

echo
echo "Environment variables (automatically set by ${BASHRC}):"
export GNUPGHOME="${IOTSTACK_HOME}/.gnupg"
export PASSWORD_STORE_DIR="${IOTSTACK_HOME}/.pass"
echo -e "  ${GRN}GNUPGHOME${RST}=${GNUPGHOME}"
echo -e "  ${GRN}PASSWORD_STORE_DIR${RST}=${PASSWORD_STORE_DIR}"
