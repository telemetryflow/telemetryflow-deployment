#!/usr/bin/env bash
# =============================================================================
# deploy-eks.sh  <staging|production>
# Deploy TelemetryFlow (TFO) to an AWS **managed EKS** cluster.
#
# Mirrors the proven deploy-demo.sh flow (install-crds, metrics-server check,
# OTLP/gRPC TLS secrets, helm upgrade --install) but targets EKS:
#   - kubeconfig via `aws eks update-kubeconfig` (cluster tfo-eks-<suffix>)
#   - creates a gp3 StorageClass (EBS CSI addon is installed by terraform, but
#     the gp3 StorageClass itself is not — overlays request storageClass: gp3)
#   - namespace observability, release telemetryflow (global standard)
#
# Cluster / infra source of truth: terraform/modules/eks + environment/.../tfo-eks
#   - cluster name   : tfo-eks-staging | tfo-eks-prod   (eks_cluster_name + eks_name_env)
#   - node group     : tfo-worker-node, nodes labeled service=observability (3 AZs)
#   - auth           : EKS Pod Identity (NOT IRSA SA annotations)
#   - region         : ap-southeast-1
#
# PREREQS (installed out-of-band, like metrics-server for demo):
#   - an ingress controller for ingressClassName: nginx (ingress-nginx)
#   - metrics-server (K8s CPU/Mem charts)
#
# Usage:
#   bash scripts/deploy-eks.sh staging
#   bash scripts/deploy-eks.sh production --profile my-sso --region ap-southeast-1
#   bash scripts/deploy-eks.sh staging --dry-run
#   bash scripts/deploy-eks.sh staging --set tfoBackend.image.tag=2.6.0
# =============================================================================
set -euo pipefail

ENV_ARG="${1:-}"; shift || true
case "${ENV_ARG}" in
  staging)
    EKS_SUFFIX="staging"; ENV_DIR="eks-staging"; OVERLAY="tfo-eks-staging.yaml"
    TIMEOUT_DEFAULT="15m"
    DOMAIN="platform-eks-staging.telemetryflow.id"
    BACKEND_HOST="api-eks-staging.telemetryflow.id"
    BULLBOARD_HOST="bullboard-eks-staging.telemetryflow.id"
    PROD=false ;;
  production|prod)
    EKS_SUFFIX="prod"; ENV_DIR="eks-production"; OVERLAY="tfo-eks-production.yaml"
    TIMEOUT_DEFAULT="20m"
    DOMAIN="platform-eks.telemetryflow.id"
    BACKEND_HOST="api-eks.telemetryflow.id"
    BULLBOARD_HOST="bullboard-eks.telemetryflow.id"
    PROD=true ;;
  *)
    echo "Usage: bash scripts/deploy-eks.sh <staging|production> [helm/aws flags]"; exit 1 ;;
esac

RELEASE="telemetryflow"
NAMESPACE="${NAMESPACE:-observability}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CHART_DIR="$(cd "${SCRIPT_DIR}/../helm/telemetryflow" && pwd)"
MANIFEST_DIR="$(cd "${SCRIPT_DIR}/../helm/values/${ENV_DIR}" && pwd)"
TIMEOUT="${TIMEOUT:-${TIMEOUT_DEFAULT}}"
AWS_REGION="${AWS_REGION:-ap-southeast-1}"
EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-tfo-eks-${EKS_SUFFIX}}"
VIZ_HOST="${DOMAIN}"

# Flags: --profile <p>, --region <r> consumed here; everything else -> helm.
AWS_PROFILE_ARG=()
EXTRA_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) [[ $# -ge 2 ]] || { echo "ERROR: --profile needs a value"; exit 1; }; AWS_PROFILE_ARG=(--profile "$2"); shift 2 ;;
    --region)  [[ $# -ge 2 ]] || { echo "ERROR: --region needs a value"; exit 1; };  AWS_REGION="$2"; shift 2 ;;
    *)         EXTRA_ARGS+=("$1"); shift ;;
  esac
done

echo "==> Target environment : eks-${ENV_ARG}"
echo "==> EKS cluster        : ${EKS_CLUSTER_NAME}  (region ${AWS_REGION})"
echo "==> Chart directory    : ${CHART_DIR}"
echo "==> Overlay            : ${MANIFEST_DIR}/${OVERLAY}"
echo "==> Release / Namespace: ${RELEASE} / ${NAMESPACE}"
echo "==> Frontend host      : ${VIZ_HOST}"
echo ""

command -v helm    >/dev/null 2>&1 || { echo "ERROR: helm not found"; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "ERROR: kubectl not found"; exit 1; }
command -v aws     >/dev/null 2>&1 || { echo "ERROR: aws CLI not found (needed for EKS kubeconfig)"; exit 1; }
for f in "${CHART_DIR}/values.yaml" "${CHART_DIR}/Chart.yaml" "${MANIFEST_DIR}/${OVERLAY}"; do
  [[ -f "$f" ]] || { echo "ERROR: required file not found: ${f}"; exit 1; }
done

# --------------------------------------------------------------------------
# Kubeconfig for the EKS cluster
# --------------------------------------------------------------------------
echo "==> aws eks update-kubeconfig --name ${EKS_CLUSTER_NAME} ..."
aws eks update-kubeconfig --name "${EKS_CLUSTER_NAME}" --region "${AWS_REGION}" "${AWS_PROFILE_ARG[@]+"${AWS_PROFILE_ARG[@]}"}"
echo "==> Context: $(kubectl config current-context 2>/dev/null || echo unknown)"
echo ""

if [[ "${PROD}" == "true" ]]; then
  CTX="$(kubectl config current-context 2>/dev/null || echo '')"
  case "${CTX}" in
    *tfo-eks-prod*) : ;;
    *)
      if [[ "${ALLOW_PROD_CONTEXT:-0}" != "1" ]]; then
        echo "ERROR: production deploy refused: context '${CTX}' is not tfo-eks-prod."
        echo "       Re-run with ALLOW_PROD_CONTEXT=1 if you are certain."; exit 1
      fi ;;
  esac
