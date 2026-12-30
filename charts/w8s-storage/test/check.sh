#!/bin/sh
# Checks what can be checked without a cluster: the Piraeus dependency is
# the pinned one, crds/ holds its CRDs byte for byte, and the chart renders
# for each setting (and refuses the ones it should). DRBD cannot run in
# kind or a container: nothing here starts a pod.
# Needs helm, tar and awk, and the dependency in charts/ (helm dependency
# build). Run from anywhere: sh test/check.sh
set -eu
chart=$(cd "$(dirname "$0")/.." && pwd)
cd "$chart"

dep=charts/piraeus-2.12.1.tgz
[ -f "$dep" ] || { echo "missing $dep: run helm dependency build first" >&2; exit 1; }
helm dependency list . | grep -q 'piraeus.*2.12.1.*ok' || { echo "Chart.lock and charts/ disagree" >&2; exit 1; }

# The CRDs of the dependency's templates/crds.yaml (its {{ if }} lines
# removed), one file per CRD, compared with crds/.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
tar -xzf "$dep" -C "$tmp" piraeus/templates/crds.yaml
grep -v '^ *{{' "$tmp/piraeus/templates/crds.yaml" | awk -v dir="$tmp" '
  function flush() { if (doc ~ /(^|\n)kind: CustomResourceDefinition\n/) { match(doc, /\n  name: [a-z.]+\n/)
    f = dir "/" substr(doc, RSTART + 9, RLENGTH - 10) ".yaml"; printf "%s", doc > f; close(f) } doc = "" }
  /^---[ \t]*$/ { flush(); next } { doc = doc $0 "\n" } END { flush() }'
n=0
for f in "$tmp"/*.yaml; do cmp "$f" "crds/$(basename "$f")"; n=$((n + 1)); done
[ "$n" = 4 ] && [ "$(ls crds | wc -l)" = 4 ] || { echo "expected 4 CRDs" >&2; exit 1; }

ns="-n piraeus-datastore"
lab="--set storage.type=file-thin,replicas=1,storageClasses.rwx.enabled=false"
prod="--set storage.devices={/dev/nvme1n1}"
helm lint . $ns >/dev/null
helm lint . $ns $lab >/dev/null
helm lint . $ns $prod --set storageClasses.rwoSingle.enabled=true,talos=false,apiTLS.enabled=false >/dev/null

kinds() { helm template t . $ns "$@" | grep -c '^kind: '; }
[ "$(kinds)" = 22 ] || { echo "default: expected 22 objects, got $(kinds)" >&2; exit 1; }
[ "$(kinds $lab)" = 21 ] || { echo "lab: expected 21 objects, got $(kinds $lab)" >&2; exit 1; }
[ "$(kinds --api-versions snapshot.storage.k8s.io/v1/VolumeSnapshotClass)" = 23 ] || { echo "snapshots: expected 23 objects" >&2; exit 1; }
[ "$(kinds --set apiTLS.enabled=false,talos=false)" = 18 ] || { echo "no TLS, no Talos: expected 18 objects" >&2; exit 1; }

out=$(helm template t . $ns $prod)
echo "$out" | grep -q 'image: "\?quay.io/piraeusdatastore/piraeus-operator:v2.12.1'
echo "$out" | grep -q 'failurePolicy: Ignore'
echo "$out" | grep -q -- '- /dev/nvme1n1'
echo "$out" | grep -q 'name: drbd-module-loader'
echo "$out" | grep -q 'path: /var/etc/lvm/backup'
echo "$out" | grep -q 'hostNetwork: true'
echo "$out" | grep -q 'apiSecretName: w8s-storage-linstor-api-tls'
[ "$(echo "$out" | grep -c 'is-default-class: "true"')" = 1 ]
[ "$(echo "$out" | grep -c 'autoPlace: "2"')" = 2 ]
echo "$out" | grep -q 'DrbdOptions/Resource/quorum: majority'
[ "$(echo "$out" | grep -c 'helm.sh/resource-policy: keep')" = 9 ]
! echo "$out" | grep -q 'kind: CustomResourceDefinition'
! echo "$out" | grep -q 'installCRDs'

out=$(helm template t . $ns $lab)
echo "$out" | grep -q 'fileThinPool:'
echo "$out" | grep -q 'autoPlace: "1"'
! echo "$out" | grep -q 'name: w8s-rwx'
echo "$out" | grep -q 'enabled: false'

out=$(helm template t . $ns --set storageClasses.rwoSingle.enabled=true,storageClasses.default=w8s-rwo-1)
echo "$out" | grep -q 'allowRemoteVolumeAccess: "false"'
[ "$(echo "$out" | grep -c 'is-default-class: "true"')" = 1 ]
[ "$(helm template t . $ns --set storageClasses.default= | grep -c 'is-default-class')" = 0 ]

refuses() { if helm template t . "$@" >/dev/null 2>&1; then echo "should have failed: $*" >&2; exit 1; fi; }
refuses -n default
refuses -n kube-system
refuses $ns --set storage.type=ceph
refuses $ns --set storage.devices={nvme1n1}
refuses $ns --set storage.type=file-thin,storage.fileThin.directory=/opt/pool
refuses $ns --set replicas=0
refuses $ns --set replicas=1
refuses $ns --set storageClasses.fsType=btrfs
refuses $ns --set storageClasses.default=w8s-rwo-1
refuses $ns --set storageClasses.rwo.enabled=false
refuses $ns --set storage.poolName=bad/name

echo ok
