# TFO-Platform — single-host Docker Compose

PostgreSQL, ClickHouse, Valkey (cache + BullMQ queue), Redis, NATS, a one-shot
`db-init` (migrations + seeds), backend and dashboard, with optional
TFO-Collector, TFO-Agent, Jaeger and Portainer. Self-contained: published images
only, no source checkout.

## Quick start

```bash
cd docker-compose/tfo-platform
cp .env.tfo-platform.example .env
# fill every empty *_PASSWORD (openssl rand -hex 24) and *_SECRET / *_KEY
# (openssl rand -hex 32), and SEED_DEFAULT_PASSWORD (12+ characters)
docker compose --profile core up -d
```

Dashboard: <http://localhost:8080> (nginx proxies `/api/` to the backend, so the
browser stays on one origin). API: <http://localhost:3000>. Sign in with
`superadmin.telemetryflow@telemetryflow.id` and your `SEED_DEFAULT_PASSWORD`.

From the repository root the same is `make env-setup` (add `COMPOSE_ENV=<env>`
for another template) followed by `make docker-up-core`.

## Environment templates

| Environment    | Command                                                  |
| -------------- | -------------------------------------------------------- |
| base (local)   | `cp .env.tfo-platform.example .env`                      |
| demo           | `cp .env.tfo-platform.demo.example .env`                 |
| staging        | `cp .env.tfo-platform.staging.example .env`              |
| production     | `cp .env.tfo-platform.production.example .env`           |
| eks-staging    | `cp .env.tfo-platform.eks-staging.example .env`          |
| eks-production | `cp .env.tfo-platform.eks-production.example .env`       |

All files share one key set. Values follow `helm/values/<env>/tfo-<env>.yaml`;
the `eks-*` files only reuse that sizing and public URL on a Docker host.
Outside `local`:

- Terminate TLS in front of port 8080 and keep `TELEMETRYFLOW_API_URL`,
  `APP_URL` and `CORS_ORIGIN` equal to the URL users open.
- For OTLP/gRPC on the backend (host port `4319`), put `otlp-grpc.crt` and
  `otlp-grpc.key` in `./certs/otlp-grpc/` (readable by uid 1001). Without them
  the receiver is skipped; OTLP/HTTP on port 3000 still works.
- `NODE_ENV=production` makes the backend refuse placeholder secrets.

## Profiles

| Profile      | Adds                                                        |
| ------------ | ----------------------------------------------------------- |
| `core`       | datastores, `db-init`, backend, dashboard                   |
| `monitoring` | TFO-Collector (`4317`/`4318`), TFO-Agent, Jaeger            |
| `tools`      | Portainer (`9100`; mounts the Docker socket)                |
| `all`        | all of the above                                            |
| `all-in`     | instrumented backend/dashboard; use with `monitoring`       |

The collector and agent forward data only with an API key: create one in the
dashboard, set `TELEMETRYFLOW_API_KEY_ID` / `TELEMETRYFLOW_API_KEY_SECRET`, then
run `up -d` again. The agent mounts `/proc`, `/sys` and `/var/log`, so it needs a
Linux host (some macOS Docker runtimes refuse the `/proc` mount). Configuration
lives in `conf/`.

## Database initialisation

`db-init` runs before the backend on every `up`: migrations always, seeds once
per database. `seed-once.js` records success in the PostgreSQL table
`tfo_deploy_seed_state`; a database that already holds organizations but has no
record is treated as seeded. The seeds are not re-runnable (duplicate-key
errors), so:

- A first seed that failed half-way is retried on the next `up`. If the retry
  hits duplicate keys, start again from empty data directories.
- `DB_SEED_ENABLED=false` skips seeding; `force` runs the seeds again.
- `DB_MIGRATE_ENABLED=false` skips migrations.

`seed-once.js` is a copy of `helm/telemetryflow/files/seed-once.js`; change both.

The first run takes several minutes. Logs: `docker compose logs -f db-init`. If
`up` gives up while a slow host is still working, run it again.

## Data

Bind mounts live under `VOLUMES_BASE_PATH` (`./volumes` locally,
`/opt/data/docker/telemetryflow-platform` in the other templates). When moving
from the former repo-root `docker-compose.yml`, stop that stack, then move its
`.env` and `volumes/` into this directory (or point `VOLUMES_BASE_PATH` at the old
location).
