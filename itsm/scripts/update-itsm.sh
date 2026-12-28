#!/usr/bin/env bash
# Data-safe upgrade of an existing ITSM release: datastore PVCs and the Secret are
# kept, migrations are additive, nothing is seeded. Fails when the release is absent.
# MODE=own (default) | shared.
# Usage: bash itsm/scripts/update-itsm.sh [environment] [--dry-run] [helm args...]
set -euo pipefail

RELEASE="telemetryflow-itsm"
NAMESPACE="${NAMESPACE:-telemetryflow}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [[ " $* " != *" --dry-run "* ]] && ! helm status "${RELEASE}" -n "${NAMESPACE}" >/dev/null 2>&1; then
  echo "ERROR: release '${RELEASE}' not found in '${NAMESPACE}'. Use deploy-itsm.sh first." >&2
  exit 1
fi

exec bash "${SCRIPT_DIR}/deploy-itsm.sh" "$@"
