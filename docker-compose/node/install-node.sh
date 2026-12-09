#!/bin/bash
#
# =============================================================================
# install-node.sh
# Target VM: VM-Node / Platform (10.0.1.10)
#
# Mirrors the Ansible role tfo_platform (node): deploys Valkey (cache+queue), NATS,
# TFO-Collector (1.4.0), TFO-Backend, TFO-Viz, optional TFO-Agent (1.3.8),
# optional Portainer. Generates every config file (backend.env,
# tfo-collector.yaml, tfo-agent.yaml, nginx.conf, certs, db-migrate.sh) + .env,
# then triggers docker-compose.
#
# Usage:
#   sudo ./install-node.sh            # deploy / update all node services
#   sudo ./install-node.sh --init     # run DB migrations + seeds (first deploy)
#   sudo ./install-node.sh --migrate  # run DB migrations only
#   sudo ./install-node.sh --seed     # run DB seeds only
#   sudo ./install-node.sh --set-org  # read org UUID from Postgres → backend.env
#   sudo ./install-node.sh --down     # stop & remove all containers
#   sudo ./install-node.sh --status   # show status
# =============================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${CYAN}[$(date +%H:%M:%S)]${NC} $*"; }
ok()   { echo -e "${GREEN}  ✓${NC} $*"; }
warn() { echo -e "${YELLOW}  !${NC} $*"; }
err()  { echo -e "${RED}  ✗${NC} $*" >&2; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
CONFIG_DIR="$SCRIPT_DIR/config"

# ─── Load default environment (single editable source) ───────────────────────
# Precedence: real environment > .env.defaults > hardcoded fallbacks below.
if [ -f "$SCRIPT_DIR/.env.defaults" ]; then
  set -a; . "$SCRIPT_DIR/.env.defaults"; set +a
fi

# ─── Topology ────────────────────────────────────────────────────────────────
export TZ="${TZ:-UTC}"
export NODE_HOST="${NODE_HOST:-10.0.1.10}"
export NODE_HOSTNAME="${NODE_HOSTNAME:-telemetryflow-node}"
export POSTGRES_HOST="${POSTGRES_HOST:-10.0.1.20}"
export CLICKHOUSE_HOST="${CLICKHOUSE_HOST:-10.0.1.30}"

# ─── Images / versions ───────────────────────────────────────────────────────
export TFO_COLLECTOR_VERSION="${TFO_COLLECTOR_VERSION:-1.4.0}"
export TFO_AGENT_VERSION="${TFO_AGENT_VERSION:-1.3.8}"
export TFO_BACKEND_VERSION="${TFO_BACKEND_VERSION:-latest}"
export TFO_VIZ_VERSION="${TFO_VIZ_VERSION:-latest}"
export RESTART_POLICY="${RESTART_POLICY:-unless-stopped}"
export WITH_AGENT="${WITH_AGENT:-true}"
export WITH_PORTAINER="${WITH_PORTAINER:-false}"

# ─── Ports ───────────────────────────────────────────────────────────────────
export CACHE_VALKEY_PORT="${CACHE_VALKEY_PORT:-6379}"
export QUEUE_VALKEY_PORT="${QUEUE_VALKEY_PORT:-6380}"
export NATS_CLIENT_PORT="${NATS_CLIENT_PORT:-4222}"
export NATS_MONITOR_PORT="${NATS_MONITOR_PORT:-8222}"
export OTEL_GRPC_PORT="${OTEL_GRPC_PORT:-4317}"
export OTEL_HTTP_PORT="${OTEL_HTTP_PORT:-4318}"
export OTEL_METRICS_PORT="${OTEL_METRICS_PORT:-8889}"
export OTEL_HEALTH_PORT="${OTEL_HEALTH_PORT:-13133}"
export BACKEND_PORT="${BACKEND_PORT:-3000}"
export FRONTEND_PORT="${FRONTEND_PORT:-8080}"
export FRONTEND_HTTPS_PORT="${FRONTEND_HTTPS_PORT:-8443}"
export PORTAINER_HTTP_PORT="${PORTAINER_HTTP_PORT:-9100}"
export PORTAINER_HTTPS_PORT="${PORTAINER_HTTPS_PORT:-9443}"

# ─── Network ─────────────────────────────────────────────────────────────────
export TFO_PLATFORM_NETWORK="${TFO_PLATFORM_NETWORK:-telemetryflow_platform_net}"
export TFO_PLATFORM_SUBNET="${TFO_PLATFORM_SUBNET:-172.152.152.0/24}"
export TFO_PLATFORM_GATEWAY="${TFO_PLATFORM_GATEWAY:-172.152.152.1}"
export CONTAINER_IP_CACHE_VALKEY="${CONTAINER_IP_CACHE_VALKEY:-172.152.152.30}"
export CONTAINER_IP_QUEUE_VALKEY="${CONTAINER_IP_QUEUE_VALKEY:-172.152.152.31}"
export CONTAINER_IP_AGENT="${CONTAINER_IP_AGENT:-172.152.152.35}"
export CONTAINER_IP_NATS="${CONTAINER_IP_NATS:-172.152.152.40}"
export CONTAINER_IP_BACKEND="${CONTAINER_IP_BACKEND:-172.152.152.50}"
export CONTAINER_IP_OTEL="${CONTAINER_IP_OTEL:-172.152.152.60}"
export CONTAINER_IP_FRONTEND="${CONTAINER_IP_FRONTEND:-172.152.152.70}"
export CONTAINER_IP_PORTAINER="${CONTAINER_IP_PORTAINER:-172.152.152.80}"

# ─── Credentials (MUST match the DB + ClickHouse VMs) ────────────────────────
export POSTGRES_DB="${POSTGRES_DB:-telemetryflow}"
export POSTGRES_USER="${POSTGRES_USER:-telemetryflow}"
export POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-}"
export CLICKHOUSE_DB="${CLICKHOUSE_DB:-telemetryflow}"
export CLICKHOUSE_USER="${CLICKHOUSE_USER:-default}"
export CLICKHOUSE_PASSWORD="${CLICKHOUSE_PASSWORD:-}"
export CLICKHOUSE_HTTP_PORT="${CLICKHOUSE_HTTP_PORT:-8123}"
export CLICKHOUSE_NATIVE_PORT="${CLICKHOUSE_NATIVE_PORT:-9000}"
export VALKEY_PASSWORD="${VALKEY_PASSWORD:-}"
export TFO_VALKEY_IMAGE="${TFO_VALKEY_IMAGE:-valkey/valkey}"
export TFO_VALKEY_VERSION="${TFO_VALKEY_VERSION:-9-alpine}"

