{{- define "vmimport.name" -}}
{{- default .Release.Name .Values.name | trunc 50 | trimSuffix "-" -}}
{{- end -}}

{{- define "vmimport.labels" -}}
app.kubernetes.io/name: w8s-vm-import
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
w8s.cloud/vm: {{ include "vmimport.name" . }}
{{- end -}}
