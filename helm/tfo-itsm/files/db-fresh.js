// Demo only: what `pnpm db:fresh` does locally, inside the cluster. Empties the
// ITSM databases, then migrates and loads the core and sample data.
// The backend keeps running, so organizations keep their ids: it remembers the
// default one from its start.
const { createRequire } = require("module");
const { execFileSync } = require("child_process");

const req = createRequire("/app/backend/package.json");
const { Client } = req("pg");
const Redis = req("ioredis");
const { withDataLock } = require("/scripts/data-lock.js");
const LOCK_KEY = 731100; // the lock of migrate.js
const e = process.env;

const run = (...args) => execFileSync("node", args, { cwd: "/app", stdio: "inherit" });
const runner = (name) => `/app/backend/dist/database/${name}.js`;

async function postgres(work) {
  const client = new Client({
    host: e.POSTGRES_HOST,
    port: Number(e.POSTGRES_PORT || 5432),
    user: e.POSTGRES_USERNAME,
    password: e.POSTGRES_PASSWORD,
    database: e.POSTGRES_DB,
  });
  await client.connect();
  try {
    await work(client);
  } finally {
    await client.end();
  }
}

async function clickhouse(query) {
  const response = await fetch(`http://${e.CLICKHOUSE_HOST}:${e.CLICKHOUSE_PORT}/`, {
    method: "POST",
    headers: { "X-ClickHouse-User": e.CLICKHOUSE_USERNAME || e.CLICKHOUSE_USER || "default", "X-ClickHouse-Key": e.CLICKHOUSE_PASSWORD || "" },
    body: query,
  });
  if (!response.ok) throw new Error(`ClickHouse answered ${response.status}`);
}

// Only the DB indexes named in the environment: the server is shared with the platform.
async function emptyValkey() {
  const stores = [
    [e.VALKEY_HOST, e.VALKEY_PORT, e.VALKEY_PASSWORD, [e.VALKEY_DB, e.VALKEY_SESSION_DB, e.VALKEY_RATE_LIMIT_DB]],
    [e.BULLMQ_VALKEY_HOST, e.BULLMQ_VALKEY_PORT, e.BULLMQ_VALKEY_PASSWORD, [e.BULLMQ_VALKEY_DB]],
  ];
  for (const [host, port, password, indexes] of stores) {
    for (const db of new Set(indexes.filter(Boolean))) {
      const client = new Redis({ host, port: Number(port || 6379), password: password || undefined, db: Number(db), lazyConnect: true, maxRetriesPerRequest: 2, retryStrategy: () => null });
      client.on("error", () => {});
      await client.connect();
      await client.flushdb();
      client.disconnect();
    }
  }
}

async function main() {
  if (![e.POSTGRES_DB, e.CLICKHOUSE_DB].every((name) => /^\w*itsm\w*$/.test(name || ""))) {
    throw new Error("not an ITSM database, nothing dropped");
  }
  await clickhouse("SELECT 1"); // both stores must answer before anything is dropped

  await postgres(async (db) => {
    await db.query("SELECT pg_advisory_lock($1)", [LOCK_KEY]);
    await db.query("SET lock_timeout = '60s'");
    await db.query("BEGIN");
    await db.query("CREATE SCHEMA IF NOT EXISTS db_fresh");
    await db.query("CREATE TABLE IF NOT EXISTS db_fresh.organizations (code text PRIMARY KEY, id uuid NOT NULL)");
    // Absent when an earlier attempt stopped half-way: then the ids saved before still count.
    if ((await db.query("SELECT to_regclass('public.organizations') IS NOT NULL AS found")).rows[0].found) {
      await db.query("INSERT INTO db_fresh.organizations SELECT code, organization_id FROM public.organizations ON CONFLICT (code) DO UPDATE SET id = EXCLUDED.id");
    }
    await db.query("DROP SCHEMA IF EXISTS public CASCADE");
    await db.query("CREATE SCHEMA public");
    await db.query("COMMIT");
  });
  await clickhouse(`DROP DATABASE IF EXISTS ${e.CLICKHOUSE_DB} SYNC`);
  await clickhouse(`CREATE DATABASE ${e.CLICKHOUSE_DB}`);
  console.log(`Emptied ${e.POSTGRES_DB} and ${e.CLICKHOUSE_DB}.`);

  run("/scripts/migrate.js");
  await postgres(async (db) => {
    await db.query(`CREATE OR REPLACE FUNCTION db_fresh.keep_id() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        NEW.organization_id := COALESCE((SELECT id FROM db_fresh.organizations WHERE code = NEW.code), NEW.organization_id);
        RETURN NEW;
      END $$`);
    await db.query("CREATE TRIGGER db_fresh_keep_id BEFORE INSERT ON public.organizations FOR EACH ROW EXECUTE FUNCTION db_fresh.keep_id()");
  });

  run(runner("postgres/seed-runner"));
  run(runner("clickhouse/seed-runner"));
  run(runner("postgres/migration-runner"), "--sample");
  run(runner("postgres/seed-runner"), "--sample");

  await postgres(async (db) => {
    await db.query("DROP TRIGGER db_fresh_keep_id ON public.organizations");
    const { rows } = await db.query("SELECT (SELECT count(*)::int FROM users) AS users, (SELECT count(*)::int FROM incidents) AS incidents");
    if (!rows[0].users || !rows[0].incidents) throw new Error("the seeds left no users or no incidents");
    console.log(`Seeded: ${rows[0].users} users, ${rows[0].incidents} incidents.`);
  });
  // Last, so that nothing cached while the tables were empty survives. Everyone signs in again.
  await emptyValkey();
  console.log("The demo is fresh.");
}

async function restart() {
  if (!e.RESTART_DEPLOYMENTS) return;
  // The data is complete by now: a failed restart must not empty it again.
  await require("/scripts/cluster.js").restartDeployments().catch((error) => console.error("WARNING: not restarted:", error.message));
}

withDataLock(main).then(restart).catch((error) => {
  console.error("db:fresh failed:", error.message);
  process.exit(1);
});
