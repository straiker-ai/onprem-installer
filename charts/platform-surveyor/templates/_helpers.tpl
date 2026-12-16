{{/*
Chart-wide label (both components share helm.sh/chart and managed-by).
*/}}
{{- define "surveyor.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "surveyor.commonLabels" -}}
helm.sh/chart: {{ include "surveyor.chart" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
{{- end }}

{{/*
prism — selector labels must stay stable (Deployment selectors are immutable).
*/}}
{{- define "prism.selectorLabels" -}}
app.kubernetes.io/name: prism
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "prism.labels" -}}
{{ include "surveyor.commonLabels" . }}
{{ include "prism.selectorLabels" . }}
{{- end }}

{{/*
job-watcher — selector labels must stay stable (Deployment selectors are immutable).
*/}}
{{- define "job-watcher.selectorLabels" -}}
app.kubernetes.io/name: job-watcher
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "job-watcher.labels" -}}
{{ include "surveyor.commonLabels" . }}
{{ include "job-watcher.selectorLabels" . }}
{{- end }}
