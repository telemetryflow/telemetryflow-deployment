#!/usr/bin/env bash
# =============================================================================
# Deploy TelemetryFlow ITSM with the chart helm/tfo-itsm.
#
# Usage:
#   bash itsm/scripts/deploy-itsm.sh [environment] [--dry-run] [helm args...]
#
#   environment  demo (default) | staging | production | eks-staging |
#                eks-production, or any helm/values/<env>/ folder
#   --dry-run    render the manifests only; the cluster is not contacted
#
# Environment variables:
#   MODE          own (default) | shared
#   NAMESPACE     default: telemetryflow
#   ECR_PASSWORD  ECR token; fetched with the aws CLI when unset
#
# helm/values/<env>/tfo-itsm-<env>[-shared].secrets.yaml is used when present
# (git-ignored; create it with itsm/scripts/generate-itsm-env.sh).
# =============================================================================
set -euo pipefail

RELEASE="telemetryflow-itsm"
NAMESPACE="${NAMESPACE:-telemetryflow}"
MODE="${MODE:-own}"
TIMEOUT="${TIMEOUT:-15m}"
AWS_REGION="${AWS_REGION:-ap-southeast-1}"
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
CHART_DIR="${REPO_DIR}/helm/tfo-itsm"

fail() { echo "ERROR: $*" >&2; exit 1; }

if [[ $# -gt 0 && "${1}" != -* ]]; then
  ENVIRONMENT="$1"
  shift
else
  ENVIRONMENT="${ENVIRONMENT:-demo}"
fi

DRY_RUN=false
EXTRA_ARGS=()
for arg in "$@"; do
  if [[ "$arg" == "--dry-run" ]]; then DRY_RUN=true; else EXTRA_ARGS+=("$arg"); fi
done

case "${MODE}" in
  own)    SUFFIX="" ;;
  shared) SUFFIX="-shared" ;;
  *)      fail "unknown MODE '${MODE}' (own or shared)" ;;
esac
OVERLAY="${REPO_DIR}/helm/values/${ENVIRONMENT}/tfo-itsm-${ENVIRONMENT}${SUFFIX}.yaml"
[[ -f "${OVERLAY}" ]] || fail "no ${MODE} overlay for '${ENVIRONMENT}': ${OVERLAY}"

VALUES=(-f "${OVERLAY}")
SECRET_VALUES="${OVERLAY%.yaml}.secrets.yaml"
[[ -f "${SECRET_VALUES}" ]] && VALUES+=(-f "${SECRET_VALUES}")

command -v helm >/dev/null 2>&1 || fail "helm not found"

render() {
  helm template "${RELEASE}" "${CHART_DIR}" --namespace "${NAMESPACE}" \
    "${VALUES[@]}" "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}" "$@"
}

echo "==> ITSM ${ENVIRONMENT} (${MODE}), release ${RELEASE}, namespace ${NAMESPACE}"
helm lint "${CHART_DIR}" "${VALUES[@]}" "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}" >/dev/null ||
  fail "helm lint failed"

if ${DRY_RUN}; then
  render
  exit 0
fi

# Refuse to install placeholder secrets. The rendered values are not printed.
APP_ENV="$(render --show-only templates/app-env.yaml)"
SECRET_DOC="$(awk '/^---/{s=0} /^kind: Secret/{s=1} s' <<<"${APP_ENV}")"
if [[ "${SECRET_DOC}" == *"<CHANGE_ME>"* ]]; then
  fail "secrets still hold <CHANGE_ME>. Run itsm/scripts/generate-itsm-env.sh ${ENVIRONMENT} ${MODE} and fill in the rest."
fi

command -v kubectl >/dev/null 2>&1 || fail "kubectl not found"
echo "==> Cluster context: $(kubectl config current-context 2>/dev/null || echo unknown)"

# With secrets.create=false the Secret must exist before the pods start.
if [[ -z "${SECRET_DOC}" ]]; then
  kubectl get secret tfo-itsm-backend-secrets -n "${NAMESPACE}" >/dev/null 2>&1 ||
    fail "Secret tfo-itsm-backend-secrets is missing in '${NAMESPACE}' (provision it through ESO/Vault first)"
fi

# Replacing these keys makes stored data unreadable: compare with the live Secret.
if [[ -n "${SECRET_DOC}" && "${ALLOW_KEY_CHANGE:-}" != "yes" ]]; then
  for name in ENCRYPTION_KEY API_KEY_HASH_SECRET MFA_ENCRYPTION_KEY LLM_ENCRYPTION_KEY \
    ITSM_ENCRYPTION_KEY TICKET_FINGERPRINT_KEY; do
    live="$(kubectl get secret tfo-itsm-backend-secrets -n "${NAMESPACE}" \
      -o "jsonpath={.data.${name}}" 2>/dev/null || true)"
    [[ -n "${live}" ]] || continue
    next="$(awk -v k="${name}:" '$1 == k { gsub(/"/, "", $2); printf "%s", $2 }' <<<"${SECRET_DOC}" | base64 | tr -d '\n')"
    [[ "${live}" == "${next}" ]] ||
      fail "${name} differs from the live Secret. Restore the original value (or set ALLOW_KEY_CHANGE=yes)."
  done
fi

# Switching an existing own-mode release to shared would leave its data behind.
if [[ "${MODE}" == "shared" ]] &&
  kubectl get statefulset tfo-itsm-postgres -n "${NAMESPACE}" >/dev/null 2>&1 &&
  [[ "${ALLOW_TOPOLOGY_SWITCH:-}" != "yes" ]]; then
  fail "this release runs its own datastores; migrate the data first, then set ALLOW_TOPOLOGY_SWITCH=yes"
fi

if [[ -z "${ECR_PASSWORD:-}" ]] && command -v aws >/dev/null 2>&1; then
  ECR_PASSWORD="$(aws ecr get-login-password --region "${AWS_REGION}" 2>/dev/null || true)"
fi
if [[ -n "${ECR_PASSWORD:-}" ]]; then
  EXTRA_ARGS+=(--set "imagePullSecrets.ecr.password=${ECR_PASSWORD}")
else
  echo "WARN: no ECR token; an existing tfo-itsm-ecr-secret is reused if present."
fi

FIRST_INSTALL=false
helm status "${RELEASE}" -n "${NAMESPACE}" >/dev/null 2>&1 || FIRST_INSTALL=true

helm upgrade --install "${RELEASE}" "${CHART_DIR}" \
  "${VALUES[@]}" \
  --namespace "${NAMESPACE}" --create-namespace \
  --timeout "${TIMEOUT}" --wait \
  "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}"

# The backend reads the default organization at start-up, before the first seed ran.
if ${FIRST_INSTALL}; then
  kubectl rollout restart deployment/tfo-itsm-backend -n "${NAMESPACE}"
  kubectl rollout status deployment/tfo-itsm-backend -n "${NAMESPACE}" --timeout="${TIMEOUT}"
fi

echo "==> Done. kubectl get pods -n ${NAMESPACE} -l app.kubernetes.io/part-of=telemetryflow-itsm"
