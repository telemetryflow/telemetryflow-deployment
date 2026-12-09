# VM-DB (PostgreSQL) — `platform-db` (10.0.1.20)

The relational store for RBAC, user management, dashboards, alert rules, and
platform metadata. One tuned PostgreSQL container with `pg_stat_statements`.
Ported from the Ansible role `tfo_postgres`.

Self-contained: the installer generates `postgresql.conf` + `.env` from scratch.
No access to the deployment repo is required on the VM — copy this folder plus
`../install-prerequisites.sh`.

---

## What it deploys

| Service | Container | Port | Notes |
|---------|-----------|------|-------|
| PostgreSQL | `telemetryflow_platform_postgres` | 5432 | `postgres:18-alpine`, tuned, `pg_stat_statements` |

## Files

| File | Role |
| ------ | ------ |
| `install-postgres.sh` | Installer (renders `postgresql.conf` + `.env`, runs compose) |
| `docker-compose.yaml` | PostgreSQL service (interpolates from `.env`) |
| `.env.defaults` | **Edit this** — host, port, DB name, credentials, image, data dir |

Generated at install time (git-ignored): `.env`, `config/postgresql.conf`.

---

## Deploy

```bash
sudo ../install-prerequisites.sh            # once per VM
# set a strong POSTGRES_PASSWORD in .env.defaults first
sudo ./install-postgres.sh                  # deploy / update
```

> **Password parity:** the Node VM connects with this same `POSTGRES_PASSWORD`,
> `POSTGRES_USER`, and `POSTGRES_DB`. Keep them identical on both VMs. The
> installer refuses to start while the password is empty or the `CHANGEME`
> placeholder.

## Commands

| Command | Does |
| --------- | ------ |
| `sudo ./install-postgres.sh` | Deploy / update |
| `sudo ./install-postgres.sh --status` | `compose ps` |
| `sudo ./install-postgres.sh --down` | Stop & remove the container |

## Verify

```bash
docker ps                                    # postgres Up/healthy
docker exec telemetryflow_platform_postgres pg_isready -U telemetryflow -d telemetryflow
```

Schema is created later by the Node VM (`node/install-node.sh --init` runs the
platform migrations + seeds against this database).

## Configuration

Edit **`.env.defaults`** (host, port, DB name, credentials, image version,
memory limit, data dir), or override per-run via environment variables.
Precedence: env → `.env.defaults` → script fallbacks. Timezone is **UTC** to
stay consistent with ClickHouse / platform timestamps.
