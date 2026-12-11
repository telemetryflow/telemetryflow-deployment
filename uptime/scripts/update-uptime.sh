#!/usr/bin/env bash
# =============================================================================
# update-uptime.sh
# Data-safe helm upgrade of an EXISTING TFO-Uptime release in OWN-RESOURCES mode
# (app tier + own datastore stack in `telemetryflow`). The chart's init
# containers are idempotent; datastore PVCs are retained across upgrades. Fails
# if the release is absent — use deploy-uptime.sh for the first install.
#
# Thin wrapper over deploy-uptime.sh with MODE=own.
# Environment = first positional arg (or $ENVIRONMENT, default demo), e.g.:
#   bash uptime/scripts/update-uptime.sh staging
# =============================================================================
set -euo pipefail

RELEASE="telemetryflow-uptime"
NAMESPACE="${NAMESPACE:-telemetryflow}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if ! helm status "${RELEASE}" -n "${NAMESPACE}" >/dev/null 2>&1; then
  echo "ERROR: release '${RELEASE}' not found in namespace '${NAMESPACE}'."
  echo "       Use deploy-uptime.sh for the initial install."
  exit 1
fi

echo "==> Updating existing release '${RELEASE}' (OWN mode, data-safe)..."
exec env MODE=own bash "${SCRIPT_DIR}/deploy-uptime.sh" "$@"
