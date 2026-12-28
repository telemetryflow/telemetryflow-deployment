// Runs the PostgreSQL then ClickHouse migrations while holding a PostgreSQL
// advisory lock, so replicas starting together cannot migrate at the same time.
const { createRequire } = require("module");
const { execFileSync } = require("child_process");

const { Client } = createRequire("/app/backend/package.json")("pg");
const LOCK_KEY = 731100;

async function main() {
  const client = new Client({
    host: process.env.POSTGRES_HOST,
    port: Number(process.env.POSTGRES_PORT || 5432),
    user: process.env.POSTGRES_USERNAME,
    password: process.env.POSTGRES_PASSWORD,
    database: process.env.POSTGRES_DB,
  });
  await client.connect();
  try {
    console.log("Waiting for the migration lock...");
    await client.query("SELECT pg_advisory_lock($1)", [LOCK_KEY]);
    for (const store of ["postgres", "clickhouse"]) {
      execFileSync("node", [`/app/backend/dist/database/${store}/migration-runner.js`], {
        cwd: "/app",
        stdio: "inherit",
      });
    }
  } finally {
    // Ending the session releases the lock.
    await client.end();
  }
}

main().catch((error) => {
  console.error("Migration failed:", error.message);
  process.exit(1);
});
