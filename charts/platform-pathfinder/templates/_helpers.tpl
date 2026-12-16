{{/*
Expand the name of the chart.
*/}}
{{- define "straiker.name" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "straiker.fullname" -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "straiker.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "straiker.labels" -}}
helm.sh/chart: {{ include "straiker.chart" . }}
{{ include "straiker.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.Version | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
# {{- if .Values.straiker.labels }}
# {{ toYaml .Values.straiker.labels }}
# {{- end }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "straiker.selectorLabels" -}}
app.kubernetes.io/name: {{ include "straiker.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "straiker.serviceAccountName" -}}
{{- printf "%s-service-account" .Release.Name }}
{{- end }}

{{/*
Escape double quotes in a string
*/}}
{{- define "straiker.escapeDoubleQuotes" -}}
  {{- regexReplaceAll "\"" . "\"" -}}
{{- end -}}

{{/*
Create docker tag default version
*/}}
{{- define "straiker.defaultVersion" -}}
{{- $defaultVersion := (printf "v%s" .Chart.Version) -}}
{{- if not .Values.tap.docker.tagLocked }}
  {{- $defaultVersion = regexReplaceAll "^([^.]+\\.[^.]+).*" $defaultVersion "$1" -}}
{{- end }}
{{- $defaultVersion }}
{{- end -}}

{{/* Compile all validation warnings into a single message and call fail. */}}
{{- define "straiker.validateValues" -}}
{{- $messages := list -}}
{{- $messages = append $messages (include "straiker.validateValues.apiKey" .) -}}
{{- $messages = append $messages (include "straiker.validateValues.cloud_endpoint" .) -}}
{{- $messages = append $messages (include "straiker.validateValues.ingress_endpoint" .) -}}
{{- $messages = without $messages "" -}}
{{- $message := join "\n" $messages -}}

{{- if $message -}}
{{- printf "\nVALUES VALIDATION:\n%s" $message | fail -}}
{{- end -}}
{{- end -}}

{{/* Validate value of foo */}}
{{- define "straiker.validateValues.apiKey" -}}
{{- if not (and .Values.straiker.apiKey (kindIs "string" .Values.straiker.apiKey) (ne .Values.straiker.apiKey "")) -}}
straiker: apiKey
    `apiKey` is required and should be a non-empty string
{{- end -}}
{{- end -}}

{{/* Validate the value of bar */}}
{{- define "straiker.validateValues.cloud_endpoint" -}}
{{- if not (and .Values.straiker.cloud_endpoint (kindIs "string" .Values.straiker.cloud_endpoint) (ne .Values.straiker.cloud_endpoint "")) -}}
straiker: cloud_endpoint
    `cloud_endpoint` is required and should be a non-empty string
{{- end -}}
{{- end -}}

{{- define "straiker.validateValues.ingress_endpoint" -}}
{{- if not (and .Values.straiker.ingress_endpoint (kindIs "string" .Values.straiker.ingress_endpoint) (ne .Values.straiker.ingress_endpoint "")) -}}
straiker: ingress_endpoint
    `ingress_endpoint` is required and should be a non-empty string
{{- end -}}
{{- end -}}