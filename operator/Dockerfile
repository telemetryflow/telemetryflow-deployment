# =============================================================================
# TelemetryFlow Platform - Operator Dockerfile
# Multi-stage build for Kubernetes Operator
# =============================================================================

# =============================================================================
# Build stage
# =============================================================================
FROM golang:1.26-trixie AS builder

WORKDIR /workspace

RUN apt-get update && \
    apt-get install -y --no-install-recommends git ca-certificates tzdata && \
    rm -rf /var/lib/apt/lists/*

COPY go.mod go.sum ./
RUN go mod download

COPY main.go main.go
COPY api/ api/
COPY internal/ internal/

ARG TARGETOS
ARG TARGETARCH
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -ldflags="-s -w" -o /manager main.go

# =============================================================================
# Production stage
# =============================================================================
FROM debian:trixie-slim

# =============================================================================
# TelemetryFlow Metadata Labels (OCI Image Spec)
# =============================================================================
LABEL org.opencontainers.image.title="TelemetryFlow Operator"
LABEL org.opencontainers.image.description="TelemetryFlow Platform Observability - Kubernetes Operator for managing TelemetryFlow deployments"
LABEL org.opencontainers.image.version="1.5.0"
LABEL org.opencontainers.image.vendor="Telemetri Data Indonesia"
LABEL org.opencontainers.image.authors="TelemetryFlow <support@telemetryflow.id>"
LABEL org.opencontainers.image.url="https://telemetryflow.id"
LABEL org.opencontainers.image.documentation="https://docs.telemetryflow.id"
LABEL org.opencontainers.image.source="https://github.com/telemetryflow/telemetryflow-deployment"
LABEL org.opencontainers.image.licenses="Apache-2.0"
LABEL org.opencontainers.image.base.name="debian:trixie-slim"
LABEL io.telemetryflow.product="TelemetryFlow Platform"
LABEL io.telemetryflow.component="telemetryflow-operator"
LABEL io.telemetryflow.platform="CEOP"
LABEL io.telemetryflow.maintainer="TelemetryFlow"

WORKDIR /

RUN apt-get update && \
    apt-get upgrade -y && \
    apt-get install -y --no-install-recommends dumb-init wget ca-certificates tzdata && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# Debian ships a default "operator" account (uid/gid 37); remove it so we can
# claim the name at the non-root uid/gid 10001 expected by the pod securityContext.
RUN userdel operator 2>/dev/null || true; \
    groupdel operator 2>/dev/null || true; \
    groupadd -g 10001 operator && \
    useradd -u 10001 -g operator -M -s /usr/sbin/nologin operator

COPY --from=builder /manager /manager

RUN chown operator:operator /manager

USER operator

HEALTHCHECK --interval=30s --timeout=10s --start-period=10s --retries=3 \
    CMD wget --no-verbose --tries=1 --spider http://localhost:8081/healthz || exit 1

ENTRYPOINT ["dumb-init", "--"]

CMD ["/manager"]
