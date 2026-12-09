#!/usr/bin/env bash
# =============================================================================
# deploy-staging.sh
# Deploy TelemetryFlow (TFO) to the staging environment
#
# Namespace : observability
# Domain    : demo.telemetryflow.id            (frontend)
#             api-staging.telemetryflow.id     (backend)
#             bullboard.demo.telemetryflow.id  (queue monitor)
# Seeds     : enabled (demo users, workspace, sample telemetry)
# Secrets   : chart-managed (secrets.create: true in the staging overlay)
#
# Manifest  : helm/values/staging/tfo-staging.yaml  (self-contained, single file)
#
# Usage:
#   bash scripts/deploy-staging.sh
#   bash scripts/deploy-staging.sh --dry-run
#   bash scripts/deploy-staging.sh --set tfoBackend.image.tag=2.6.0
#   SKIP_COLLECTORS=1 bash scripts/deploy-staging.sh   # core stack only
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
MANIFEST_DIR="$(cd "${SCRIPT_DIR}/../helm/values/staging" && pwd)"
MANIFEST="tfo-staging.yaml"
TIMEOUT="${TIMEOUT:-15m}"

DOMAIN="platform-staging.telemetryflow.id"
BACKEND_HOST="api-staging.telemetryflow.id"
VIZ_HOST="${DOMAIN}"
BULLBOARD_HOST="bullboard-staging.telemetryflow.id"

# ClickHouse S3 storage — idempotent node-role IAM prereq (see IAM block below).
# ClickHouse reads/writes its data on S3 via the instance role
# (use_environment_credentials); without s3:PutObject the s3_disk init fails and
# the pod CrashLoopBackOffs. Override per env with its OWN bucket/role/profile.
ENSURE_CLICKHOUSE_S3_IAM="${ENSURE_CLICKHOUSE_S3_IAM:-true}"
CLICKHOUSE_S3_ROLE="${CLICKHOUSE_S3_ROLE:-tfo-ec2-role}"
CLICKHOUSE_S3_BUCKET="${CLICKHOUSE_S3_BUCKET:-tfo-observability-112233445566-ap-southeast-1-an}"

# Arg parse: --reset-clickhouse / --yes are handled here; everything else passes
# through to helm (e.g. --dry-run, --set image.tag=X).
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
# Idempotent IAM prereq for ClickHouse S3 storage.
# Check-if-not-exist: only attach the inline policy when it is MISSING, so a
# normal redeploy performs NO IAM write. Runs only when ENSURE_CLICKHOUSE_S3_IAM=true
# AND a bucket is set for THIS environment.
# ---------------------------------------------------------------------------
if [ "${ENSURE_CLICKHOUSE_S3_IAM}" = "true" ]; then
  if [ -z "${CLICKHOUSE_S3_BUCKET}" ]; then
    echo "WARN: ENSURE_CLICKHOUSE_S3_IAM=true but CLICKHOUSE_S3_BUCKET is empty — skipping (set this env's own bucket)."
  elif command -v aws >/dev/null 2>&1; then
    AWS_PROFILE_ARG=""
    [ -n "${AWS_DEPLOY_PROFILE:-}" ] && AWS_PROFILE_ARG="--profile ${AWS_DEPLOY_PROFILE}"
    # shellcheck disable=SC2086
    if aws iam get-role-policy --role-name "${CLICKHOUSE_S3_ROLE}" --policy-name tfo-clickhouse-s3 ${AWS_PROFILE_ARG} >/dev/null 2>&1; then
      echo "==> IAM S3 policy already present on '${CLICKHOUSE_S3_ROLE}' — skipping (idempotent)."
    else
      echo "==> IAM S3 policy MISSING on '${CLICKHOUSE_S3_ROLE}' — attaching for bucket '${CLICKHOUSE_S3_BUCKET}'..."
      _tfo_s3_policy=$(cat <<JSON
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
)
      # shellcheck disable=SC2086
      if aws iam put-role-policy --role-name "${CLICKHOUSE_S3_ROLE}" --policy-name tfo-clickhouse-s3 --policy-document "${_tfo_s3_policy}" ${AWS_PROFILE_ARG}; then
        echo "    IAM S3 policy attached."
      else
        echo "WARN: failed to attach IAM S3 policy (insufficient perms / wrong profile)."
        echo "      ClickHouse S3 will CrashLoopBackOff until role '${CLICKHOUSE_S3_ROLE}' has s3:PutObject on the bucket."
      fi
    fi
  else
    echo "WARN: aws CLI not found — cannot ensure IAM S3 policy. Attach 'tfo-clickhouse-s3' to ${CLICKHOUSE_S3_ROLE} manually."
  fi
  echo ""
