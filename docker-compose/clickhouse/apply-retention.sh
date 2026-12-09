#!/bin/bash
#
# =============================================================================
# apply-retention.sh  (VM / docker edition)
# Apply RAW telemetry retention (ClickHouse TTL) to the LIVE container.
#
# The platform migrations bake TTL = TELEMETRY_RETENTION_DAYS at CREATE time, so
# a table that already exists does NOT pick up a changed value on redeploy. This
# runs ALTER TABLE ... MODIFY TTL on the raw tables so the live container matches
# the env. Single local container only (no S3, no kube-context).
#
# Usage:
#   RETENTION_DAYS=30 ./apply-retention.sh           # dry-run (prints SQL)
#   RETENTION_DAYS=30 APPLY=1 ./apply-retention.sh   # execute (run off-peak)
#
# Env:
#   RETENTION_DAYS       (required)  retention in days [1..3650]
#   CH_CONTAINER         default telemetryflow_platform_clickhouse
#   CLICKHOUSE_DB        default telemetryflow
#   CLICKHOUSE_USER      default default
#   CLICKHOUSE_PASSWORD  (optional)
#   APPLY                set to 1 to actually run ALTERs (otherwise dry-run)
#
# SAFETY: MODIFY TTL may trigger background deletion of rows older than the new
# window. Run off-peak. This only ever touches the local container.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/.env.defaults" ]; then set -a; . "$SCRIPT_DIR/.env.defaults"; set +a; fi

RETENTION_DAYS="${RETENTION_DAYS:-${TELEMETRY_RETENTION_DAYS:-}}"
: "${RETENTION_DAYS:?set RETENTION_DAYS (e.g. 30)}"
CH_CONTAINER="${CH_CONTAINER:-${TFO_CLICKHOUSE_CONTAINER_NAME:-telemetryflow_platform_clickhouse}}"
CLICKHOUSE_DB="${CLICKHOUSE_DB:-telemetryflow}"
CLICKHOUSE_USER="${CLICKHOUSE_USER:-default}"
CLICKHOUSE_PASSWORD="${CLICKHOUSE_PASSWORD:-}"
APPLY="${APPLY:-0}"

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${CYAN}==>${NC} $*"; }
ok()   { echo -e "${GREEN}  ✓${NC} $*"; }
err()  { echo -e "${RED}  ✗${NC} $*" >&2; }

if ! [[ "${RETENTION_DAYS}" =~ ^[0-9]+$ ]] || [ "${RETENTION_DAYS}" -lt 1 ] || [ "${RETENTION_DAYS}" -gt 3650 ]; then
  err "RETENTION_DAYS must be an integer in [1, 3650] (got '${RETENTION_DAYS}')."; exit 1
fi

command -v docker >/dev/null 2>&1 || { err "docker not found"; exit 1; }
docker ps --format '{{.Names}}' | grep -qx "${CH_CONTAINER}" \
  || { err "ClickHouse container '${CH_CONTAINER}' is not running."; exit 1; }

log "container: ${CH_CONTAINER}   db: ${CLICKHOUSE_DB}   retention: ${RETENTION_DAYS}d   apply: ${APPLY}"

# table : ttl_column  (metrics/logs/traces use timestamp; QAN uses period_start)
TABLES=(
  "metrics:timestamp"
  "logs:timestamp"
  "traces:timestamp"
  "qan_metrics:period_start"
)

ch_client() {
  local sql="$1"
  local auth=(--user "${CLICKHOUSE_USER}")
  [ -n "${CLICKHOUSE_PASSWORD}" ] && auth+=(--password "${CLICKHOUSE_PASSWORD}")
  docker exec -i "${CH_CONTAINER}" clickhouse-client "${auth[@]}" -q "${sql}"
}

run_sql() {
  local sql="$1"
  if [ "${APPLY}" = "1" ]; then ch_client "${sql}"; else echo "    [dry-run] ${sql}"; fi
}

for entry in "${TABLES[@]}"; do
  table="${entry%%:*}"; col="${entry##*:}"
  if [ "${APPLY}" = "1" ]; then
    exists="$(ch_client "EXISTS TABLE ${CLICKHOUSE_DB}.${table}" 2>/dev/null || echo 0)"
    if [ "${exists}" != "1" ]; then log "${table}: not present yet — skipped"; continue; fi
  fi
  sql="ALTER TABLE ${CLICKHOUSE_DB}.${table} MODIFY TTL toDateTime(${col}) + INTERVAL ${RETENTION_DAYS} DAY"
  log "${table} (ttl on ${col})"
  run_sql "${sql}"
done

if [ "${APPLY}" != "1" ]; then
  echo ""; log "Dry-run only. Re-run with APPLY=1 to execute (off-peak)."
else
  echo ""; ok "Applied retention = ${RETENTION_DAYS}d on ${CLICKHOUSE_DB}.{metrics,logs,traces,qan_metrics}"
fi
