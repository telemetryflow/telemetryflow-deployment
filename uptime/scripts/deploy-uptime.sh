#!/usr/bin/env bash
# =============================================================================
# deploy-uptime.sh
# Deploy TelemetryFlow Uptime (TFO-Uptime) to ANY environment.
#
# ENVIRONMENT selects the overlay folder/name. It may be given as the FIRST
# positional argument (preferred) or via the ENVIRONMENT env var; default demo.
# Any value with a matching overlay under helm/values/<env>/ works:
#   demo  staging  production  eks-staging  eks-production  (and any you add)
#
# MODE (env, default "own") selects the topology:
#   own     -> OWN-RESOURCES: app tier + a self-contained datastore stack
#              (PostgreSQL, ClickHouse, Redis, Valkey, queue-Valkey) all deployed
#              in the `telemetryflow` namespace. Overlay:
#              helm/values/<env>/tfo-uptime-<env>.yaml
#   shared  -> SHARED: app tier only; reuse the platform datastores in the
#              `observability` namespace. Overlay:
#              helm/values/<env>/tfo-uptime-<env>-shared.yaml
#
# Chart     : helm/tfo-uptime
# Namespace : telemetryflow (override with NAMESPACE=<ns>)
# Hosts     : read from the selected overlay's ingress blocks (per environment).
#
# Prefer the thin wrappers:
#   deploy-uptime.sh          (MODE=own)
#   deploy-uptime-shared.sh   (MODE=shared)
#
# Usage:
#   bash uptime/scripts/deploy-uptime.sh                      # demo, own
#   bash uptime/scripts/deploy-uptime.sh staging              # staging, own
#   bash uptime/scripts/deploy-uptime-shared.sh production    # production, shared
#   ENVIRONMENT=eks-staging bash uptime/scripts/deploy-uptime.sh --dry-run
#   bash uptime/scripts/deploy-uptime.sh staging --set backend.image.tag=2.6.0
# =============================================================================
set -euo pipefail

RELEASE="telemetryflow-uptime"
NAMESPACE="${NAMESPACE:-telemetryflow}"
MODE="${MODE:-own}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
UPTIME_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_DIR="$(cd "${UPTIME_DIR}/.." && pwd)"
CHART_DIR="$(cd "${REPO_DIR}/helm/tfo-uptime" && pwd)"
VALUES_BASE="${CHART_DIR}/values.yaml"
TIMEOUT="${TIMEOUT:-15m}"
AWS_REGION="${AWS_REGION:-ap-southeast-1}"

# ---------------------------------------------------------------------------
# Environment selection: first non-flag positional arg wins, else $ENVIRONMENT,
# else "demo". A leading "-" means the caller went straight to helm args.
# ---------------------------------------------------------------------------
if [[ $# -gt 0 && "${1}" != -* ]]; then
  ENVIRONMENT="${1}"
  shift
else
  ENVIRONMENT="${ENVIRONMENT:-demo}"
fi

VALUES_DIR="${REPO_DIR}/helm/values/${ENVIRONMENT}"
case "${MODE}" in
  own)    VALUES_OVERLAY="${VALUES_DIR}/tfo-uptime-${ENVIRONMENT}.yaml" ;;
  shared) VALUES_OVERLAY="${VALUES_DIR}/tfo-uptime-${ENVIRONMENT}-shared.yaml" ;;
  *) echo "ERROR: unknown MODE='${MODE}' (expected 'own' or 'shared')"; exit 1 ;;
esac