export TFO_API_KEY_ID="${TFO_API_KEY_ID:-}"
export TFO_API_KEY_SECRET="${TFO_API_KEY_SECRET:-}"
export TFO_ENVIRONMENT="${TFO_ENVIRONMENT:-production}"
export TFO_DATACENTER="${TFO_DATACENTER:-dc1}"
export TFO_COLLECTOR_ID="${TFO_COLLECTOR_ID:-telemetryflow-platform-collector}"

# ─── Telemetry retention ─────────────────────────────────────────────────────
export TELEMETRY_RETENTION_DAYS="${TELEMETRY_RETENTION_DAYS:-30}"
export TELEMETRY_METRICS_RETENTION_DAYS="${TELEMETRY_METRICS_RETENTION_DAYS:-15}"
export TELEMETRY_LOGS_RETENTION_DAYS="${TELEMETRY_LOGS_RETENTION_DAYS:-15}"
export TELEMETRY_TRACES_RETENTION_DAYS="${TELEMETRY_TRACES_RETENTION_DAYS:-15}"
export TELEMETRY_AGGREGATION_ENABLED="${TELEMETRY_AGGREGATION_ENABLED:-true}"
export TELEMETRY_AGGREGATION_INTERVALS="${TELEMETRY_AGGREGATION_INTERVALS:-1m,5m,15m,1h,1d}"
export DEFAULT_ORGANIZATION_ID="${DEFAULT_ORGANIZATION_ID:-}"

# ─── Data dirs ───────────────────────────────────────────────────────────────
BASE_DATA="${BASE_DATA:-/opt/data/docker/telemetryflow-platform}"
export CACHE_VALKEY_DATA_DIR="${CACHE_VALKEY_DATA_DIR:-$BASE_DATA/cache-valkey}"
export QUEUE_VALKEY_DATA_DIR="${QUEUE_VALKEY_DATA_DIR:-$BASE_DATA/queue-valkey}"
export NATS_DATA_DIR="${NATS_DATA_DIR:-$BASE_DATA/nats}"
export AGENT_DATA_DIR="${AGENT_DATA_DIR:-$BASE_DATA/agent}"
export PORTAINER_DATA_DIR="${PORTAINER_DATA_DIR:-$BASE_DATA/portainer}"

compose() {
  local profiles=()
  [ "${WITH_AGENT}" = "true" ]     && profiles+=(--profile agent)
  [ "${WITH_PORTAINER}" = "true" ] && profiles+=(--profile tools)
  if docker compose version >/dev/null 2>&1; then docker compose "${profiles[@]}" "$@"
  elif command -v docker-compose >/dev/null 2>&1; then docker-compose "${profiles[@]}" "$@"
  else err "Docker Compose not found."; exit 1; fi
}

require_docker() {
  command -v docker >/dev/null 2>&1 || { err "Docker is not installed."; exit 1; }
  docker info >/dev/null 2>&1 || { err "Docker daemon not running / no permission (try sudo)."; exit 1; }
}

