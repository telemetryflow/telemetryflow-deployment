#!/usr/bin/env bash
# =============================================================================
# update-production.sh
# Update (helm upgrade) the TFO Platform production deployment — WITHOUT uninstall.
# Data-safe: pure helm upgrade, never uninstalls or wipes the namespace.
# Refuses to run when the release does not exist, and refuses a non-prod kube
# context (guard via PROD_CONTEXT_MATCH, default "PROD"); --rollback [N] support.
#
# Usage:
#   bash scripts/update-production.sh
#   bash scripts/update-production.sh --backend-tag 2.5.7
#   bash scripts/update-production.sh --platform-tag 2.6.0 --restart-backend
#   bash scripts/update-production.sh --agent-tag 1.3.8 --restart-agents
#   bash scripts/update-production.sh --rollback        # previous revision
#   bash scripts/update-production.sh --rollback 12     # specific revision
#
# Image tag flags accept strict semver only. Other args forwarded to helm.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/telemetryflow-update.lib.sh
source "${SCRIPT_DIR}/lib/telemetryflow-update.lib.sh"

tfu_main production "$@"
