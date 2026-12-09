#!/usr/bin/env bash
# =============================================================================
# apply-clickhouse-retention.sh
# Apply RAW telemetry retention (ClickHouse TTL) to a LIVE cluster.
#
# The monolith migrations bake TTL = TELEMETRY_RETENTION_DAYS at CREATE time, so a
# table that already exists does NOT pick up a changed value on redeploy. This runs
# ALTER TABLE ... MODIFY TTL on the raw tables so the live cluster matches the env.
#
#   demo = 5   staging = 7   prod = 30   (days)
#
# Two modes (MODE env):
#   delete (default) → TTL ... + INTERVAL N DAY            — drop rows older than N days
#   tier             → TTL ... + INTERVAL N DAY TO VOLUME 's3' — MOVE (archive) parts
#                      older than N days to the S3 volume; local keeps only the hot N days.
#                      With ARCHIVE_DAYS set, also hard-delete from S3 at that horizon:
#                        TTL ... + INTERVAL N DAY TO VOLUME 's3', ... + INTERVAL M DAY DELETE
#                      (3 days local → archive in S3 → permanently deleted at M days total).
#
# Usage:
#   RETENTION_DAYS=3 ./scripts/apply-clickhouse-retention.sh                                 # dry-run, delete mode
#   RETENTION_DAYS=3 MODE=tier ./scripts/apply-clickhouse-retention.sh                       # dry-run, archive-to-S3 (kept forever)
#   RETENTION_DAYS=3 MODE=tier ARCHIVE_DAYS=15 ./scripts/apply-clickhouse-retention.sh       # dry-run, archive then delete at 15d
#   RETENTION_DAYS=3 MODE=tier ARCHIVE_DAYS=15 APPLY=1 ./scripts/apply-clickhouse-retention.sh  # execute (off-peak)
#
# Env:
#   RETENTION_DAYS   (required)  hot window in days [1..3650]
#   MODE             delete (default) | tier   — tier archives to the 's3' volume
#   ARCHIVE_DAYS     (tier only)  total lifetime in days before permanent delete from S3;
#                    must be > RETENTION_DAYS. Unset = keep the S3 archive indefinitely.
#                    Per env: demo=15, staging=30, prod=90.
#   NAMESPACE        default observability
#   CH_POD           default auto-detect (app=clickhouse / clickhouse-shard0-0)
#   CLICKHOUSE_DB    default telemetryflow_db
#   APPLY            set to 1 to actually run ALTERs (otherwise dry-run)
#   EXPECTED_CONTEXT exact kube-context name to accept when it is not TFO-*/tfo-*/tf-*
#
# SAFETY: confirms kube-context before mutating. TFO/TDID only: any context that is
# not recognisably TFO is refused unless EXPECTED_CONTEXT names it exactly. In delete mode, MODIFY TTL may trigger
# background deletion of rows older than the new window. In tier mode it triggers a
# background MOVE of old parts to S3 (archive, not deleted). Either way: run off-peak.
# tier mode REQUIRES the storage policy to define an 's3' volume (checked at APPLY).
# =============================================================================
set -euo pipefail

RETENTION_DAYS="${RETENTION_DAYS:?set RETENTION_DAYS (demo=3, staging=7, prod=30)}"
MODE="${MODE:-delete}"
NAMESPACE="${NAMESPACE:-observability}"
CLICKHOUSE_DB="${CLICKHOUSE_DB:-telemetryflow_db}"
APPLY="${APPLY:-0}"

ARCHIVE_DAYS="${ARCHIVE_DAYS:-}"
case "${MODE}" in
  delete) TTL_ACTION="" ;;
  tier)   TTL_ACTION=" TO VOLUME 's3'" ;;
  *) echo "MODE must be 'delete' or 'tier' (got '${MODE}')." >&2; exit 1 ;;
esac

if [ -n "${ARCHIVE_DAYS}" ]; then
  if [ "${MODE}" != "tier" ]; then
    echo "ARCHIVE_DAYS is only valid with MODE=tier." >&2; exit 1
  fi
  if ! [[ "${ARCHIVE_DAYS}" =~ ^[0-9]+$ ]] || [ "${ARCHIVE_DAYS}" -le "${RETENTION_DAYS}" ] || [ "${ARCHIVE_DAYS}" -gt 3650 ]; then
    echo "ARCHIVE_DAYS must be an integer in (RETENTION_DAYS, 3650] (got '${ARCHIVE_DAYS}', hot=${RETENTION_DAYS})." >&2; exit 1
  fi
