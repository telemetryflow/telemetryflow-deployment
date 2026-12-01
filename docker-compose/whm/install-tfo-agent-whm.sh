#!/bin/bash
#
# =============================================================================
# install-tfo-agent-whm.sh
# TFO-Agent installer for WHM / cPanel / CloudLinux hosting servers.
#
# The agent installs as a NATIVE .rpm/.deb binary + systemd service — NO Docker
# (Docker can conflict with cPanel/WHM). It collects host metrics (CPU, memory,
# disk, network) and ships them to the platform node's collector, with
# heartbeats to the backend API.
#
# Usage:
#   sudo ./whm-check.sh                                    # 1. verify prereqs
#   sudo ./install-tfo-agent-whm.sh --platform-host=10.0.1.10   # 2. install
#   sudo ./install-tfo-agent-whm.sh --status
#   sudo ./install-tfo-agent-whm.sh --uninstall
#
# Offline / firewalled WHM hosts (GitHub asset CDN blocked):
#   fetch the package on a connected host, copy it over, then:
#   sudo ./install-tfo-agent-whm.sh --package=/path/tfo-agent-1.3.7-1.x86_64.rpm \
#        --platform-host=10.0.1.10
# =============================================================================

set -uo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${BLUE}[INFO]${NC} $1"; }
okmsg() { echo -e "${GREEN}[ OK ]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
errmsg(){ echo -e "${RED}[FAIL]${NC} $1" >&2; }

SCRIPT_NAME="install-tfo-agent-whm.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Load defaults (env / --flags > .env.defaults > fallbacks) ───────────────
for _envf in "$SCRIPT_DIR/.env.defaults" "/tmp/.env-tfo-agent-whm.defaults"; do
  [ -f "$_envf" ] && { set -a; . "$_envf"; set +a; break; }
done

TFO_AGENT_VERSION="${TFO_AGENT_VERSION:-1.3.7}"
TFO_AGENT_REPO="telemetryflow/telemetryflow-agent"
SERVICE_NAME="tfo-agent"
CONFIG_DIR="/etc/tfo-agent"
DATA_DIR="/var/lib/tfo-agent"
LOG_DIR="/var/log/tfo-agent"
AGENT_USER="tfo-agent"
AGENT_GROUP="tfo-agent"

PLATFORM_HOST="${PLATFORM_HOST:-10.0.1.10}"
COLLECTOR_HOST="${COLLECTOR_HOST:-}"
COLLECTOR_HTTP_PORT="${COLLECTOR_HTTP_PORT:-4318}"
BACKEND_PORT="${BACKEND_PORT:-3000}"

CONFIG_ONLY="${CONFIG_ONLY:-false}"
FORCE_BINARY="${FORCE_BINARY:-false}"
TFO_AGENT_PACKAGE="${TFO_AGENT_PACKAGE:-}"

TELEMETRYFLOW_API_KEY_ID="${TELEMETRYFLOW_API_KEY_ID:-}"
TELEMETRYFLOW_API_KEY_SECRET="${TELEMETRYFLOW_API_KEY_SECRET:-}"
TFO_ENVIRONMENT="${TFO_ENVIRONMENT:-production}"
TFO_REGION="${TFO_REGION:-}"
TFO_CLUSTER="${TFO_CLUSTER:-telemetryflow}"
TFO_DATACENTER="${TFO_DATACENTER:-dc1}"
TFO_PROVIDER="${TFO_PROVIDER:-cloudlinux}"

check_root() { [ "$(id -u)" -eq 0 ] || { errmsg "Run as root (sudo)."; exit 1; }; }

detect_os() {
  if [ -f /etc/os-release ]; then . /etc/os-release; OS="${ID:-}"; OS_VERSION="${VERSION_ID:-}"; OS_FAMILY="${ID_LIKE:-}";
  elif [ -f /etc/redhat-release ]; then OS="rhel"; OS_VERSION=""; OS_FAMILY="rhel";
  else errmsg "Cannot detect OS."; exit 1; fi
  case "$(uname -m)" in
    x86_64)        PKG_ARCH="amd64"; RPM_ARCH="x86_64" ;;
    aarch64|arm64) PKG_ARCH="arm64"; RPM_ARCH="aarch64" ;;
    *) errmsg "Unsupported architecture: $(uname -m)"; exit 1 ;;
  esac
  info "OS: ${OS} ${OS_VERSION} (family: ${OS_FAMILY:-n/a}), arch $(uname -m)"
}

