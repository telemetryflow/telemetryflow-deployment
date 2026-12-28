# TelemetryFlow — 3-VM Docker-Compose Installation

Direct, from-scratch installation of the **TelemetryFlow (TFO) Platform** across
**three Virtual Machines**, using bash + docker-compose. A standalone port of the
Ansible pipeline (`../ansible`): each VM gets one installer that generates its own
config and runs its `docker-compose.yaml`.

**Fully independent.** Each VM folder is self-contained — the installer generates
its `.env` and every config file (postgresql.conf, ClickHouse `config.d/`
drop-ins, collector/agent YAML, nginx, backend.env, TLS cert). **No access to
this repository is required on the target VM** — copy the one folder for that VM
(plus `install-prerequisites.sh`) and run it.

---

## Topology (3 VMs)

| VM | Folder | Host | Runs |
| ---- | -------- | ------ | ------ |
| **VM-Node** | [`node/`](node/README.md) | `10.0.1.10` | cache-Valkey + queue-Valkey, NATS, **TFO-Collector 1.3.1**, TFO-Backend, TFO-Viz, (**TFO-Agent 1.3.8**, Portainer) + DB migrate/seed |
| **VM-ClickHouse** | [`clickhouse/`](clickhouse/README.md) | `10.0.1.30` | ClickHouse (local-only, no S3) + retention |
| **VM-DB** | [`postgres/`](postgres/README.md) | `10.0.1.20` | PostgreSQL (tuned, `pg_stat_statements`) |
| all VMs | `install-prerequisites.sh` | — | Docker Engine + compose + net tools |
| WHM hosts | [`whm/`](whm/README.md) | — | **Native** TFO-Agent 1.3.8 for cPanel/CloudLinux hosting servers (no Docker) |

```
         ┌──────────────────────── VM-Node (10.0.1.10) ────────────────────────┐
browser →│  TFO-Viz :8443 ──/api/──► TFO-Backend :3000 ──┐                     │
agents  →│  TFO-Collector :4317/4318 ──► TFO-Backend ────┤  Valkey×2  NATS     │
         │  TFO-Agent (self-monitor) ──► TFO-Collector   │  (v1.3.8)           │
         └──────────────────────────────┬────────────────┴──────────┬──────────┘
                                        │                           │
                        PostgreSQL ◄────┘           ClickHouse ◄────┘
                        VM-DB 10.0.1.20:5432        VM-ClickHouse 10.0.1.30:8123
```

Versions: **TFO-Agent `1.3.8`**, **TFO-Collector `1.3.1`**, TFO-Backend `latest`,
TFO-Viz `latest`. Pin backend/viz per release in each folder's `.env.defaults`.

> Update all `10.0.1.x` IPs to match your environment — they come straight from
> `../ansible/inventory.yml`. Edit each folder's `.env.defaults` (or override
> per-run via environment variables).

## Install order (run on each VM, as root)

```bash
# 0. Prerequisites — Docker Engine + compose + net tools (ALL three VMs)
sudo ./install-prerequisites.sh

# 1a. On VM-DB (10.0.1.20) — set POSTGRES_PASSWORD in postgres/.env.defaults first
sudo postgres/install-postgres.sh

# 1b. On VM-ClickHouse (10.0.1.30) — set CLICKHOUSE_PASSWORD in clickhouse/.env.defaults first
sudo clickhouse/install-clickhouse.sh

# 1c. On VM-Node (10.0.1.10) — AFTER DB + ClickHouse are up
#     set matching POSTGRES_PASSWORD / CLICKHOUSE_PASSWORD + a VALKEY_PASSWORD
sudo node/install-node.sh            # start all node services
sudo node/install-node.sh --init     # initialize schema + seed
sudo node/install-node.sh --set-org  # fix alert-scheduler org UUID (after seed)
```

Then open the dashboard at **`https://10.0.1.10:8443`** (HTTPS — login needs a
secure context; the self-signed cert warning is expected once).

## Configuration & precedence

Each VM folder ships an editable **`.env.defaults`** (IPs, ports, versions,
credentials, timezone `UTC`). The installer sources it, then applies:

```text
real environment  >  .env.defaults  >  hardcoded fallbacks in the script
```

```bash
# override per run:
sudo CLICKHOUSE_PASSWORD='…' TFO_CLICKHOUSE_VERSION='26.7' clickhouse/install-clickhouse.sh
sudo POSTGRES_HOST=10.0.1.20 CLICKHOUSE_HOST=10.0.1.30 node/install-node.sh
```

## Security (read before production)

- **No secrets are committed.** `.env.defaults` ships `CHANGEME` placeholders.
  Generated files (`.env`, `config/`, `logs/`, `certs/`) are git-ignored.
- **DB / Valkey passwords** (`POSTGRES_PASSWORD`, `CLICKHOUSE_PASSWORD`,
  `VALKEY_PASSWORD`): you set them; installers refuse to start on the
  placeholder. The Node VM's `POSTGRES_PASSWORD` / `CLICKHOUSE_PASSWORD` **must
  match** the DB / ClickHouse VMs.
- **App secrets** (JWT/session/encryption keys): auto-generated with
  `openssl rand -hex 32` on the Node VM's first run and persisted back into its
  `.env.defaults` — override to pin a known value.
- Restrict the DB/ClickHouse VM ports (5432 / 8123 / 9000) to the Node VM at the
  firewall/security-group level; they listen on all interfaces inside their VM.

## Relationship to the other deploy paths

| Path | Use |
| ------ | ----- |
| `node/`, `clickhouse/`, `postgres/` | Multi-VM, direct install, one folder per VM |
| [`tfo-platform/`](tfo-platform/README.md) | TFO-Platform single-host all-in-one (profiles: core/monitoring/tools/all) |
| [`tfo-uptime/`](tfo-uptime/README.md) | TFO-Uptime single-host stack from published images |
| [`tfo-itsm/`](tfo-itsm/README.md) | TFO-ITSM single-host stack from published images |
| `../ansible/` | Same 3-VM topology, orchestrated over SSH |
| `../helm/` | Kubernetes (RKE2/EKS) |

> **Start here:** open the README inside the folder for the VM you're deploying.
