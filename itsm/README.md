# TelemetryFlow ITSM — Deployment (`itsm.telemetryflow.id`)

Deploys **TFO-ITSM** (incident response and IT service management) with the
chart [`helm/tfo-itsm`](../helm/tfo-itsm) as release `telemetryflow-itsm` in the
`telemetryflow` namespace. For a single Docker host use
[`docker-compose/tfo-itsm`](../docker-compose/tfo-itsm/README.md).

## Topologies

| Mode | Datastores | Overlay | Scripts |
|------|-----------|---------|---------|
| **own** | PostgreSQL, ClickHouse, Valkey, queue-Valkey in `telemetryflow` | `helm/values/<env>/tfo-itsm-<env>.yaml` | `deploy-itsm.sh`, `update-itsm.sh` |
| **shared** | platform stores in `observability` | `helm/values/<env>/tfo-itsm-<env>-shared.yaml` | `deploy-itsm-shared.sh`, `update-itsm-shared.sh` |

Both modes run RustFS for attachments unless you point the app at AWS S3.

```mermaid
flowchart LR
  user([Browser]) --> ing[Ingress]
  subgraph tns["namespace: telemetryflow"]
    viz["tfo-itsm-viz<br/>nginx :8080"]
    be["tfo-itsm-backend<br/>NestJS :3000"]
    s3[("tfo-itsm-rustfs :9000")]
    pg[("tfo-itsm-postgres")]
    ch[("tfo-itsm-clickhouse")]
    vk[("tfo-itsm-valkey<br/>sessions, cache")]
    qv[("tfo-itsm-queue-valkey<br/>BullMQ")]
  end
  ing --> viz
  viz -->|"/api, /socket.io"| be
  be --> pg & ch & vk & qv & s3
```

In shared mode the four datastores are replaced by:

```mermaid
flowchart LR
  be["tfo-itsm-backend"] -->|"DB telemetryflow_itsm_db"| pg[("postgresql")]
  be -->|"DB telemetryflow_itsm_db"| ch[("clickhouse")]
  be -->|"sessions 8, cache 9, rate limit 10, BullMQ 7"| qv[("queue-valkey (noeviction)")]
```

Sessions live in Valkey and must not be evicted, so shared mode uses the
platform's `queue-valkey`, not its `allkeys-lru` caches.

## Start-up order

```mermaid
sequenceDiagram
  participant H as helm
  participant B as backend pod
  participant S as seed job (hook)
  H->>B: create
  B->>B: wait-for-postgres (creates the database), wait-for-clickhouse
  B->>B: run-migrations (PostgreSQL, then ClickHouse, under an advisory lock)
  B->>B: start, /health ready
  H->>S: post-install
  S->>S: migrations (no-op), core seed
  H->>B: rollout restart (deploy script, first install)
```

- The core seed runs on the **first install only** (`seed.runOnUpgrade` to repeat).
- **Sample data is never loaded by default.** `seed.sample.enabled=true` plus
  `seed.sample.confirmProduction=true` loads it.

## Deploy

```bash
# 1. secrets (git-ignored values file, mode 600)
bash itsm/scripts/generate-itsm-env.sh demo own
# 2. preview, then install
bash itsm/scripts/deploy-itsm.sh demo --dry-run
bash itsm/scripts/deploy-itsm.sh demo
# later
bash itsm/scripts/update-itsm.sh demo --set-string backend.image.tag=3.1.1
```

For shared mode use `generate-itsm-env.sh <env> shared`, fill in the platform
PostgreSQL and ClickHouse passwords, and use the `-shared` scripts. A shared
Valkey without authentication needs `VALKEY_PASSWORD: ""`.

First sign-in: `administrator.telemetryflow@telemetryflow.id` (also `superadmin`,
`developer`, `viewer`, `demo`) with `SEED_DEFAULT_PASSWORD`. Change it when asked.

## Secrets

| Environment | `secrets.create` | Source |
|---|---|---|
| demo, staging, eks-staging | true | generated `.secrets.yaml` file, or `ITSM_VALUES_<ENV>` in CI |
| production, eks-production | false | External Secrets / Vault provides `tfo-itsm-backend-secrets` |

The externally managed Secret needs every key of `secrets.data` in
[`values.yaml`](../helm/tfo-itsm/values.yaml). Production refuses placeholder
values. The deploy script refuses to replace an encryption key that differs from
the live Secret. **Keep the `*_ENCRYPTION_KEY`, `ENCRYPTION_KEY`, `API_KEY_HASH_SECRET`
and `TICKET_FINGERPRINT_KEY` values**: changing them makes stored data unreadable.
The chart-managed Secret is kept on `helm uninstall`; so are the data volumes.

## Object storage

RustFS is in-cluster by default. For AWS S3 set
`objectStorage.rustfs.enabled=false`, leave `backend.env.OBJECT_STORAGE_ENDPOINT`
empty, set the bucket and region, and give keys in the Secret or an IRSA role via
`backend.serviceAccount.annotations`.

## Images

`telemetryflow/telemetryflow-itsm-{backend,frontend}:3.1.0` in ECR. Build and
push them from the source repository with `AWS_ACCOUNT_ID=... ./run-ecr.sh -c`
before the first deployment, and after source changes.

## Operations

```bash
kubectl get pods -n telemetryflow -l app.kubernetes.io/part-of=telemetryflow-itsm
kubectl logs -n telemetryflow deploy/tfo-itsm-backend -c run-migrations
kubectl logs -n telemetryflow job/tfo-itsm-seed -c seed
```

- **The demo resets itself every 4 hours** (00, 04, 08, ... Asia/Jakarta): CronJob
  `tfo-itsm-db-fresh` deletes all ITSM data, then migrates and loads core and sample
  data. The API answers with errors while it runs, and everyone has to sign in again.
  It and the seed jobs of a deploy wait for each other, and a run that cannot start
  within an hour is skipped. Set by `dbFresh` in the demo overlays; the chart refuses it in any other environment.

  With `dbFresh.pullLatest` (on in the demo) each reset also runs the newest images of
  the configured tag: it renews the ECR pull token (Secret `tfo-itsm-ecr-token`), resets
  with a freshly pulled backend image and restarts backend and frontend. For the
  token the nodes assume the IAM role `tfo-itsm-ecr-pull`, which may only pull the two
  ITSM images. Create it once with `itsm/scripts/create-ecr-pull-role.sh`; without it
  the reset stops before deleting anything.

  ```bash
  # now, pause, resume, last run
  kubectl create job -n telemetryflow --from=cronjob/tfo-itsm-db-fresh db-fresh-now
  kubectl patch cronjob -n telemetryflow tfo-itsm-db-fresh -p '{"spec":{"suspend":true}}'
  kubectl patch cronjob -n telemetryflow tfo-itsm-db-fresh -p '{"spec":{"suspend":false}}'
  kubectl logs -n telemetryflow -l app.kubernetes.io/name=tfo-itsm-db-fresh --tail=50
  ```
- The chart does not back up data. Back up PostgreSQL, ClickHouse, the RustFS
  volume and the Secret before upgrades that carry migrations.
- `frontend.realIpFrom` lists the proxies whose `X-Forwarded-For` is believed;
  narrow it to your ingress CIDRs.
- `helm/tfo-itsm/files/nginx-default.conf` mirrors the image's nginx server
  block (which relies on Docker DNS). Keep them in step when routes change.
- CI: [`deploy-itsm.yml`](../.github/workflows/deploy-itsm.yml), manual only.
