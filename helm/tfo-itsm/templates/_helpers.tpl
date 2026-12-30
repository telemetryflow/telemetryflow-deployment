{{/* TelemetryFlow ITSM chart helpers */}}

{{- define "itsm.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "itsm.namespace" -}}
{{- default .Release.Namespace .Values.global.namespace }}
{{- end }}

{{- define "itsm.labels" -}}
helm.sh/chart: {{ include "itsm.chart" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: telemetryflow-itsm
{{- with .Values.global.labels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/* Call with (dict "root" . "name" "<component>") */}}
{{- define "itsm.selectorLabels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
{{- end }}

{{/* Metadata block for a namespaced object. Call with (dict "root" . "name" "x" "component" "y") */}}
{{- define "itsm.metadata" -}}
name: {{ .name }}
namespace: {{ include "itsm.namespace" .root }}
labels:
  app.kubernetes.io/name: {{ .name }}
  app.kubernetes.io/component: {{ .component }}
  {{- include "itsm.labels" .root | nindent 2 }}
{{- end }}

{{- define "itsm.imagePullSecrets" -}}
{{- $names := list }}
{{- range $key, $cfg := .Values.imagePullSecrets }}
{{- if and $cfg.enabled $cfg.name }}
{{- $names = append $names $cfg.name }}
{{- end }}
{{- end }}
{{- if and .Values.dbFresh.enabled .Values.dbFresh.pullLatest }}
{{- $names = append $names .Values.dbFresh.pullSecret }}
{{- end }}
{{- range .Values.global.imagePullSecrets }}
{{- $names = append $names . }}
{{- end }}
{{- if $names }}
imagePullSecrets:
{{- range uniq $names }}
  - name: {{ . }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Backend environment: backend.env, then the in-chart datastore and RustFS
addresses when those are deployed by this release.
*/}}
{{- define "itsm.backendEnv" -}}
{{- $env := deepCopy .Values.backend.env }}
{{- if .Values.datastores.enabled }}
{{- $env = mergeOverwrite $env (deepCopy .Values.datastores.backendEnv) }}
{{- end }}
{{- if .Values.objectStorage.rustfs.enabled }}
{{- $rustfs := .Values.objectStorage.rustfs }}
{{- $env = mergeOverwrite $env (dict
      "OBJECT_STORAGE_ENDPOINT" (printf "http://%s:%v" $rustfs.name $rustfs.port)
      "OBJECT_STORAGE_FORCE_PATH_STYLE" "true") }}
{{- end }}
{{- range $key, $value := $env }}
{{ $key }}: {{ $value | quote }}
{{- end }}
{{- end }}

{{- define "itsm.backendImage" -}}
{{- printf "%s:%s" .Values.backend.image.repository (toString .Values.backend.image.tag) }}
{{- end }}

{{/* envFrom plus the password aliases, shared by every backend-image container. */}}
{{- define "itsm.backendEnvSources" -}}
envFrom:
  - configMapRef:
      name: {{ .Values.backend.name }}-env
  - secretRef:
      name: {{ .Values.secrets.name }}
env:
  - name: REDIS_PASSWORD
    valueFrom:
      secretKeyRef:
        name: {{ .Values.secrets.name }}
        key: VALKEY_PASSWORD
  - name: BULLMQ_VALKEY_PASSWORD
    valueFrom:
      secretKeyRef:
        name: {{ .Values.secrets.name }}
        key: VALKEY_PASSWORD
{{- end }}

{{/* Waits for PostgreSQL (creating the database if absent) and ClickHouse. */}}
{{- define "itsm.waitInitContainers" -}}
- name: wait-for-postgres
  image: {{ .Values.backend.initContainers.postgresClient.image }}
  command:
    - sh
    - -c
    - |
      set -eu
      export PGPASSWORD="$POSTGRES_PASSWORD"
      until pg_isready -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" -U "$POSTGRES_USERNAME" >/dev/null 2>&1; do
        echo "PostgreSQL not ready, retrying"; sleep 2
      done
      found=$(psql -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" -U "$POSTGRES_USERNAME" -d postgres \
        -tAc "SELECT 1 FROM pg_database WHERE datname='${POSTGRES_DB}'")
      if [ "$found" != "1" ]; then
        psql -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" -U "$POSTGRES_USERNAME" -d postgres \
          -c "CREATE DATABASE \"${POSTGRES_DB}\""
      fi
  {{- include "itsm.backendEnvSources" . | nindent 2 }}
  securityContext:
    runAsNonRoot: true
    runAsUser: 70
    allowPrivilegeEscalation: false
    capabilities:
      drop: ["ALL"]
- name: wait-for-clickhouse
  image: {{ .Values.backend.initContainers.waiter.image }}
  command:
    - sh
    - -c
    - |
      until wget -q -O - "http://${CLICKHOUSE_HOST}:${CLICKHOUSE_PORT}/ping" 2>/dev/null | grep -q "Ok."; do
        echo "ClickHouse not ready, retrying"; sleep 2
      done
  envFrom:
    - configMapRef:
        name: {{ .Values.backend.name }}-env
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities:
      drop: ["ALL"]
{{- end }}

{{- define "itsm.migrateInitContainer" -}}
- name: run-migrations
  image: {{ include "itsm.backendImage" . | quote }}
  imagePullPolicy: {{ .Values.backend.image.pullPolicy }}
  command: ["node", "/scripts/migrate.js"]
  {{- include "itsm.backendEnvSources" . | nindent 2 }}
  securityContext:
    {{- toYaml .Values.backend.containerSecurityContext | nindent 4 }}
  volumeMounts:
    - name: scripts
      mountPath: /scripts
      readOnly: true
    - name: tmp
      mountPath: /tmp
{{- end }}
