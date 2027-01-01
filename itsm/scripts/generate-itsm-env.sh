#!/usr/bin/env bash
# Write random ITSM secrets to a git-ignored Helm values file.
# Usage: bash itsm/scripts/generate-itsm-env.sh <environment> [own|shared]
# Never overwrites: replacing the encryption keys makes stored data unreadable.
set -euo pipefail

ENVIRONMENT="${1:?usage: generate-itsm-env.sh <environment> [own|shared]}"
MODE="${2:-own}"
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
case "${MODE}" in
  own) SUFFIX="" ;;
  shared) SUFFIX="-shared" ;;
  *) echo "ERROR: mode must be own or shared" >&2; exit 1 ;;
esac
DIR="${REPO_DIR}/helm/values/${ENVIRONMENT}"
FILE="${DIR}/tfo-itsm-${ENVIRONMENT}${SUFFIX}.secrets.yaml"
[[ -d "${DIR}" ]] || { echo "ERROR: ${DIR} does not exist" >&2; exit 1; }
[[ -e "${FILE}" ]] && { echo "ERROR: ${FILE} exists; keep it" >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "ERROR: openssl not found" >&2; exit 1; }

key() { openssl rand -hex 32; }
short() { openssl rand -hex 16; }

# Shared stores belong to the platform: copy their passwords in yourself.
if [[ "${MODE}" == "shared" ]]; then
  PG="<CHANGE_ME>"; CH="<CHANGE_ME>"; VK=""
else
  PG="$(short)"; CH="$(short)"; VK="$(short)"
fi

umask 077
cat >"${FILE}" <<YAML
secrets:
  data:
    POSTGRES_PASSWORD: "${PG}"
    CLICKHOUSE_PASSWORD: "${CH}"
    VALKEY_PASSWORD: "${VK}"
    JWT_SECRET: "$(key)"
    JWT_REFRESH_SECRET: "$(key)"
    SESSION_SECRET: "$(key)"
    ENCRYPTION_KEY: "$(key)"
    API_KEY_HASH_SECRET: "$(key)"
    MFA_ENCRYPTION_KEY: "$(key)"
    LLM_ENCRYPTION_KEY: "$(key)"
    ITSM_ENCRYPTION_KEY: "$(key)"
    TICKET_FINGERPRINT_KEY: "$(key)"
    SEED_DEFAULT_PASSWORD: "$(short)"
    # System API key of TFO-Agent and TFO-Collector: give them this pair.
    TELEMETRYFLOW_API_KEY_ID: "tfk_$(openssl rand -hex 16)"
    TELEMETRYFLOW_API_KEY_SECRET: "tfs_$(openssl rand -hex 32)"
    OBJECT_STORAGE_ACCESS_KEY_ID: "$(short)"
    OBJECT_STORAGE_SECRET_ACCESS_KEY: "$(key)"
YAML

echo "Wrote ${FILE} (mode 600). Back it up in your secret manager."
[[ "${MODE}" == "shared" ]] && echo "Fill in POSTGRES_PASSWORD and CLICKHOUSE_PASSWORD of the platform stores."
exit 0
