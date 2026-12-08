#!/usr/bin/env bash
# =============================================================================
# telemetryflow-update.lib.sh — shared library for the update-*.sh scripts
# DO NOT EXECUTE DIRECTLY — sourced by the environment wrappers
# (update-staging.sh / update-production.sh).
#
# Provides a data-safe `helm upgrade` path (never uninstalls, never wipes the
# namespace — unlike deploy-*.sh --reset-clickhouse) with:
#   - common flag parsing incl. semver-validated image tag overrides
#   - release-exists guard (never installs), prod context guard
#   - revision capture + one-command rollback
#   - optional backend/agent rollout restarts
#   - post-upgrade checks
#
# Layout (deployment repo):
#   chart   : scripts/../helm/telemetryflow
#   base    : <chart>/values.yaml
#   overlay : scripts/../helm/values/<env>/tfo-<env>.yaml
# =============================================================================

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
tfu_info()  { echo "==> $*"; }
tfu_warn()  { echo "WARN: $*"; }
tfu_error() { echo "ERROR: $*" >&2; exit 1; }

tfu_usage() {
  sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

# ---------------------------------------------------------------------------
# Semver validation — accepts optional leading 'v', pre-release and build
# suffixes (2.5.0, v1.3.2, 2.5.0-b4627d6, 1.2.3-rc.1+build.5).
# ---------------------------------------------------------------------------
tfu_is_semver() {
  [[ "${1}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]
}

# tfu_add_tag <helm-key> <value> <flag-name>
tfu_add_tag() {
  local key="$1" value="$2" flag="$3"
  tfu_is_semver "${value}" \
    || tfu_error "Invalid semver '${value}' for ${flag} (expected X.Y.Z, e.g. 2.5.6 or 1.3.2-rc.1)."
  HELM_ARGS+=(--set "${key}=${value}")
  TAG_NOTES+=("${key}=${value}")
}

# ---------------------------------------------------------------------------
# Environment configuration — mirrors the deploy-*.sh chart/overlay layout.
# ---------------------------------------------------------------------------
tfu_configure_env() {
  ENVIRONMENT="$1"
  local env_dir overlay_name
  case "${ENVIRONMENT}" in
    staging)
      env_dir="staging";    overlay_name="tfo-staging.yaml";    TIMEOUT="15m"
      ;;
    production|prod)
      ENVIRONMENT="production"
      env_dir="production"; overlay_name="tfo-production.yaml"; TIMEOUT="20m"
      REQUIRE_PROD_CONTEXT=1
      ;;
    demo)
      env_dir="demo";       overlay_name="tfo-demo.yaml";       TIMEOUT="15m"
      ;;
    eks-staging)
      env_dir="eks-staging";    overlay_name="tfo-eks-staging.yaml";    TIMEOUT="15m"
      ;;
    eks-production|eks-prod)
      ENVIRONMENT="eks-production"
      env_dir="eks-production"; overlay_name="tfo-eks-production.yaml"; TIMEOUT="20m"
      REQUIRE_PROD_CONTEXT=1
      ;;
    *)
      tfu_error "Unknown environment '${ENVIRONMENT}' (expected: staging | production | demo | eks-staging | eks-production)"
      ;;
  esac

  CHART_DIR="$(cd "${SCRIPT_DIR}/../helm/telemetryflow" && pwd)" \
    || tfu_error "Chart not found at ${SCRIPT_DIR}/../helm/telemetryflow"
  local overlay_dir
  overlay_dir="$(cd "${SCRIPT_DIR}/../helm/values/${env_dir}" && pwd)" \
    || tfu_error "Values overlay dir not found: ${SCRIPT_DIR}/../helm/values/${env_dir}"
  OVERLAY_FILE="${overlay_dir}/${overlay_name}"
  RELEASE="telemetryflow"
  NAMESPACE="${NAMESPACE:-observability}"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
