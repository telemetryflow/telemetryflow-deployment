# TelemetryFlow Uptime — Deployment (`uptime.telemetryflow.id`)

Deploys **TFO-Uptime** (the AI-powered uptime-monitoring & status-page product,
repo `telemetryflow-uptime`) onto the **TFO-PLATFORM-DEMO** RKE2 cluster,
**sharing** the datastores already running for `platform-demo`.

This is a sibling of the platform-demo deployment: same cluster, same ECR
registry, same ingress/TLS posture — but it deploys **only the Uptime
application tier** (NestJS backend + Vue SPA). TFO-Uptime does **not** ingest
OTLP telemetry, so there is no collector, agent, or gRPC ingest port.

---

## Topology

```
                         TFO-PLATFORM-DEMO (RKE2, AWS EC2)
┌──────────────────────────────────────────────────────────────────────────┐
│ namespace: telemetryflow            │ namespace: observability (platform-demo)│
│  ┌────────────────────────────┐     │  ┌──────────────┐  ┌───────────────┐  │
│  │ tfo-uptime-viz  (Vue+nginx)│     │  │ postgresql   │  │ clickhouse    │  │
│  │   uptime.telemetryflow.id  │     │  │  :5432       │  │  :8123/:9000  │  │
│  └─────────────┬──────────────┘     │  └──────────────┘  └───────────────┘  │
│        /api,/ws │ (same-origin proxy)│  ┌──────────────┐  ┌───────────────┐  │
│  ┌─────────────▼──────────────┐     │  │ cache-redis  │  │ cache-valkey  │  │
│  │ tfo-uptime-backend (Nest)  │────▶│  │  :6379       │  │  :6379        │  │
│  │   api-uptime.telemetryflow │     │  └──────────────┘  ┌───────────────┐  │
│  │   :3000  (/api/v2, /api)   │────▶│      (shared)      │ queue-valkey  │  │
│  └────────────────────────────┘     │                    │  :6379        │  │
│                                      │                    └───────────────┘  │
└──────────────────────────────────────────────────────────────────────────┘
```

### Resource sharing — what is reused vs. isolated

| Store          | Service (in `observability`)                      | Uptime isolation                                   |
|----------------|---------------------------------------------------|----------------------------------------------------|
| PostgreSQL     | `postgresql.observability.svc.cluster.local:5432` | own DB `telemetryflow_uptime_db` (auto-created)    |
| ClickHouse     | `clickhouse.observability.svc.cluster.local:8123` | own DB `telemetryflow_uptime_db` (migrator creates)|
| Redis          | `cache-redis.observability.svc.cluster.local:6379`| DB indexes `4/5/6` (platform uses `0/0/0/1`)       |
| Valkey (L2)    | `cache-valkey.observability.svc.cluster.local:6379`| DB index `2` + key prefix `tf:uptime:cache:`      |
| queue-Valkey   | `queue-valkey.observability.svc.cluster.local:6379`| BullMQ DB index `3` (platform uses `1`)           |

Platform-demo data is never read or written by Uptime — only the shared servers
are reused, each with a dedicated database / DB index / key prefix.

---

## Layout

The chart and env values live in the **centralized** repo-level `helm/` folder
(alongside `helm/telemetryflow`, `helm/tfo-agent`, `helm/tfo-collector`); the
bash scripts and docs stay under `uptime/`.

```
helm/
├── tfo-uptime/                          # the chart (app tier only)
│   ├── Chart.yaml                       # name: tfo-uptime
│   ├── values.yaml                      # base defaults (cross-ns wiring, env, placeholder secrets)
│   └── templates/
│       ├── _helpers.tpl
│       ├── namespace.yaml
│       ├── image-pull-secrets.yaml      # ECR dockerconfigjson (token at deploy)
│       ├── secrets.yaml                 # tfo-uptime-backend-secrets
│       ├── backend.yaml                 # SA + Svc + env CM + Deploy + Ingress + HPA + PDB
│       ├── frontend.yaml                # nginx CM + env CM + Svc + Deploy + Ingress + PDB
│       └── NOTES.txt
└── values/
    └── demo/
        └── tfo-uptime-demo.yaml         # demo overlay (hosts, images, secrets)
                                         # add staging/production as
                                         # values/<env>/tfo-uptime-<env>.yaml

uptime/
├── README.md
├── .env.example                         # placeholder env (public-safe)
└── scripts/
    ├── deploy-uptime.sh                 # helm upgrade --install (fresh); ENVIRONMENT selects overlay
    └── update-uptime.sh                 # data-safe upgrade (release must exist)
```

