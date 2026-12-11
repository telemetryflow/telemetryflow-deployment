#!/usr/bin/env bash
# =============================================================================
# deploy-uptime.sh
# Deploy TelemetryFlow Uptime (TFO-Uptime) to the demo cluster.
#
# Namespace : telemetryflow                         (app tier — backend + frontend)
# Shares    : observability namespace datastores    (PostgreSQL, ClickHouse,
#             Redis, Valkey, queue-Valkey) already deployed for platform-demo.
#             TFO-Uptime writes to its OWN logical DB (telemetryflow_uptime_db)
#             and isolated cache/queue DB indexes — platform-demo data untouched.
# Domain    : uptime.telemetryflow.id               (frontend)
#             api-uptime.telemetryflow.id           (backend + Swagger at /api)
# Seeds     : enabled (demo users, sample monitors / status pages)
# Secrets   : chart-managed (secrets.create: true in the overlay)
# Collectors: none — Uptime does not ingest OTLP telemetry.
#
# Chart     : helm/tfo-uptime                              (centralized chart)
# Values    : helm/values/<env>/tfo-uptime-<env>.yaml       (per-environment)
#
# ENVIRONMENT selects the overlay (default: demo). e.g. ENVIRONMENT=staging
# resolves helm/values/staging/tfo-uptime-staging.yaml.
#
# Usage:
#   bash uptime/scripts/deploy-uptime.sh
#   ENVIRONMENT=demo bash uptime/scripts/deploy-uptime.sh --dry-run
#   bash uptime/scripts/deploy-uptime.sh --set backend.image.tag=2.6.0
# =============================================================================
set -euo pipefail

RELEASE="telemetryflow-uptime"
NAMESPACE="${NAMESPACE:-telemetryflow}"
ENVIRONMENT="${ENVIRONMENT:-demo}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
UPTIME_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_DIR="$(cd "${UPTIME_DIR}/.." && pwd)"
CHART_DIR="$(cd "${REPO_DIR}/helm/tfo-uptime" && pwd)"
VALUES_BASE="${CHART_DIR}/values.yaml"
VALUES_OVERLAY="${REPO_DIR}/helm/values/${ENVIRONMENT}/tfo-uptime-${ENVIRONMENT}.yaml"
TIMEOUT="${TIMEOUT:-15m}"
AWS_REGION="${AWS_REGION:-ap-southeast-1}"

DOMAIN="uptime.telemetryflow.id"
BACKEND_HOST="api-uptime.telemetryflow.id"

EXTRA_ARGS=("$@")

echo "==> Checking prerequisites..."
command -v helm    >/dev/null 2>&1 || { echo "ERROR: helm not found"; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "ERROR: kubectl not found"; exit 1; }

echo "==> Cluster context : $(kubectl config current-context 2>/dev/null || echo unknown)"
echo "==> Chart directory : ${CHART_DIR}"
echo "==> Environment     : ${ENVIRONMENT}"
echo "==> Overlay         : ${VALUES_OVERLAY}"
echo "==> Release         : ${RELEASE}"
echo "==> App namespace   : ${NAMESPACE}"
echo "==> Shared stores   : observability (reused, not re-deployed)"
echo "==> Frontend host   : ${DOMAIN}"
echo "==> Backend host    : ${BACKEND_HOST}"
echo ""

for f in "${VALUES_BASE}" "${CHART_DIR}/Chart.yaml" "${VALUES_OVERLAY}"; do
  [[ -f "$f" ]] || { echo "ERROR: required file not found: ${f}"; exit 1; }
done

# ---------------------------------------------------------------------------
# Pre-flight: confirm the shared datastores exist in the observability ns.
# Non-fatal (warn only) — a fresh demo may deploy platform + uptime together.
# ---------------------------------------------------------------------------
echo "==> Checking shared datastores in 'observability'..."
for svc in postgresql clickhouse cache-redis cache-valkey queue-valkey; do
  if kubectl get svc "${svc}" -n observability >/dev/null 2>&1; then
    echo "    [ok]   ${svc}.observability.svc.cluster.local"
  else
    echo "    [warn] ${svc} not found in 'observability' — deploy platform-demo first (deploy-demo.sh)."
  fi
done
echo ""

# ---------------------------------------------------------------------------
# ECR token refresh (imagePullSecrets.ecr). The dockerconfigjson token expires
# ~12h; fetch a fresh one at deploy time. ECR_PASSWORD may be injected by CI.
# ---------------------------------------------------------------------------
if [[ -n "${ECR_PASSWORD:-}" ]]; then
  echo "==> Using ECR token from environment (injected by the deploy pipeline)."
  EXTRA_ARGS+=(--set "imagePullSecrets.ecr.password=${ECR_PASSWORD}")
elif command -v aws >/dev/null 2>&1; then
  echo "==> Refreshing ECR login token..."
  ECR_PASSWORD="$(aws ecr get-login-password --region "${AWS_REGION}" ${AWS_PROFILE:+--profile "${AWS_PROFILE}"} 2>/dev/null || true)"
  if [[ -n "${ECR_PASSWORD}" ]]; then
    EXTRA_ARGS+=(--set "imagePullSecrets.ecr.password=${ECR_PASSWORD}")
    echo "==> ECR token injected (imagePullSecrets.ecr.password)"
  else
    echo "WARN: could not fetch ECR token — existing telemetryflow-ecr-secret will be reused (if any)."
  fi
else
  echo "WARN: aws CLI not found — cannot refresh ECR token."
fi
echo ""

# ---------------------------------------------------------------------------
# Precheck: lint + template
# ---------------------------------------------------------------------------
echo "==> Precheck (lint + template)..."
helm lint "${CHART_DIR}" -f "${VALUES_BASE}" -f "${VALUES_OVERLAY}" || true
helm template "${RELEASE}" "${CHART_DIR}" --namespace "${NAMESPACE}" \
  -f "${VALUES_BASE}" -f "${VALUES_OVERLAY}" \
  --set imagePullSecrets.ecr.password=precheck > /dev/null
echo "==> precheck OK"
echo ""

# ---------------------------------------------------------------------------
# Deploy
# ---------------------------------------------------------------------------
echo "==> Running helm upgrade --install..."
helm upgrade --install "${RELEASE}" "${CHART_DIR}" \
  -f "${VALUES_BASE}" \
  -f "${VALUES_OVERLAY}" \
  --namespace "${NAMESPACE}" \
  --create-namespace \
  --timeout "${TIMEOUT}" \
  --wait \
  "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}"

echo ""
echo "==> Deployment complete."
echo ""
echo "    Frontend : https://${DOMAIN}"
echo "    API      : https://${BACKEND_HOST}/api/v2"
echo "    Swagger  : https://${BACKEND_HOST}/api"
echo ""
echo "==> Verify:"
echo "    kubectl get pods -n ${NAMESPACE}"
echo "    kubectl logs -n ${NAMESPACE} -l app.kubernetes.io/name=tfo-uptime-backend -c run-migrations --tail=50"
echo "    kubectl logs -n ${NAMESPACE} -l app.kubernetes.io/name=tfo-uptime-backend -c run-seeds --tail=50"
