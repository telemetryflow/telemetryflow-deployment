#!/usr/bin/env bash
# =============================================================================
# deploy-production.sh
# Deploy TelemetryFlow (TFO) to the production environment
#
# Namespace : observability
# Domain    : telemetryflow.id           (frontend)
#             api.telemetryflow.id       (backend)
#             (BullMQ board via port-forward only)
# Replicas  : 2–8 (HPA), PDB enabled
# Seeds     : disabled
# TLS       : terminated at reverse proxy / LoadBalancer
#
# Manifest  : helm/values/production/tfo-production.yaml  (self-contained)
#
# IMPORTANT: Provision secrets before running this script.
#   Placeholder manifests (fill, then apply): helm/values/production/secrets/
#
#   Required secrets:
#     tfo-backend-secrets     — database passwords, JWT/session/encryption keys
#     tfo-agent-secret        — TELEMETRYFLOW_API_KEY_ID, TELEMETRYFLOW_API_KEY_SECRET
#     tfo-postgresql-secret   — PostgreSQL credentials
#     tfo-clickhouse-secret   — ClickHouse credentials
#     tfo-redis-secret        — Redis credentials
#     tfo-nats-secret         — NATS credentials
#
# Usage:
#   bash scripts/deploy-production.sh
#   bash scripts/deploy-production.sh --dry-run
#   bash scripts/deploy-production.sh --set tfoBackend.image.tag=2.6.0
#   SKIP_COLLECTORS=1 bash scripts/deploy-production.sh  # core stack only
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
MANIFEST_DIR="$(cd "${SCRIPT_DIR}/../helm/values/production" && pwd)"
MANIFEST="tfo-production.yaml"
TIMEOUT="${TIMEOUT:-20m}"   # allow time for HA replicas, migrations, agent registration

DOMAIN="platform.telemetryflow.id"
BACKEND_HOST="api.telemetryflow.id"
VIZ_HOST="${DOMAIN}"

# ClickHouse S3 storage — idempotent node-role IAM prereq (see IAM block below).
# ClickHouse native S3 is currently DEMO-ONLY; production keeps CH on block storage,
# so this defaults OFF. To adopt S3 in production later, point these at THIS
# environment's OWN bucket/role/profile (never the demo bucket):
#   ENSURE_CLICKHOUSE_S3_IAM=true CLICKHOUSE_S3_BUCKET=<prod-bucket> \
#   CLICKHOUSE_S3_ROLE=<prod-node-role> AWS_DEPLOY_PROFILE=<prod-profile> bash ...
ENSURE_CLICKHOUSE_S3_IAM="${ENSURE_CLICKHOUSE_S3_IAM:-false}"
CLICKHOUSE_S3_ROLE="${CLICKHOUSE_S3_ROLE:-tfo-ec2-role}"
CLICKHOUSE_S3_BUCKET="${CLICKHOUSE_S3_BUCKET:-}"

# Pass through any extra arguments (e.g. --dry-run, --set image.tag=X).
# NOTE: production has NO --reset-clickhouse (that destructive path is demo/staging
# only); a prod CH reset must be done deliberately by hand.
EXTRA_ARGS=("$@")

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

# Verify namespace exists (production secrets must be pre-provisioned;
# the production overlay sets secrets.create: false)
if ! kubectl get namespace "${NAMESPACE}" >/dev/null 2>&1; then
  echo "ERROR: Namespace '${NAMESPACE}' does not exist."
  echo "       Create it and provision secrets first:"
  echo "       kubectl create namespace ${NAMESPACE}"
  echo "       kubectl apply -f helm/values/production/secrets/   # fill placeholders first"
  exit 1
fi

# Verify required secrets exist
echo "==> Verifying required secrets..."
for SECRET in tfo-backend-secrets tfo-agent-secret tfo-postgresql-secret tfo-clickhouse-secret tfo-redis-secret tfo-nats-secret; do
  if ! kubectl get secret "${SECRET}" -n "${NAMESPACE}" >/dev/null 2>&1; then
    echo "ERROR: Secret '${SECRET}' not found in namespace '${NAMESPACE}'."
    echo "       Fill and apply: helm/values/production/secrets/tfo-prod-secret-*.yaml"
    exit 1
  fi
done
echo "==> All required secrets verified."
echo ""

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
# Idempotent IAM prereq for ClickHouse S3 storage. OFF by default in production
# (S3 is demo-only); runs only when ENSURE_CLICKHOUSE_S3_IAM=true AND a bucket is
# set for THIS env. Check-if-not-exist — only attaches the inline policy when it
# is MISSING, so a normal redeploy performs NO IAM write.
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
# PROD: swap for a cert-manager Certificate (same keys) + agent ca_file for
# verified TLS. Override via COLLECTOR_OTLP_GRPC_TLS_SECRET / _SERVICE.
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
  bash "${SCRIPT_DIR}/deploy-tfo-collectors.sh" --env production || {
    echo "WARN: One or more collectors failed to install."
    echo "      Run manually: bash scripts/deploy-tfo-collectors.sh --env production --list"
  }
fi
echo ""

echo "    Frontend : https://${VIZ_HOST}"
echo "    API      : https://${BACKEND_HOST}"
echo "    BullMQ   : bullboard.telemetryflow.id (or) kubectl port-forward -n ${NAMESPACE} svc/tfo-bullboard 3000:3000"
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
