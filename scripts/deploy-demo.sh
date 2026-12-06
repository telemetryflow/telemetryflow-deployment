#!/usr/bin/env bash
# =============================================================================
# deploy-demo.sh
# Deploy TelemetryFlow (TFO) to the demo environment
#
# Namespace : observability
# Domain    : platform-demo.telemetryflow.id    (frontend)
#             api-demo.telemetryflow.id         (backend)
#             bullboard-demo.telemetryflow.id   (queue monitor)
# Seeds     : enabled (demo users, workspace, sample telemetry)
# Secrets   : chart-managed (secrets.create: true in the demo overlay)
# Collectors: none — demo runs a single in-cluster collector from the platform
#             chart; there are no per-cluster collector releases for demo.
#
# Manifest  : helm/values/demo/tfo-demo.yaml  (self-contained, single file)
#
# Usage:
#   bash scripts/deploy-demo.sh
#   bash scripts/deploy-demo.sh --dry-run
#   bash scripts/deploy-demo.sh --set tfoBackend.image.tag=2.6.0
#
# Ingress is rendered by the chart (className nginx, disabled by default in
# the overlay) — there is no separate Gateway API manifest step.
# =============================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
RELEASE="telemetryflow"
NAMESPACE="${NAMESPACE:-observability}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CHART_DIR="$(cd "${SCRIPT_DIR}/../helm/telemetryflow" && pwd)"
MANIFEST_DIR="$(cd "${SCRIPT_DIR}/../helm/values/demo" && pwd)"
MANIFEST="tfo-demo.yaml"
TIMEOUT="${TIMEOUT:-15m}"

DOMAIN="platform-demo.telemetryflow.id"
BACKEND_HOST="api-demo.telemetryflow.id"   # api-<env> scheme, not api.${DOMAIN}
VIZ_HOST="${DOMAIN}"
BULLBOARD_HOST="bullboard-demo.telemetryflow.id"

# Flags:
#   --reset-clickhouse  helm uninstall + DELETE the ClickHouse PVC(s) before the
#                       fresh install (clean CH reset; WIPES local CH data). Lets CH
#                       start empty-local and write to S3; breaks a full-disk deadlock.
#   --yes | -y          skip the interactive confirmation for --reset-clickhouse
# All other args pass through to helm (e.g. --dry-run, --set image.tag=X).
RESET_CLICKHOUSE=false
ASSUME_YES=false
EXTRA_ARGS=()
for arg in "$@"; do
  case "$arg" in
    --reset-clickhouse) RESET_CLICKHOUSE=true ;;
    --yes|-y)           ASSUME_YES=true ;;
    *)                  EXTRA_ARGS+=("$arg") ;;
  esac
done

# ---------------------------------------------------------------------------
# Pre-flight checks
# ---------------------------------------------------------------------------
echo "==> Checking prerequisites..."
command -v helm    >/dev/null 2>&1 || { echo "ERROR: helm not found"; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "ERROR: kubectl not found"; exit 1; }

echo "==> Cluster context : $(kubectl config current-context)"
echo "==> Chart directory : ${CHART_DIR}"
echo "==> Manifest        : ${MANIFEST_DIR}/${MANIFEST}"
echo "==> Release         : ${RELEASE}"
echo "==> Namespace       : ${NAMESPACE}"
echo "==> Backend host    : ${BACKEND_HOST}"
echo "==> Viz host        : ${VIZ_HOST}"
echo ""

for f in "${CHART_DIR}/values.yaml" "${CHART_DIR}/Chart.yaml" "${MANIFEST_DIR}/${MANIFEST}"; do
  [[ -f "$f" ]] || { echo "ERROR: required file not found: ${f}"; exit 1; }
done

# Install / verify CRDs (Prometheus Operator ServiceMonitor etc.)
echo "==> Installing CRDs (Prometheus Operator)..."
bash "${SCRIPT_DIR}/install-crds.sh" || {
  echo "WARN: CRD installation failed or was skipped. ServiceMonitor resources will not be rendered."
  echo "      Run manually: bash scripts/install-crds.sh"
}
echo ""

