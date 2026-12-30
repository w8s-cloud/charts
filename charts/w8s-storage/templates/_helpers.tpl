{{- define "w8ss.labels" -}}
app.kubernetes.io/name: w8s-storage
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{/*
A pod template that only sets resources, one container per key of the
given map ({container name: resources}), as the operator's podTemplate
patches expect. An empty map renders nothing.
*/}}
{{- define "w8ss.resourcesTemplate" -}}
{{- if . -}}
podTemplate:
  spec:
    containers:
    {{- range $name, $res := . }}
    - name: {{ $name }}
      resources:
        {{- toYaml $res | nindent 8 }}
    {{- end }}
{{- end }}
{{- end -}}

{{/* Fails the render on values that cannot work, naming what to fix. */}}
{{- define "w8ss.validate" -}}
{{- $v := .Values -}}
{{- if has .Release.Namespace (list "default" "kube-system" "kube-public" "kube-node-lease") -}}
{{- fail (printf "install into a namespace of its own (piraeus-datastore), not %q: every Piraeus pod runs in the release namespace, which must allow privileged pods" .Release.Namespace) -}}
{{- end -}}
{{- if not (has $v.storage.type (list "lvm-thin" "file-thin")) -}}
{{- fail (printf "storage.type must be lvm-thin or file-thin, not %q" $v.storage.type) -}}
{{- end -}}
{{- range $v.storage.devices -}}
{{- if not (hasPrefix "/dev/" .) -}}
{{- fail (printf "storage.devices: %q is not a device path under /dev/" .) -}}
{{- end -}}
{{- end -}}
{{- if and (eq $v.storage.type "file-thin") (not (hasPrefix "/var/" $v.storage.fileThin.directory)) -}}
{{- fail "storage.fileThin.directory must be under /var/: on Talos the rest of the root file system is read-only" -}}
{{- end -}}
{{- if not (regexMatch "^[A-Za-z0-9][A-Za-z0-9_-]*$" $v.storage.poolName) -}}
{{- fail (printf "storage.poolName %q: letters, digits, - and _ only" $v.storage.poolName) -}}
{{- end -}}
{{- if or (lt (int $v.replicas) 1) (ne (toString (int $v.replicas)) (toString $v.replicas)) -}}
{{- fail (printf "replicas must be a whole number of 1 or more, not %v" $v.replicas) -}}
{{- end -}}
{{- if and $v.storageClasses.rwx.enabled (lt (int $v.replicas) 2) -}}
{{- fail "storageClasses.rwx needs replicas >= 2: DRBD Reactor only runs an NFS export on a resource with quorum, which one replica never has (piraeus-operator issue 906). In a one-replica lab, set storageClasses.rwx.enabled=false" -}}
{{- end -}}
{{- if not (has $v.storageClasses.fsType (list "ext4" "xfs")) -}}
{{- fail (printf "storageClasses.fsType must be ext4 or xfs, not %q" $v.storageClasses.fsType) -}}
{{- end -}}
{{- $names := list -}}
{{- range $key := list "rwo" "rwx" "rwoSingle" -}}
{{- $sc := index $v.storageClasses $key -}}
{{- if $sc.enabled -}}{{- $names = append $names $sc.name -}}{{- end -}}
{{- end -}}
{{- if and $v.storageClasses.default (not (has $v.storageClasses.default $names)) -}}
{{- fail (printf "storageClasses.default %q is not one of the enabled classes %v; use \"\" for none" $v.storageClasses.default $names) -}}
{{- end -}}
{{- if .Values.checkPodSecurity -}}
{{- $ns := lookup "v1" "Namespace" "" .Release.Namespace -}}
{{- if $ns -}}
{{- $level := "" -}}
{{- if $ns.metadata.labels -}}{{- $level = index $ns.metadata.labels "pod-security.kubernetes.io/enforce" | default "" -}}{{- end -}}
{{- if ne $level "privileged" -}}
{{- fail (printf "namespace %s must allow privileged pods (satellites, CSI node and NFS server mount host devices): kubectl label namespace %s pod-security.kubernetes.io/enforce=privileged, then install again. Or checkPodSecurity=false on a cluster without Pod Security admission" .Release.Namespace .Release.Namespace) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