is_placeholder() {
  case "${1:-}" in ""|CHANGEME*|*set_a_strong_password*|*tfk_xxx*|*tfs_xxx*) return 0 ;; *) return 1 ;; esac
}

require_passwords() {
  local bad=0
  is_placeholder "${POSTGRES_PASSWORD}"   && { err "POSTGRES_PASSWORD is unset/placeholder (must match the DB VM)."; bad=1; }
  is_placeholder "${CLICKHOUSE_PASSWORD}" && { err "CLICKHOUSE_PASSWORD is unset/placeholder (must match the ClickHouse VM)."; bad=1; }
  is_placeholder "${VALKEY_PASSWORD}"     && { err "VALKEY_PASSWORD is unset/placeholder."; bad=1; }
  [ "$bad" -eq 1 ] && { err "Set the passwords in .env.defaults, then re-run."; exit 1; }
  if is_placeholder "${TFO_API_KEY_ID}" || is_placeholder "${TFO_API_KEY_SECRET}"; then
    warn "TFO_API_KEY_ID/SECRET are placeholders — create an API key in the UI and set them before pointing external agents at this collector."
  fi
}

# Replace a KEY=... line in .env.defaults (or append it).
persist_default() {
  local key="$1" val="$2" file="$SCRIPT_DIR/.env.defaults"
  [ -f "$file" ] || return 0
  if grep -q "^${key}=" "$file" 2>/dev/null; then
    sed -i.bak "s|^${key}=.*|${key}=${val}|" "$file" && rm -f "$file.bak"
  else
    echo "${key}=${val}" >> "$file"
  fi
}

# Auto-generate any secret still set to CHANGEME, and persist it so rebuilds reuse it.
ensure_secrets() {
  local k v
  for k in JWT_SECRET JWT_REFRESH_SECRET SESSION_SECRET ENCRYPTION_KEY MFA_ENCRYPTION_KEY LLM_ENCRYPTION_KEY ITSM_ENCRYPTION_KEY; do
    v="$(eval "printf '%s' \"\${$k:-}\"")"
    if is_placeholder "$v"; then
      v="$(openssl rand -hex 32)"
      export "$k=$v"
      persist_default "$k" "$v"
      ok "generated $k (persisted to .env.defaults)"
    fi
  done
}

write_env() {
  log "Writing .env ..."
  cat > "$SCRIPT_DIR/.env" <<EOF
# Auto-generated by install-node.sh — $(date)
TZ=${TZ}
NODE_HOST=${NODE_HOST}
NODE_HOSTNAME=${NODE_HOSTNAME}
RESTART_POLICY=${RESTART_POLICY}

TFO_COLLECTOR_VERSION=${TFO_COLLECTOR_VERSION}
TFO_AGENT_VERSION=${TFO_AGENT_VERSION}
TFO_BACKEND_VERSION=${TFO_BACKEND_VERSION}
TFO_VIZ_VERSION=${TFO_VIZ_VERSION}

TFO_VALKEY_IMAGE=${TFO_VALKEY_IMAGE}
TFO_VALKEY_VERSION=${TFO_VALKEY_VERSION}
CACHE_VALKEY_PORT=${CACHE_VALKEY_PORT}
QUEUE_VALKEY_PORT=${QUEUE_VALKEY_PORT}
VALKEY_PASSWORD=${VALKEY_PASSWORD}
NATS_CLIENT_PORT=${NATS_CLIENT_PORT}
NATS_MONITOR_PORT=${NATS_MONITOR_PORT}
OTEL_GRPC_PORT=${OTEL_GRPC_PORT}
OTEL_HTTP_PORT=${OTEL_HTTP_PORT}
OTEL_METRICS_PORT=${OTEL_METRICS_PORT}
OTEL_HEALTH_PORT=${OTEL_HEALTH_PORT}
BACKEND_PORT=${BACKEND_PORT}
FRONTEND_PORT=${FRONTEND_PORT}
FRONTEND_HTTPS_PORT=${FRONTEND_HTTPS_PORT}
PORTAINER_HTTP_PORT=${PORTAINER_HTTP_PORT}
PORTAINER_HTTPS_PORT=${PORTAINER_HTTPS_PORT}

TFO_PLATFORM_NETWORK=${TFO_PLATFORM_NETWORK}
TFO_PLATFORM_SUBNET=${TFO_PLATFORM_SUBNET}
TFO_PLATFORM_GATEWAY=${TFO_PLATFORM_GATEWAY}
CONTAINER_IP_CACHE_VALKEY=${CONTAINER_IP_CACHE_VALKEY}
CONTAINER_IP_QUEUE_VALKEY=${CONTAINER_IP_QUEUE_VALKEY}
CONTAINER_IP_AGENT=${CONTAINER_IP_AGENT}
CONTAINER_IP_NATS=${CONTAINER_IP_NATS}
CONTAINER_IP_BACKEND=${CONTAINER_IP_BACKEND}
CONTAINER_IP_OTEL=${CONTAINER_IP_OTEL}
CONTAINER_IP_FRONTEND=${CONTAINER_IP_FRONTEND}
CONTAINER_IP_PORTAINER=${CONTAINER_IP_PORTAINER}

CACHE_VALKEY_DATA_DIR=${CACHE_VALKEY_DATA_DIR}
QUEUE_VALKEY_DATA_DIR=${QUEUE_VALKEY_DATA_DIR}
NATS_DATA_DIR=${NATS_DATA_DIR}
AGENT_DATA_DIR=${AGENT_DATA_DIR}
PORTAINER_DATA_DIR=${PORTAINER_DATA_DIR}

TFO_API_KEY_ID=${TFO_API_KEY_ID}
TFO_API_KEY_SECRET=${TFO_API_KEY_SECRET}
TFO_ENVIRONMENT=${TFO_ENVIRONMENT}
TFO_COLLECTOR_ID=${TFO_COLLECTOR_ID}
EOF
  chmod 600 "$SCRIPT_DIR/.env"
  ok ".env written"
}

