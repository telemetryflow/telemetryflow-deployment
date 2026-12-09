#!/bin/bash
#
# =============================================================================
# install-postgres.sh
# Target VM: VM-DB (10.0.1.20)
#
# Mirrors the Ansible role tfo_postgres.
# Creates data dir, renders postgresql.conf + .env, then triggers docker-compose.
#
# Usage:
#   sudo ./install-postgres.sh            # deploy / update
#   sudo ./install-postgres.sh --down     # stop & remove container
#   sudo ./install-postgres.sh --status   # show status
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
export POSTGRES_HOST="${POSTGRES_HOST:-10.0.1.20}"
export POSTGRES_PORT="${POSTGRES_PORT:-5432}"
export POSTGRES_DB="${POSTGRES_DB:-telemetryflow}"
export POSTGRES_USER="${POSTGRES_USER:-telemetryflow}"
export POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-}"

export TFO_POSTGRES_IMAGE="${TFO_POSTGRES_IMAGE:-postgres}"
export TFO_POSTGRES_VERSION="${TFO_POSTGRES_VERSION:-18-alpine}"
export TFO_POSTGRES_CONTAINER_NAME="${TFO_POSTGRES_CONTAINER_NAME:-telemetryflow_platform_postgres}"
export TFO_POSTGRES_RESTART_POLICY="${TFO_POSTGRES_RESTART_POLICY:-unless-stopped}"
export TFO_POSTGRES_MEMORY_LIMIT="${TFO_POSTGRES_MEMORY_LIMIT:-2G}"

export POSTGRES_DATA_DIR="${POSTGRES_DATA_DIR:-/opt/data/docker/telemetryflow-platform/postgres/postgresql}"

compose() {
  if docker compose version >/dev/null 2>&1; then docker compose "$@"
  elif command -v docker-compose >/dev/null 2>&1; then docker-compose "$@"
  else err "Docker Compose not found."; exit 1; fi
}

require_docker() {
  command -v docker >/dev/null 2>&1 || { err "Docker is not installed."; exit 1; }
  docker info >/dev/null 2>&1 || { err "Docker daemon not running / no permission (try sudo)."; exit 1; }
}

require_password() {
  case "${POSTGRES_PASSWORD}" in
    ""|CHANGEME*|*set_a_strong_password*)
      err "POSTGRES_PASSWORD is unset or still the placeholder."
      err "Set a strong password in .env.defaults (must match the Node VM), then re-run."
      exit 1 ;;
  esac
}

write_config() {
  log "Generating config/postgresql.conf (tuned, pg_stat_statements)..."
  mkdir -p "$SCRIPT_DIR/config"
  cat > "$SCRIPT_DIR/config/postgresql.conf" <<EOF
#=========================================================================
# TELEMETRYFLOW - POSTGRESQL CONFIGURATION (auto-generated, self-contained)
# Optimized for RBAC, User Management, and Dashboard Storage
#=========================================================================

# ── Connection ──────────────────────────────────────────────────────────
listen_addresses = '*'
max_connections = 200
superuser_reserved_connections = 3

# ── Memory ──────────────────────────────────────────────────────────────
shared_buffers = 256MB
work_mem = 4MB
maintenance_work_mem = 64MB
max_prepared_transactions = 0
effective_cache_size = 1GB

# ── Query Planner ───────────────────────────────────────────────────────
random_page_cost = 1.1
seq_page_cost = 1.0
effective_io_concurrency = 200

# ── Write Ahead Log ─────────────────────────────────────────────────────
# NOTE: wal_segment_size is fixed at initdb time and CANNOT be set here.
wal_level = replica
max_wal_size = 1GB
min_wal_size = 80MB
wal_writer_delay = 200ms
commit_delay = 0
fsync = on
synchronous_commit = on
wal_sync_method = fdatasync

# ── Checkpoints ─────────────────────────────────────────────────────────
checkpoint_timeout = 5min
checkpoint_completion_target = 0.9
checkpoint_warning = 30s

# ── Autovacuum ──────────────────────────────────────────────────────────
autovacuum = on
log_autovacuum_min_duration = 0
autovacuum_max_workers = 3
autovacuum_naptime = 1min
autovacuum_vacuum_threshold = 50
autovacuum_vacuum_scale_factor = 0.2
autovacuum_vacuum_cost_delay = 20ms
autovacuum_vacuum_cost_limit = -1

# ── Logging ─────────────────────────────────────────────────────────────
log_destination = 'stderr'
logging_collector = on
log_directory = 'log'
log_filename = 'postgresql-%Y-%m-%d_%H%M%S.log'
log_file_mode = 0600
log_rotation_age = 1d
log_rotation_size = 100MB
log_min_messages = warning
log_min_error_statement = error
log_min_duration_statement = 1000
log_checkpoints = on
log_connections = on
log_disconnections = on
log_duration = off
log_line_prefix = '%t [%p]: [%l-1] user=%u,db=%d,app=%a,client=%h '
log_lock_waits = on
log_statement = 'none'
log_temp_files = 0
log_error_verbosity = default

# ── Statistics ──────────────────────────────────────────────────────────
track_activities = on
track_counts = on
track_io_timing = on
track_functions = all
default_statistics_target = 100
shared_preload_libraries = 'pg_stat_statements'
pg_stat_statements.max = 10000
pg_stat_statements.track = all
pg_stat_statements.track_utility = on
pg_stat_statements.save = on

# ── Client Connection Defaults ──────────────────────────────────────────
timezone = '${TZ}'
lc_messages = 'en_US.UTF-8'
lc_monetary = 'en_US.UTF-8'
lc_numeric = 'en_US.UTF-8'
lc_time = 'en_US.UTF-8'
default_text_search_config = 'pg_catalog.english'
client_encoding = 'UTF8'

# ── Lock Management ─────────────────────────────────────────────────────
deadlock_timeout = 1s
max_locks_per_transaction = 64

# ── Replication (future use) ────────────────────────────────────────────
max_wal_senders = 10
wal_keep_size = 128MB
wal_sender_timeout = 60s
hot_standby = on
hot_standby_feedback = off

# ── Performance Tuning ──────────────────────────────────────────────────
max_worker_processes = 8
max_parallel_workers_per_gather = 2
max_parallel_workers = 8
max_parallel_maintenance_workers = 2
bgwriter_delay = 200ms
bgwriter_lru_maxpages = 100
bgwriter_lru_multiplier = 2.0
statement_timeout = 0
lock_timeout = 0
idle_in_transaction_session_timeout = 0

# ── Security ────────────────────────────────────────────────────────────
ssl = off
password_encryption = scram-sha-256
EOF
  ok "postgresql.conf written (pg_stat_statements + timezone ${TZ})"
}

