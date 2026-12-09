#!/bin/bash
#
# =============================================================================
# install-clickhouse.sh
# Target VM: VM-ClickHouse (10.0.1.30)
#
# Mirrors the Ansible role tfo_clickhouse.
# Creates data/log directories, writes config.d/ drop-ins + .env, runs compose.
#
# Usage:
#   sudo ./install-clickhouse.sh            # deploy / update
#   sudo ./install-clickhouse.sh --down     # stop & remove container
#   sudo ./install-clickhouse.sh --status   # show status
# =============================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${CYAN}[$(date +%H:%M:%S)]${NC} $*"; }
ok()   { echo -e "${GREEN}  ✓${NC} $*"; }
warn() { echo -e "${YELLOW}  !${NC} $*"; }
err()  { echo -e "${RED}  ✗${NC} $*" >&2; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ─── Load default environment (single editable source) ───────────────────────
# Precedence: real environment > .env.defaults > hardcoded fallbacks below.
if [ -f "$SCRIPT_DIR/.env.defaults" ]; then
  set -a; . "$SCRIPT_DIR/.env.defaults"; set +a
fi

# ─── Configuration (override via environment) ────────────────────────────────
export TZ="${TZ:-UTC}"
export CLICKHOUSE_HOST="${CLICKHOUSE_HOST:-10.0.1.30}"
export CLICKHOUSE_HTTP_PORT="${CLICKHOUSE_HTTP_PORT:-8123}"
export CLICKHOUSE_NATIVE_PORT="${CLICKHOUSE_NATIVE_PORT:-9000}"
export CLICKHOUSE_DB="${CLICKHOUSE_DB:-telemetryflow}"
export CLICKHOUSE_USER="${CLICKHOUSE_USER:-default}"
export CLICKHOUSE_PASSWORD="${CLICKHOUSE_PASSWORD:-}"

export TFO_CLICKHOUSE_IMAGE="${TFO_CLICKHOUSE_IMAGE:-clickhouse/clickhouse-server}"
export TFO_CLICKHOUSE_VERSION="${TFO_CLICKHOUSE_VERSION:-latest}"
export TFO_CLICKHOUSE_CONTAINER_NAME="${TFO_CLICKHOUSE_CONTAINER_NAME:-telemetryflow_platform_clickhouse}"
export TFO_CLICKHOUSE_RESTART_POLICY="${TFO_CLICKHOUSE_RESTART_POLICY:-unless-stopped}"
export TFO_CLICKHOUSE_MEMORY_LIMIT="${TFO_CLICKHOUSE_MEMORY_LIMIT:-4G}"

export CLICKHOUSE_DATA_DIR="${CLICKHOUSE_DATA_DIR:-/opt/data/docker/telemetryflow-platform/clickhouse/data}"
export CLICKHOUSE_LOGS_DIR="${CLICKHOUSE_LOGS_DIR:-/opt/data/docker/telemetryflow-platform/clickhouse/logs}"

compose() {
  if docker compose version >/dev/null 2>&1; then docker compose "$@"
  elif command -v docker-compose >/dev/null 2>&1; then docker-compose "$@"
  else err "Docker Compose not found. Install Docker Engine + compose plugin first."; exit 1; fi
}

require_docker() {
  command -v docker >/dev/null 2>&1 || { err "Docker is not installed on this host."; exit 1; }
  docker info >/dev/null 2>&1 || { err "Docker daemon is not running or current user lacks permission (try sudo)."; exit 1; }
}

require_password() {
  case "${CLICKHOUSE_PASSWORD}" in
    ""|CHANGEME*|*set_a_strong_password*)
      err "CLICKHOUSE_PASSWORD is unset or still the placeholder."
      err "Set a strong password in .env.defaults (must match the Node VM), then re-run."
      exit 1 ;;
  esac
}

write_config() {
  # ClickHouse-recommended approach: DO NOT replace config.xml / users.xml (the
  # image ships required sections like <user_directories> that differ per version).
  # Ship only config.d/*.xml drop-ins that MERGE over the image defaults. The
  # default user / DB / password come via env (CLICKHOUSE_* in compose).
  log "Generating ClickHouse config.d drop-ins..."
  local cd="$SCRIPT_DIR/config/clickhouse/config.d"
  mkdir -p "$cd"

  # ── Listen on all interfaces ───────────────────────────────────────────────
  cat > "$cd/00-listen.xml" <<'EOF'
<?xml version="1.0"?>
<clickhouse>
    <listen_host>::</listen_host>
</clickhouse>
EOF

  # ── Timezone (UTC for timestamp compatibility) ─────────────────────────────
  cat > "$cd/10-timezone.xml" <<EOF
<?xml version="1.0"?>
<clickhouse>
    <timezone>${TZ}</timezone>
</clickhouse>
EOF

  # ── MergeTree tuning (compact parts up to 100MB) ───────────────────────────
  cat > "$cd/20-merge-tree.xml" <<'EOF'
<?xml version="1.0"?>
<clickhouse>
    <merge_tree>
        <max_parts_in_total>10000</max_parts_in_total>
        <max_delay_to_insert>1</max_delay_to_insert>
        <number_of_free_entries_in_pool_to_execute_mutation>10</number_of_free_entries_in_pool_to_execute_mutation>
        <temporary_directories_lifetime>86400</temporary_directories_lifetime>
        <min_bytes_for_wide_part>104857600</min_bytes_for_wide_part>
        <!-- REQUIRED on ClickHouse 26.x: the platform's AggregatingMergeTree
             tables (metrics, etc.) carry dimension columns outside ORDER BY.
             Newer CH rejects this by default (code 36 BAD_ARGUMENTS). The K8s
             chart sets the same flag. The columns are functionally dependent on
             the sorting key, so allowing this is correct for these migrations. -->
        <allow_dimensions_outside_sorting_key>1</allow_dimensions_outside_sorting_key>
    </merge_tree>
</clickhouse>
EOF

  # ── SYSTEM LOG RETENTION (TTL) ─────────────────────────────────────────────
  # Without this, system.text_log / trace_log / query_log grow UNBOUNDED.
  cat > "$cd/30-system-log-ttl.xml" <<'EOF'
<?xml version="1.0"?>
<clickhouse>
    <text_log>
        <level>warning</level>
        <ttl>event_date + INTERVAL 1 DAY</ttl>
    </text_log>
    <trace_log>
        <level>error</level>
        <ttl>event_date + INTERVAL 1 DAY</ttl>
    </trace_log>
    <query_log>
        <ttl>event_date + INTERVAL 1 DAY</ttl>
    </query_log>
    <query_thread_log>
        <ttl>event_date + INTERVAL 1 DAY</ttl>
    </query_thread_log>
    <query_views_log>
        <ttl>event_date + INTERVAL 1 DAY</ttl>
    </query_views_log>
    <part_log>
        <ttl>event_date + INTERVAL 1 DAY</ttl>
    </part_log>
    <metric_log>
        <ttl>event_date + INTERVAL 2 DAY</ttl>
    </metric_log>
    <asynchronous_metric_log>
        <ttl>event_date + INTERVAL 2 DAY</ttl>
    </asynchronous_metric_log>
    <processors_profile_log remove="remove"/>
    <opentelemetry_span_log remove="remove"/>
</clickhouse>
EOF

  # ── STORAGE: LOCAL-ONLY (NO S3) ────────────────────────────────────────────
  # No <storage_configuration> drop-in is written, so all parts live on the
  # local CLICKHOUSE_DATA_DIR volume. Raw-data retention is enforced purely by
  # per-table TTL (see apply-retention.sh).

  ok "ClickHouse config.d drop-ins generated (local-only, no S3)"
}

