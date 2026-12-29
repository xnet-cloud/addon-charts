{{/* vim: set filetype=mustache: */}}
{{/*
Expand the name of the chart.
*/}}
{{- define "prometheus-k8s-events-exporter.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "prometheus-k8s-events-exporter.namePodTag" -}}
{{- index .Values "name-pod-tag" | default "" -}}
{{- end -}}

{{- define "prometheus-k8s-events-exporter.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $tag := include "prometheus-k8s-events-exporter.namePodTag" . -}}
{{- if $tag -}}
{{- printf "%s-%s-event-exporter" .Release.Name $tag | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "prometheus-k8s-events-exporter.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "prometheus-k8s-events-exporter.labels" -}}
app.kubernetes.io/name: {{ include "prometheus-k8s-events-exporter.name" . }}
helm.sh/chart: {{ include "prometheus-k8s-events-exporter.chart" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- with (include "prometheus-k8s-events-exporter.namePodTag" .) }}
name-pod-tag: {{ . | quote }}
{{- end }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- if .Values.extraLabels }}
{{ toYaml .Values.extraLabels }}
{{- end }}
{{- end -}}

{{/*
Create the name of the service account to use
*/}}
{{- define "prometheus-k8s-events-exporter.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
    {{ default (include "prometheus-k8s-events-exporter.fullname" .) .Values.serviceAccount.name }}
{{- else -}}
    {{ default "default" .Values.serviceAccount.name }}
{{- end -}}
{{- end -}}

{{/*
Image with parent global.image.registry / global.imageRegistry prefix
*/}}
{{- define "prometheus-k8s-events-exporter.image" -}}
{{- $reg := (((.Values).global).image).registry | default ((.Values).global).imageRegistry | default "" -}}
{{- $repo := .Values.image.repository -}}
{{- $hasDomain := or (contains "." (splitList "/" $repo | first)) (contains ":" (splitList "/" $repo | first)) -}}
{{- if and $reg (not $hasDomain) -}}
{{- printf "%s/%s:%s" $reg $repo .Values.image.tag -}}
{{- else -}}
{{- printf "%s:%s" $repo .Values.image.tag -}}
{{- end -}}
{{- end -}}
