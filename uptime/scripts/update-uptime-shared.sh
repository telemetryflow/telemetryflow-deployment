#!/usr/bin/env bash
# =============================================================================
# update-uptime-shared.sh
# Data-safe helm upgrade of an EXISTING TFO-Uptime release in SHARED mode (app
# tier only, reusing the platform-demo datastores in `observability`). Fails if
# the release is absent — use deploy-uptime-shared.sh for the first install.
#
# Thin wrapper over deploy-uptime.sh with MODE=shared.
# Environment = first positional arg (or $ENVIRONMENT, default demo), e.g.:
#   bash uptime/scripts/update-uptime-shared.sh staging
# =============================================================================
set -euo pipefail

RELEASE="telemetryflow-uptime"
NAMESPACE="${NAMESPACE:-telemetryflow}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if ! helm status "${RELEASE}" -n "${NAMESPACE}" >/dev/null 2>&1; then
  echo "ERROR: release '${RELEASE}' not found in namespace '${NAMESPACE}'."
  echo "       Use deploy-uptime-shared.sh for the initial install."
  exit 1
fi

echo "==> Updating existing release '${RELEASE}' (SHARED mode, data-safe)..."
exec env MODE=shared bash "${SCRIPT_DIR}/deploy-uptime.sh" "$@"