write_env() {
  log "Writing .env ..."
  cat > "$SCRIPT_DIR/.env" <<EOF
# Auto-generated by install-postgres.sh — $(date)
TZ=${TZ}
POSTGRES_HOST=${POSTGRES_HOST}
POSTGRES_PORT=${POSTGRES_PORT}
POSTGRES_DB=${POSTGRES_DB}
POSTGRES_USER=${POSTGRES_USER}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
TFO_POSTGRES_IMAGE=${TFO_POSTGRES_IMAGE}
TFO_POSTGRES_VERSION=${TFO_POSTGRES_VERSION}
TFO_POSTGRES_CONTAINER_NAME=${TFO_POSTGRES_CONTAINER_NAME}
TFO_POSTGRES_RESTART_POLICY=${TFO_POSTGRES_RESTART_POLICY}
TFO_POSTGRES_MEMORY_LIMIT=${TFO_POSTGRES_MEMORY_LIMIT}
POSTGRES_DATA_DIR=${POSTGRES_DATA_DIR}
EOF
  chmod 600 "$SCRIPT_DIR/.env"
  ok ".env written"
}

wait_health() {
  log "Waiting for PostgreSQL to accept connections..."
  local i
  for i in $(seq 1 15); do
    if docker exec "$TFO_POSTGRES_CONTAINER_NAME" pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null 2>&1; then
      ok "PostgreSQL is ready"
      return 0
    fi
    sleep 5
  done
  warn "PostgreSQL not ready within timeout. Check: compose logs postgres"
  return 1
}

do_up() {
  require_docker
  require_password
  log "Creating data directory..."
  mkdir -p "$POSTGRES_DATA_DIR"
  ok "Data dir ready"

  write_config
  write_env

  log "Pulling image ${TFO_POSTGRES_IMAGE}:${TFO_POSTGRES_VERSION}..."
  compose pull

  log "Starting TFO-PostgreSQL container..."
  compose up -d --force-recreate

  wait_health || true

  echo ""
  echo "======================================================================"
  echo "  TFO-PostgreSQL deployed"
  echo "  Host:     ${POSTGRES_HOST}"
  echo "  Port:     ${POSTGRES_PORT}"
  echo "  Database: ${POSTGRES_DB}"
  echo "  User:     ${POSTGRES_USER}"
  echo "  Data Dir: ${POSTGRES_DATA_DIR}"
  echo ""
  echo "  Next: on VM-Node, ensure the SAME POSTGRES_PASSWORD is set, then run"
  echo "        node/install-node.sh"
  echo "======================================================================"
}

do_down()   { require_docker; write_env; log "Stopping TFO-PostgreSQL..."; compose down; ok "Stopped"; }
do_status() { require_docker; write_env; compose ps; }

case "${1:-up}" in
  up|"")    do_up ;;
  --down)   do_down ;;
  --status) do_status ;;
  *) err "Unknown argument: $1"; echo "Usage: $0 [--down|--status]"; exit 1 ;;
esac
