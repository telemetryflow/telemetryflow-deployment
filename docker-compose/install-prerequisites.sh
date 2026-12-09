#!/bin/bash
#
# =============================================================================
# install-prerequisites.sh
# Run on EACH VM before its service installer:
#   - VM-ClickHouse (10.0.1.30)
#   - VM-DB         (10.0.1.20)
#   - VM-Node       (10.0.1.10)
#
# Mirrors the Ansible roles docker_install + net_tools.
# Installs: Docker Engine, docker compose plugin, and basic net/diagnostic tools.
# Idempotent — safe to re-run.
#
# Usage:
#   sudo ./install-prerequisites.sh
#   sudo ./install-prerequisites.sh --check   # only verify, don't install
# =============================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${CYAN}[$(date +%H:%M:%S)]${NC} $*"; }
ok()   { echo -e "${GREEN}  ✓${NC} $*"; }
warn() { echo -e "${YELLOW}  !${NC} $*"; }
err()  { echo -e "${RED}  ✗${NC} $*" >&2; }

TZ_SET="${TZ:-UTC}"
DOCKER_USERS="${DOCKER_USERS:-root}"   # space/comma separated extra users for docker group

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    err "This script must be run as root (use sudo)."
    exit 1
  fi
}

detect_os() {
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_LIKE="${ID_LIKE:-}"
    OS_VER="${VERSION_ID:-}"
  else
    err "Cannot detect OS (missing /etc/os-release)."
    exit 1
  fi
  log "Detected OS: ${OS_ID} ${OS_VER} (like: ${OS_LIKE:-n/a})"
}

check_only() {
  local fail=0
  if command -v docker >/dev/null 2>&1; then ok "docker: $(docker --version)"; else err "docker not installed"; fail=1; fi
  if docker compose version >/dev/null 2>&1; then ok "compose: $(docker compose version | head -1)";
  elif command -v docker-compose >/dev/null 2>&1; then ok "compose (legacy): $(docker-compose --version)";
  else err "docker compose not installed"; fail=1; fi
  if docker info >/dev/null 2>&1; then ok "docker daemon reachable"; else warn "docker daemon not reachable"; fi
  for t in curl wget jq net-tools; do
    command -v "${t%%-*}" >/dev/null 2>&1 && ok "$t present" || warn "$t missing"
  done
  return $fail
}

install_net_tools() {
  log "Installing base/diagnostic tools..."
  case "${OS_ID}${OS_LIKE}" in
    *debian*|*ubuntu*)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y
      apt-get install -y ca-certificates curl wget gnupg lsb-release \
        net-tools dnsutils iputils-ping traceroute telnet jq chrony
      ;;
    *rhel*|*centos*|*fedora*|*cloudlinux*)
      yum install -y ca-certificates curl wget net-tools bind-utils \
        iputils traceroute telnet jq chrony || true
      ;;
    *)
      warn "Unknown OS family — skipping net-tools auto-install."
      ;;
  esac
  ok "Base tools installed"
}

install_docker() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    ok "Docker + compose already installed — skipping"
    return
  fi
  log "Installing Docker Engine via get.docker.com convenience script..."
  curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
  sh /tmp/get-docker.sh
  rm -f /tmp/get-docker.sh
  ok "Docker Engine installed"
}

enable_docker() {
  log "Enabling & starting Docker service..."
  systemctl enable docker >/dev/null 2>&1 || true
  systemctl start docker  >/dev/null 2>&1 || true
  ok "Docker service enabled"
}

configure_users() {
  local users="${DOCKER_USERS//,/ }"
  for u in $users; do
    [ "$u" = "root" ] && continue
    if id "$u" >/dev/null 2>&1; then
      usermod -aG docker "$u" && ok "Added $u to docker group (re-login required)"
    fi
  done
}

set_timezone() {
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone "$TZ_SET" 2>/dev/null && ok "Timezone set to $TZ_SET" || warn "Could not set timezone"
  fi
}

main() {
  require_root
  detect_os
  install_net_tools
  install_docker
  enable_docker
  configure_users
  set_timezone

  echo ""
  log "Verifying installation..."
  check_only || true

  echo ""
  echo "======================================================================"
  echo "  Prerequisites ready on this VM."
  echo "  Next step — run the matching service installer:"
  echo "    VM-ClickHouse (10.0.1.30) ->  clickhouse/install-clickhouse.sh"
  echo "    VM-DB         (10.0.1.20) ->  postgres/install-postgres.sh"
  echo "    VM-Node       (10.0.1.10) ->  node/install-node.sh"
  echo "======================================================================"
}

case "${1:-install}" in
  install|"") main ;;
  --check)    require_root; detect_os; check_only ;;
  *) err "Unknown argument: $1"; echo "Usage: $0 [--check]"; exit 1 ;;
esac
