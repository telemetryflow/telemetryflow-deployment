# VM-ClickHouse — `platform-clickhouse` (10.0.1.30)

The columnar telemetry store (metrics, logs, traces, QAN). One ClickHouse
container, local-only storage (no S3), with system-log TTL and the MergeTree
flags the platform migrations require. Ported from the Ansible role
`tfo_clickhouse`.

Self-contained: the installer writes every `config.d/` drop-in from scratch.
No access to the deployment repo is required on the VM — copy this folder plus
`../install-prerequisites.sh`.

---

## What it deploys

| Service | Container | Port(s) | Notes |
|---------|-----------|---------|-------|
| ClickHouse | `telemetryflow_platform_clickhouse` | 8123 (HTTP), 9000 (native) | local-only, TTL on system logs |

## Files

| File | Role |
| ------ | ------ |
| `install-clickhouse.sh` | Installer (writes `config.d/` drop-ins + `.env`, runs compose) |
| `docker-compose.yaml` | ClickHouse service (interpolates from `.env`) |
| `apply-retention.sh` | Apply raw-telemetry TTL to the live container (off-peak) |
| `.env.defaults` | **Edit this** — host, ports, DB name, credentials, image, data dirs, retention |

Generated at install time (git-ignored): `.env`, `config/clickhouse/config.d/*.xml`.

---

## Deploy

```bash
sudo ../install-prerequisites.sh            # once per VM
# set a strong CLICKHOUSE_PASSWORD in .env.defaults first
sudo ./install-clickhouse.sh                # deploy / update
```

> **Password parity:** the Node VM connects with this same `CLICKHOUSE_PASSWORD`,
> `CLICKHOUSE_USER`, and `CLICKHOUSE_DB`. Keep them identical on both VMs. The
> installer refuses to start while the password is empty or the `CHANGEME`
> placeholder.

## Image / version

The official `clickhouse/clickhouse-server` repo publishes **no `-alpine` tags**,
so `.env.defaults` defaults to `latest` (proven with the platform migrations).
To pin a line, set `TFO_CLICKHOUSE_VERSION=26.7` (or similar) in `.env.defaults`.
On ClickHouse 26.x the installer's `20-merge-tree.xml` drop-in sets
`allow_dimensions_outside_sorting_key=1` — without it the platform's
AggregatingMergeTree migrations fail with `code 36 BAD_ARGUMENTS`.

## Commands

| Command | Does |
| --------- | ------ |
| `sudo ./install-clickhouse.sh` | Deploy / update |
| `sudo ./install-clickhouse.sh --status` | `compose ps` |
| `sudo ./install-clickhouse.sh --down` | Stop & remove the container |
| `RETENTION_DAYS=30 ./apply-retention.sh` | Dry-run the raw-TTL change |
| `RETENTION_DAYS=30 APPLY=1 ./apply-retention.sh` | Apply the raw-TTL change (off-peak) |

## Verify

```bash
docker ps                                            # clickhouse Up/healthy
curl -s http://10.0.1.30:8123/ping                   # -> Ok.
```

Schema (metrics/logs/traces tables) is created later by the Node VM
(`node/install-node.sh --init` runs the ClickHouse migrations against this host).

## Configuration

Edit **`.env.defaults`** (host, ports, DB name, credentials, image version,
memory limit, data dirs, retention), or override per-run via environment.
Precedence: env → `.env.defaults` → script fallbacks. Timezone is **UTC**
(required for ClickHouse timestamp compatibility).
