#!/usr/bin/env bash
set -euo pipefail

# =====================================================================
# generate-secrets.sh
#   Generate the TelemetryFlow platform secrets (JWT/session/encryption
#   keys, database passwords, agent API key) and materialize them as
#   .env + Kubernetes Secret manifests.
#
#   The secret NAMES and KEYS mirror what the chart manages in staging
#   (helm/values/staging/tfo-staging.yaml) and what the production
#   placeholders expect (helm/values/production/secrets/*.yaml):
#
#     tfo-backend-secrets     POSTGRES/CLICKHOUSE/REDIS_PASSWORD,
#                             JWT_SECRET, JWT_REFRESH_SECRET, SESSION_SECRET,
#                             ENCRYPTION_KEY, MFA_ENCRYPTION_KEY,
#                             LLM_ENCRYPTION_KEY, ITSM_ENCRYPTION_KEY,
#                             API_KEY_HASH_SECRET, DB_MONITORING_ENCRYPTION_KEY,
#                             VALKEY_PASSWORD, BULLMQ_VALKEY_PASSWORD,
#                             ADMIN_PASSWORD, SUPER_ADMIN_PASSWORD,
#                             TELEMETRYFLOW_VIZ_PASSWORD, and external
#                             placeholders (AUTH0_CLIENT_SECRET,
#                             RECAPTCHA_SECRET_KEY, SMTP_USER, SMTP_PASSWORD)
#     tfo-agent-secret        TELEMETRYFLOW_API_KEY_ID / _SECRET
#     tfo-postgresql-secret   postgres-password / password / replication-password
#     tfo-clickhouse-secret   password
#     tfo-redis-secret        redis-password
#     tfo-valkey-secret       valkey-password
#     tfo-nats-secret         nats-password
#     tfo-collector-telemetryflow-secret  (standalone collector release)
#
#   DRY-RUN is the default: secrets are generated and printed only.
#   --apply fills the placeholder files (REPLACE_ME) in the secrets dir,
#   preserving their documentation headers, and writes a .env.
# =====================================================================
SCRIPT_NAME="generate-secrets.sh"
SCRIPT_VERSION="2.0.0"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ===== CONFIG =====
APPLY=0
LIST_ONLY=0
NAMESPACE="${NAMESPACE:-observability}"
OUT_DIR="$ROOT_DIR/helm/values/production/secrets"
ENV_FILE="$OUT_DIR/secrets.env"

# ===== STAGE TABLE (secret generation, data not branching) =====
# name | bytes | note
GEN=(
  "JWT_SECRET|32"
  "JWT_REFRESH_SECRET|32"
  "SESSION_SECRET|32"
  "ENCRYPTION_KEY|32"
  "MFA_ENCRYPTION_KEY|32"
  "LLM_ENCRYPTION_KEY|32"
  "ITSM_ENCRYPTION_KEY|32"
  "API_KEY_HASH_SECRET|32"
  "POSTGRES_PASSWORD|24"
  "CLICKHOUSE_PASSWORD|24"
  "REDIS_PASSWORD|24"
  "VALKEY_PASSWORD|24"
  "NATS_PASSWORD|24"
  "TELEMETRYFLOW_API_KEY_ID|16"
  "TELEMETRYFLOW_API_KEY_SECRET|32"
  "DB_MONITORING_ENCRYPTION_KEY|32"
  "ADMIN_PASSWORD|18"
  "SUPER_ADMIN_PASSWORD|18"
  "TELEMETRYFLOW_VIZ_PASSWORD|18"
)

