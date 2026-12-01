#!/usr/bin/env bash
# =============================================================================
# update-staging.sh
# Update (helm upgrade) the TFO Platform staging deployment — WITHOUT uninstall.
# Data-safe: pure helm upgrade, never uninstalls or wipes the namespace.
# Refuses to run when the release does not exist; --rollback [N] support.
#
# Usage:
#   bash scripts/update-staging.sh
#   bash scripts/update-staging.sh --backend-tag 2.5.7
#   bash scripts/update-staging.sh --platform-tag 2.6.0 --restart-backend
#   bash scripts/update-staging.sh --agent-tag 1.3.5 --restart-agents
#   bash scripts/update-staging.sh --rollback        # previous revision
#   bash scripts/update-staging.sh --rollback 12     # specific revision
#
# Image tag flags accept strict semver only. Other args forwarded to helm.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/telemetryflow-update.lib.sh
source "${SCRIPT_DIR}/lib/telemetryflow-update.lib.sh"

tfu_main staging "$@"
