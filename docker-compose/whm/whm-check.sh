#!/bin/bash
#
# =============================================================================
# whm-check.sh — prerequisite check for WHM / CloudLinux / cPanel hosting VMs
#
# The TFO-Agent runs as a NATIVE systemd binary on WHM hosts — it does NOT need
# Docker (do NOT run the docker-compose install-prerequisites.sh here; Docker can
# conflict with cPanel/WHM). This script only verifies what the native agent
# needs: root, systemd, curl, and reachability to the platform node.
#
# Usage:
#   sudo ./whm-check.sh                          # check + install curl if missing
#   sudo ./whm-check.sh --check                  # check only, install nothing
#   PLATFORM_HOST=10.0.1.10 sudo ./whm-check.sh
# =============================================================================

set -uo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
ok()   { echo -e "${GREEN}  ✓${NC} $*"; }
warn() { echo -e "${YELLOW}  !${NC} $*"; }
err()  { echo -e "${RED}  ✗${NC} $*" >&2; }
log()  { echo -e "${CYAN}==>${NC} $*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$SCRIPT_DIR/.env.defaults" ] && { set -a; . "$SCRIPT_DIR/.env.defaults"; set +a; }

PLATFORM_HOST="${PLATFORM_HOST:-10.0.1.10}"
BACKEND_PORT="${BACKEND_PORT:-3000}"
COLLECTOR_HTTP_PORT="${COLLECTOR_HTTP_PORT:-4318}"
CHECK_ONLY=false
[ "${1:-}" = "--check" ] && CHECK_ONLY=true

require_root() { [ "$(id -u)" -eq 0 ] || { err "Run as root (sudo)."; exit 1; }; }

detect_pkg() {
  if command -v dnf >/dev/null 2>&1; then echo dnf
  elif command -v yum >/dev/null 2>&1; then echo yum
  elif command -v apt-get >/dev/null 2>&1; then echo apt-get
  else echo none; fi
}

install_curl() {
  command -v curl >/dev/null 2>&1 && { ok "curl present"; return; }
  $CHECK_ONLY && { err "curl missing (needed to download the agent)"; return 1; }
  local pm; pm="$(detect_pkg)"
  log "Installing curl via ${pm}..."
  case "$pm" in
    dnf|yum) $pm install -y curl ca-certificates ;;
    apt-get) export DEBIAN_FRONTEND=noninteractive; apt-get update -y && apt-get install -y curl ca-certificates ;;
    *) err "No supported package manager — install curl manually."; return 1 ;;
  esac
  command -v curl >/dev/null 2>&1 && ok "curl installed" || { err "curl install failed"; return 1; }
}

main() {
  require_root
  echo ""
  log "WHM/CloudLinux agent prerequisites (NO Docker needed)"
  echo ""

  if [ -r /etc/os-release ]; then . /etc/os-release; log "OS: ${PRETTY_NAME:-$ID $VERSION_ID}"; fi

  if command -v systemctl >/dev/null 2>&1; then ok "systemd present"; else err "systemd missing — the agent service needs it"; fi

  install_curl || true

  for t in wget ping; do command -v "$t" >/dev/null 2>&1 && ok "$t present" || warn "$t missing (optional)"; done

  echo ""
  log "Reachability to platform ${PLATFORM_HOST} (the agent must reach these):"
  if curl -sS -o /dev/null -m 8 "http://${PLATFORM_HOST}:${BACKEND_PORT}/health" 2>/dev/null; then
    ok "backend   http://${PLATFORM_HOST}:${BACKEND_PORT} reachable"
  else
    warn "backend   http://${PLATFORM_HOST}:${BACKEND_PORT} NOT reachable (heartbeat will fail)"
  fi
  if curl -sS -o /dev/null -m 8 "http://${PLATFORM_HOST}:${COLLECTOR_HTTP_PORT}/" 2>/dev/null; then
    ok "collector http://${PLATFORM_HOST}:${COLLECTOR_HTTP_PORT} reachable"
  else
    warn "collector http://${PLATFORM_HOST}:${COLLECTOR_HTTP_PORT} NOT reachable (metrics export will buffer)"
  fi

  echo ""
  echo "======================================================================"
  echo "  WHM prerequisites checked. The agent is a native binary — no Docker."
  echo "  Next:  sudo ./install-tfo-agent-whm.sh --platform-host=${PLATFORM_HOST}"
  echo "  If 'NOT reachable' above: open routing/firewall from this VM to the"
  echo "  node, or set PLATFORM_HOST to an address this VM can actually reach."
  echo "======================================================================"
}

main "$@"