usage(){ cat <<USAGE_EOF
$SCRIPT_NAME $SCRIPT_VERSION

  Generate TelemetryFlow platform secrets and (with --apply) fill the
  production placeholder manifests. Dry-run unless --apply is given.

USAGE
  $0 [--apply] [--namespace NAME] [--out DIR] [--list] [--print-{env,manifests}]

MODES
      (default)        DRY-RUN. Generates fresh secrets and prints the
                       .env block plus all Secret manifests to stdout.
                       Nothing is written to disk.
      --apply          Fill the REPLACE_ME placeholders in the secrets
                       dir (default helm/values/production/secrets) and
                       write secrets.env there. Existing headers are
                       preserved; files without placeholders are skipped.
                       Requires typing "apply" to confirm.

OPTIONS
      --namespace      Namespace rendered into fresh manifests
                       (default: observability).
      --out DIR        Secrets directory to fill/write (default:
                       helm/values/production/secrets).
      --list           Show what would be generated/which files would be
                       touched, without generating anything.
      --print-env      DRY-RUN output limited to the .env block.
      --print-manifests
                       DRY-RUN output limited to the YAML manifests.

EXAMPLES
  $0                                  # generate + print everything
  $0 --print-env                      # .env block only
  $0 --apply                          # fill production/secrets placeholders
  $0 --apply --out /tmp/secrets       # write into a scratch dir
  NAMESPACE=stfo $0 --print-manifests # custom namespace for fresh manifests
USAGE_EOF
}

# ===== FUNCTIONS =====
info(){ echo "==> $*"; }
warn(){ echo "WARN: $*" >&2; }
die(){  echo "ERROR: $*" >&2; exit 1; }

hex(){ openssl rand -hex "${1:-32}"; }

# generate_all — fills SECRETS_* variables from the GEN table.
# The API key carries the platform's key-type prefixes (tfk_/tfs_), as
# issued by TFO Platform > API Keys.
generate_all(){
  local row name bytes
  for row in "${GEN[@]}"; do
    IFS='|' read -r name bytes <<<"$row"
    case "$name" in
      TELEMETRYFLOW_API_KEY_ID)     eval "$name=\"tfk_\$(hex "$bytes")\"" ;;
      TELEMETRYFLOW_API_KEY_SECRET) eval "$name=\"tfs_\$(hex "$bytes")\"" ;;
      # Login passwords: prefix a fixed Aa1@ so the value always satisfies an
      # upper/lower/digit/special complexity policy, then append random hex.
      ADMIN_PASSWORD|SUPER_ADMIN_PASSWORD|TELEMETRYFLOW_VIZ_PASSWORD)
                                    eval "$name=\"Aa1@\$(hex "$bytes")\"" ;;
      *)                            eval "$name=\"\$(hex "$bytes")\"" ;;
    esac
  done
}

# print_env — .env block (for .env files / ansible group_vars / vault)
print_env(){
  echo "# Generated on $(date -u +%Y-%m-%dT%H:%M:%SZ) by $SCRIPT_NAME $SCRIPT_VERSION"
  local row name
  for row in "${GEN[@]}"; do
    IFS='|' read -r name _ <<<"$row"
    eval "echo \"${name}=\$${name}\""
  done
}