# Check metrics-server (required for K8s CPU/Memory usage charts)
echo "==> Checking metrics-server availability..."
if kubectl get apiservice v1beta1.metrics.k8s.io >/dev/null 2>&1; then
  echo "==> metrics-server: available"
else
  echo "WARN: metrics-server not found — Kubernetes CPU/Memory usage charts will be empty."
  echo "      Install metrics-server:"
  echo "      kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml"
  echo "      Proceeding (set metrics_api: false in the agent manifest to suppress warnings)."
fi
echo ""

# ---------------------------------------------------------------------------
# ECR token refresh (imagePullSecrets.ecr)
# The dockerconfigjson token expires ~12h; fetch a fresh one at deploy time
# when the AWS CLI is available. The chart creates the secret from it.
# ---------------------------------------------------------------------------
if [[ -n "${ECR_PASSWORD:-}" ]]; then
  echo "==> Using ECR token from environment (injected by the deploy pipeline)."
  EXTRA_ARGS+=(--set "imagePullSecrets.ecr.password=${ECR_PASSWORD}")
elif command -v aws >/dev/null 2>&1; then
  echo "==> Refreshing ECR login token..."
  ECR_PASSWORD="$(aws ecr get-login-password --region "${AWS_REGION:-ap-southeast-1}" --profile "${AWS_PROFILE:-112233445566_AdministratorAccess}" 2>/dev/null || true)"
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
# Deploy
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# ClickHouse S3 IAM prereq (idempotent, check-if-not-exist). ClickHouse uses S3
# as its source-of-truth part store via the node instance role
# (use_environment_credentials); without s3:PutObject on the bucket the s3_disk
# init fails -> CrashLoopBackOff. Only attach when the inline policy is MISSING,
# so a normal redeploy performs NO IAM write.
# ---------------------------------------------------------------------------
CLICKHOUSE_S3_ROLE="${CLICKHOUSE_S3_ROLE:-tfo-ec2-role}"
CLICKHOUSE_S3_BUCKET="${CLICKHOUSE_S3_BUCKET:-tfo-observability-112233445566-ap-southeast-1-an}"
if [[ "${ENSURE_CLICKHOUSE_S3_IAM:-true}" == "true" && -n "${CLICKHOUSE_S3_BUCKET}" ]]; then
  if command -v aws >/dev/null 2>&1; then
    _awsp=(--profile "${AWS_PROFILE:-112233445566_AdministratorAccess}")
    if aws iam get-role-policy --role-name "${CLICKHOUSE_S3_ROLE}" --policy-name tfo-clickhouse-s3 "${_awsp[@]}" >/dev/null 2>&1; then
      echo "==> IAM S3 policy already present on '${CLICKHOUSE_S3_ROLE}' — skipping (idempotent)."
    else
      echo "==> IAM S3 policy MISSING on '${CLICKHOUSE_S3_ROLE}' — attaching for bucket '${CLICKHOUSE_S3_BUCKET}'..."
      _tfo_s3_policy="$(cat <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    { "Sid": "TfoClickhouseS3Obj", "Effect": "Allow",
      "Action": ["s3:GetObject","s3:PutObject","s3:DeleteObject","s3:AbortMultipartUpload"],
      "Resource": "arn:aws:s3:::${CLICKHOUSE_S3_BUCKET}/*" },
    { "Sid": "TfoClickhouseS3List", "Effect": "Allow",
      "Action": ["s3:ListBucket","s3:GetBucketLocation"],
      "Resource": "arn:aws:s3:::${CLICKHOUSE_S3_BUCKET}" }
  ]
}
JSON
)"
      if aws iam put-role-policy --role-name "${CLICKHOUSE_S3_ROLE}" --policy-name tfo-clickhouse-s3 --policy-document "${_tfo_s3_policy}" "${_awsp[@]}"; then
        echo "    IAM S3 policy attached."
      else
        echo "WARN: failed to attach IAM S3 policy (insufficient perms / wrong profile)."
        echo "      ClickHouse S3 will CrashLoopBackOff until '${CLICKHOUSE_S3_ROLE}' has s3:PutObject on the bucket."
      fi
    fi
  else
    echo "WARN: aws CLI not found — cannot ensure ClickHouse S3 IAM policy."
  fi
fi

