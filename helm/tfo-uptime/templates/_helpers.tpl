{{/*
TelemetryFlow Uptime Helm Chart Helpers
*/}}

{{/*
Chart name.
*/}}
{{- define "uptime.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Chart label (chart-version).
*/}}
{{- define "uptime.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
The namespace the Uptime app tier is deployed into.
*/}}
{{- define "uptime.namespace" -}}
{{- default .Release.Namespace .Values.global.namespace }}
{{- end }}

{{/*
The namespace that holds the SHARED datastores (platform-demo stack).
Used to build cross-namespace service FQDNs for PostgreSQL/ClickHouse/Redis/Valkey.
*/}}
{{- define "uptime.sharedStoresNamespace" -}}
{{- default "observability" .Values.global.sharedStoresNamespace }}
{{- end }}

{{/*
Common labels.
*/}}
{{- define "uptime.labels" -}}
helm.sh/chart: {{ include "uptime.chart" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: telemetryflow-uptime
{{- with .Values.global.labels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
Selector labels for a component. Call with a dict:
  {{ include "uptime.selectorLabels" (dict "root" . "componentName" "tfo-uptime-backend") }}
*/}}
{{- define "uptime.selectorLabels" -}}
app.kubernetes.io/name: {{ .componentName }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
{{- end }}

{{/*
Image pull secrets — only chart-created, enabled entries plus any pre-existing
names listed under global.imagePullSecrets.
*/}}
{{- define "uptime.imagePullSecrets" -}}
{{- $names := list }}
{{- range $key, $cfg := .Values.imagePullSecrets }}
{{- if and $cfg.enabled $cfg.name }}
{{- $names = append $names $cfg.name }}
{{- end }}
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
