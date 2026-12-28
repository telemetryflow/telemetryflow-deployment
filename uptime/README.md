# TelemetryFlow Uptime — Deployment (`uptime.telemetryflow.id`)

Deploys **TFO-Uptime** (the AI-powered uptime-monitoring & status-page product,
repo `telemetryflow-uptime`) onto the **TFO-PLATFORM-DEMO** RKE2 cluster.

Sibling of the platform-demo deployment: same cluster, same ECR registry, same
ingress/TLS posture. The app tier (NestJS backend + Vue SPA) runs in the
`telemetryflow` namespace. The backend ingress + resource sizing mirror the
platform **tfo-backend**; the frontend mirrors **tfo-viz**. TFO-Uptime does
**not** ingest OTLP telemetry, so there is no collector, agent, or gRPC port.

## Two topologies (modes)

| Mode | What it deploys | Datastores | Use |
|------|-----------------|-----------|-----|
| **shared** | app tier only | reuses platform-demo stores in `observability` (own DB / indexes) | lowest cost; needs platform-demo up |
| **own** | app tier **+** its own datastore stack | PostgreSQL/ClickHouse/Redis/Valkey/queue-Valkey in `telemetryflow` | self-contained; no dependency on platform-demo |

The mode is chosen by the overlay + script:

| | deploy (fresh) | update (data-safe) | overlay |
|-|----------------|--------------------|---------|
| **shared** | `deploy-uptime-shared.sh` | `update-uptime-shared.sh` | `helm/values/<env>/tfo-uptime-<env>-shared.yaml` |
| **own** | `deploy-uptime.sh` | `update-uptime.sh` | `helm/values/<env>/tfo-uptime-<env>.yaml` |

Both modes use the same chart (`helm/tfo-uptime`) and release
(`telemetryflow-uptime`) in the `telemetryflow` namespace — they are mutually
exclusive deployments of that release, toggled by `datastores.enabled`.

---

## Topology

### Shared mode

```mermaid
flowchart LR
  subgraph tns["namespace: telemetryflow (app tier)"]
    viz["tfo-uptime-viz<br/>Vue + nginx<br/>uptime.telemetryflow.id"]
    be["tfo-uptime-backend<br/>NestJS :3000<br/>api-uptime.telemetryflow.id"]
    viz -->|"/api, /ws (same-origin proxy)"| be
  end
  subgraph ons["namespace: observability (platform-demo — shared)"]
    pg[("postgresql :5432")]
    ch[("clickhouse :8123 / :9000")]
    rd[("cache-redis :6379")]
    vk[("cache-valkey :6379")]
    qv[("queue-valkey :6379")]
  end
  be -->|own DB telemetryflow_uptime_db| pg
  be -->|own DB telemetryflow_uptime_db| ch
  be -->|DB idx 4/5/6| rd
  be -->|DB idx 2| vk
  be -->|BullMQ DB idx 3| qv
```

### Own-resources mode

```mermaid
flowchart LR
  subgraph tns["namespace: telemetryflow (self-contained)"]
    viz["tfo-uptime-viz<br/>Vue + nginx<br/>uptime.telemetryflow.id"]
    be["tfo-uptime-backend<br/>NestJS :3000<br/>api-uptime.telemetryflow.id"]
    viz -->|"/api, /ws (same-origin proxy)"| be
    pg[("tfo-uptime-postgres :5432")]
    ch[("tfo-uptime-clickhouse :8123 / :9000")]
    rd[("tfo-uptime-redis :6379")]
    vk[("tfo-uptime-valkey :6379")]
    qv[("tfo-uptime-queue-valkey :6379")]
    be --> pg
    be --> ch
    be --> rd
    be --> vk
    be --> qv
  end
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
├── tfo-uptime/                          # the chart (app tier + optional own datastores)
│   ├── Chart.yaml                       # name: tfo-uptime
│   ├── values.yaml                      # base defaults (shared-mode wiring, datastores block, placeholder secrets)
│   └── templates/
│       ├── _helpers.tpl
│       ├── namespace.yaml
│       ├── image-pull-secrets.yaml      # ECR dockerconfigjson (token at deploy)
│       ├── secrets.yaml                 # tfo-uptime-backend-secrets
│       ├── backend.yaml                 # SA + Svc + env CM + Deploy + Ingress + HPA + PDB
│       ├── frontend.yaml                # nginx CM + env CM + Svc + Deploy + Ingress + PDB
│       ├── datastores.yaml              # OWN mode: PG/CH/Redis/Valkey/queue-Valkey StatefulSets (datastores.enabled)
│       └── NOTES.txt
└── values/                             # one folder per environment, OWN + SHARED each
    ├── demo/            tfo-uptime-demo.yaml            + tfo-uptime-demo-shared.yaml
    ├── staging/         tfo-uptime-staging.yaml         + tfo-uptime-staging-shared.yaml
    ├── production/      tfo-uptime-production.yaml      + tfo-uptime-production-shared.yaml
    ├── eks-staging/     tfo-uptime-eks-staging.yaml     + tfo-uptime-eks-staging-shared.yaml
    └── eks-production/  tfo-uptime-eks-production.yaml  + tfo-uptime-eks-production-shared.yaml
                                         # add more as values/<env>/tfo-uptime-<env>[-shared].yaml

uptime/
├── README.md
├── .env.example                         # placeholder env (public-safe)
└── scripts/
    ├── deploy-uptime.sh                 # fresh install, OWN mode (MODE/ENVIRONMENT-aware core)
    ├── deploy-uptime-shared.sh          # fresh install, SHARED mode
    ├── update-uptime.sh                 # data-safe upgrade, OWN mode
    └── update-uptime-shared.sh          # data-safe upgrade, SHARED mode
```

