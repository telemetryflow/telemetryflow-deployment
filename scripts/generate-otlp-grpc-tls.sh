#!/usr/bin/env bash
set -euo pipefail

# =====================================================================
# generate-otlp-grpc-tls.sh
#   Provision the server TLS cert/key for the TelemetryFlow backend's
#   native OTLP/gRPC receiver (the ":4317" listener), as a Kubernetes
#   Secret the chart mounts read-only at /etc/tfo/tls.
#
#   The backend (secure-by-default) requires TLS for OTLP/gRPC:
#     OTLP_GRPC_TLS_CERT=/etc/tfo/tls/otlp-grpc.crt
#     OTLP_GRPC_TLS_KEY =/etc/tfo/tls/otlp-grpc.key
#   so the Secret MUST carry exactly those two keys. The chart wires the
#   mount from tfoBackend.otlpGrpcTls.secretName (see values + the
#   tfo-platform/deployment.yaml volume/volumeMount block).
#
#   This emits a self-signed cert (one-way TLS: the server presents it;
#   clients verify it — client auth is via API-key gRPC metadata, not
#   mTLS). For staging/production prefer a cert-manager Certificate or
#   your own CA; this helper targets the demo/in-cluster east-west hop.
#
#   SECURITY: this script EMBEDS no key material — it generates fresh
#   material at run time. Generated files land under a gitignored out
#   dir; never commit the cert, key, or filled Secret manifest.
# =====================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

NAMESPACE="${NAMESPACE:-observability}"
SECRET_NAME="${SECRET_NAME:-tfo-backend-otlp-grpc-tls}"
# In-cluster DNS of the backend Service (one per SAN). Override SERVICE/
# SERVICE_NAMESPACE if your release names differ.
SERVICE="${SERVICE:-tfo-backend}"
SERVICE_NAMESPACE="${SERVICE_NAMESPACE:-$NAMESPACE}"
CLUSTER_DOMAIN="${CLUSTER_DOMAIN:-cluster.local}"
DAYS="${DAYS:-825}"            # <=825d keeps modern TLS clients happy
OUT_DIR="${OUT_DIR:-$ROOT_DIR/.otlp-grpc-tls.out}"  # gitignored (*secret* / *.key)

CRT_KEY="otlp-grpc.crt"        # Secret data keys — MUST match env paths
KEY_KEY="otlp-grpc.key"

APPLY=false

usage(){ cat <<USAGE_EOF
generate-otlp-grpc-tls.sh — mint the OTLP/gRPC server TLS Secret.

Usage:
  $0 [--apply]

Options:
  --apply        kubectl apply the Secret to the cluster (current context).
                 Default: print the Secret manifest to stdout only.
  -h, --help     Show this help.

Environment overrides:
  NAMESPACE          Target namespace          (default: observability)
  SECRET_NAME        Secret name               (default: tfo-backend-otlp-grpc-tls)
  SERVICE            Backend Service name       (default: tfo-backend)
  SERVICE_NAMESPACE  Service namespace          (default: \$NAMESPACE)
  CLUSTER_DOMAIN     Cluster DNS domain         (default: cluster.local)
  DAYS               Cert validity in days      (default: 825)
  OUT_DIR            Scratch dir for cert/key   (default: .otlp-grpc-tls.out)

Examples:
  $0                                  # print manifest (review first)
  $0 --apply                          # generate + apply to \$NAMESPACE
  NAMESPACE=observability $0 --apply  # explicit namespace

After applying, (re)deploy so the pod mounts it:
  helm upgrade tfo helm/telemetryflow -n $NAMESPACE -f helm/values/demo/tfo-demo.yaml

IMPORTANT: run this BEFORE 'helm upgrade' so the Secret exists when the
backend starts. If it is missing the backend does NOT crash — it logs a
warning and skips only the gRPC receiver (HTTP OTLP ingest stays up).
USAGE_EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

command -v openssl >/dev/null 2>&1 || { echo "openssl is required" >&2; exit 1; }

SAN="DNS:${SERVICE}"
SAN="${SAN},DNS:${SERVICE}.${SERVICE_NAMESPACE}"
SAN="${SAN},DNS:${SERVICE}.${SERVICE_NAMESPACE}.svc"
SAN="${SAN},DNS:${SERVICE}.${SERVICE_NAMESPACE}.svc.${CLUSTER_DOMAIN}"
SAN="${SAN},DNS:localhost,IP:127.0.0.1"

mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR"
CRT_PATH="$OUT_DIR/$CRT_KEY"
KEY_PATH="$OUT_DIR/$KEY_KEY"

echo "Generating self-signed OTLP/gRPC server cert" >&2
echo "  CN=${SERVICE}.${SERVICE_NAMESPACE}.svc.${CLUSTER_DOMAIN}" >&2
echo "  SAN=${SAN}" >&2
echo "  validity=${DAYS}d  out=${OUT_DIR}" >&2

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$KEY_PATH" \
  -out "$CRT_PATH" \
  -days "$DAYS" \
  -subj "/CN=${SERVICE}.${SERVICE_NAMESPACE}.svc.${CLUSTER_DOMAIN}" \
  -addext "subjectAltName=${SAN}" \
  -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
  -addext "extendedKeyUsage=serverAuth" >/dev/null 2>&1
chmod 600 "$KEY_PATH"

# Build the Secret manifest (base64 via kubectl's dry-run so key names are
# exactly otlp-grpc.crt / otlp-grpc.key — what OTLP_GRPC_TLS_CERT/KEY expect).
MANIFEST="$(kubectl create secret generic "$SECRET_NAME" \
  --namespace "$NAMESPACE" \
  --from-file="${CRT_KEY}=${CRT_PATH}" \
  --from-file="${KEY_KEY}=${KEY_PATH}" \
  --dry-run=client -o yaml)"

if [ "$APPLY" = true ]; then
  echo "Applying Secret ${SECRET_NAME} to namespace ${NAMESPACE} (context: $(kubectl config current-context))" >&2
  printf '%s\n' "$MANIFEST" | kubectl apply -f -
  echo "Done. Now (re)deploy the backend so the pod mounts the Secret." >&2
else
  printf '%s\n' "$MANIFEST"
  echo "" >&2
  echo "Printed manifest only. Re-run with --apply to create it, or pipe to kubectl apply -f -." >&2
fi