write_env() {
  log "Writing .env ..."
  cat > "$SCRIPT_DIR/.env" <<EOF
# Auto-generated by install-clickhouse.sh — $(date)
TZ=${TZ}
CLICKHOUSE_HOST=${CLICKHOUSE_HOST}
CLICKHOUSE_HTTP_PORT=${CLICKHOUSE_HTTP_PORT}
CLICKHOUSE_NATIVE_PORT=${CLICKHOUSE_NATIVE_PORT}
CLICKHOUSE_DB=${CLICKHOUSE_DB}
CLICKHOUSE_USER=${CLICKHOUSE_USER}
CLICKHOUSE_PASSWORD=${CLICKHOUSE_PASSWORD}
TFO_CLICKHOUSE_IMAGE=${TFO_CLICKHOUSE_IMAGE}
TFO_CLICKHOUSE_VERSION=${TFO_CLICKHOUSE_VERSION}
TFO_CLICKHOUSE_CONTAINER_NAME=${TFO_CLICKHOUSE_CONTAINER_NAME}
TFO_CLICKHOUSE_RESTART_POLICY=${TFO_CLICKHOUSE_RESTART_POLICY}
TFO_CLICKHOUSE_MEMORY_LIMIT=${TFO_CLICKHOUSE_MEMORY_LIMIT}
CLICKHOUSE_DATA_DIR=${CLICKHOUSE_DATA_DIR}
CLICKHOUSE_LOGS_DIR=${CLICKHOUSE_LOGS_DIR}
EOF
  chmod 600 "$SCRIPT_DIR/.env"
  ok ".env written"
}

wait_health() {
  log "Waiting for ClickHouse health check (http://localhost:${CLICKHOUSE_HTTP_PORT}/ping)..."
  local i
  for i in $(seq 1 15); do
    if wget --spider -q "http://localhost:${CLICKHOUSE_HTTP_PORT}/ping" 2>/dev/null \
       || curl -fsS "http://localhost:${CLICKHOUSE_HTTP_PORT}/ping" >/dev/null 2>&1; then
      ok "ClickHouse is healthy"
      return 0
    fi
    sleep 5
  done
  warn "Health check did not pass within timeout. Check: compose logs clickhouse"
  return 1
}

do_up() {
  require_docker
  require_password
  log "Creating directory structure..."
  mkdir -p "$CLICKHOUSE_DATA_DIR" "$CLICKHOUSE_LOGS_DIR"
  ok "Directories ready"

  write_config
  write_env

  log "Pulling image ${TFO_CLICKHOUSE_IMAGE}:${TFO_CLICKHOUSE_VERSION}..."
  compose pull

  log "Starting TFO-ClickHouse container..."
  compose up -d --force-recreate

  wait_health || true

  echo ""
  echo "======================================================================"
  echo "  TFO-ClickHouse deployed"
  echo "  Host:        ${CLICKHOUSE_HOST}"
  echo "  HTTP Port:   ${CLICKHOUSE_HTTP_PORT}"
  echo "  Native Port: ${CLICKHOUSE_NATIVE_PORT}"
  echo "  Database:    ${CLICKHOUSE_DB}"
  echo "  Data Dir:    ${CLICKHOUSE_DATA_DIR}"
  echo ""
  echo "  Next: on VM-Node, ensure the SAME CLICKHOUSE_PASSWORD is set, then run"
  echo "        node/install-node.sh"
  echo "======================================================================"
}

do_down()   { require_docker; write_env; log "Stopping TFO-ClickHouse..."; compose down; ok "Stopped"; }
do_status() { require_docker; write_env; compose ps; }

case "${1:-up}" in
  up|"")    do_up ;;
  --down)   do_down ;;
  --status) do_status ;;
  *) err "Unknown argument: $1"; echo "Usage: $0 [--down|--status]"; exit 1 ;;
esac