write_backend_env() {
  log "Writing config/backend.env ..."
  cat > "$CONFIG_DIR/backend.env" <<EOF
# TelemetryFlow Platform — Backend Environment (auto-generated)
NODE_ENV=${TFO_ENVIRONMENT}
PORT=${BACKEND_PORT}
TZ=${TZ}
CORS_ORIGIN=*

# RUM (Real User Monitoring) — browser-facing ingestion edge /v1/rum/*.
# Kill-switch: when not truthy the backend returns 503 on every RUM beacon.
# Default off; set true to enable browser RUM ingestion on this deployment.
RUM_INGESTION_ENABLED=${RUM_INGESTION_ENABLED:-false}

# PostgreSQL (external VM)
POSTGRES_HOST=${POSTGRES_HOST}
POSTGRES_PORT=5432
POSTGRES_DB=${POSTGRES_DB}
POSTGRES_USER=${POSTGRES_USER}
POSTGRES_USERNAME=${POSTGRES_USER}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}

# ClickHouse (external VM). The NestJS @clickhouse/client uses HTTP (8123).
# Set CLICKHOUSE_PORT=${CLICKHOUSE_NATIVE_PORT} if your build uses the native protocol.
CLICKHOUSE_HOST=${CLICKHOUSE_HOST}
CLICKHOUSE_PORT=${CLICKHOUSE_HTTP_PORT}
CLICKHOUSE_DB=${CLICKHOUSE_DB}
CLICKHOUSE_USER=${CLICKHOUSE_USER}
CLICKHOUSE_PASSWORD=${CLICKHOUSE_PASSWORD}

# Valkey (cache L2 + auth/session + rate limiters). VALKEY_* is preferred over
# REDIS_* by the platform's cache/auth/ingestion config; REDIS_* kept as a
# Redis-compatible fallback pointing at the same cache-valkey instance.
VALKEY_HOST=telemetryflow_platform_cache_valkey
VALKEY_PORT=6379
VALKEY_PASSWORD=${VALKEY_PASSWORD}
VALKEY_DB=0
REDIS_HOST=telemetryflow_platform_cache_valkey
REDIS_PORT=6379
REDIS_PASSWORD=${VALKEY_PASSWORD}
REDIS_DB=0
REDIS_SESSION_DB=0
REDIS_CACHE_DB=0
NATS_URL=nats://telemetryflow_platform_nats:4222

# JWT / Secrets
JWT_SECRET=${JWT_SECRET}
JWT_REFRESH_SECRET=${JWT_REFRESH_SECRET}
SESSION_SECRET=${SESSION_SECRET}
JWT_ACCESS_EXPIRY=15m
JWT_REFRESH_EXPIRY=7d
ENCRYPTION_KEY=${ENCRYPTION_KEY}
MFA_ENCRYPTION_KEY=${MFA_ENCRYPTION_KEY}
LLM_ENCRYPTION_KEY=${LLM_ENCRYPTION_KEY}
ITSM_ENCRYPTION_KEY=${ITSM_ENCRYPTION_KEY}
DB_MONITORING_ENCRYPTION_KEY=${ENCRYPTION_KEY}
DB_MONITORING_ALLOWED_INTERNAL_HOSTS=${DB_MONITORING_ALLOWED_INTERNAL_HOSTS:-}
REGISTRATION_MODE=${REGISTRATION_MODE:-invite}
DEFAULT_REGION_ID=${DEFAULT_REGION_ID:-00000000-0000-0000-0000-000000000001}
TRUST_PROXY=${TRUST_PROXY:-}
SMTP_ALLOWED_INTERNAL_HOSTS=${SMTP_ALLOWED_INTERNAL_HOSTS:-}
RETENTION_PLATFORM_BACKUP_DESTINATION=${RETENTION_PLATFORM_BACKUP_DESTINATION:-}
RETENTION_ARCHIVE_ALLOWED_BUCKETS=${RETENTION_ARCHIVE_ALLOWED_BUCKETS:-}

