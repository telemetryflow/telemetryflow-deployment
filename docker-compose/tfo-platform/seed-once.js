// Runs the Platform seed command at most once per database.
// The seeds are not re-runnable (duplicate-key errors), so the outcome is
// recorded in PostgreSQL, next to the data it describes.
// Usage: node seed-once.js --run-- <command> [args...]   (SEED_FORCE=true re-runs)
// Keep helm/telemetryflow/files/ and docker-compose/tfo-platform/ copies identical.
const { spawn } = require("child_process");
const { Client } = require(
  require.resolve("pg", { paths: ["/app/backend", "/app"] }),
);

const TABLE = "public.tfo_deploy_seed_state";
const [command, ...args] = process.argv.slice(
  process.argv.indexOf("--run--") + 1,
);

const run = () =>
  new Promise((resolve, reject) => {
    const child = spawn(command, args, { stdio: "inherit" });
    child.on("error", reject);
    child.on("exit", (code) => resolve(code ?? 1));
  });

const markDone = (db) =>
  db.query(
    `INSERT INTO ${TABLE} (id, completed_at) VALUES (1, now())
     ON CONFLICT (id) DO UPDATE SET completed_at = now()`,
  );

async function main() {
  // Same variables and defaults as the Platform's postgres seed runner.
  const db = new Client({
    host: process.env.POSTGRES_HOST || "localhost",
    port: Number(process.env.POSTGRES_PORT || 5432),
    user: process.env.POSTGRES_USERNAME || "postgres",
    password: process.env.POSTGRES_PASSWORD || "postgres",
    database: process.env.POSTGRES_DB || "telemetryflow_db",
  });
  await db.connect();
  try {
    // Serialises replicas; released when this session ends, even on a crash.
    await db.query("SELECT pg_advisory_lock(hashtext('tfo-seed-once'))");
    await db.query(
      `CREATE TABLE IF NOT EXISTS ${TABLE}
       (id int PRIMARY KEY, completed_at timestamptz)`,
    );
    const marker = await db.query(
      `SELECT completed_at FROM ${TABLE} WHERE id = 1`,
    );
    if (process.env.SEED_FORCE !== "true") {
      if (marker.rows[0]?.completed_at) {
        console.log("Seeds skipped: already completed on this database.");
        return 0;
      }
      // No marker at all, yet organizations exist: seeded before this marker
      // was introduced. A marker without completed_at is a failed attempt.
      if (marker.rows.length === 0) {
        const found = await db.query(
          "SELECT to_regclass('public.organizations') IS NOT NULL AS ok",
        );
        const seeded =
          found.rows[0].ok &&
          (await db.query("SELECT 1 FROM public.organizations LIMIT 1"))
            .rows.length > 0;
        if (seeded) {
          await markDone(db);
          console.log("Seeds skipped: existing data found, marked as seeded.");
          return 0;
        }
      }
    }
    await db.query(
      `INSERT INTO ${TABLE} (id) VALUES (1) ON CONFLICT (id) DO NOTHING`,
    );
    const code = await run();
    if (code === 0) await markDone(db);
    else
      console.error(
        `Seeding failed (exit ${code}). If a partial seed now blocks retries, ` +
          "see the seeding section of the chart or compose README.",
      );
    return code;
  } finally {
    await db.end();
  }
}

main().then(
  (code) => process.exit(code),
  (error) => {
    console.error("seed-once:", error.message);
    process.exit(1);
  },
);
