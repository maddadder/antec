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

{{- define "hls-origin.securityHeaders" -}}
add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
add_header X-Content-Type-Options "nosniff" always;
add_header Content-Security-Policy "default-src 'none'; sandbox" always;
add_header Referrer-Policy "no-referrer" always;
add_header X-Frame-Options "DENY" always;
{{- end -}}

{{- define "hls-origin.corsHeaders" -}}
add_header Access-Control-Allow-Origin "*" always;
add_header Access-Control-Allow-Methods "GET, HEAD, OPTIONS" always;
add_header Access-Control-Allow-Headers "Range, Origin, Accept, Content-Type" always;
add_header Access-Control-Expose-Headers "Content-Length, Content-Range" always;
{{- end -}}