check_systemd() { command -v systemctl >/dev/null 2>&1 || { errmsg "systemd required."; exit 1; }; okmsg "systemd present"; }

require_api_key() {
  case "${TELEMETRYFLOW_API_KEY_ID}:${TELEMETRYFLOW_API_KEY_SECRET}" in
    ""*|*":"|*CHANGEME*)
      warn "TELEMETRYFLOW_API_KEY_ID/SECRET are unset or placeholders."
      warn "The agent will install but heartbeat/registration will be rejected."
      warn "Set real keys in .env.defaults (UI → Settings → API Keys) and re-run --config-only." ;;
  esac
}

is_rpm_os() { case "${OS}:${OS_FAMILY}" in rhel*|centos*|fedora*|cloudlinux*|*rhel*) return 0 ;; *) return 1 ;; esac; }

installed_version() {
  if command -v rpm >/dev/null 2>&1 && rpm -q tfo-agent >/dev/null 2>&1; then rpm -q --qf '%{VERSION}' tfo-agent 2>/dev/null
  elif command -v dpkg >/dev/null 2>&1 && dpkg -s tfo-agent >/dev/null 2>&1; then dpkg-query -W -f='${Version}' tfo-agent 2>/dev/null; fi
}

download_and_install() {
  local have; have="$(installed_version)"
  if [ "$CONFIG_ONLY" = "true" ]; then info "Config-only — skipping binary (installed: ${have:-none})."; return 0; fi
  if [ -n "$have" ] && [[ "$have" == "$TFO_AGENT_VERSION"* ]] && [ "$FORCE_BINARY" != "true" ]; then
    info "tfo-agent v${have} already installed — skipping download (use --reinstall-binary to force)."; return 0
  fi

  local pkg_type package_file
  if is_rpm_os; then pkg_type="rpm"; package_file="tfo-agent-${TFO_AGENT_VERSION}-1.${RPM_ARCH}.rpm"
  else pkg_type="deb"; package_file="tfo-agent_${TFO_AGENT_VERSION}_${PKG_ARCH}.deb"; fi

  local src=""
  if [ -n "$TFO_AGENT_PACKAGE" ] && [ -f "$TFO_AGENT_PACKAGE" ]; then src="$TFO_AGENT_PACKAGE"
  else
    local d
    for d in "${TFO_AGENT_PKG_DIR:-}" /tmp "$SCRIPT_DIR"; do
      [ -n "$d" ] && [ -f "$d/$package_file" ] && { src="$d/$package_file"; break; }
    done
  fi

  if [ -n "$src" ]; then
    info "Installing from local package: $src"
  else
    local url="https://github.com/${TFO_AGENT_REPO}/releases/download/v${TFO_AGENT_VERSION}/${package_file}"
    info "Downloading ${package_file} ..."
    if ! curl -fL --retry 3 --retry-delay 3 --connect-timeout 20 -o "/tmp/${package_file}" "$url"; then
      errmsg "Download failed (GitHub asset CDN unreachable — common on WHM)."
      errmsg "Fetch it on a connected host and re-run with:"
      errmsg "  sudo $SCRIPT_NAME --package=/path/${package_file} --platform-host=${PLATFORM_HOST}"
      exit 1
    fi
    src="/tmp/${package_file}"
  fi

  if [ "$pkg_type" = "rpm" ]; then rpm -Uvh --force "$src" || yum install -y "$src"
  else dpkg -i "$src" || apt-get install -f -y; fi
  [ "$src" = "/tmp/${package_file}" ] && rm -f "$src"
  okmsg "Package installed"
}