# TFO API Keys
TELEMETRYFLOW_API_KEY_ID=${TFO_API_KEY_ID}
TELEMETRYFLOW_API_KEY_SECRET=${TFO_API_KEY_SECRET}

# Frontend settings
TELEMETRYFLOW_USE_MOCK=false
TELEMETRYFLOW_LIMIT_DATA=50000
TELEMETRYFLOW_LIMIT_DATA_MAX=100000

# Telemetry retention (ClickHouse TTL, days) — baked into tables at migrate time
TELEMETRY_RETENTION_DAYS=${TELEMETRY_RETENTION_DAYS}
TELEMETRY_METRICS_RETENTION_DAYS=${TELEMETRY_METRICS_RETENTION_DAYS}
TELEMETRY_LOGS_RETENTION_DAYS=${TELEMETRY_LOGS_RETENTION_DAYS}
TELEMETRY_TRACES_RETENTION_DAYS=${TELEMETRY_TRACES_RETENTION_DAYS}
TELEMETRY_AGGREGATION_ENABLED=${TELEMETRY_AGGREGATION_ENABLED}
TELEMETRY_AGGREGATION_INTERVALS=${TELEMETRY_AGGREGATION_INTERVALS}

# Alerting — fallback org UUID (fill via: ./install-node.sh --set-org)
DEFAULT_ORGANIZATION_ID=${DEFAULT_ORGANIZATION_ID}

# Logging
LOGGER_TYPE=winston
LOG_LEVEL=info
LOG_FILE_ENABLED=true
LOG_FILE_DIRNAME=logs
LOG_FILE_JSON=true

# Cache
CACHE_ENABLED=true
CACHE_L1_ENABLED=true
CACHE_L1_TTL=60
CACHE_L2_ENABLED=true
CACHE_L2_TTL=1800
CACHE_L2_PROVIDER=valkey
CACHE_KEY_PREFIX=tf:cache:

# BullMQ / Queues — dedicated queue-valkey (noeviction). The platform reads
# BULLMQ_VALKEY_HOST (preferred) or BULLMQ_REDIS_HOST (compat); set both.
ENABLE_BULLMQ=true
QUEUE_ENABLED=true
BULLMQ_VALKEY_HOST=telemetryflow_platform_queue_valkey
BULLMQ_VALKEY_PORT=6379
BULLMQ_REDIS_HOST=telemetryflow_platform_queue_valkey
BULLMQ_REDIS_PORT=6379
BULLMQ_REDIS_PASSWORD=${VALKEY_PASSWORD}
BULLMQ_REDIS_DB=1
QUEUE_OTLP_CONCURRENCY=10
QUEUE_EVENTS_CONCURRENCY=5
QUEUE_TELEMETRY_CONCURRENCY=10
QUEUE_ALERTS_CONCURRENCY=5
QUEUE_NOTIFICATIONS_CONCURRENCY=3

# OpenTelemetry (backend self-telemetry — off by default)
OTEL_ENABLED=false
OTEL_SERVICE_NAME=telemetryflow-platform
OTEL_EXPORTER_OTLP_ENDPOINT=http://telemetryflow_platform_collector:4318

# Rate Limiting
THROTTLE_TTL=60000
THROTTLE_LIMIT=100
THROTTLE_INGESTION_TTL=60000
THROTTLE_INGESTION_LIMIT=1000

HOSTNAME=${NODE_HOSTNAME}
EOF
  chmod 600 "$CONFIG_DIR/backend.env"
  ok "backend.env written"
}

