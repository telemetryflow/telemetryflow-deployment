# TelemetryFlow ITSM — Docker Compose

Runs TFO-ITSM from published images; this folder is self-contained.

```mermaid
flowchart LR
  user([Browser]) -->|":8300"| fe[frontend nginx]
  fe --> be[backend]
  be --> pg[(postgres)] & ch[(clickhouse)] & vk[(valkey)] & qv[(queue-valkey)] & s3[(rustfs)]
  subgraph monitoring["profile: monitoring"]
    agent[tfo-agent] --> col[tfo-collector] --> platform([TelemetryFlow Platform])
    jaeger[jaeger]
  end
```

## Quick start

```bash
cp .env.tfo-itsm.example .env      # or .env.tfo-itsm.<env>.example
# fill in every empty secret: openssl rand -hex 32
docker compose run --rm seed       # first install: migrations + core data
docker compose up -d
open http://localhost:8300
```

Sign in as `administrator.telemetryflow@telemetryflow.id` with
`SEED_DEFAULT_PASSWORD` (12+ characters) and change it when asked.

Before that first seed, also set `TELEMETRYFLOW_API_KEY_ID` and
`TELEMETRYFLOW_API_KEY_SECRET`. Empty seeds no system key. Images built before 2027-01-01
seed the development key from the source code instead, which is public.

`<env>` is `demo`, `staging`, `production`, `eks-staging` or `eks-production`;
the files mirror the Helm overlays (URL, registry, log level).

## Profiles

| Profile | Services |
|---|---|
| `core` | postgres, clickhouse, valkey, queue-valkey, migrate, backend, frontend |
| `storage` | rustfs, rustfs-init (attachments; omit for AWS S3) |
| `monitoring` | tfo-collector, tfo-agent, jaeger |
| `seed` / `sample` | one-off data jobs |

Sample data is optional: `docker compose run --rm seed-sample` (with
`NODE_ENV=production` it also needs `CONFIRM_PRODUCTION=yes`).

## Upgrade

```bash
# back up first, then set VERSION in .env
docker compose pull
docker compose up -d        # "migrate" runs before the backend starts
```

`docker compose down` keeps the data; `down -v` deletes it.

## Notes

- Images: `${IMAGE_REGISTRY}telemetryflow/telemetryflow-itsm-{backend,frontend}:${VERSION}`.
  They must exist in that registry (log in to ECR for the per-environment files).
- Ports bind to `127.0.0.1`. Put a TLS proxy in front; the bundled nginx then
  records the proxy's address as the client address.
- Do not change the encryption keys after the first install.