tfu_parse_args() {
  ROLLBACK_TO=""
  RESTART_BACKEND=0
  RESTART_AGENTS=0
  HELM_ARGS=()
  TAG_NOTES=()

  while [[ $# -gt 0 ]]; do
    case $1 in
      --rollback)
        ROLLBACK_TO="previous"
        if [[ $# -ge 2 && "$2" =~ ^[0-9]+$ ]]; then
          ROLLBACK_TO="$2"; shift
        fi
        ;;
      --restart-backend) RESTART_BACKEND=1 ;;
      --restart-agents)  RESTART_AGENTS=1 ;;
      --help|-h)         tfu_usage ;;
      --backend-tag)   [[ $# -ge 2 ]] || tfu_error "--backend-tag requires a semver value";   tfu_add_tag tfoBackend.image.tag "$2" "$1";   shift ;;
      --viz-tag)       [[ $# -ge 2 ]] || tfu_error "--viz-tag requires a semver value";       tfu_add_tag tfoViz.image.tag "$2" "$1";       shift ;;
      --agent-tag)     [[ $# -ge 2 ]] || tfu_error "--agent-tag requires a semver value";     tfu_add_tag tfoAgent.image.tag "$2" "$1";     shift ;;
      --collector-tag) [[ $# -ge 2 ]] || tfu_error "--collector-tag requires a semver value"; tfu_add_tag tfoCollector.image.tag "$2" "$1"; shift ;;
      --platform-tag)  [[ $# -ge 2 ]] || tfu_error "--platform-tag requires a semver value";  tfu_add_tag tfoBackend.image.tag "$2" "$1";   tfu_add_tag tfoViz.image.tag "$2" "$1"; shift ;;
      *)               HELM_ARGS+=("$1") ;;
    esac
    shift
  done
}

# ---------------------------------------------------------------------------
# Pre-flight
# ---------------------------------------------------------------------------
tfu_preflight() {
  command -v helm    >/dev/null 2>&1 || tfu_error "helm not found"
  command -v kubectl >/dev/null 2>&1 || tfu_error "kubectl not found"
  [[ -f "${CHART_DIR}/values.yaml" ]] || tfu_error "Base values not found: ${CHART_DIR}/values.yaml"
  [[ -f "${OVERLAY_FILE}" ]]          || tfu_error "Values overlay not found: ${OVERLAY_FILE}"

  tfu_info "Environment     : ${ENVIRONMENT}"
  tfu_info "Cluster context : $(kubectl config current-context)"
  tfu_info "Chart directory : ${CHART_DIR}"
  tfu_info "Values overlay  : ${OVERLAY_FILE}"
  tfu_info "Release         : ${RELEASE}"
  tfu_info "Namespace       : ${NAMESPACE}"
  tfu_info "Timeout         : ${TIMEOUT}"
  if [[ ${#TAG_NOTES[@]} -gt 0 ]]; then
    tfu_info "Image overrides : ${TAG_NOTES[*]}"
  fi
  echo ""

  # Production must never be touched from a non-prod kube context.
  # Override the expected substring with PROD_CONTEXT_MATCH (default: PROD).
  if [[ "${REQUIRE_PROD_CONTEXT:-0}" == "1" ]]; then
    local ctx match
    ctx="$(kubectl config current-context)"
    match="${PROD_CONTEXT_MATCH:-PROD}"
    if [[ "${ctx}" != *"${match}"* ]]; then
      tfu_warn "Current context '${ctx}' does not look like a PRODUCTION context (missing '${match}')."
      tfu_warn "Select the prod context explicitly:  kubectl config use-context <TFO-PROD-context>"
      tfu_warn "Or override the guard:  PROD_CONTEXT_MATCH=<substr> bash $0 ..."
      tfu_error "Refusing to update production from a non-prod context. Re-run with the prod context active."
    fi
  fi

  # The release MUST already exist — this flow never installs.
  if ! RELEASE="${RELEASE}" helm list -n "${NAMESPACE}" -o json 2>/dev/null \
    | RELEASE="${RELEASE}" python3 -c 'import json,os,sys
try:
    rs = json.load(sys.stdin)
except Exception:
    rs = []
sys.exit(0 if isinstance(rs, list) and any(r.get("name") == os.environ["RELEASE"] for r in rs) else 1)'; then
    tfu_error "Release '${RELEASE}' not found in namespace '${NAMESPACE}'.
      This script only updates existing deployments (it never installs).
      For the initial install run: bash scripts/deploy-${ENVIRONMENT}.sh"
  fi

  CURRENT_REV="$(helm history "${RELEASE}" -n "${NAMESPACE}" -o json 2>/dev/null | python3 -c 'import json,sys
try:
    rs = json.load(sys.stdin)
    print(max(r["revision"] for r in rs))
except Exception:
    print("")')"
  [[ -n "${CURRENT_REV}" ]] || tfu_error "Could not read helm history for ${RELEASE} (network? retry)."
  PREV_REV="$((CURRENT_REV - 1))"
  tfu_info "Current revision : ${CURRENT_REV}"
  echo ""
}

# ---------------------------------------------------------------------------
# Rollback (exclusive — caller exits afterwards)
# ---------------------------------------------------------------------------
tfu_rollback() {
  local target="${ROLLBACK_TO}"
  if [[ "${target}" == "previous" ]]; then
    [[ "${PREV_REV}" -ge 1 ]] || tfu_error "No previous revision to roll back to (current: ${CURRENT_REV})."
    target="${PREV_REV}"
  fi
  tfu_info "Rolling back ${RELEASE} to revision ${target}..."
  helm rollback "${RELEASE}" "${target}" -n "${NAMESPACE}" --wait --timeout "${TIMEOUT}"
  tfu_info "Rollback complete. Verify: kubectl get pods -n ${NAMESPACE}"
}

# ---------------------------------------------------------------------------
# OTLP/gRPC receiver TLS secret (secure-by-default: gRPC ingest REQUIRES TLS).
# Provision the Secret the backend mounts at /etc/tfo/tls BEFORE helm upgrade
# so the pod can mount it (otherwise the secret-volume fails MountVolume.SetUp
# and the pod never starts). Idempotent: minted ONLY when absent, so a normal
# update reuses the existing cert (no churn). Override via
# OTLP_GRPC_TLS_SECRET / OTLP_GRPC_TLS_SERVICE.
# ---------------------------------------------------------------------------
tfu_ensure_otlp_grpc_tls() {
  local secret="${OTLP_GRPC_TLS_SECRET:-tfo-backend-otlp-grpc-tls}"
  if kubectl get secret "${secret}" -n "${NAMESPACE}" >/dev/null 2>&1; then
    tfu_info "OTLP/gRPC TLS secret '${secret}' present — skipping (idempotent)."
  else
    tfu_info "OTLP/gRPC TLS secret '${secret}' MISSING — minting via generate-otlp-grpc-tls.sh..."
    NAMESPACE="${NAMESPACE}" SECRET_NAME="${secret}" \
      SERVICE="${OTLP_GRPC_TLS_SERVICE:-tfo-backend}" \
      bash "${SCRIPT_DIR}/generate-otlp-grpc-tls.sh" --apply
  fi
  echo ""
}

# ---------------------------------------------------------------------------
# helm upgrade (no --install, no uninstall)
# ---------------------------------------------------------------------------
tfu_upgrade() {
  tfu_info "Running helm upgrade (data-safe update)..."

  if ! helm upgrade "${RELEASE}" "${CHART_DIR}" \
    -f "${CHART_DIR}/values.yaml" \
    -f "${OVERLAY_FILE}" \
    --namespace "${NAMESPACE}" \
    --set global.createNamespace=false \
    --timeout "${TIMEOUT}" \
    --wait \
    ${HELM_ARGS[@]+"${HELM_ARGS[@]}"}; then
    tfu_error "helm upgrade FAILED.
      Inspect:  helm status ${RELEASE} -n ${NAMESPACE}
      Rollback: helm rollback ${RELEASE} ${PREV_REV} -n ${NAMESPACE}
      (or rerun this script with --rollback)"
  fi

  NEW_REV="$(helm history "${RELEASE}" -n "${NAMESPACE}" -o json 2>/dev/null | python3 -c 'import json,sys
try:
    rs = json.load(sys.stdin)
    print(max(r["revision"] for r in rs))
except Exception:
    print("")')"
  [[ -n "${NEW_REV}" ]] || NEW_REV="${CURRENT_REV}"
  tfu_info "Upgrade complete: revision ${CURRENT_REV} -> ${NEW_REV}"
  echo ""
}

# ---------------------------------------------------------------------------
# Optional rollout restarts
# ---------------------------------------------------------------------------
tfu_rollouts() {
  if [[ "${RESTART_BACKEND}" == "1" ]]; then
    tfu_info "Restarting tfo-backend..."
    kubectl rollout restart deploy/tfo-backend -n "${NAMESPACE}"
    kubectl rollout status  deploy/tfo-backend -n "${NAMESPACE}" --timeout=5m || tfu_warn "backend rollout still in progress"
  fi
  if [[ "${RESTART_AGENTS}" == "1" ]]; then
    tfu_info "Restarting tfo-agent DaemonSet + tfo-agent-k8s..."
    kubectl rollout restart daemonset/tfo-agent     -n "${NAMESPACE}" 2>/dev/null || tfu_warn "tfo-agent DaemonSet not found"
    kubectl rollout restart deploy/tfo-agent-k8s    -n "${NAMESPACE}" 2>/dev/null || tfu_warn "tfo-agent-k8s deploy not found"
    kubectl rollout status  daemonset/tfo-agent     -n "${NAMESPACE}" --timeout=5m 2>/dev/null || tfu_warn "agent DaemonSet rollout still in progress"
    kubectl rollout status  deploy/tfo-agent-k8s    -n "${NAMESPACE}" --timeout=5m 2>/dev/null || tfu_warn "agent-k8s rollout still in progress"
  fi
  if [[ "${RESTART_BACKEND}" == "1" || "${RESTART_AGENTS}" == "1" ]]; then
    echo ""
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Post-check
# ---------------------------------------------------------------------------
tfu_postcheck() {
  local status not_ready
  status="$(RELEASE="${RELEASE}" helm list -n "${NAMESPACE}" -o json 2>/dev/null | python3 -c 'import json,os,sys
try:
    rs = json.load(sys.stdin)
    print(next((r["status"] for r in rs if r["name"] == os.environ.get("RELEASE", "telemetryflow")), "unknown"))
except Exception:
    print("unknown")')"
  if [[ "${status}" == "deployed" ]]; then
    tfu_info "Helm status: deployed (revision ${NEW_REV})"
  else
    tfu_warn "Helm status is '${status}' — inspect: helm status ${RELEASE} -n ${NAMESPACE}"
    tfu_warn "Rollback with: bash $0 --rollback"
  fi

  not_ready="$(kubectl get pods -n "${NAMESPACE}" 2>/dev/null | awk 'NR>1 && $3 !~ /Running|Completed/ {print}')"
  if [[ -n "${not_ready}" ]]; then
    tfu_warn "Pods not Running/Completed:"
    echo "${not_ready}"
  else
    tfu_info "All pods Running/Completed."
  fi
  echo ""

  tfu_info "Rollback hint: helm rollback ${RELEASE} ${PREV_REV} -n ${NAMESPACE}   (or: bash $0 --rollback)"
  echo ""
  tfu_info "Update complete."
}

# ---------------------------------------------------------------------------
# Entry point — wrappers call: tfu_main <environment> "$@"
# ---------------------------------------------------------------------------
tfu_main() {
  local env="$1"; shift
  tfu_configure_env "${env}"
  tfu_parse_args "$@"
  tfu_preflight
  if [[ -n "${ROLLBACK_TO}" ]]; then
    tfu_rollback
    exit 0
  fi
  tfu_ensure_otlp_grpc_tls
  tfu_upgrade
  tfu_rollouts
  tfu_postcheck
}
