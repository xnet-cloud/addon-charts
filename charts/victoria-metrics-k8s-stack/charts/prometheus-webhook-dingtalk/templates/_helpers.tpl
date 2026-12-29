{{/* vim: set filetype=mustache: */}}
{{/*
Expand the name of the chart.
*/}}
{{- define "prometheus-webhook-dingtalk.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
*/}}
{{- define "prometheus-webhook-dingtalk.fullname" -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Image with parent global.image.registry / global.imageRegistry prefix
*/}}
{{- define "prometheus-webhook-dingtalk.image" -}}
{{- $reg := (((.Values).global).image).registry | default ((.Values).global).imageRegistry | default "" -}}
{{- $repo := .Values.image -}}
{{- $hasDomain := or (contains "." (splitList "/" $repo | first)) (contains ":" (splitList "/" $repo | first)) -}}
{{- if and $reg (not $hasDomain) -}}
{{- printf "%s/%s:%s" $reg $repo .Values.imageTag -}}
{{- else -}}
{{- printf "%s:%s" $repo .Values.imageTag -}}
{{- end -}}
{{- end -}}