# print_manifests — full Secret manifests, names/keys mirroring the chart
print_manifests(){
  cat <<EOF
---
apiVersion: v1
kind: Secret
metadata:
  name: tfo-backend-secrets
  namespace: ${NAMESPACE}
type: Opaque
stringData:
  POSTGRES_PASSWORD: "${POSTGRES_PASSWORD}"
  CLICKHOUSE_PASSWORD: "${CLICKHOUSE_PASSWORD}"
  REDIS_PASSWORD: "${REDIS_PASSWORD}"
  JWT_SECRET: "${JWT_SECRET}"
  JWT_REFRESH_SECRET: "${JWT_REFRESH_SECRET}"
  SESSION_SECRET: "${SESSION_SECRET}"
  ENCRYPTION_KEY: "${ENCRYPTION_KEY}"
  MFA_ENCRYPTION_KEY: "${MFA_ENCRYPTION_KEY}"
  LLM_ENCRYPTION_KEY: "${LLM_ENCRYPTION_KEY}"
  ITSM_ENCRYPTION_KEY: "${ITSM_ENCRYPTION_KEY}"
  API_KEY_HASH_SECRET: "${API_KEY_HASH_SECRET}"
  DB_MONITORING_ENCRYPTION_KEY: "${DB_MONITORING_ENCRYPTION_KEY}"
  VALKEY_PASSWORD: "${VALKEY_PASSWORD}"
  BULLMQ_VALKEY_PASSWORD: "${VALKEY_PASSWORD}"
  ADMIN_PASSWORD: "${ADMIN_PASSWORD}"
  SUPER_ADMIN_PASSWORD: "${SUPER_ADMIN_PASSWORD}"
  TELEMETRYFLOW_VIZ_PASSWORD: "${TELEMETRYFLOW_VIZ_PASSWORD}"
  # External provider credentials — not auto-generated; fill from the provider.
  AUTH0_CLIENT_SECRET: ""
  RECAPTCHA_SECRET_KEY: ""
  SMTP_USER: ""
  SMTP_PASSWORD: ""
---
apiVersion: v1
kind: Secret
metadata:
  name: tfo-agent-secret
  namespace: ${NAMESPACE}
type: Opaque
stringData:
  TELEMETRYFLOW_API_KEY_ID: "${TELEMETRYFLOW_API_KEY_ID}"
  TELEMETRYFLOW_API_KEY_SECRET: "${TELEMETRYFLOW_API_KEY_SECRET}"
---
apiVersion: v1
kind: Secret
metadata:
  name: tfo-postgresql-secret
  namespace: ${NAMESPACE}
type: Opaque
stringData:
  postgres-password: "${POSTGRES_PASSWORD}"
  password: "${POSTGRES_PASSWORD}"
  replication-password: "${POSTGRES_PASSWORD}"
---
apiVersion: v1
kind: Secret
metadata:
  name: tfo-clickhouse-secret
  namespace: ${NAMESPACE}
type: Opaque
stringData:
  password: "${CLICKHOUSE_PASSWORD}"
---
apiVersion: v1
kind: Secret
metadata:
  name: tfo-redis-secret
  namespace: ${NAMESPACE}
type: Opaque
stringData:
  redis-password: "${REDIS_PASSWORD}"
---
apiVersion: v1
kind: Secret
metadata:
  name: tfo-valkey-secret
  namespace: ${NAMESPACE}
type: Opaque
stringData:
  valkey-password: "${VALKEY_PASSWORD}"
---
apiVersion: v1
kind: Secret
metadata:
  name: tfo-nats-secret
  namespace: ${NAMESPACE}
type: Opaque
stringData:
  nats-password: "${NATS_PASSWORD}"
EOF
}

# fill_file <file> <key>=<value>... — replace KEY: "REPLACE_ME" lines
# in place, preserving everything else (headers, labels, annotations).
fill_file(){
  local f="$1"; shift
  local kv key value replaced=0
  for kv in "$@"; do
    key="${kv%%=*}"; value="${kv#*=}"
    if grep -q "^  ${key}: \"REPLACE_ME\"$" "$f" || \
       grep -q "^  ${key}: \"tfk_REPLACE_ME\"$" "$f"; then
      sed -i '' "s|^  ${key}: \"tfk_REPLACE_ME\"$|  ${key}: \"${value}\"|; s|^  ${key}: \"REPLACE_ME\"$|  ${key}: \"${value}\"|" "$f"
      replaced=1
    fi
  done
  [[ "$replaced" == "1" ]] || return 1
}

