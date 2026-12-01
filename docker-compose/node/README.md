# VM-Node (Platform) — `platform-node` (10.0.1.10)

The main application VM. Runs the platform services via one `docker compose`
stack and drives the database migrations/seeds against the external PostgreSQL
and ClickHouse VMs. Self-contained — the installer generates every config file
from scratch. Ported from the Ansible role `tfo_platform` (node).

---

## What it deploys

| Service | Container | Port(s) | Notes |
| --------- | ----------- | --------- | ------- |
| cache-valkey | `telemetryflow_platform_cache_valkey` | 6379 | cache L2 + auth/session + rate limiters (`allkeys-lru`) |
| queue-valkey | `telemetryflow_platform_queue_valkey` | 6380→6379 | BullMQ backing store (`noeviction` — jobs never evicted) |
| NATS | `telemetryflow_platform_nats` | 4222, 8222 | messaging (JetStream) |
| TFO-Collector | `telemetryflow_platform_collector` | 4317, 4318, 8889, 13133 | **v1.4.0** — OTLP ingest → backend |
| TFO-Backend | `telemetryflow_platform_backend` | 3000 | NestJS API |
| TFO-Viz | `telemetryflow_platform_frontend` | 8080, 8443 | nginx + SPA (HTTPS on 8443), proxies `/api/`→backend, `/v1/`→collector |
| TFO-Agent *(optional)* | `telemetryflow_platform_agent` | — | **v1.3.7** — self-monitors this node (`WITH_AGENT=true`) |
| Portainer *(optional)* | `telemetryflow_platform_portainer` | 9100, 9443 | container UI (`WITH_PORTAINER=true`) |

Talks to **external VMs**: PostgreSQL `10.0.1.20:5432`, ClickHouse `10.0.1.30:8123`.

## Files

| File | Role |
| ------ | ------ |
| `install-node.sh` | Installer + DB lifecycle (migrate/seed/init/set-org) |
| `docker-compose.yaml` | All services (interpolates from `.env`; agent/portainer behind profiles) |
| `.env.defaults` | **Edit this** — topology, ports, versions, credentials, secrets, retention |

Generated at install time (git-ignored): `.env`, `logs/`, and `config/` holding
`backend.env`, `tfo-collector.yaml`, `tfo-agent.yaml`, `nginx.conf`, `certs/`, `db-migrate.sh`.

---

## Prerequisites

Docker + compose (`sudo ../install-prerequisites.sh`), and the **DB + ClickHouse
VMs up and reachable** before initializing the database. The same
`POSTGRES_PASSWORD` / `CLICKHOUSE_PASSWORD` you set on those VMs must be set here.

## Deploy + initialize (first time)

```bash
# 1. set POSTGRES_PASSWORD, CLICKHOUSE_PASSWORD, VALKEY_PASSWORD in .env.defaults
#    (JWT/encryption secrets are auto-generated on first run if left as CHANGEME)
sudo ./install-node.sh            # start all node services
sudo ./install-node.sh --init     # run DB migrations + seeds (needs DB + CH up)
sudo ./install-node.sh --set-org  # fix alert-scheduler org UUID (after seeding)
```

Open:

- **Frontend/Viz: `https://10.0.1.10:8443`** — use HTTPS. The browser needs a
  secure context (HTTPS or `localhost`) for `crypto.randomUUID()`; on a plain-HTTP
  LAN IP login fails. `http://…:8080` redirects here. The cert is self-signed, so
  accept the browser warning once.
- Backend API: `http://10.0.1.10:3000`

## Secrets

- **DB / Valkey passwords** (`POSTGRES_PASSWORD`, `CLICKHOUSE_PASSWORD`,
  `VALKEY_PASSWORD`): you set these. The installer refuses to start while any is
  the `CHANGEME` placeholder. DB/CH passwords **must match** the DB/ClickHouse VMs.
- **App secrets** (`JWT_SECRET`, `JWT_REFRESH_SECRET`, `SESSION_SECRET`,
  `ENCRYPTION_KEY`, `MFA_ENCRYPTION_KEY`, `LLM_ENCRYPTION_KEY`): left as
  `CHANGEME`, the installer generates a random 32-byte hex value for each on the
  first run and **persists it back into `.env.defaults`** so rebuilds reuse it.
- **API key** (`TFO_API_KEY_ID` / `TFO_API_KEY_SECRET`): create one in the UI
  (Settings → API Keys) and set these before pointing external agents at the
  collector's v2 endpoints.

## Commands

| Command | Does |
| --------- | ------ |
| `sudo ./install-node.sh` | Deploy / update all services (no DB writes) |
| `sudo ./install-node.sh --init` | Migrations **+** seeds |
| `sudo ./install-node.sh --migrate` | Migrations only |
| `sudo ./install-node.sh --seed` | Seeds only |
| `sudo ./install-node.sh --set-org` | Read org UUID from Postgres → `backend.env` → restart backend |
| `sudo ./install-node.sh --status` | `compose ps` |
| `sudo ./install-node.sh --down` | Stop & remove all containers |

Toggle optional services in `.env.defaults`: `WITH_AGENT=true|false`,
`WITH_PORTAINER=true|false`.

## Verify

```bash
docker ps                                       # services Up/healthy
curl -s http://10.0.1.10:3000/health
docker logs --tail 40 telemetryflow_platform_backend
```

## Notes

- **Backend internal port is 3000** (the image's `EXPOSE`/healthcheck). Publish a
  different host port via `BACKEND_PORT`.
- **ClickHouse port**: `backend.env` uses the HTTP port (`8123`), matching the
  NestJS `@clickhouse/client`. If your platform build uses the native protocol,
  set `CLICKHOUSE_PORT=9000` in `backend.env` (the CH VM exposes both).
- **TFO-Agent** runs with `pid: host` + `cgroup: host` and read-only `/proc`,
  `/sys`, `/etc`, `/var`, `/run` mounts so it can read true host metrics.