write_collector_yaml() {
  log "Writing config/tfo-collector.yaml ..."
  cat > "$CONFIG_DIR/tfo-collector.yaml" <<EOF
# TelemetryFlow Collector — VM-Node (auto-generated) — forwards to local backend
extensions:
  health_check:
    endpoint: "0.0.0.0:13133"
  tfoauth:
    api_key_id: "\${env:TELEMETRYFLOW_API_KEY_ID}"
    api_key_secret: "\${env:TELEMETRYFLOW_API_KEY_SECRET}"
  tfoidentity:
    id: "\${env:TELEMETRYFLOW_COLLECTOR_ID}"
    name: "TelemetryFlow Collector"
    description: "TFO Collector - TelemetryFlow Platform node"
    tags:
      environment: ${TFO_ENVIRONMENT}
      datacenter: ${TFO_DATACENTER}
    enrich_resources: true

receivers:
  tfootlp:
    protocols:
      grpc:
        endpoint: "0.0.0.0:4317"
        # Raised from gRPC default 4 MiB — the agent batches all registered series
        # per cycle (≈14k metrics ≈ >4 MiB), which 4 MiB rejected (ResourceExhausted).
        max_recv_msg_size_mib: 32
      http:
        endpoint: "0.0.0.0:4318"
        transport: tcp
        cors:
          allowed_origins: ["*"]
          allowed_headers: ["*"]
    enable_v2_endpoints: true
    v2_auth:
      required: true
      validate_secret: false

processors:
  memory_limiter:
    check_interval: 1s
    limit_percentage: 80
    spike_limit_percentage: 25
  resource:
    attributes:
      - key: service.namespace
        value: telemetryflow
        action: upsert
      - key: deployment.environment
        value: "${TFO_ENVIRONMENT}"
        action: upsert
  attributes/agent:
    actions:
      - key: tfo.source
        value: "tfo-agent"
        action: insert
  batch:
    timeout: 200ms
    send_batch_size: 8192

exporters:
  debug:
    verbosity: normal
  tfo:
    endpoint: "http://telemetryflow_platform_backend:${BACKEND_PORT}"
    use_v2_api: true
    headers:
      X-TelemetryFlow-Key-ID: "\${env:TELEMETRYFLOW_API_KEY_ID}"
      X-TelemetryFlow-Key-Secret: "\${env:TELEMETRYFLOW_API_KEY_SECRET}"
    collector_identity: tfoidentity
    timeout: 30s
    retry_on_failure:
      enabled: true
      initial_interval: 5s
      max_interval: 30s
      max_elapsed_time: 300s
    compression: gzip

service:
  extensions: [health_check, tfoauth, tfoidentity]
  pipelines:
    traces:
      receivers: [tfootlp]
      processors: [memory_limiter, resource, attributes/agent, batch]
      exporters: [debug, tfo]
    metrics:
      receivers: [tfootlp]
      processors: [memory_limiter, resource, attributes/agent, batch]
      exporters: [debug, tfo]
    logs:
      receivers: [tfootlp]
      processors: [memory_limiter, resource, attributes/agent, batch]
      exporters: [debug, tfo]
  telemetry:
    logs:
      level: info
      encoding: json
EOF
  ok "tfo-collector.yaml written"
}

write_agent_yaml() {
  [ "${WITH_AGENT}" = "true" ] || return 0
  log "Writing config/tfo-agent.yaml (self-monitor, v${TFO_AGENT_VERSION}) ..."
  cat > "$CONFIG_DIR/tfo-agent.yaml" <<EOF
# TelemetryFlow Agent — VM-Node self-monitor (auto-generated)
# Sends host metrics to the local collector (OTLP) on this node.
telemetryflow:
  api_key_id: "\${TELEMETRYFLOW_API_KEY_ID}"
  api_key_secret: "\${TELEMETRYFLOW_API_KEY_SECRET}"
  endpoint: "http://telemetryflow_platform_collector:4318"
  backend_endpoint: "http://telemetryflow_platform_backend:${BACKEND_PORT}/api/v2"
  protocol: "http"
  timeout: 30s
  retry:
    enabled: true
    max_attempts: 5
    initial_interval: 1s
    max_interval: 30s

agent:
  id: ""
  hostname: "\${TELEMETRYFLOW_HOSTNAME:-${NODE_HOSTNAME}}"
  name: "tfo-node-agent"
  tags:
    deployment: vm
  labels:
    environment: "\${HOST_ENV:-${TFO_ENVIRONMENT}}"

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
    filesystem_type_exclude:
      - tmpfs
      - devtmpfs
      - overlay
      - squashfs
    network_device_exclude:
      - lo
      - veth*
      - docker*
      - br-*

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
  path: /var/lib/tfo-agent/buffer
  max_size_mb: 50
  max_age: 24h
  flush_interval: 5s

logging:
  level: info
  format: json
EOF
  ok "tfo-agent.yaml written"
}

write_tls_cert() {
  local cert_dir="$CONFIG_DIR/certs"
  local crt="$cert_dir/frontend.crt" key="$cert_dir/frontend.key"
  mkdir -p "$cert_dir"
  if [ -f "$crt" ] && [ -f "$key" ] \
     && openssl x509 -in "$crt" -noout -text 2>/dev/null | grep -q "IP Address:${NODE_HOST}\b"; then
    chmod 0644 "$crt" "$key" 2>/dev/null || true
    ok "TLS cert present (SAN covers ${NODE_HOST}); keeping it"
    return
  fi
  log "Generating self-signed TLS cert for ${NODE_HOST} ..."
  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout "$key" -out "$crt" \
    -subj "/C=ID/O=TelemetryFlow/CN=${NODE_HOST}" \
    -addext "subjectAltName=IP:${NODE_HOST},DNS:localhost,IP:127.0.0.1" \
    >/dev/null 2>&1
  chmod 0644 "$crt" "$key" 2>/dev/null || true
  ok "TLS cert written to config/certs/"
}