# apply_fill — fill every placeholder manifest + write secrets.env
apply_fill(){
  local filled=0 skipped=0
  fill_file "$OUT_DIR/tfo-prod-secret-backend.yaml" \
    POSTGRES_PASSWORD="$POSTGRES_PASSWORD" \
    CLICKHOUSE_PASSWORD="$CLICKHOUSE_PASSWORD" \
    REDIS_PASSWORD="$REDIS_PASSWORD" \
    JWT_SECRET="$JWT_SECRET" \
    JWT_REFRESH_SECRET="$JWT_REFRESH_SECRET" \
    SESSION_SECRET="$SESSION_SECRET" \
    ENCRYPTION_KEY="$ENCRYPTION_KEY" \
    MFA_ENCRYPTION_KEY="$MFA_ENCRYPTION_KEY" \
    LLM_ENCRYPTION_KEY="$LLM_ENCRYPTION_KEY" \
    ITSM_ENCRYPTION_KEY="$ITSM_ENCRYPTION_KEY" \
    API_KEY_HASH_SECRET="$API_KEY_HASH_SECRET" \
    DB_MONITORING_ENCRYPTION_KEY="$DB_MONITORING_ENCRYPTION_KEY" \
    VALKEY_PASSWORD="$VALKEY_PASSWORD" \
    BULLMQ_VALKEY_PASSWORD="$VALKEY_PASSWORD" \
    ADMIN_PASSWORD="$ADMIN_PASSWORD" \
    SUPER_ADMIN_PASSWORD="$SUPER_ADMIN_PASSWORD" \
    TELEMETRYFLOW_VIZ_PASSWORD="$TELEMETRYFLOW_VIZ_PASSWORD" \
    && { info "filled tfo-prod-secret-backend.yaml"; filled=$((filled+1)); } \
    || { warn "no placeholders in tfo-prod-secret-backend.yaml (skipped)"; skipped=$((skipped+1)); }

  fill_file "$OUT_DIR/tfo-prod-secret-agent.yaml" \
    TELEMETRYFLOW_API_KEY_ID="$TELEMETRYFLOW_API_KEY_ID" \
    TELEMETRYFLOW_API_KEY_SECRET="$TELEMETRYFLOW_API_KEY_SECRET" \
    && { info "filled tfo-prod-secret-agent.yaml"; filled=$((filled+1)); } \
    || { warn "no placeholders in tfo-prod-secret-agent.yaml (skipped)"; skipped=$((skipped+1)); }

  fill_file "$OUT_DIR/tfo-prod-secret-postgresql.yaml" \
    postgres-password="$POSTGRES_PASSWORD" \
    password="$POSTGRES_PASSWORD" \
    replication-password="$POSTGRES_PASSWORD" \
    && { info "filled tfo-prod-secret-postgresql.yaml"; filled=$((filled+1)); } \
    || { warn "no placeholders in tfo-prod-secret-postgresql.yaml (skipped)"; skipped=$((skipped+1)); }

  fill_file "$OUT_DIR/tfo-prod-secret-clickhouse.yaml" \
    password="$CLICKHOUSE_PASSWORD" \
    && { info "filled tfo-prod-secret-clickhouse.yaml"; filled=$((filled+1)); } \
    || { warn "no placeholders in tfo-prod-secret-clickhouse.yaml (skipped)"; skipped=$((skipped+1)); }

  fill_file "$OUT_DIR/tfo-prod-secret-redis.yaml" \
    redis-password="$REDIS_PASSWORD" \
    && { info "filled tfo-prod-secret-redis.yaml"; filled=$((filled+1)); } \
    || { warn "no placeholders in tfo-prod-secret-redis.yaml (skipped)"; skipped=$((skipped+1)); }

  fill_file "$OUT_DIR/tfo-prod-secret-valkey.yaml" \
    valkey-password="$VALKEY_PASSWORD" \
    && { info "filled tfo-prod-secret-valkey.yaml"; filled=$((filled+1)); } \
    || { warn "no placeholders in tfo-prod-secret-valkey.yaml (skipped)"; skipped=$((skipped+1)); }

  fill_file "$OUT_DIR/tfo-prod-secret-nats.yaml" \
    nats-password="$NATS_PASSWORD" \
    && { info "filled tfo-prod-secret-nats.yaml"; filled=$((filled+1)); } \
    || { warn "no placeholders in tfo-prod-secret-nats.yaml (skipped)"; skipped=$((skipped+1)); }

  fill_file "$OUT_DIR/tfo-prod-secret-telemetryflow.yaml" \
    TELEMETRYFLOW_API_KEY_ID="$TELEMETRYFLOW_API_KEY_ID" \
    TELEMETRYFLOW_API_KEY_SECRET="$TELEMETRYFLOW_API_KEY_SECRET" \
    && { info "filled tfo-prod-secret-telemetryflow.yaml"; filled=$((filled+1)); } \
    || { warn "no placeholders in tfo-prod-secret-telemetryflow.yaml (skipped)"; skipped=$((skipped+1)); }

  print_env > "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  info "wrote $ENV_FILE (chmod 600)"
  echo
  echo "filled=$filled skipped=$skipped"
  echo "NEVER commit the filled files or secrets.env — add them to .gitignore."
}

