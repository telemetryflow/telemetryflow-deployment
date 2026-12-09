# tfo-collector — TelemetryFlow Collector chart

Standalone OpenTelemetry **gateway collector**. Receives OTLP from TFO agents
(gRPC `:4317` / HTTP `:4318`), enriches with `k8sattributes`, and exports
metrics/traces/logs to the TFO backend. Use it when the collector is deployed on
its own — a dedicated collector tier or a per-site gateway — separate from the
platform umbrella [`../telemetryflow`](../telemetryflow) chart.

## Usage

```bash
helm upgrade --install tfo-collector-<cluster> helm/tfo-collector \
  -f helm/tfo-collector/values.yaml \
  -f helm/values/<env>/tfo-<env>-tfo-collector-<cluster>.yaml \
  -n observability --create-namespace
```

Or via the runner: `scripts/deploy-tfo-collectors.sh`.

## Secrets

`secrets.create: false` by default. The collector exports to the backend using
`TELEMETRYFLOW_API_KEY_ID` / `TELEMETRYFLOW_API_KEY_SECRET` (TFO Platform → API
Keys), consumed via `envFromSecrets` → `tfo-collector-secret`. Provide it with
`secrets.create: true` (real values in a PRIVATE overlay) or out of band / ESO.

## OTLP/gRPC TLS

Secure-by-default gRPC ingest expects a TLS secret mounted at
`tfoCollector.otlpGrpcTls.mountPath` (keys `otlp-grpc.crt` / `otlp-grpc.key`).
Mint it with `scripts/generate-otlp-grpc-tls.sh SERVICE=tfo-collector`, then set
`tfoCollector.otlpGrpcTls.secretName` in the overlay.