write_nginx_conf() {
  log "Writing config/nginx.conf ..."
  cat > "$CONFIG_DIR/nginx.conf" <<'EOF'
# ── HTTP (port 80) — kept for healthcheck; redirects browsers to HTTPS
server {
    listen 80;
    listen [::]:80;
    server_name _;
    location /health {
        access_log off;
        return 200 "healthy\n";
        add_header Content-Type text/plain;
    }
    location / {
        return 301 https://$host:__FRONTEND_HTTPS_PORT__$request_uri;
    }
}

# ── HTTPS (port 443) — the SPA + API/collector proxies
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name _;

    ssl_certificate     /etc/nginx/certs/frontend.crt;
    ssl_certificate_key /etc/nginx/certs/frontend.key;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;

    root /usr/share/nginx/html;
    index index.html;

    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "camera=(), microphone=(), geolocation=()" always;

    location /api/ {
        proxy_pass http://telemetryflow_platform_backend:3000/api/;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_connect_timeout 60s;
        proxy_send_timeout 60s;
        proxy_read_timeout 60s;
    }

    location /v1/ {
        proxy_pass http://telemetryflow_platform_collector:4318/v1/;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location / {
        try_files $uri $uri/ /index.html;
    }

    location ~* \.(js|css|png|jpg|jpeg|gif|ico|svg|woff|woff2|ttf|eot)$ {
        expires 1y;
        add_header Cache-Control "public, immutable";
        access_log off;
    }

    location /health {
        access_log off;
        return 200 "healthy\n";
        add_header Content-Type text/plain;
    }

    location ~ /\. { deny all; access_log off; log_not_found off; }

    error_page 404 /index.html;
    error_page 500 502 503 504 /50x.html;
    location = /50x.html { root /usr/share/nginx/html; internal; }
}
EOF
  sed -i.bak "s/__FRONTEND_HTTPS_PORT__/${FRONTEND_HTTPS_PORT}/g" "$CONFIG_DIR/nginx.conf" \
    && rm -f "$CONFIG_DIR/nginx.conf.bak"
  ok "nginx.conf written"
}

write_db_migrate() {
  log "Writing config/db-migrate.sh (wrapper) ..."
  cat > "$CONFIG_DIR/db-migrate.sh" <<'EOF'
#!/bin/sh
set -e
# db-migrate.sh — runs INSIDE the backend container. Default = migrate + seed.
RUN_MIGRATE=true
RUN_SEED=true
for a in "$@"; do
  case "$a" in
    --migrate) RUN_MIGRATE=true;  RUN_SEED=false ;;
    --seed)    RUN_MIGRATE=false; RUN_SEED=true  ;;
    --all)     RUN_MIGRATE=true;  RUN_SEED=true  ;;
    --yes|-y)  : ;;
  esac
done
cd /app
if [ "$RUN_MIGRATE" = true ]; then
  echo "[db-migrate] PostgreSQL migrations..."
  node backend/dist/database/postgres/migration-runner.js
  echo "[db-migrate] ClickHouse migrations..."
  node backend/dist/database/clickhouse/migration-runner.js
fi
if [ "$RUN_SEED" = true ]; then
  echo "[db-migrate] PostgreSQL seeds..."
  node backend/dist/database/postgres/seed-runner.js
  echo "[db-migrate] ClickHouse seeds..."
  node backend/dist/database/clickhouse/seed-runner.js
fi
echo "[db-migrate] Done (migrate=${RUN_MIGRATE}, seed=${RUN_SEED})."
EOF
  chmod +x "$CONFIG_DIR/db-migrate.sh"
  ok "db-migrate.sh written"
}

prepare() {
  mkdir -p "$CONFIG_DIR" "$SCRIPT_DIR/logs" "$CACHE_VALKEY_DATA_DIR" "$QUEUE_VALKEY_DATA_DIR" "$NATS_DATA_DIR" "$PORTAINER_DATA_DIR" "$AGENT_DATA_DIR"
  # The backend runs as a NON-root user and writes to /app/logs (bind mount).
  chmod 0777 "$SCRIPT_DIR/logs" 2>/dev/null || true
  ensure_secrets
  write_env
  write_backend_env
  write_collector_yaml
  write_agent_yaml
  write_tls_cert
  write_nginx_conf
  write_db_migrate
}

