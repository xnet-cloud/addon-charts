{{/*
Expand the name of the chart.
*/}}
{{- define "kepler.name" -}}
{{- default "kepler" .Values.kepler.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
*/}}
{{- define "kepler.fullname" -}}
{{- if .Values.kepler.fullnameOverride }}
{{- .Values.kepler.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name (include "kepler.name" .) | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "kepler.chart" -}}
{{- printf "%s-%s" .Chart.Name (.Values.kepler.image.tag | default "0.8.0") | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "kepler.labels" -}}
helm.sh/chart: {{ include "kepler.chart" . }}
{{ include "kepler.selectorLabels" . }}
app.kubernetes.io/version: {{ .Values.kepler.image.tag | default "release-0.8.0" | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
release: {{ .Release.Name }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "kepler.selectorLabels" -}}
app.kubernetes.io/name: {{ include "kepler.name" . }}
app.kubernetes.io/component: exporter
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "kepler.serviceAccountName" -}}
{{- if .Values.kepler.serviceAccount.create }}
{{- default (include "kepler.fullname" .) .Values.kepler.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.kepler.serviceAccount.name }}
{{- end }}
{{- end }}