create_directories() {
  mkdir -p "$CONFIG_DIR" "$DATA_DIR/buffer" "$LOG_DIR"
  if id "$AGENT_USER" >/dev/null 2>&1; then
    chown -R "$AGENT_USER:$AGENT_GROUP" "$DATA_DIR" "$LOG_DIR" 2>/dev/null || true
  fi
}

configure_agent() {
  local collector_host="${COLLECTOR_HOST:-$PLATFORM_HOST}"
  cat > "$CONFIG_DIR/tfo-agent.env" <<EOF
# TFO-Agent environment — generated by $SCRIPT_NAME on $(date)
TELEMETRYFLOW_API_KEY_ID=${TELEMETRYFLOW_API_KEY_ID}
TELEMETRYFLOW_API_KEY_SECRET=${TELEMETRYFLOW_API_KEY_SECRET}
TELEMETRYFLOW_BACKEND_ENDPOINT=http://${PLATFORM_HOST}:${BACKEND_PORT}/api/v2
TELEMETRYFLOW_ENDPOINT=http://${collector_host}:${COLLECTOR_HTTP_PORT}
EOF
  chmod 600 "$CONFIG_DIR/tfo-agent.env"
  okmsg "Wrote $CONFIG_DIR/tfo-agent.env"
}

create_config_yaml() {
  local host; host="$(hostname)"
  local collector_host="${COLLECTOR_HOST:-$PLATFORM_HOST}"
  local collector_ep="http://${collector_host}:${COLLECTOR_HTTP_PORT}"
  cat > "$CONFIG_DIR/tfo-agent.yaml" <<EOF
# TelemetryFlow Agent — ${host} (WHM/CloudLinux) — generated $(date)
telemetryflow:
  api_key_id: "\${TELEMETRYFLOW_API_KEY_ID}"
  api_key_secret: "\${TELEMETRYFLOW_API_KEY_SECRET}"
  endpoint: "${collector_ep}"
  backend_endpoint: "http://${PLATFORM_HOST}:${BACKEND_PORT}/api/v2"
  protocol: http
  tls:
    enabled: false
    skip_verify: true
  timeout: 30s
  retry:
    enabled: true
    max_attempts: 5
    initial_interval: 1s
    max_interval: 30s

agent:
  id: ""
  hostname: "${host}"
  name: "${AGENT_NAME:-$host}"
  description: "TFO Agent - WHM/cPanel host"
  tags:
    environment: "${TFO_ENVIRONMENT}"
    provider: "${TFO_PROVIDER}"
    region: "${TFO_REGION}"
    cluster: "${TFO_CLUSTER}"
    datacenter: "${TFO_DATACENTER}"
    instance_type: "vm"
    workload: "whm-hosting"

heartbeat:
  interval: 60s
  timeout: 10s
  include_system_info: true

collectors:
  system:
    enabled: true
    interval: 30s
    cpu: true
    memory: true
    disk: true
    network: true
  node_exporter:
    enabled: true
    interval: 30s
    cpu: true
    memory: true
    diskio: true
    filesystem: true
    network: true
    loadavg: true
    psi: true
    vmstat: true
    filesystem_mount_exclude: "^/(dev|proc|sys|run)(\$|/)"
    network_device_exclude: "^(veth|docker|br-|lo).*\$"
    disk_device_exclude: '^(ram|loop|fd|sr)\d+\$'

exporter:
  otlp:
    enabled: true
    protocol: http
    batch_size: 100
    flush_interval: 10s
    compression: gzip
    endpoint_version: v2
    metrics:
      enabled: true

buffer:
  enabled: true
  path: "${DATA_DIR}/buffer"
  max_size_mb: 100
  max_age: 24h
  flush_interval: 5s

logging:
  level: info
  format: json
EOF
  okmsg "Wrote $CONFIG_DIR/tfo-agent.yaml"
}

