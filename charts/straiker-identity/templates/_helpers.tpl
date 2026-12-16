{{- define "identity.name" -}}keycloak{{- end }}

{{- define "identity.labels" -}}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
app.kubernetes.io/name: keycloak
app.kubernetes.io/part-of: straiker-identity
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "identity.selectorLabels" -}}
app.kubernetes.io/name: keycloak
app.kubernetes.io/part-of: straiker-identity
{{- end }}

{{- define "identity.image" -}}
{{- $registry := .Values.global.dockerRegistry | default .Values.image.defaultRegistry -}}
{{- printf "%s/%s:%s" ($registry | trimSuffix "/") .Values.image.repository .Values.image.tag -}}
{{- end }}

{{/* Same default as straiker-frontend's "frontend.origin": the console's browser origin. */}}
{{- define "identity.origin" -}}
{{- .Values.origin | default (printf "https://app.%s:%v" .Values.global.appDomain .Values.edgeHttpsPort) | trimSuffix "/" -}}
{{- end }}

{{/* Public base URL of Keycloak (hostname v2: full URL incl. path); tokens carry <this>/realms/<realm> as issuer. */}}
{{- define "identity.publicUrl" -}}
{{- printf "%s%s" (include "identity.origin" .) .Values.relativePath -}}
{{- end }}

{{/* In-cluster base URL (the console's token/JWKS calls and the config Job). */}}
{{- define "identity.internalUrl" -}}
{{- printf "http://%s.%s.svc.cluster.local:%v%s" (include "identity.name" .) .Release.Namespace .Values.service.port .Values.relativePath -}}
{{- end }}

{{- define "identity.nodeSelector" -}}
{{- .Values.nodeSelector | default .Values.global.sharedNodeSelector | toYaml -}}
{{- end }}
