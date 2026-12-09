#!/usr/bin/env bash
# deploy-eks-production.sh — thin wrapper: EKS production (cluster tfo-eks-prod).
# Refuses unless the current context is tfo-eks-prod (ALLOW_PROD_CONTEXT=1 to override).
# All args forwarded to deploy-eks.sh.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
exec bash "${SCRIPT_DIR}/deploy-eks.sh" production "$@"