enable_and_start() {
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  systemctl restart "$SERVICE_NAME"
  sleep 3
  if systemctl is-active --quiet "$SERVICE_NAME"; then okmsg "tfo-agent service is running";
  else errmsg "tfo-agent failed to start — recent logs:"; journalctl -u "$SERVICE_NAME" --no-pager -n 20 || true; exit 1; fi
}

show_status() {
  echo ""; systemctl status "$SERVICE_NAME" --no-pager 2>/dev/null || true
  echo ""; echo "Recent logs:"; journalctl -u "$SERVICE_NAME" --no-pager -n 10 2>/dev/null || true
  echo ""; if curl -s -m 5 "http://localhost:13133/" >/dev/null 2>&1; then okmsg "health endpoint responding"; else warn "health endpoint not responding"; fi
}

uninstall_agent() {
  systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && systemctl stop "$SERVICE_NAME"
  systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null && systemctl disable "$SERVICE_NAME"
  if is_rpm_os; then rpm -e tfo-agent 2>/dev/null || yum remove -y tfo-agent 2>/dev/null || true
  else dpkg --remove tfo-agent 2>/dev/null || apt-get remove -y tfo-agent 2>/dev/null || true; fi
  systemctl daemon-reload
  read -r -p "Remove config/data/logs under /etc,/var/lib,/var/log/tfo-agent? (y/N): " a
  if [[ "$a" =~ ^[Yy]$ ]]; then rm -rf "$CONFIG_DIR" "$DATA_DIR" "$LOG_DIR"; okmsg "Removed config/data/logs"; else info "Config preserved."; fi
  okmsg "tfo-agent uninstalled"
}

usage() {
  cat <<EOF

Usage: sudo ./$SCRIPT_NAME [options]
  --platform-host=HOST   Platform node (backend + collector). Default: ${PLATFORM_HOST}
  --package=FILE         Install from a local .rpm/.deb (skip GitHub download)
  --config-only          Regenerate config + restart, skip binary download
  --reinstall-binary     Force re-download even if the same version is installed
  --status               Show agent status
  --uninstall            Remove the agent
  --help                 This help
EOF
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --platform-host=*) PLATFORM_HOST="${1#*=}" ;;
      --package=*)       TFO_AGENT_PACKAGE="${1#*=}" ;;
      --config-only)     CONFIG_ONLY="true" ;;
      --reinstall-binary) FORCE_BINARY="true" ;;
      --status)          show_status; exit 0 ;;
      --uninstall)       check_root; detect_os; uninstall_agent; exit 0 ;;
      --help|-h)         usage; exit 0 ;;
      *) errmsg "Unknown option: $1"; usage; exit 1 ;;
    esac
    shift
  done

  echo ""; info "TFO-Agent (WHM/CloudLinux) installer — v${TFO_AGENT_VERSION}"; echo ""
  check_root
  detect_os
  check_systemd
  require_api_key
  download_and_install
  create_directories
  configure_agent
  create_config_yaml
  enable_and_start

  echo ""
  echo "======================================================================"
  echo "  TFO-Agent installed on $(hostname) (WHM/cPanel native, no Docker)"
  echo "  Platform : http://${PLATFORM_HOST}:${BACKEND_PORT} (backend)"
  echo "             http://${COLLECTOR_HOST:-$PLATFORM_HOST}:${COLLECTOR_HTTP_PORT} (collector)"
  echo "  Service  : systemctl status ${SERVICE_NAME}"
  echo "  Logs     : journalctl -u ${SERVICE_NAME} -f"
  echo "  Reconfig : sudo ./$SCRIPT_NAME --config-only --platform-host=${PLATFORM_HOST}"
  echo "======================================================================"
}

main "$@"