fi

if ! [[ "${RETENTION_DAYS}" =~ ^[0-9]+$ ]] || [ "${RETENTION_DAYS}" -lt 1 ] || [ "${RETENTION_DAYS}" -gt 3650 ]; then
  echo "RETENTION_DAYS must be an integer in [1, 3650] (got '${RETENTION_DAYS}')." >&2; exit 1
fi

CTX="$(kubectl config current-context 2>/dev/null || echo unknown)"
echo "==> kube-context : ${CTX}"
echo "==> namespace    : ${NAMESPACE}   db: ${CLICKHOUSE_DB}   hot: ${RETENTION_DAYS}d   archive-delete: ${ARCHIVE_DAYS:-none}   mode: ${MODE}   apply: ${APPLY}"
case "${CTX}" in
  TFO-*|tfo-*|tf-*|*telemetryflow*) ;;
  *)
    if [ "${CTX}" != "${EXPECTED_CONTEXT:-}" ]; then
      echo "REFUSED: '${CTX}' is not a recognised TFO/TDID context. If it really is, set EXPECTED_CONTEXT='${CTX}'." >&2; exit 1
    fi;;
esac

CH_POD="${CH_POD:-$(kubectl -n "${NAMESPACE}" get pods -l app=clickhouse -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)}"
[ -z "${CH_POD}" ] && CH_POD="clickhouse-shard0-0"
echo "==> clickhouse pod: ${CH_POD}"

# tier mode preflight: the TTL action references the 's3' volume, so refuse to apply
# if the live storage policy has no such volume (otherwise every ALTER errors).
if [ "${MODE}" = "tier" ] && [ "${APPLY}" = "1" ]; then
  has_s3="$(kubectl -n "${NAMESPACE}" exec -i "${CH_POD}" -- clickhouse-client -q \
    "SELECT count() FROM system.storage_policies WHERE volume_name = 's3'" 2>/dev/null || echo 0)"
  if [ "${has_s3}" = "0" ]; then
    echo "REFUSED: no 's3' volume in system.storage_policies — tiering is not configured on this" >&2
    echo "         ClickHouse (clickhouse.config.s3.enabled must be true). Aborting." >&2
    exit 1
  fi
  echo "==> s3 volume    : present (storage policy OK for tiering)"
fi

# table : ttl_column  (metrics/logs/traces use timestamp; QAN uses period_start)
TABLES=(
  "metrics:timestamp"
  "logs:timestamp"
  "traces:timestamp"
  "qan_metrics:period_start"
)

run_sql() {
  local sql="$1"
  if [ "${APPLY}" = "1" ]; then
    kubectl -n "${NAMESPACE}" exec -i "${CH_POD}" -- clickhouse-client -q "${sql}"
  else
    echo "    [dry-run] ${sql}"
  fi
}

for entry in "${TABLES[@]}"; do
  table="${entry%%:*}"; col="${entry##*:}"
  ttl="toDateTime(${col}) + INTERVAL ${RETENTION_DAYS} DAY${TTL_ACTION}"
  if [ "${MODE}" = "tier" ] && [ -n "${ARCHIVE_DAYS}" ]; then
    ttl="${ttl}, toDateTime(${col}) + INTERVAL ${ARCHIVE_DAYS} DAY DELETE"
  fi
  sql="ALTER TABLE ${CLICKHOUSE_DB}.${table} MODIFY TTL ${ttl}"
  echo "==> ${table} (ttl on ${col})"
  run_sql "${sql}"
done

if [ "${APPLY}" != "1" ]; then
  echo ""; echo "Dry-run only. Re-run with APPLY=1 to execute (off-peak)."
else
  echo ""; echo "Applied. Verify: kubectl -n ${NAMESPACE} exec ${CH_POD} -- clickhouse-client -q \\"
  echo "  \"SELECT table, engine_full FROM system.tables WHERE database='${CLICKHOUSE_DB}' AND table IN ('metrics','logs','traces','qan_metrics') FORMAT Vertical\""
fi