Per-environment overlays follow the platform convention
(`helm/values/<env>/tfo-uptime-<env>.yaml`). The scripts resolve the overlay
from `ENVIRONMENT` (default `demo`), so adding a new environment is just
dropping in its values file.

CI workflow: [`.github/workflows/deploy-uptime.yml`](../.github/workflows/deploy-uptime.yml)
(`workflow_dispatch` lanes `fresh`/`update`, plus a daily data-safe `update`).

---

## Deploy

Prereqs: `kubectl` pointed at the demo cluster, `helm`, and (for the ECR token)
`aws` CLI or an injected `ECR_PASSWORD`. Deploy **platform-demo first** so the
shared datastores exist.

```bash
# Fresh install (helm upgrade --install, data-safe)
bash uptime/scripts/deploy-uptime.sh

# Preview only
bash uptime/scripts/deploy-uptime.sh --dry-run

# Pin an image tag
bash uptime/scripts/deploy-uptime.sh --set backend.image.tag=2.6.0 --set frontend.image.tag=2.6.0

# Update an existing release
bash uptime/scripts/update-uptime.sh
```

Equivalent raw Helm:

```bash
helm upgrade --install telemetryflow-uptime helm/tfo-uptime \
  -f helm/tfo-uptime/values.yaml \
  -f helm/values/demo/tfo-uptime-demo.yaml \
  -n telemetryflow --create-namespace \
  --set imagePullSecrets.ecr.password="$(aws ecr get-login-password --region ap-southeast-1)"
```

Select a different environment with the `ENVIRONMENT` variable (resolves
`helm/values/<env>/tfo-uptime-<env>.yaml`):

```bash
ENVIRONMENT=staging bash uptime/scripts/deploy-uptime.sh
```

### First-boot init order (backend pod)

1. **create-postgres-db** — waits for PostgreSQL, creates `telemetryflow_uptime_db` if absent.
2. **wait-for-clickhouse** — waits for `/ping` on the shared ClickHouse.
3. **run-migrations** — `node backend/dist/database/{postgres,clickhouse}/migration-runner.js` (ClickHouse DB auto-created here).
4. **run-seeds** — `node backend/dist/database/{postgres,clickhouse}/seed-runner.js` (demo users, monitors, status pages).

---

## Verify

```bash
kubectl get pods -n telemetryflow
kubectl logs -n telemetryflow -l app.kubernetes.io/name=tfo-uptime-backend -c run-migrations --tail=50
kubectl logs -n telemetryflow -l app.kubernetes.io/name=tfo-uptime-backend -c run-seeds --tail=50
```

- Frontend: <https://uptime.telemetryflow.id>
- API:      <https://api-uptime.telemetryflow.id/api/v2>
- Swagger:  <https://api-uptime.telemetryflow.id/api>

---

## Ingress / TLS

- `ingressClassName: traefik` (RKE2 bundled controller) — matches platform-demo.
- `tls: []` — TLS is terminated upstream (edge LB / Cloudflare), same as the
  platform-demo overlay. The frontend serves the SPA and proxies `/api` + `/ws`
  to the backend same-origin, so `api-uptime` is optional (exposed for Swagger /
  direct API).

## Secrets

- Demo deploys use chart-managed secrets (`secrets.create: true`) with
  **demo-grade** values in `helm/values/tfo-uptime.yaml` — **rotate before any
  external exposure**. The shared-store passwords match the platform-demo stack;
  the app crypto keys are Uptime-specific (not the platform's keys).
- For production: set `secrets.create: false` and inject
  `tfo-uptime-backend-secrets` via External Secrets / `generate-secrets.sh`.
- The **public** mirror (`github-telemetryflow-deployment`) keeps every secret as
  a placeholder — never push real values there.
