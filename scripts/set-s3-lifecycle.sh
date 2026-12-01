#!/usr/bin/env bash
# =============================================================================
# set-s3-lifecycle.sh
# Set an S3 bucket lifecycle (object expiration) policy. Default: expire ALL
# objects after 7 days + abort incomplete multipart uploads after 7 days.
#
#   DRY-RUN by default (prints current + proposed policy). APPLY=1 to write it.
#
# ⚠️  CLICKHOUSE SAFETY (READ THIS):
#   This bucket also stores ClickHouse S3-disk part data under the `clickhouse/`
#   prefix. A lifecycle Expiration deletes objects REGARDLESS of whether ClickHouse
#   still references them. So EXPIRE_DAYS MUST be >= this environment's ClickHouse
#   retention (TELEMETRY_RETENTION_DAYS):
#       demo = 3d, staging = 7d  -> 7-day default is SAFE
#       prod = 14d               -> 7-day default WOULD CORRUPT DATA
#   Per-env bucket expiration target: demo 7d, staging 7d, PROD 30d (>= 14d CH).
#
# Usage:
#   BUCKET=... EXPIRE_DAYS=7 ./scripts/set-s3-lifecycle.sh                 # dry-run
#   BUCKET=... EXPIRE_DAYS=7 APPLY=1 ./scripts/set-s3-lifecycle.sh         # apply
#   # prod: expire everything at 30 days (>= 14d CH retention, safe):
#   BUCKET=<prod-bucket> EXPIRE_DAYS=30 APPLY=1 ./scripts/set-s3-lifecycle.sh
#
# Env:
#   BUCKET                 default tfo-observability-112233445566-ap-southeast-1-an
#   EXPIRE_DAYS            default 7   (catch-all object expiration)
#   ABORT_MPU_DAYS        default 7   (abort incomplete multipart uploads)
#   NONCURRENT_DAYS      default = EXPIRE_DAYS (versioned buckets)
#   CLICKHOUSE_EXPIRE_DAYS default 0  (0 = no dedicated clickhouse rule; catch-all
#                                      covers it. >0 = separate `clickhouse/` rule)
#   REGION                 default ap-southeast-1
#   AWS_PROFILE            optional
#   APPLY                  set 1 to write (else dry-run)
#
# Run with your own AWS auth (aws sso login / AWS_PROFILE). Do NOT reuse pasted keys.
# =============================================================================
set -euo pipefail

BUCKET="${BUCKET:-tfo-observability-112233445566-ap-southeast-1-an}"
EXPIRE_DAYS="${EXPIRE_DAYS:-7}"
ABORT_MPU_DAYS="${ABORT_MPU_DAYS:-7}"
NONCURRENT_DAYS="${NONCURRENT_DAYS:-$EXPIRE_DAYS}"
CLICKHOUSE_EXPIRE_DAYS="${CLICKHOUSE_EXPIRE_DAYS:-0}"
REGION="${REGION:-ap-southeast-1}"
APPLY="${APPLY:-0}"
PROFILE_ARG=()
[ -n "${AWS_PROFILE:-}" ] && PROFILE_ARG=(--profile "${AWS_PROFILE}")

for v in EXPIRE_DAYS ABORT_MPU_DAYS NONCURRENT_DAYS CLICKHOUSE_EXPIRE_DAYS; do
  val="${!v}"
  [[ "${val}" =~ ^[0-9]+$ ]] || { echo "${v} must be a non-negative integer (got '${val}')." >&2; exit 1; }
done

echo "==> Bucket   : ${BUCKET}  (region ${REGION})"
echo "==> Expire   : all objects after ${EXPIRE_DAYS}d · abort-MPU ${ABORT_MPU_DAYS}d · noncurrent ${NONCURRENT_DAYS}d"
[ "${CLICKHOUSE_EXPIRE_DAYS}" -gt 0 ] && echo "==> clickhouse/ prefix: dedicated ${CLICKHOUSE_EXPIRE_DAYS}d expiration"
echo "==> Apply    : ${APPLY}"
echo ""

echo "==> Current lifecycle:"
aws s3api get-bucket-lifecycle-configuration "${PROFILE_ARG[@]}" --region "${REGION}" \
  --bucket "${BUCKET}" 2>/dev/null || echo "    (none set)"
echo ""

TMP="$(mktemp)"; trap 'rm -f "${TMP}"' EXIT

# Build the catch-all rule. If a dedicated clickhouse rule is requested, scope the
# catch-all away from clickhouse/ by using an explicit prefix list; otherwise the
# catch-all (empty prefix) also governs clickhouse/.
{
  echo '{'
  echo '  "Rules": ['
  echo '    {'
  echo '      "ID": "abort-incomplete-mpu",'
  echo '      "Filter": { "Prefix": "" },'
  echo '      "Status": "Enabled",'
  echo "      \"AbortIncompleteMultipartUpload\": { \"DaysAfterInitiation\": ${ABORT_MPU_DAYS} }"
  echo '    },'
  if [ "${CLICKHOUSE_EXPIRE_DAYS}" -gt 0 ]; then
    echo '    {'
    echo '      "ID": "clickhouse-parts",'
    echo '      "Filter": { "Prefix": "clickhouse/" },'
    echo '      "Status": "Enabled",'
    echo "      \"Expiration\": { \"Days\": ${CLICKHOUSE_EXPIRE_DAYS} },"
    echo "      \"NoncurrentVersionExpiration\": { \"NoncurrentDays\": ${CLICKHOUSE_EXPIRE_DAYS} }"
    echo '    },'
  fi
  echo '    {'
  echo '      "ID": "default-expire",'
  echo '      "Filter": { "Prefix": "" },'
  echo '      "Status": "Enabled",'
  echo "      \"Expiration\": { \"Days\": ${EXPIRE_DAYS} },"
  echo "      \"NoncurrentVersionExpiration\": { \"NoncurrentDays\": ${NONCURRENT_DAYS} }"
  echo '    }'
  echo '  ]'
  echo '}'
} > "${TMP}"

echo "==> Proposed lifecycle:"; cat "${TMP}"; echo ""

if [ "${CLICKHOUSE_EXPIRE_DAYS}" -eq 0 ]; then
  echo "NOTE: catch-all ${EXPIRE_DAYS}d also governs clickhouse/ parts."
  echo "      Safe only if ${EXPIRE_DAYS} >= this env's ClickHouse retention"
  echo "      (CH retention: demo 3 / staging 7 / prod 14). For prod use EXPIRE_DAYS=30."
  echo ""
fi

if [ "${APPLY}" = "1" ]; then
  aws s3api put-bucket-lifecycle-configuration "${PROFILE_ARG[@]}" --region "${REGION}" \
    --bucket "${BUCKET}" --lifecycle-configuration "file://${TMP}"
  echo "==> Applied. Verify:"
  echo "    aws s3api get-bucket-lifecycle-configuration ${AWS_PROFILE:+--profile $AWS_PROFILE} --region ${REGION} --bucket ${BUCKET}"
else
  echo "Dry-run only. Re-run with APPLY=1 to write this policy."
fi