# ---------------------------------------------------------------------------
# Optional: clean ClickHouse reset (--reset-clickhouse)
# ---------------------------------------------------------------------------
if [[ "${RESET_CLICKHOUSE}" == "true" ]]; then
  CURRENT_CTX="$(kubectl config current-context)"
  # Safety: DELETES the ClickHouse PVC (wipes local CH data). Only run on the TFO
  # demo, so a whitelabel/prod cluster is never wiped. deploy-demo.sh is demo-only
  # by design (staging/prod use their own scripts, which have no --reset-clickhouse),
  # so the TFO/demo context names plus "default" are accepted — the Lens IDE embedded
  # terminal names the demo's generated context "default". Override with
  # ALLOW_RESET_CONTEXT=1 for any other context name.
  case "${CURRENT_CTX}" in
    *TFO*|*tfo*|*demo*|*Demo*|*DEMO*|default) : ;;
    *)
      if [[ "${ALLOW_RESET_CONTEXT:-0}" == "1" ]]; then
        echo "WARN: --reset-clickhouse on context '${CURRENT_CTX}' (ALLOW_RESET_CONTEXT=1)."
      else
        echo "ERROR: --reset-clickhouse refused: context '${CURRENT_CTX}' is not the TFO demo."
        echo "       Expected TFO-PLATFORM-DEMO / 'default' (Lens). Drop the flag, switch"
        echo "       context, or re-run with ALLOW_RESET_CONTEXT=1 if you are certain."
        exit 1
      fi ;;
  esac
  echo "==> --reset-clickhouse: 'helm uninstall ${RELEASE}' + DELETE ClickHouse PVC(s) in ns '${NAMESPACE}' (context '${CURRENT_CTX}') — local ClickHouse data WIPED."
  CH_PVCS="$(kubectl get pvc -n "${NAMESPACE}" -o name 2>/dev/null | grep -iE 'clickhouse|ch-data' || true)"
  echo "    PVCs to delete: ${CH_PVCS:-<none found>}"
  if [[ "${ASSUME_YES}" != "true" ]]; then
    read -r -p "    Type 'reset' to confirm: " _confirm
    [[ "${_confirm}" == "reset" ]] || { echo "Aborted."; exit 1; }
  fi
  echo "==> helm uninstall ${RELEASE}..."
  helm uninstall "${RELEASE}" --namespace "${NAMESPACE}" --wait --timeout "${TIMEOUT}" || \
    echo "    (release absent or already removed — continuing)"
  if [[ -n "${CH_PVCS}" ]]; then
    echo "==> Deleting ClickHouse PVC(s)..."
    # shellcheck disable=SC2086
    kubectl delete -n "${NAMESPACE}" ${CH_PVCS} || true
  fi
  echo "==> ClickHouse reset complete; proceeding to fresh install."
  echo ""
fi

# ---------------------------------------------------------------------------
# OTLP/gRPC receiver TLS secret (secure-by-default: gRPC ingest REQUIRES TLS).
# Provision the Secret the backend mounts at /etc/tfo/tls BEFORE the backend is
# deployed so the pod can mount it on first start (otherwise the secret-volume
# fails MountVolume.SetUp and the pod never starts). Idempotent: minted ONLY
# when absent, so a normal redeploy reuses the existing cert (no churn).
# Override via OTLP_GRPC_TLS_SECRET / OTLP_GRPC_TLS_SERVICE.
# ---------------------------------------------------------------------------
OTLP_GRPC_TLS_SECRET="${OTLP_GRPC_TLS_SECRET:-tfo-backend-otlp-grpc-tls}"
if kubectl get secret "${OTLP_GRPC_TLS_SECRET}" -n "${NAMESPACE}" >/dev/null 2>&1; then
  echo "==> OTLP/gRPC TLS secret '${OTLP_GRPC_TLS_SECRET}' present — skipping (idempotent)."
else
  echo "==> OTLP/gRPC TLS secret '${OTLP_GRPC_TLS_SECRET}' MISSING — minting via generate-otlp-grpc-tls.sh..."
  NAMESPACE="${NAMESPACE}" SECRET_NAME="${OTLP_GRPC_TLS_SECRET}" \
    SERVICE="${OTLP_GRPC_TLS_SERVICE:-tfo-backend}" \
    bash "${SCRIPT_DIR}/generate-otlp-grpc-tls.sh" --apply
