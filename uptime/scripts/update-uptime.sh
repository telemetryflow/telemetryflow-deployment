#!/usr/bin/env bash
# =============================================================================
# update-uptime.sh
# Data-safe helm upgrade of an EXISTING TFO-Uptime release (no seeds re-run is
# forced; the chart's init containers are idempotent). Fails if the release is
# absent — use deploy-uptime.sh for the first install.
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

echo "==> Updating existing release '${RELEASE}' (data-safe)..."
exec bash "${SCRIPT_DIR}/deploy-uptime.sh" "$@"
