#!/usr/bin/env bash
# update-eks-production.sh — data-safe helm upgrade (NO uninstall) for EKS production.
# Release must already exist. Supports --rollback [N] and image-tag flags.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/telemetryflow-update.lib.sh
source "${SCRIPT_DIR}/lib/telemetryflow-update.lib.sh"
tfu_main eks-production "$@"
