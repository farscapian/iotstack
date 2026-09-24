#!/bin/bash
# docker-build.sh -- Build the iotstack container image as iotstack:<git_tag>
#
# Usage: scripts/docker-build.sh [extra docker build args...]
# Tags the image iotstack:<latest git tag> and iotstack:latest.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/config.sh
source "${SCRIPT_DIR}/config.sh"
# shellcheck source=scripts/iotstack-version.sh
source "${SCRIPT_DIR}/iotstack-version.sh"

command -v docker &>/dev/null || { echo "[ERROR] docker not found" >&2; exit 1; }

tag=$(iotstack_git_tag)
commit=$(iotstack_git_commit_short)
image="iotstack:${tag}"

echo "[INFO] Building ${image} (commit ${commit})"
docker build \
  --build-arg "IOTSTACK_VERSION=${tag}" \
  --build-arg "IOTSTACK_GIT_COMMIT=${commit}" \
  -t "$image" -t "iotstack:latest" \
  "$@" "$PROJECT_ROOT"
echo "[OK] Built ${image}"
