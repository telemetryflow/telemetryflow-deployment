# WHM / cPanel / CloudLinux Hosting — TFO-Agent (native, no Docker)

Monitor **WHM / cPanel hosting servers** (CloudLinux and friends) with the
TFO-Agent. On these hosts the agent installs as a **native `.rpm`/`.deb` binary

+ systemd service — NOT a container.** Docker is intentionally avoided here: it
conflicts with cPanel/WHM and is unnecessary for host-metric collection.

This is the WHM-compatible counterpart to the Docker-based platform install in
the sibling folders (`node/`, `clickhouse/`, `postgres/`). The agent ships host
metrics (CPU, memory, disk, network, load, PSI) to the platform node's collector
and heartbeats to the backend API.

---

## Files

| File | Role |
| ------ | ------ |
| `whm-check.sh` | Prereq check — root, systemd, curl, reachability to the node (installs nothing but curl) |
| `install-tfo-agent-whm.sh` | Native agent installer (`.rpm`/`.deb` + systemd), config generator, `--status` / `--uninstall` |
| `.env.defaults` | **Edit this** — agent version, platform host/ports, API key, identity tags |

The agent version defaults to **1.3.8**. Config lands in `/etc/tfo-agent/`
(`tfo-agent.yaml` + `tfo-agent.env`); data in `/var/lib/tfo-agent/`.

---

## Install (run on each WHM server, as root)

```bash
# 1. verify prerequisites + reachability to the platform node
sudo ./whm-check.sh

# 2. set TELEMETRYFLOW_API_KEY_ID/SECRET + PLATFORM_HOST in .env.defaults, then:
sudo ./install-tfo-agent-whm.sh --platform-host=10.0.1.10
```

The platform node (`10.0.1.10` by default) is the VM running the backend +
TFO-Collector from the `node/` folder. The WHM host must be able to reach
`:3000` (backend) and `:4318` (collector) — `whm-check.sh` tests both.

### Offline / firewalled WHM hosts

Public WHM boxes often can't reach GitHub's asset CDN. Fetch the package on a
connected host, copy it over, and install locally:

```bash
sudo ./install-tfo-agent-whm.sh \
  --package=/root/tfo-agent-1.3.8-1.x86_64.rpm \
  --platform-host=10.0.1.10
```

## Commands

| Command | Does |
| --------- | ------ |
| `sudo ./install-tfo-agent-whm.sh --platform-host=HOST` | Install / update + configure + start |
| `sudo ./install-tfo-agent-whm.sh --config-only` | Regenerate config + restart (no download) |
| `sudo ./install-tfo-agent-whm.sh --reinstall-binary` | Force re-download of the same version |
| `sudo ./install-tfo-agent-whm.sh --status` | Service status + recent logs + health probe |
| `sudo ./install-tfo-agent-whm.sh --uninstall` | Stop, disable, remove package (asks about config) |

## Fleet rollout

For many WHM servers, drive this installer over SSH from one host — loop your
inventory, `scp` the folder (and the package, for offline hosts), then run
`sudo ./install-tfo-agent-whm.sh --platform-host=<node>` on each. Or use the
repo's `ansible/` path (`tfo_agent_binary` role) which does the same natively.

## Security

+ **No secrets committed.** `.env.defaults` ships `CHANGEME` placeholders for the
  API key; `tfo-agent.env` (rendered at install, `chmod 600`) holds the real key
  on the host only.
+ The agent is read-only w.r.t. the host (metric collection); it opens no inbound
  ports beyond its local health endpoint (`:13133`).
+ Restrict the platform node's `:3000` / `:4318` to the WHM fleet's source IPs at
  the firewall.

## Notes

+ **Do NOT run the docker-compose `install-prerequisites.sh` on a WHM host** — it
  installs Docker, which conflicts with cPanel/WHM. Use `whm-check.sh` instead.
+ Supports RHEL-family (CloudLinux/CentOS/AlmaLinux/Rocky → `.rpm`) and
  Debian/Ubuntu (`.deb`); architecture auto-detected (`x86_64` / `aarch64`).
