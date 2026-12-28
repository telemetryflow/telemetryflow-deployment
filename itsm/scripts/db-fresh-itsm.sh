#!/usr/bin/env bash
# First-time `db:fresh` for the demo: empty the ITSM databases so that the next
# deploy migrates and seeds them from nothing (core and sample data).
# Usage: bash itsm/scripts/db-fresh-itsm.sh demo
# Refuses outside "demo", and on a database that already has users.
set -euo pipefail

ENVIRONMENT="${1:?usage: db-fresh-itsm.sh demo}"
NAMESPACE="${NAMESPACE:-telemetryflow}"
POD="tfo-itsm-db-fresh"
[[ "${ENVIRONMENT}" == "demo" ]] || { echo "ERROR: db:fresh is for the demo environment only" >&2; exit 1; }

kc() { kubectl -n "${NAMESPACE}" "$@"; }

if ! kc get deploy tfo-itsm-backend >/dev/null 2>&1; then
  echo "No ITSM release yet: nothing to empty, the first install seeds itself."
  exit 0
fi
IMAGE="$(kc get deploy tfo-itsm-backend -o jsonpath='{.spec.template.spec.containers[0].image}')"
PULL_SECRET="$(kc get deploy tfo-itsm-backend -o jsonpath='{.spec.template.spec.imagePullSecrets[0].name}')"

trap 'kc delete pod "${POD}" --ignore-not-found --wait=false >/dev/null' EXIT
kc delete pod "${POD}" --ignore-not-found >/dev/null
kc apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${POD}
spec:
  restartPolicy: Never
  imagePullSecrets: [{ name: "${PULL_SECRET}" }]
  containers:
    - name: db
      image: ${IMAGE}
      command: ["sleep", "600"]
      envFrom:
        - configMapRef: { name: tfo-itsm-backend-env }
        - secretRef: { name: tfo-itsm-backend-secrets }
YAML
kc wait --for=condition=Ready "pod/${POD}" --timeout=300s >/dev/null

kc exec -i "${POD}" -- node - <<'JS'
const req = require("module").createRequire("/app/backend/package.json");
const { Client } = req("pg");
(async () => {
  const e = process.env;
  if (![e.POSTGRES_DB, e.CLICKHOUSE_DB].every((n) => /itsm/.test(n || ""))) throw new Error("not an ITSM database, nothing dropped");
  const c = new Client({ host: e.POSTGRES_HOST, port: +e.POSTGRES_PORT, user: e.POSTGRES_USERNAME, password: e.POSTGRES_PASSWORD, database: e.POSTGRES_DB });
  await c.connect();
  const has = (await c.query("select to_regclass('public.users') is not null h")).rows[0].h;
  if (has && (await c.query("select count(*)::int n from users")).rows[0].n > 0) throw new Error("the database already has users, nothing dropped");
  await c.query("DROP SCHEMA public CASCADE");
  await c.query("CREATE SCHEMA public");
  await c.end();
  const headers = { "X-ClickHouse-User": e.CLICKHOUSE_USERNAME || e.CLICKHOUSE_USER || "default", "X-ClickHouse-Key": e.CLICKHOUSE_PASSWORD || "" };
  for (const body of [`DROP DATABASE IF EXISTS ${e.CLICKHOUSE_DB} SYNC`, `CREATE DATABASE ${e.CLICKHOUSE_DB}`]) {
    const r = await fetch(`http://${e.CLICKHOUSE_HOST}:${e.CLICKHOUSE_PORT}/`, { method: "POST", headers, body });
    if (!r.ok) throw new Error(`ClickHouse answered ${r.status}`);
  }
  console.log(`Emptied ${e.POSTGRES_DB}. The next deploy migrates and seeds it.`);
})().catch((err) => { console.error("ERROR:", err.message); process.exit(1); });
JS