# Helpful error when the overlay is missing: list what IS available.
if [[ ! -f "${VALUES_OVERLAY}" ]]; then
  echo "ERROR: no ${MODE}-mode overlay for environment '${ENVIRONMENT}':"
  echo "       ${VALUES_OVERLAY}"
  echo ""
  echo "Available uptime environments (mode):"
  for f in "${REPO_DIR}"/helm/values/*/tfo-uptime-*.yaml; do
    [[ -e "$f" ]] || continue
    b="$(basename "$f")"; b="${b#tfo-uptime-}"; b="${b%.yaml}"
    if [[ "$b" == *-shared ]]; then echo "    ${b%-shared}  (shared)"; else echo "    ${b}  (own)"; fi
  done | sort -u
  exit 1
fi

# Display hosts come from the overlay's ingress blocks (backend first, then
# frontend) so the banner is always correct for the chosen environment.
BACKEND_HOST=""; DOMAIN=""
while IFS= read -r _h; do
  if [[ -z "${BACKEND_HOST}" ]]; then BACKEND_HOST="${_h}"; else DOMAIN="${_h}"; break; fi
done < <(grep -E '^[[:space:]]*- host:' "${VALUES_OVERLAY}" | sed -E 's/.*- host:[[:space:]]*//; s/["'"'"']//g; s/[[:space:]]*$//')
BACKEND_HOST="${BACKEND_HOST:-api-uptime.telemetryflow.id}"
DOMAIN="${DOMAIN:-uptime.telemetryflow.id}"

EXTRA_ARGS=("$@")

echo "==> Checking prerequisites..."
command -v helm    >/dev/null 2>&1 || { echo "ERROR: helm not found"; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "ERROR: kubectl not found"; exit 1; }

echo "==> Cluster context : $(kubectl config current-context 2>/dev/null || echo unknown)"
echo "==> Mode            : ${MODE}"
echo "==> Environment     : ${ENVIRONMENT}"
echo "==> Chart directory : ${CHART_DIR}"
echo "==> Overlay         : ${VALUES_OVERLAY}"
echo "==> Release         : ${RELEASE}"
echo "==> App namespace   : ${NAMESPACE}"
if [[ "${MODE}" == "shared" ]]; then
  echo "==> Datastores      : SHARED (reuse platform-demo stores in 'observability')"
else
  echo "==> Datastores      : OWN (deployed in '${NAMESPACE}')"
fi
echo "==> Frontend host   : ${DOMAIN}"
echo "==> Backend host    : ${BACKEND_HOST}"
echo ""

for f in "${VALUES_BASE}" "${CHART_DIR}/Chart.yaml" "${VALUES_OVERLAY}"; do
  [[ -f "$f" ]] || { echo "ERROR: required file not found: ${f}"; exit 1; }
done

# ---------------------------------------------------------------------------
# Pre-flight: in SHARED mode confirm the platform-demo datastores exist.
# Non-fatal (warn only) — a fresh demo may deploy platform + uptime together.
# ---------------------------------------------------------------------------
if [[ "${MODE}" == "shared" ]]; then
  echo "==> Checking shared datastores in 'observability'..."
  for svc in postgresql clickhouse cache-redis cache-valkey queue-valkey; do
    if kubectl get svc "${svc}" -n observability >/dev/null 2>&1; then
      echo "    [ok]   ${svc}.observability.svc.cluster.local"
    else
      echo "    [warn] ${svc} not found in 'observability' — deploy the platform first (scripts/deploy-${ENVIRONMENT}.sh)."
    fi
  done
  echo ""
fi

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
  --set-string "global.namespace=${NAMESPACE}" \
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
  --set-string "global.namespace=${NAMESPACE}" \
  --create-namespace \
  --timeout "${TIMEOUT}" \
  --wait \
  "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}"

echo ""
echo "==> Deployment complete (mode=${MODE})."
echo ""
echo "    Frontend : https://${DOMAIN}"
echo "    API      : https://${BACKEND_HOST}/api/v2"
echo "    Swagger  : https://${BACKEND_HOST}/api"
echo ""
echo "==> Verify:"
echo "    kubectl get pods -n ${NAMESPACE}"
echo "    kubectl logs -n ${NAMESPACE} -l app.kubernetes.io/name=tfo-uptime-backend -c run-migrations --tail=50"
echo "    kubectl logs -n ${NAMESPACE} -l app.kubernetes.io/name=tfo-uptime-backend -c run-seeds --tail=50"