fi

# ---------------------------------------------------------------------------
# Optional: clean ClickHouse reset (--reset-clickhouse)
# ---------------------------------------------------------------------------
if [ "${RESET_CLICKHOUSE}" = "true" ]; then
  CURRENT_CTX="$(kubectl config current-context)"
  # Safety: DELETES the ClickHouse PVC (wipes local CH data). Only run on the TFO
  # staging, so a whitelabel/prod cluster is never wiped. Accept TFO/staging context
  # names plus "default" (the Lens IDE embedded terminal names the generated context
  # "default"). Override any other name with ALLOW_RESET_CONTEXT=1.
  case "${CURRENT_CTX}" in
    *TFO*|*tfo*|*staging*|*Staging*|*STAGING*|default) : ;;
    *)
      if [ "${ALLOW_RESET_CONTEXT:-0}" = "1" ]; then
        echo "WARN: --reset-clickhouse on context '${CURRENT_CTX}' (ALLOW_RESET_CONTEXT=1)."
      else
        echo "ERROR: --reset-clickhouse refused: context '${CURRENT_CTX}' is not the TFO staging."
        echo "       Expected a TFO/staging context or 'default' (Lens). Drop the flag, switch"
        echo "       context, or re-run with ALLOW_RESET_CONTEXT=1 if you are certain."
        exit 1
      fi ;;
  esac
  echo "==> --reset-clickhouse: 'helm uninstall ${RELEASE}' + DELETE ClickHouse PVC(s) in ns '${NAMESPACE}' (context '${CURRENT_CTX}') — local ClickHouse data WIPED."
  CH_PVCS="$(kubectl get pvc -n "${NAMESPACE}" -o name 2>/dev/null | grep -iE 'clickhouse|ch-data' || true)"
  echo "    PVCs to delete: ${CH_PVCS:-<none found>}"
  if [ "${ASSUME_YES}" != "true" ]; then
    read -r -p "    Type 'reset' to confirm: " _confirm
    [ "${_confirm}" = "reset" ] || { echo "Aborted."; exit 1; }
  fi
  echo "==> helm uninstall ${RELEASE}..."
  helm uninstall "${RELEASE}" --namespace "${NAMESPACE}" --wait --timeout "${TIMEOUT}" || \
    echo "    (release absent or already removed — continuing)"
  if [ -n "${CH_PVCS}" ]; then
    echo "==> Deleting ClickHouse PVC(s)..."
    # shellcheck disable=SC2086
    kubectl delete -n "${NAMESPACE}" ${CH_PVCS} || true
  fi
  echo "==> ClickHouse reset complete; proceeding to fresh install."
  echo ""
fi

# ---------------------------------------------------------------------------
# Deploy
# ---------------------------------------------------------------------------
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
# Collector OTLP/gRPC receiver TLS secret — agents export in-cluster over
# gRPC+TLS on tfo-collector:4317 (no internet egress). The collector mounts this
# at /etc/tfo/tls (tfoCollector.otlpGrpcTls); SAN = tfo-collector in-cluster DNS.
# Same generator, SERVICE=tfo-collector. Idempotent. Minted BEFORE helm upgrade.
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
# Per-cluster TFO Collectors
# Separate Helm releases (tfo-collector-<cluster>) on this platform cluster.
# Skip with SKIP_COLLECTORS=1 when only the core stack needs redeploying.
# ---------------------------------------------------------------------------
if [[ "${SKIP_COLLECTORS:-0}" == "1" ]]; then
  echo "==> Skipping per-cluster TFO Collectors (SKIP_COLLECTORS=1)"
else
  echo "==> Installing per-cluster TFO Collectors..."
  bash "${SCRIPT_DIR}/deploy-tfo-collectors.sh" --env staging || {
    echo "WARN: One or more collectors failed to install."
    echo "      Run manually: bash scripts/deploy-tfo-collectors.sh --env staging --list"
  }
fi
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
echo "==> Migration logs:"
echo "    kubectl logs -l app.kubernetes.io/name=tfo-backend -n ${NAMESPACE} -c run-migrations --tail=50"
echo ""
echo "==> K8s collector (tfo-agent-k8s) status:"
echo "    kubectl get deployment tfo-agent-k8s -n ${NAMESPACE}"
echo "    kubectl logs -l app.kubernetes.io/component=k8s-collector -n ${NAMESPACE} --tail=50"
echo ""
echo "==> K8s cluster auto-registration result:"
echo "    kubectl logs -l app.kubernetes.io/component=k8s-collector -n ${NAMESPACE} --tail=30 | grep -i 'cluster\|register\|sync\|error'"