do_up() {
  require_docker
  require_passwords
  log "Preparing directories & config..."
  prepare
  ok "Config ready"

  log "Pulling images..."
  compose pull

  log "Starting platform node services..."
  compose up -d --force-recreate

  echo ""
  echo "======================================================================"
  echo "  TFO Platform Node deployed on ${NODE_HOST}"
  echo "  Frontend/Viz : https://${NODE_HOST}:${FRONTEND_HTTPS_PORT}  (use HTTPS — login needs a secure context)"
  echo "                 http://${NODE_HOST}:${FRONTEND_PORT} redirects to the HTTPS URL above"
  echo "  Backend API  : http://${NODE_HOST}:${BACKEND_PORT}"
  echo "  Collector    : grpc ${OTEL_GRPC_PORT} / http ${OTEL_HTTP_PORT}  (TFO-Collector ${TFO_COLLECTOR_VERSION})"
  [ "${WITH_AGENT}" = "true" ]     && echo "  Agent        : self-monitoring this node (TFO-Agent ${TFO_AGENT_VERSION})"
  [ "${WITH_PORTAINER}" = "true" ] && echo "  Portainer    : http://${NODE_HOST}:${PORTAINER_HTTP_PORT}"
  echo "  PostgreSQL   : ${POSTGRES_HOST}:5432   (external VM)"
  echo "  ClickHouse   : ${CLICKHOUSE_HOST}:${CLICKHOUSE_HTTP_PORT} (external VM)"
  echo ""
  echo "  Next: initialize the databases ->  sudo $0 --init    (migrations + seeds)"
  echo "        then fix alert-scheduler  ->  sudo $0 --set-org (after seeding)"
  echo "======================================================================"
}

_db() {
  require_docker
  docker ps --format '{{.Names}}' | grep -qx telemetryflow_platform_backend \
    || { err "backend container not running — run 'sudo $0' first."; exit 1; }
  docker exec -i telemetryflow_platform_backend sh /app/scripts/db-migrate.sh "$@"
}
do_migrate() { log "Running DB migrations (no seed)...";       _db --migrate --yes; ok "Migrations done"; }
do_seed()    { log "Running DB seeds...";                      _db --seed --yes;    ok "Seeds done"; }
do_init()    { log "Running DB migrate + seed (full init)..."; _db --all --yes;     ok "Database initialized"; }

psql_q() {
  docker run --rm -e PGPASSWORD="$POSTGRES_PASSWORD" \
    "${TFO_POSTGRES_IMAGE:-postgres}:${TFO_POSTGRES_VERSION:-18-alpine}" \
    psql -h "$POSTGRES_HOST" -p 5432 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "$1"
}

do_set_org() {
  require_docker
  log "Querying organization UUID from PostgreSQL (${POSTGRES_HOST})..."
  if ! psql_q "SELECT 1" >/dev/null 2>/tmp/_pgerr; then
    err "Cannot reach PostgreSQL — real error:"; sed 's/^/    /' /tmp/_pgerr >&2; rm -f /tmp/_pgerr; exit 1
  fi
  local tbl
  tbl="$(psql_q "SELECT table_name FROM information_schema.tables WHERE table_schema='public' AND table_name IN ('organizations','organization') LIMIT 1" 2>/dev/null | tr -d '[:space:]')"
  if [ -z "$tbl" ]; then
    err "No organizations table in '${POSTGRES_DB}'. The DB isn't seeded yet — run: sudo $0 --init"; exit 1
  fi
  local uuid
  uuid="$(psql_q "SELECT id FROM ${tbl} LIMIT 1" 2>/dev/null | tr -d '[:space:]')"
  if [ -z "$uuid" ]; then
    err "Table '${tbl}' is empty — run: sudo $0 --seed"; exit 1
  fi
  log "Default organization UUID: ${uuid}"
  persist_default DEFAULT_ORGANIZATION_ID "$uuid"
  export DEFAULT_ORGANIZATION_ID="$uuid"
  log "Regenerating backend.env and restarting backend..."
  mkdir -p "$CONFIG_DIR"; write_backend_env
  docker restart telemetryflow_platform_backend >/dev/null 2>&1 || true
  ok "DEFAULT_ORGANIZATION_ID set to ${uuid}"
}

do_down()   { require_docker; log "Stopping platform node services..."; compose down; ok "Stopped"; }
do_status() { require_docker; compose ps; }

case "${1:-up}" in
  up|"")                 do_up ;;
  --migrate)             do_migrate ;;
  --seed)                do_seed ;;
  --init|--migrate-seed) do_init ;;
  --set-org)             do_set_org ;;
  --down)                do_down ;;
  --status)              do_status ;;
  *) err "Unknown argument: $1"; echo "Usage: $0 [--migrate|--seed|--init|--set-org|--down|--status]"; exit 1 ;;
esac
