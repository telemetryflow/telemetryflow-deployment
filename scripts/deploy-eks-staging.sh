#!/usr/bin/env bash
# deploy-eks-staging.sh — thin wrapper: EKS staging (cluster tfo-eks-staging).
# All args forwarded to deploy-eks.sh (e.g. --profile, --dry-run, --set ...).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
exec bash "${SCRIPT_DIR}/deploy-eks.sh" staging "$@"
