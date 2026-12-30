#!/usr/bin/env bash
# The IAM role that the demo reset assumes: may only pull the two ITSM images.
# Usage: AWS_PROFILE=... bash itsm/scripts/create-ecr-pull-role.sh [--dry-run]
set -euo pipefail
export ROLE="${ROLE:-tfo-itsm-ecr-pull}" # dbFresh.ecrRole in helm/tfo-itsm
export REPOSITORIES="telemetryflow-itsm telemetryflow-itsm-viz"
exec bash "$(cd "$(dirname "$0")/../.." && pwd)/scripts/create-ecr-pull-role.sh" "$@"
