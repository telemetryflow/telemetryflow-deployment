#!/usr/bin/env bash
# =============================================================================
# create-s3-budgets.sh — AWS Budgets for S3 spend (account 112233445566)
#
#   1. S3-Monthly-500 : $500 / month, scoped to Amazon S3
#        alerts → 80% ACTUAL ($400) · 100% FORECASTED · 100% ACTUAL ($500)
#   2. S3-Daily-20    : $20 / day, scoped to Amazon S3
#        alert  → 100% ACTUAL ($20 in a single day)
#
# All alerts email support@telemetryflow.id (override with ALERT_EMAIL).
# AWS Budgets is a GLOBAL service (us-east-1 endpoint) — no --region needed.
# Requires `budgets:CreateBudget` (AdministratorAccess has it). Idempotent-ish:
# re-running fails with "DuplicateRecordException" if a budget already exists —
# delete it first (aws budgets delete-budget --budget-name <name>) to recreate.
#
# Run it yourself with your own AWS auth (aws sso login / env / AWS_PROFILE).
# Do NOT paste long-lived keys; use a profile.
# =============================================================================
set -euo pipefail

ACCOUNT_ID="${AWS_ACCOUNT_ID:-112233445566}"
ALERT_EMAIL="${ALERT_EMAIL:-support@telemetryflow.id}"
S3_SERVICE="Amazon Simple Storage Service"   # exact Cost Explorer service name
PROFILE_ARG=()
[ -n "${AWS_PROFILE:-}" ] && PROFILE_ARG=(--profile "${AWS_PROFILE}")

echo "==> Account   : ${ACCOUNT_ID}"
echo "==> Alerts to : ${ALERT_EMAIL}"
echo "==> Caller    : $(aws sts get-caller-identity "${PROFILE_ARG[@]}" --query Arn --output text 2>/dev/null || echo '(not authenticated — run aws sso login)')"
echo ""

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# ── 1) Monthly $500 S3 budget ────────────────────────────────────────────────
cat > "${TMP}/budget-monthly.json" <<JSON
{
  "BudgetName": "S3-Monthly-500",
  "BudgetLimit": { "Amount": "500", "Unit": "USD" },
  "TimeUnit": "MONTHLY",
  "BudgetType": "COST",
  "CostFilters": { "Service": ["${S3_SERVICE}"] }
}
JSON
cat > "${TMP}/notif-monthly.json" <<JSON
[
  { "Notification": { "NotificationType": "ACTUAL",     "ComparisonOperator": "GREATER_THAN", "Threshold": 80,  "ThresholdType": "PERCENTAGE" },
    "Subscribers": [ { "SubscriptionType": "EMAIL", "Address": "${ALERT_EMAIL}" } ] },
  { "Notification": { "NotificationType": "FORECASTED", "ComparisonOperator": "GREATER_THAN", "Threshold": 100, "ThresholdType": "PERCENTAGE" },
    "Subscribers": [ { "SubscriptionType": "EMAIL", "Address": "${ALERT_EMAIL}" } ] },
  { "Notification": { "NotificationType": "ACTUAL",     "ComparisonOperator": "GREATER_THAN", "Threshold": 100, "ThresholdType": "PERCENTAGE" },
    "Subscribers": [ { "SubscriptionType": "EMAIL", "Address": "${ALERT_EMAIL}" } ] }
]
JSON

echo "==> Creating budget S3-Monthly-500 (\$500/mo)…"
aws budgets create-budget "${PROFILE_ARG[@]}" \
  --account-id "${ACCOUNT_ID}" \
  --budget "file://${TMP}/budget-monthly.json" \
  --notifications-with-subscribers "file://${TMP}/notif-monthly.json"

# ── 2) Daily $20 S3 budget ───────────────────────────────────────────────────
cat > "${TMP}/budget-daily.json" <<JSON
{
  "BudgetName": "S3-Daily-20",
  "BudgetLimit": { "Amount": "20", "Unit": "USD" },
  "TimeUnit": "DAILY",
  "BudgetType": "COST",
  "CostFilters": { "Service": ["${S3_SERVICE}"] }
}
JSON
cat > "${TMP}/notif-daily.json" <<JSON
[
  { "Notification": { "NotificationType": "ACTUAL", "ComparisonOperator": "GREATER_THAN", "Threshold": 100, "ThresholdType": "PERCENTAGE" },
    "Subscribers": [ { "SubscriptionType": "EMAIL", "Address": "${ALERT_EMAIL}" } ] }
]
JSON

echo "==> Creating budget S3-Daily-20 (\$20/day)…"
aws budgets create-budget "${PROFILE_ARG[@]}" \
  --account-id "${ACCOUNT_ID}" \
  --budget "file://${TMP}/budget-daily.json" \
  --notifications-with-subscribers "file://${TMP}/notif-daily.json"

echo ""
echo "==> Done. Verify:"
echo "    aws budgets describe-budgets ${AWS_PROFILE:+--profile $AWS_PROFILE} --account-id ${ACCOUNT_ID} --query 'Budgets[].BudgetName'"
echo "    Console: https://us-east-1.console.aws.amazon.com/billing/home#/budgets"
echo "    (${ALERT_EMAIL} receives alerts directly — EMAIL budget subscribers need no confirmation.)"
