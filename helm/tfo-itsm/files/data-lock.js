// Lets only one job at a time fill or empty the ITSM database: the seed jobs of a
// deploy and the demo reset (db-fresh.js) wait for each other.
//   node data-lock.js "<shell command>"
const { createRequire } = require("module");
const { execFileSync } = require("child_process");

const { Client } = createRequire("/app/backend/package.json")("pg");
const DATA_LOCK = 731101; // migrate.js has its own, 731100

async function withDataLock(work) {
  const client = new Client({
    host: process.env.POSTGRES_HOST,
    port: Number(process.env.POSTGRES_PORT || 5432),
    user: process.env.POSTGRES_USERNAME,
    password: process.env.POSTGRES_PASSWORD,
    database: process.env.POSTGRES_DB,
    keepAlive: true,
  });
  await client.connect();
  try {
    console.log("Waiting for the data lock...");
    await client.query("SELECT pg_advisory_lock($1)", [DATA_LOCK]);
    console.log("Data lock taken.");
    await work();
  } finally {
    // Ending the session releases the lock.
    await client.end();
  }
}

module.exports = { withDataLock };

if (require.main === module) {
  withDataLock(async () => execFileSync("sh", ["-c", process.argv[2]], { cwd: "/app", stdio: "inherit" })).catch((error) => {
    console.error("Failed:", error.message);
    process.exit(1);
  });
}