# ===== ARGUMENTS =====
PRINT_ENV=0
PRINT_MANIFESTS=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply)           APPLY=1 ;;
    --namespace)       NAMESPACE="${2:-}"; shift ;;
    --out)             OUT_DIR="${2:-}"; shift ;;
    --list)            LIST_ONLY=1 ;;
    --print-env)       PRINT_ENV=1 ;;
    --print-manifests) PRINT_MANIFESTS=1 ;;
    -V|--version)      printf '%s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"; exit 0 ;;
    -h|--help)         usage; exit 0 ;;
    *) printf '[X] Unknown argument: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
  esac; shift
done

# ===== PLAN =====
MODE=$([[ "$APPLY" == "1" ]] && echo "APPLY — placeholder files WILL be filled" || echo "DRY-RUN — printed only, nothing is written")
cat <<PLAN
=====================================================================
 $SCRIPT_NAME $SCRIPT_VERSION — platform secret generation
=====================================================================
 mode        $MODE
 namespace   $NAMESPACE (fresh manifests only)
 secrets     ${#GEN[@]} values from the GEN table
 out dir     $OUT_DIR
 env file    $ENV_FILE
=====================================================================
PLAN

if [[ "$LIST_ONLY" == "1" ]]; then
  echo "GEN table:"
  local_row=""
  for row in "${GEN[@]}"; do
    IFS='|' read -r name bytes <<<"$row"
    printf '   %-32s %s bytes\n' "$name" "$bytes"
  done
  echo
  echo "--apply would fill:"
  for f in backend agent postgresql clickhouse redis valkey nats telemetryflow; do
    [[ -f "$OUT_DIR/tfo-prod-secret-$f.yaml" ]] \
      && printf '   %s (%s placeholders)\n' "tfo-prod-secret-$f.yaml" "$(grep -c 'REPLACE_ME' "$OUT_DIR/tfo-prod-secret-$f.yaml" || true)" \
      || printf '   %s (missing)\n' "tfo-prod-secret-$f.yaml"
  done
  exit 0
fi

[[ -d "$OUT_DIR" ]] || [[ "$APPLY" != "1" ]] || die "Out dir not found: $OUT_DIR"

# ===== GENERATE =====
generate_all

# ===== RUN =====
if [[ "$APPLY" == "1" ]]; then
  printf '\nThis will fill placeholder files in %s with REAL secrets.\n' "$OUT_DIR"
  printf 'Type "apply" to continue: '
  read -r answer
  [[ "$answer" == "apply" ]] || die "Not confirmed — nothing ran."
  apply_fill
  exit 0
fi

# DRY-RUN output
if [[ "$PRINT_ENV" == "1" ]] && [[ "$PRINT_MANIFESTS" == "1" ]]; then
  print_env; echo; print_manifests
elif [[ "$PRINT_ENV" == "1" ]]; then
  print_env
elif [[ "$PRINT_MANIFESTS" == "1" ]]; then
  print_manifests
else
  echo
  echo "=== .env ==="
  print_env
  echo
  echo "=== Kubernetes Secret Manifests ==="
  print_manifests
fi
echo
echo "That was a DRY-RUN — nothing was written. To fill the placeholder files:"
echo "  $0 --apply"
