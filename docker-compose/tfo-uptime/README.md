# TFO-Uptime — Docker Compose

Self-contained, single-host deployment of **TelemetryFlow Uptime** (uptime
monitoring and status pages) from published images. The application source
repository is not needed: copy this folder to the host and run it.

TFO-Uptime does not ingest OTLP telemetry, so there is no collector or agent.

## Topology

```mermaid
flowchart LR
  user([Browser]) -->|":8080"| fe["frontend<br/>nginx + Vue SPA"]
  api([API client]) -.->|"127.0.0.1:3000"| be
  fe -->|"/api, /ws"| be["backend<br/>NestJS :3000"]
  be --> pg[("postgres")]
  be --> ch[("clickhouse")]
  be --> rd[("redis<br/>sessions")]
  be --> vk[("valkey<br/>L2 cache")]
  be --> qv[("queue-valkey<br/>BullMQ, noeviction")]
```

Start order:

```mermaid
flowchart LR
  ds["postgres + clickhouse<br/>healthy"] --> m["migrate"] --> s["seed"] --> b["backend healthy"] --> f["frontend"]
  v["volume-init"] --> b
  c["redis, valkey, queue-valkey<br/>healthy"] --> b
```

`volume-init`, `migrate` and `seed` run once and exit with code 0.

## Requirements

- Docker Engine with Compose v2
- About 4 GB of free RAM and a few GB of disk
- Access to Docker Hub (images are published for `linux/amd64` and `linux/arm64`)

## Quick start

```bash
cp .env.tfo-uptime.example .env      # or .env.tfo-uptime.<env>.example, see below
chmod 600 .env

# fill every REQUIRED value, one different value per key:
openssl rand -hex 32

docker compose config --quiet        # fails and names the first missing secret
docker compose up -d
docker compose ps -a
```

Open <http://localhost:8080> and sign in as `superadmin.telemetryflow@telemetryflow.id`
with your `SEED_DEFAULT_PASSWORD`. The other seeded accounts are
`administrator.`, `developer.`, `viewer.` and `demo.telemetryflow@telemetryflow.id`.
Change the seeded passwords after the first sign-in.

With `SEED_DEMO_DATA=false` the core seeds still create some example alert rules
and alert instances; review them before going live.

## Environment templates

```bash
cp .env.tfo-uptime.<env>.example .env
```

| Template | Public URL | Swagger | Demo data | ClickHouse profile |
| --- | --- | --- | --- | --- |
| `.env.tfo-uptime.example` | `http://localhost:8080` | off | off | `local` |
| `.env.tfo-uptime.demo.example` | `https://uptime.telemetryflow.id` | on | on | `local` |
| `.env.tfo-uptime.staging.example` | `https://uptime-staging.telemetryflow.id` | on | on | `prod` |
| `.env.tfo-uptime.production.example` | `https://uptime-prod.telemetryflow.id` | off | off | `prod` |
| `.env.tfo-uptime.eks-staging.example` | `https://uptime-eks-staging.telemetryflow.id` | on | on | `prod` |
| `.env.tfo-uptime.eks-production.example` | `https://uptime-eks.telemetryflow.id` | off | off | `prod` |

URL, Swagger and demo-data settings follow `helm/values/<env>/tfo-uptime-<env>.yaml`.
The `eks-*` templates only carry those application settings; this stack still runs
on one Docker host, not on EKS.

`prod` ClickHouse tuning allows 5 GB of mark cache and 8 GB of uncompressed cache.
Use it on a host sized for that, or set `CLICKHOUSE_CONFIG_PROFILE=local`.

## Public access

This stack serves plain HTTP. For anything other than `localhost`, put a TLS
terminating proxy or load balancer in front of port `8080`, and set `APP_URL`,
`CORS_ORIGIN` and `TELEMETRYFLOW_DOMAIN` to the public address. The backend
refuses to start with `CORS_ORIGIN=*`.

The backend port is bound to `127.0.0.1`. The browser only needs the frontend,
which proxies `/api` and `/ws`. Set `BACKEND_BIND_ADDRESS=0.0.0.0` to expose it.
With `SWAGGER_ENABLED=true`, Swagger is at `http://localhost:3000/api`.

The datastores publish no ports. Redis and Valkey have no password and must stay
on the internal network.

## Operations

```bash
docker compose logs -f backend
docker compose logs migrate seed
docker compose exec postgres psql -U postgres -d telemetryflow_uptime_db
docker compose down           # stop, keep data
docker compose down -v        # stop and DELETE all data
```

**Slow hosts:** ClickHouse can need several minutes to answer after a restart.
The healthcheck allows about six minutes, and `migrate` retries up to three times
after a ClickHouse timeout. If `up` still gives up, run it again.

**Upgrade:** set `TFO_UPTIME_VERSION` in `.env`, back up, then
`docker compose pull && docker compose up -d`. Migrations run before the backend
starts. Set `RUN_SEEDS=false` to skip seeding on later starts.

**Backup:** dump PostgreSQL, and snapshot the `clickhouse-data` volume while the
stack is stopped.

```bash
docker compose exec -T postgres pg_dump -U postgres -Fc telemetryflow_uptime_db > uptime.dump
```

**Changing secrets after first start:** database passwords are stored when the
volume is created, so change them inside the database as well. Changing the
`*_ENCRYPTION_KEY` values makes previously encrypted settings unreadable.

## Images from a private registry

The default is Docker Hub. To use another registry, log in with `docker login`
and set `TFO_UPTIME_BACKEND_IMAGE` and `TFO_UPTIME_FRONTEND_IMAGE` in `.env`.

## Files

| Path | Purpose |
| --- | --- |
| `docker-compose.yml` | the stack |
| `.env.tfo-uptime*.example` | environment templates |
| `config/nginx/default.conf` | SPA and `/api`, `/ws` proxy, mounted into the frontend |
| `config/clickhouse/config.d/` | ClickHouse tuning (`local`, `prod`) and system log limits |

Kubernetes deployment: see [`../../uptime/README.md`](../../uptime/README.md).
