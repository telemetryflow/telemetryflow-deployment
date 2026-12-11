#!/usr/bin/env bash
# =============================================================================
# deploy-uptime-shared.sh
# Deploy TFO-Uptime in SHARED mode: app tier only, reusing the platform-demo
# datastores (PostgreSQL/ClickHouse/Redis/Valkey/queue-Valkey) in the
# `observability` namespace. The app tier runs in `telemetryflow`.
#
# Thin wrapper over deploy-uptime.sh with MODE=shared.
# Overlay: helm/values/<env>/tfo-uptime-<env>-shared.yaml
# Environment = first positional arg (or $ENVIRONMENT, default demo).
#
# Usage:
#   bash uptime/scripts/deploy-uptime-shared.sh              # demo
#   bash uptime/scripts/deploy-uptime-shared.sh staging
#   bash uptime/scripts/deploy-uptime-shared.sh production --dry-run
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
exec env MODE=shared bash "${SCRIPT_DIR}/deploy-uptime.sh" "$@"