fi
echo ""

# ---------------------------------------------------------------------------
# Collector OTLP/gRPC receiver TLS secret (demo: agents export in-cluster over
# gRPC+TLS on tfo-collector:4317, no internet egress). The collector mounts this
# at /etc/tfo/tls (tfoCollector.otlpGrpcTls); SAN = tfo-collector in-cluster DNS.
# Same generator, SERVICE=tfo-collector. Idempotent. Minted BEFORE helm upgrade
# so the collector pod can mount it on first start.
# Override via COLLECTOR_OTLP_GRPC_TLS_SECRET / COLLECTOR_OTLP_GRPC_TLS_SERVICE.
# ---------------------------------------------------------------------------
COLLECTOR_OTLP_GRPC_TLS_SECRET="${COLLECTOR_OTLP_GRPC_TLS_SECRET:-tfo-collector-grpc-tls}"
if kubectl get secret "${COLLECTOR_OTLP_GRPC_TLS_SECRET}" -n "${NAMESPACE}" >/dev/null 2>&1; then
  echo "==> Collector OTLP/gRPC TLS secret '${COLLECTOR_OTLP_GRPC_TLS_SECRET}' present — skipping (idempotent)."
else
  echo "==> Collector OTLP/gRPC TLS secret '${COLLECTOR_OTLP_GRPC_TLS_SECRET}' MISSING — minting via generate-otlp-grpc-tls.sh..."
  NAMESPACE="${NAMESPACE}" SECRET_NAME="${COLLECTOR_OTLP_GRPC_TLS_SECRET}" \
    SERVICE="${COLLECTOR_OTLP_GRPC_TLS_SERVICE:-tfo-collector}" \
    bash "${SCRIPT_DIR}/generate-otlp-grpc-tls.sh" --apply
fi
echo ""

echo "==> Running helm upgrade --install..."

helm upgrade --install "${RELEASE}" "${CHART_DIR}" \
  -f "${CHART_DIR}/values.yaml" \
  -f "${MANIFEST_DIR}/${MANIFEST}" \
  --namespace "${NAMESPACE}" \
  --create-namespace \
  --set global.createNamespace=false \
  --timeout "${TIMEOUT}" \
  --wait \
  "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}"

echo ""
echo "==> Deployment complete."
echo ""

# ---------------------------------------------------------------------------
# Demo credentials (seeded by initContainers.runSeeds)
# ---------------------------------------------------------------------------
echo "==> Demo credentials (seeded — change immediately if exposed):"
echo "    See helm/values/demo/tfo-demo.yaml (secrets + seed users)"
echo ""

echo "    Frontend : https://${VIZ_HOST}"
echo "    API      : https://${BACKEND_HOST}"
echo "    BullMQ   : https://${BULLBOARD_HOST}"
echo ""

# ---------------------------------------------------------------------------
# Post-deploy status hints
# ---------------------------------------------------------------------------
echo "==> Verify deployment:"
echo "    kubectl get pods -n ${NAMESPACE}"
echo ""
echo "==> HPA status:"
echo "    kubectl get hpa -n ${NAMESPACE}"
echo ""
echo "==> PDB status:"
echo "    kubectl get pdb -n ${NAMESPACE}"
echo ""
echo "==> Migration + seed logs:"
echo "    kubectl logs -l app.kubernetes.io/name=tfo-backend -n ${NAMESPACE} -c run-migrations --tail=50"
echo "    kubectl logs -l app.kubernetes.io/name=tfo-backend -n ${NAMESPACE} -c run-seeds --tail=50"
echo ""
echo "==> K8s collector (tfo-agent-k8s) status:"
echo "    kubectl get deployment tfo-agent-k8s -n ${NAMESPACE}"
echo "    kubectl logs -l app.kubernetes.io/component=k8s-collector -n ${NAMESPACE} --tail=50"
echo ""
echo "==> K8s cluster auto-registration result:"
echo "    kubectl logs -l app.kubernetes.io/component=k8s-collector -n ${NAMESPACE} --tail=30 | grep -i 'cluster\|register\|sync\|error'"
