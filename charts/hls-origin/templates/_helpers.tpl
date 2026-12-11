{{- define "hls-origin.fullname" -}}
{{- printf "%s" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "hls-origin.labels" -}}
app.kubernetes.io/name: hls-origin
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "hls-origin.selectorLabels" -}}
app.kubernetes.io/name: hls-origin
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