Per-environment overlays follow the platform convention
(`helm/values/<env>/tfo-uptime-<env>.yaml` for own, `…-<env>-shared.yaml` for
shared). The scripts resolve the overlay from the environment (first positional
arg, or `ENVIRONMENT`, default `demo`) and `MODE` (own/shared), so adding a new
environment is just dropping in its two files.

| Environment | Ingress | StorageClass | TLS | Secrets | Frontend / API host |
| --- | --- | --- | --- | --- | --- |
| `demo` | traefik | default | upstream | chart-managed | `uptime` / `api-uptime` |
| `staging` | traefik | default | upstream | chart-managed | `uptime-staging` / `api-uptime-staging` |
| `production` | traefik | default | `secretName` | ESO/Vault (`create:false`) | `uptime-prod` / `api-uptime-prod` |
| `eks-staging` | nginx | `gp3` | upstream | chart-managed | `uptime-eks-staging` / `api-uptime-eks-staging` |
| `eks-production` | nginx | `gp3` | `secretName` | ESO/Vault (`create:false`) | `uptime-eks` / `api-uptime-eks` |

All hosts are under `telemetryflow.id` and are editable in each overlay. (Note:
`demo` currently owns the clean `uptime.telemetryflow.id`; `production` uses
`uptime-prod` to avoid a collision — swap them when demo is retired.)

CI workflow: [`.github/workflows/deploy-uptime.yml`](../.github/workflows/deploy-uptime.yml)
(`workflow_dispatch` inputs: `environment` × `mode` fresh/update × `topology`
own/shared, plus a daily data-safe demo own `update`). Each environment needs a
base64 kubeconfig secret `KUBE_CONFIG_<ENV>` (e.g. `KUBE_CONFIG_EKS_STAGING`).

---

## Deploy

Prereqs: `kubectl` pointed at the target cluster, `helm`, and (for the ECR token)
`aws` CLI or an injected `ECR_PASSWORD`. In **shared** mode, deploy the
**platform first** so the shared datastores exist; **own** mode has no such
dependency.

The environment is the **first positional argument** (default `demo`); `MODE` is
chosen by which script you run (own vs `-shared`).

```bash
# OWN resources (self-contained datastore stack in telemetryflow)
bash uptime/scripts/deploy-uptime.sh                     # demo
bash uptime/scripts/deploy-uptime.sh staging
bash uptime/scripts/update-uptime.sh staging             # data-safe upgrade

# SHARED resources (reuse the platform datastores)
bash uptime/scripts/deploy-uptime-shared.sh demo
bash uptime/scripts/update-uptime-shared.sh demo         # data-safe upgrade

# Other environments
bash uptime/scripts/deploy-uptime.sh production
bash uptime/scripts/deploy-uptime.sh eks-staging
bash uptime/scripts/deploy-uptime.sh eks-production

# Preview / pin tags (env still first)
bash uptime/scripts/deploy-uptime.sh staging --dry-run
bash uptime/scripts/deploy-uptime.sh staging --set backend.image.tag=2.6.0 --set frontend.image.tag=2.6.0

# ENVIRONMENT= env var still works instead of the positional arg
ENVIRONMENT=staging bash uptime/scripts/deploy-uptime-shared.sh
```

Equivalent raw Helm (swap the overlay for the target environment/mode):

```bash
helm upgrade --install telemetryflow-uptime helm/tfo-uptime \
  -f helm/tfo-uptime/values.yaml \
  -f helm/values/staging/tfo-uptime-staging.yaml \
  -n telemetryflow --create-namespace \
  --set imagePullSecrets.ecr.password="$(aws ecr get-login-password --region ap-southeast-1)"
```

**Another namespace:** `NAMESPACE=<ns> bash uptime/scripts/deploy-uptime.sh` (also
the `-shared` and `update-` scripts) moves the app tier, its own datastores and
the frontend's `/api` proxy target. Shared datastores stay in `observability`.
With raw Helm, `-n <ns>` alone is not enough because the values set
`global.namespace`; also pass `--set-string global.namespace=<ns>`.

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

- Non-prod (`demo`, `staging`, `eks-staging`) use chart-managed secrets
  (`secrets.create: true`) with **demo-grade** values — **rotate before any
  external exposure**. The shared-store passwords match the platform stack; the
  app crypto keys are Uptime-specific (not the platform's keys).
- `production` and `eks-production` set `secrets.create: false` (parity with the
  platform production overlay). Provision `tfo-uptime-backend-secrets` — which in
  **own** mode also carries the datastore `POSTGRES_PASSWORD` / `CLICKHOUSE_PASSWORD`
  — via External Secrets / Vault / `generate-secrets.sh` **before** deploying.
- The **public** mirror (`github-telemetryflow-deployment`) keeps every secret as
  a placeholder — never push real values there.
