{{- define "kubevirt-macvtap.namespace" -}}
{{- default .Release.Namespace .Values.namespaceOverride -}}
{{- end -}}
{{- define "kubevirt-macvtap.fullname" -}}
{{- printf "%s-%s" .Release.Name "macvtap" | trunc 63 | trimSuffix "-" -}}
{{- end -}}