fi

# CRDs (Prometheus Operator ServiceMonitor etc.)
echo "==> Installing CRDs..."
bash "${SCRIPT_DIR}/install-crds.sh" || echo "WARN: CRD install skipped/failed — ServiceMonitors won't render."
echo ""

echo "==> Checking metrics-server..."
kubectl get apiservice v1beta1.metrics.k8s.io >/dev/null 2>&1 \
  && echo "==> metrics-server: available" \
  || echo "WARN: metrics-server not found — K8s CPU/Mem charts will be empty."
echo ""

# --------------------------------------------------------------------------
# gp3 StorageClass (EBS CSI addon is installed by terraform; the SC is not).
# Idempotent. Overlays request storageClass: gp3 for every PVC.
# --------------------------------------------------------------------------
if kubectl get storageclass gp3 >/dev/null 2>&1; then
  echo "==> StorageClass gp3 present — skipping."
else
  echo "==> Creating StorageClass gp3 (ebs.csi.aws.com, WaitForFirstConsumer)..."
  kubectl apply -f - <<'YAML'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: gp3
  annotations:
    storageclass.kubernetes.io/is-default-class: "false"
provisioner: ebs.csi.aws.com
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
reclaimPolicy: Delete
parameters:
  type: gp3
  encrypted: "true"
YAML
fi
echo ""

# --------------------------------------------------------------------------
# Optional ECR token (only if images are mirrored to ECR; docker.io images
# need no secret). Guarded — injected by CI as ECR_PASSWORD, else skipped.
# --------------------------------------------------------------------------
if [[ -n "${ECR_PASSWORD:-}" ]]; then
  EXTRA_ARGS+=(--set "imagePullSecrets.ecr.password=${ECR_PASSWORD}")
  echo "==> ECR token injected (imagePullSecrets.ecr.password)"; echo ""
fi

# --------------------------------------------------------------------------
# OTLP/gRPC receiver TLS secrets (secure-by-default; minted BEFORE helm so the
# backend + collector pods can mount them on first start). Idempotent.
# --------------------------------------------------------------------------
OTLP_GRPC_TLS_SECRET="${OTLP_GRPC_TLS_SECRET:-tfo-backend-otlp-grpc-tls}"
if kubectl get secret "${OTLP_GRPC_TLS_SECRET}" -n "${NAMESPACE}" >/dev/null 2>&1; then
  echo "==> Backend OTLP/gRPC TLS secret present — skipping."
else
  echo "==> Minting backend OTLP/gRPC TLS secret..."
  NAMESPACE="${NAMESPACE}" SECRET_NAME="${OTLP_GRPC_TLS_SECRET}" \
    SERVICE="${OTLP_GRPC_TLS_SERVICE:-tfo-backend}" \
    bash "${SCRIPT_DIR}/generate-otlp-grpc-tls.sh" --apply
fi
COLLECTOR_OTLP_GRPC_TLS_SECRET="${COLLECTOR_OTLP_GRPC_TLS_SECRET:-tfo-collector-grpc-tls}"
if kubectl get secret "${COLLECTOR_OTLP_GRPC_TLS_SECRET}" -n "${NAMESPACE}" >/dev/null 2>&1; then
  echo "==> Collector OTLP/gRPC TLS secret present — skipping."
else
  echo "==> Minting collector OTLP/gRPC TLS secret..."
  NAMESPACE="${NAMESPACE}" SECRET_NAME="${COLLECTOR_OTLP_GRPC_TLS_SECRET}" \
    SERVICE="${COLLECTOR_OTLP_GRPC_TLS_SERVICE:-tfo-collector}" \
    bash "${SCRIPT_DIR}/generate-otlp-grpc-tls.sh" --apply
fi
echo ""

echo "==> Running helm upgrade --install..."
helm upgrade --install "${RELEASE}" "${CHART_DIR}" \
  -f "${CHART_DIR}/values.yaml" \
  -f "${MANIFEST_DIR}/${OVERLAY}" \
  --namespace "${NAMESPACE}" \
  --create-namespace \
  --set global.createNamespace=false \
  --timeout "${TIMEOUT}" \
  --wait \
  "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}"

echo ""
echo "==> Deployment complete."
echo "    Frontend : https://${VIZ_HOST}"
echo "    API      : https://${BACKEND_HOST}"
echo "    BullMQ   : https://${BULLBOARD_HOST}"
echo ""
echo "==> Verify:"
echo "    kubectl get pods -n ${NAMESPACE}"
echo "    kubectl get pvc  -n ${NAMESPACE}   # should be Bound on gp3"
echo "    kubectl get ingress -n ${NAMESPACE}"
