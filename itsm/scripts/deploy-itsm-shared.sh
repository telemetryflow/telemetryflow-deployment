#!/usr/bin/env bash
# Deploy ITSM in SHARED mode (platform datastores in "observability").
# Usage: bash itsm/scripts/deploy-itsm-shared.sh [environment] [--dry-run] [helm args...]
set -euo pipefail
exec env MODE=shared bash "$(cd "$(dirname "$0")" && pwd)/deploy-itsm.sh" "$@"
