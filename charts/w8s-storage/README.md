# w8s-storage

Storage for **w8s On-prem**: Piraeus Datastore (LINSTOR and DRBD) at
pinned versions, hyperconverged on the servers' own NVMe, on Talos Linux.
There are no storage nodes: every server can hold disks, and the cluster
grows by adding disks or servers. Out of the box it gives replicated
block volumes (`w8s-rwo`) and ReadWriteMany (`w8s-rwx`) through LINSTOR
CSI's highly available NFS exports.

## Who installs it

**A cluster admin.** It brings an operator, four CRDs, cluster roles, a
validating webhook and privileged pods on every node that mount host
devices. An ordinary w8s app install refuses all of that. Today the only
way to install it is with `helm install`, as a cluster admin. A w8s
catalog entry would need an off-by-default capability switch in the
agent, like `capabilities.apps.vmPlatform`. That switch is not built
yet (see "Not done here").

## Install

1. **Talos machine config, on every node that runs Piraeus** (next
   section). Satellites crash-loop without it.
2. **A namespace that allows privileged pods.** Every Piraeus pod runs in
   the release namespace, and Talos enforces Pod Security `baseline` by
   default. The render fails if the namespace exists without the label
   (`checkPodSecurity`).

   ```sh
   kubectl create namespace piraeus-datastore
   kubectl label namespace piraeus-datastore pod-security.kubernetes.io/enforce=privileged
   ```

   Do not use `helm install --create-namespace` instead. Helm creates that
   namespace without the label, after the check has already passed.

3. **The chart**, naming the empty NVMe devices of the storage nodes:

   ```sh
   helm install storage oci://oci.w8s.cloud/charts/w8s-storage --version 0.1.0 \
     -n piraeus-datastore --set 'storage.devices={/dev/nvme1n1}'
   kubectl wait linstorcluster/linstorcluster --for=condition=Available --timeout=15m
   ```

A lab on one node, with no spare disk, using sparse files on the
EPHEMERAL partition, one copy and no RWX:

```sh
helm install storage oci://oci.w8s.cloud/charts/w8s-storage --version 0.1.0 -n piraeus-datastore \
  --set storage.type=file-thin,replicas=1,storageClasses.rwx.enabled=false
```

Install it with Helm itself: `helm`, or a controller that runs Helm, such
as Flux's helm-controller. Do not use `helm template | kubectl apply`. The
chart reads back what it generated once (the API TLS keys, through
`lookup`), and a plain template run would make new keys every time.

## Talos machine config

The chart cannot change a machine config. Do these two things on every
node that runs Piraeus, before you install:

- **The `siderolabs/drbd` system extension**, in the installer image from
  [factory.talos.dev](https://factory.talos.dev). It must match the node's
  Talos version, so it is upgraded with Talos.
- **Kernel modules and their parameters.** This is the Piraeus Talos
  guide's list, with the optional modules this chart uses turned on:

  ```yaml
  machine:
    kernel:
      modules:
        - name: drbd
          parameters:
            - usermode_helper=disabled   # required by the Piraeus Talos guide
        - name: drbd_transport_tcp
        - name: dm-thin-pool             # LVM_THIN pools (storage.type=lvm-thin)
        - name: dm-snapshot              # Piraeus guide: snapshots on LVM pools
  ```

  `talosctl patch mc --patch @drbd.yaml` on each node. Then check:
  - `talosctl read /proc/modules` lists `drbd` and `drbd_transport_tcp`;
  - `talosctl read /sys/module/drbd/parameters/usermode_helper` says
    `disabled`.

  The chart removes the operator's module loader, so the satellite can
  load no module itself. A module that is missing silently disables its
  LINSTOR layer on that node (Piraeus `docs/how-to/drbd-loader.md`). The
  `file-thin` lab pool also uses loop devices. We assume Talos's kernel
  has them built in; this was not checked here.

- **Firewall.** Satellites use the host network (`satellite.hostNetwork`).
  If the Talos ingress firewall (`NetworkRuleConfig`) is on, allow TCP
  3366 (satellite) and 7000–7999 (DRBD) between the nodes.

## What it installs

| Part | Version | What | Where |
|---|---|---|---|
| Piraeus Operator chart (dependency) | 2.12.1 (2026-10-28, newest stable) | the operator; its CRDs come from this chart's `crds/` | release namespace |
| LINSTOR controller and satellites | 1.35.3 | placement and orchestration; one satellite DaemonSet per node | release namespace |
| LINSTOR CSI | 1.13.2 | CSI controller, CSI node and the NFS server image | release namespace |
| DRBD Reactor | 1.12.0 | promotes and moves NFS exports; DRBD metrics | in the satellite and NFS server pods |
| HA controller, affinity controller | 1.3.4, 1.5.0 | faster pod failover when storage fails; PV affinity in step with LINSTOR | release namespace |
| DRBD kernel module | the version in the Talos extension (9.3.5 on Talos 1.13 and 1.14) | replication | the host |
| `LinstorCluster` `linstorcluster` | | nodes, API TLS, resources, NFS server on/off | cluster-scoped |
| `LinstorSatelliteConfiguration` `w8s-storage-satellites` | | the Piraeus Talos guide's changes, host network, resources | cluster-scoped |
| `LinstorSatelliteConfiguration` `w8s-storage-pool` | | the storage pool on `storage.nodeSelector` nodes | cluster-scoped |
| StorageClasses `w8s-rwo`, `w8s-rwx`, (`w8s-rwo-1`) | | below | cluster-scoped |
| `VolumeSnapshotClass` `w8s-snapshot` | | only if the cluster serves `snapshot.storage.k8s.io/v1` | cluster-scoped |
| Secrets `w8s-storage-linstor-api-{ca,tls}`, `-client-tls` | | the LINSTOR API's CA and certificates, generated once | release namespace |

The operator pins every component image by tag in its image ConfigMap
(`quay.io/piraeusdatastore/...` and `registry.k8s.io/sig-storage/...`).
The chart pins the operator chart and the operator image
(`quay.io/piraeusdatastore/piraeus-operator:v2.12.1`). The images are
pinned by tag, not by digest. Piraeus signs them with cosign.

### StorageClasses

| Class | Parameters | Use |
|---|---|---|
| `w8s-rwo` (default) | `autoPlace: "2"` (`replicas`), `WaitForFirstConsumer`, expansion on | Replicated block for ordinary RWO claims. If a replica is on the pod's node, reads are local; otherwise the volume is attached diskless over DRBD. |
| `w8s-rwx` | as above, plus `DrbdOptions/Resource/quorum: majority` | Claims with `accessModes: [ReadWriteMany]` become an NFS export (next section). HA needs `replicas` ≥ 2 and 3 or more nodes. The render refuses RWX with one replica. |
| `w8s-rwo-1` (off) | `autoPlace: "1"`, `allowRemoteVolumeAccess: "false"` | For workloads that replicate themselves. The pod is pinned to the node that holds its one copy. |

With 2 replicas, LINSTOR adds a diskless tiebreaker on a third node so
that DRBD keeps quorum. That is why a 3-node cluster survives one node
with 2 copies.

### Values

| Value | Default | |
|---|---|---|
| `talos` | `true` | Apply the Piraeus Talos guide's satellite changes. |
| `checkPodSecurity` | `true` | Fail if the namespace is not `privileged`. |
| `nodeSelector`, `tolerations` | `{}`, `[]` | Where Piraeus runs. A node outside it cannot mount w8s volumes. The default is every node without a `NoSchedule` taint: all workers, plus the control planes when they schedule workloads. |
| `storage.nodeSelector` | `{}` | Which of those nodes hold data. The rest run diskless. |
| `storage.type` | `lvm-thin` | `lvm-thin` (production) or `file-thin` (lab). |
| `storage.devices` | `[]` | Raw devices for the thin pool. LINSTOR runs `pvcreate` on them. If empty, the pool registers once a VG `linstor_<poolName>` with thin LV `<poolName>` exists. |
| `storage.poolName` | `w8s` | The LINSTOR storage pool name. |
| `storage.fileThin.directory` | `/var/lib/linstor-pools/w8s` | The file-thin directory. It must be under `/var`. |
| `replicas` | `2` | Copies for `w8s-rwo` and `w8s-rwx`. |
| `storageClasses.default` | `w8s-rwo` | The default class, or `""`. |
| `storageClasses.{rwo,rwx,rwoSingle}.{enabled,name}` | on, on, off | `rwx.enabled=false` also removes the NFS server DaemonSet. |
| `storageClasses.fsType`, `.reclaimPolicy` | `ext4`, `Delete` | |
| `snapshotClass.{enabled,name,default}` | `true`, `w8s-snapshot`, `true` | |
| `apiTLS.enabled` | `true` | HTTPS and client certificates on the LINSTOR API. |
| `satellite.hostNetwork` | `true` | DRBD on the host network (below). |
| `resources.*` | see `values.yaml` | Per component, keyed by container name. |
| `piraeus.*` | | Passed to the operator chart. `webhook.failurePolicy: Ignore` (below). |

## Decisions in this chart, and why

Decided by Daniel on 2026-12-30:
- Satellites use the host network (`satellite.hostNetwork: true`).
- `w8s-rwo` is the default class, and `w8s-rwo-1` is off by default.
- Every node that runs Piraeus holds storage. There is no storage node
  label (`storage.nodeSelector: {}`).

- **One chart and one release.** The Piraeus docs install the operator
  chart and a separate `linstor-cluster` chart. Here they are one release,
  which needs two things:
  1. The CRDs live in `crds/`, so Helm creates them before the
     `LinstorCluster`.
  2. The operator's webhook is set to `failurePolicy: Ignore`. That
     webhook validates every StorageClass in the cluster, and upstream's
     `Fail` would reject this chart's own `LinstorCluster` and
     StorageClasses while the operator is still starting. It would also
     block every StorageClass change in the cluster whenever the operator
     is down. With `Ignore`, validation still runs whenever the operator
     answers.
- **Satellites on the host network.** Piraeus's own guide says DRBD on
  the pod network "will temporarily disrupt replication when the LINSTOR
  Satellite Pod is restarted", and that the host network "might also
  offer better performance". A satellite pod is replaced on every
  operator upgrade, so the default here is the host network.
  - The cost is that the pod-network NetworkPolicy no longer protects the
    satellite. Use the Talos firewall instead.
  - Switching back to the pod network later needs a reboot of every node
    (Piraeus `docs/how-to/drbd-host-networking.md`).
- **API TLS generated once.** Without it, any pod that reaches
  `linstor-controller:3370` can create and delete volumes. The chart
  generates the CA and certificates on the first install with `genCA` and
  stores them in Secrets.
  - Later renders read them back with `lookup`, and they are never
    rendered from values.
  - The Secrets have `helm.sh/resource-policy: keep`.
  - They are valid for ten years.
  - The scheme is Piraeus's `docs/how-to/api-tls.md`: one CA, one server
    certificate and one client certificate shared by all clients.
- **Satellite-to-controller TLS (`internalTLS`) is not set.** It needs a
  Secret per node, which a chart cannot know in advance. Without
  cert-manager it stays a follow-up. Traffic on 3366 is plain text inside
  the cluster network.
- **Defaults kept from upstream:** satellite deletion policy `Retain`, one
  LINSTOR controller, LINSTOR's auto-tiebreaker and its auto-quorum
  (except `w8s-rwx`, which states `quorum: majority`).

## How RWX works (verified against upstream source)

- **What serves it: NFS-Ganesha (user space), not kernel nfsd.** There is
  one Ganesha instance per RWX volume, started inside the
  `linstor-csi-nfs-server` pod on a node that holds a replica. LINSTOR
  CSI's design chose Ganesha because kernel nfsd keeps one client-tracking
  database per node, so exports could not fail over one by one. Sources:
  [linstor-csi `docs/design/read-write-many.md`](https://github.com/piraeusdatastore/linstor-csi/blob/v1.13.2/docs/design/read-write-many.md)
  and the [NFS server Dockerfile](https://github.com/piraeusdatastore/linstor-csi/blob/v1.13.2/nfs/Dockerfile).
  LINSTOR CSI 1.13 installs Ganesha 9.14 from Debian backports, because
  Ganesha 6.5 broke Linux 6.19+ clients
  ([CHANGELOG 1.13.0](https://github.com/piraeusdatastore/linstor-csi/blob/v1.13.2/CHANGELOG.md)).
- **Protocol: NFSv4 only.** It uses a single port and no helper daemons.
- **Failover.** Each volume gets a second DRBD volume for Ganesha's
  client-recovery state, and a DRBD Reactor *promoter* configuration.
  When the primary node fails:
  1. Reactor on a surviving replica (one with quorum) promotes DRBD.
  2. It mounts the data and recovery volumes and starts Ganesha.
  3. It points the `linstor-csi-nfs` Service's EndpointSlice at itself.
  4. Clients reconnect to the same Service IP and reclaim their locks.
- **What it needs:**
  - The CSI node runs with `hostNetwork: true` (since Operator 2.10.0),
    "so RWX mounts use a stable IP when connecting to NFS"
    ([operator CHANGELOG 2.10.0](https://github.com/piraeusdatastore/piraeus-operator/blob/v2.12.1/CHANGELOG.md)).
  - The NFS server is a privileged DaemonSet with systemd as PID 1.
  - Quorum, so 2 or more replicas and 3 or more nodes for real HA.
  - A diskful replica in the cluster. Diskless-only nodes cannot serve
    an export ([piraeus-operator#1049](https://github.com/piraeusdatastore/piraeus-operator/issues/1049)).
  - It came in Operator 2.10.0 and LINSTOR CSI 1.10.0.
- **On Talos with the DRBD extension:** a user reports RWX working on
  Talos 1.13.0 (kernel 6.18), DRBD 9.3.1, Operator 2.10.5
  ([piraeus-operator#906](https://github.com/piraeusdatastore/piraeus-operator/issues/906)).
  - Their failures were resources with one replica, or with `quorum off`.
    That is why `w8s-rwx` refuses one replica and states
    `quorum: majority`.
  - The Talos kernels of 1.11 to 1.13 have the NFSv4.0, 4.1 and 4.2
    client built in (`CONFIG_NFS_V4*=y` in siderolabs/pkgs).
  - The Piraeus Talos guide itself does not mention RWX. We have not run
    it on Talos ourselves.
- **Known risks:**
  - [cilium#48420](https://github.com/cilium/cilium/issues/48420) (open,
    2026-09): on Talos 1.13.9 with Cilium 1.20.x, socket-LB can attach to
    a dying cgroup. hostNetwork pods then silently time out on ClusterIPs,
    which breaks RWX mounts.
  - [piraeus-operator#705](https://github.com/piraeusdatastore/piraeus-operator/issues/705):
    Cilium cluster-scope IPAM with encryption broke DRBD quorum on Talos
    (workaround `ipam.mode=kubernetes`). That issue was with satellites on
    the pod network; host networking keeps DRBD off the Cilium datapath.

## Versions

- **Kubernetes 1.30 or newer.** Operator 2.12.0 raised the minimum to
  v1.30 (`kubeVersion` in `Chart.yaml`).
- **Talos 1.13 or newer is recommended.** It is the first release with
  DRBD 9.3 in its extension (9.3.5), and the oldest that Sidero still
  supports.

  | Talos | Kubernetes | DRBD extension | Kernel |
  |---|---|---|---|
  | 1.11 | 1.29–1.34 | 9.2.16 | 6.12 |
  | 1.12 | 1.30–1.35 | 9.2.16 | 6.18 |
  | 1.13 | 1.31–1.36 | 9.3.5 | 6.18 |
  | 1.14 | 1.32–1.37 | 9.3.5 | 6.18 |

  Talos 1.11 and 1.12 can technically run it with Kubernetes ≥ 1.30 and
  DRBD 9.2, but they are out of community support.
  Sources: siderolabs/docs support matrices and the siderolabs/pkgs
  Pkgfile on each release branch.
- **Future Talos kernels (7.x) are Linux 6.19+ clients.** They need
  Ganesha ≥ 9, which LINSTOR CSI 1.13 ships.

## What it costs per node

The figures below are the **requests and limits this chart sets**, not
measurements. Upstream sets no requests or limits on any component,
and **nobody has published measured figures** for LINSTOR, CSI or NFS
server pods. The benchmark plan below records `kubectl top` during each
run to replace these with real numbers.

| Per node (DaemonSets) | CPU request | Memory request | Memory limit |
|---|---|---|---|
| satellite (`linstor-satellite` JVM, `drbd-reactor`) | 55m | 272Mi | 832Mi |
| CSI node (driver, registrar, liveness probe) | 20m | 64Mi | 384Mi |
| HA controller | 5m | 24Mi | 128Mi |
| NFS server (systemd, Reactor, one Ganesha per active RWX volume) | 20m | 96Mi | 1Gi |
| **Total per node** | **100m** | **456Mi** | **~2.3Gi** |

| Once per cluster | CPU request | Memory request | Memory limit |
|---|---|---|---|
| LINSTOR controller (JVM) | 50m | 384Mi | 1Gi |
| CSI controller (driver and 5 sidecars) | 35m | 144Mi | 832Mi |
| affinity controller | 5m | 32Mi | 128Mi |
| operator | 20m | 64Mi | 256Mi |
| **Total** | **110m** | **624Mi** | **~2.2Gi** |

- **No CPU limits anywhere.** The data path (DRBD) is in the kernel and
  is accounted to no pod, and throttling LINSTOR's JVMs only slows
  recovery.
- **No hugepages and no dedicated cores.** Compare that with the
  requirements in the next section.
- The NFS server's memory grows with the number and activity of RWX
  volumes. Raise `resources.nfsServer` for many busy RWX volumes.
- The memory limits are deliberately loose. A JVM killed for memory
  takes LINSTOR's control path with it. Tighten them only after
  measuring.

## How it compares

Every published benchmark below is either vendor-run or old, and none of
them tests our setup (Talos, DRBD 9.3, LINSTOR CSI NFS). **We do not
claim Piraeus is faster than anything here.** Our own numbers come from
the benchmark plan below.

### RWO: latency, IOPS and CPU/memory cost

| | Data path | Documented resource needs | Published performance |
|---|---|---|---|
| **Piraeus (DRBD)** | in-kernel block replication; local reads when a replica is local | none documented upstream; this chart's requests: 100m CPU, ~0.5Gi per node | A Flant benchmark, published about 2022 (old, independent, later reposted by LINBIT): local DRBD gave the best reads and lowest latency, Ceph used noticeably more CPU and RAM, and Mayastor led on random writes ([palark.com](https://palark.com/blog/kubernetes-storage-performance-linstor-ceph-mayastor-vitastor/); our numbers come from search excerpts, not the tables). No recent independent Piraeus benchmark found. |
| **Longhorn V1** | user-space engine per volume, exported over iSCSI | no fixed reservation | Vendor kbench page, last edited 2026-11, run on OCI DenseIO.E5 with 3 nodes ([wiki](https://github.com/longhorn/longhorn/wiki/Performance-Benchmark)). Its local-path baseline: 1468k read / 686k write IOPS. The V1/V2 numbers are only in images, which we did not read. An independent FORTH paper (arXiv 2502.14419, Feb 2025) reports the default engine capped near 50–60K IOPS on a 400K-IOPS device (from search excerpts). |
| **Longhorn V2 (SPDK)** | SPDK, polled | "uses 1 CPU core… 100% of a dedicated CPU core" per node, plus 2 GiB of hugepages, kernel ≥ 5.19 ([docs 1.11](https://github.com/longhorn/website/blob/master/content/docs/1.11.4/v2-data-engine/quick-start.md)). Still a **Technical Preview**. | SUSE says "up to 10× V1 in certain scenarios" (vendor, KubeCon EU 2026, search excerpt). |
| **OpenEBS Mayastor** | SPDK, NVMe-oF/TCP | "two CPU cores… for exclusive use", 1 GiB RAM, at least 2 GiB of hugepages per io-engine node ([prerequisites](https://github.com/openebs/website/blob/main/docs/main/quickstart-guide/prerequisites.md)) | MayaData/Intel, 2020, Optane (vendor, old): within 1–5.6% of the raw device (search excerpt). No recent independent replicated benchmark found. |
| **Rook-Ceph RBD** | user-space OSDs, librbd/krbd | "4 minimum, 6 recommended" cores per NVMe OSD, and `osd_memory_target` 4 GiB per OSD, plus MON/MGR ([Ceph hardware docs](https://github.com/ceph/ceph/blob/main/doc/start/hardware-cpu-memory.rst)) | Ceph Reef RBD, 2023, project-run on 10 nodes and 60 NVMe: about 800K random-write IOPS, sub-0.5 ms 4K sync-write latency, "nearly 11 cores per OSD" in random-write tests ([ceph.io](https://ceph.io/en/news/blog/2023/reef-freeze-rbd-performance/); search excerpt). |

**What the sources support:**
- **Cost per node is the clearest difference, and it is documented.**
  DRBD needs no dedicated cores and no hugepages. Longhorn V2 and
  Mayastor reserve 1–2 polling cores and 2 GiB of hugepages on every
  node. Ceph wants 4–6 cores and 4 GiB per NVMe OSD.
- **On latency, the only multi-system comparison that includes LINSTOR
  is from about 2022.** It favours DRBD for reads and latency, and SPDK
  for random writes.
- **DRBD replication with protocol C (synchronous)** adds a network round
  trip and a remote write to every write. No current, documented figure
  for that overhead exists; the benchmark plan measures it.

### RWX

| | How | Scale |
|---|---|---|
| **Piraeus** | One NFS-Ganesha per volume, on one replica node, failed over by DRBD Reactor | **One server per volume.** A volume's throughput is capped by one node and one user-space process, and clients go through NFS on top of DRBD. Failover means promoting DRBD, starting Ganesha, and clients reclaiming locks within NFSv4's grace period. |
| **Longhorn** | One `share-manager` pod per volume, also NFS-Ganesha (NFSv4.1) | The same shape as Piraeus. Documented failover: a 90 s grace period, 30 s with fast failover ([rwx-volumes](https://github.com/longhorn/website/blob/master/content/docs/1.11.4/nodes-and-volumes/volumes/rwx-volumes.md)). |
| **Mayastor** | No RWX of its own | Needs an NFS layer on top. |
| **CephFS** | Clients talk to the MDS for metadata, and directly to every OSD for data | **Scales out:** data bandwidth grows with OSDs, and metadata can use several active MDS. It costs at least one MDS (CPU-heavy, `mds_cache_memory_limit` 4 GiB by default) plus the OSDs. No current CephFS RWX benchmark was found. |

**Ganesha's user-space overhead.** We found no current, documented
measurement. One 2019 gist (setup undocumented, DRBD-backed, 4k randrw at
QD64) shows Ganesha and kernel nfsd close, and both at roughly 43–58% of
local
([gist](https://gist.github.com/kvaps/8c2831ca15cf161a11e62cc4276793f7)).
A 2018 ganesha-devel thread reports Ganesha far behind knfsd. Treat both
as anecdote.

**Verdict for RWX:** Piraeus RWX suits what RWX is mostly used for here:
shared configuration, uploads, CI caches, and moderate shared data that
must survive a node. It is the same architecture as Longhorn's. For
many clients writing heavily to one shared volume, CephFS's scale-out is
the better architecture, at several times the per-node cost.

## Benchmark plan (3-node Talos cluster)

**Nothing below has been run yet.** Run it on the target hardware before
any performance claim goes into sales material.

**Setup**
- 3 Talos nodes with identical NVMe, this chart at its defaults
  (`replicas: 2`, host network) and Cilium as in production.
- A fio pod pinned with `nodeName`.
- Run every job 3 times and report the median, with p99 latency.
- While each job runs, record `kubectl top pod -n piraeus-datastore` and
  the node CPU.

```ini
; w8s.fio: run as  fio --directory=<mount> --size=20G --runtime=120 --time_based --ramp_time=10 w8s.fio
[global]
ioengine=libaio
direct=1
group_reporting=1
[randread-4k-qd1]
rw=randread
bs=4k
iodepth=1
stonewall
[randwrite-4k-qd1]
rw=randwrite
bs=4k
iodepth=1
stonewall
[randread-4k-qd32]
rw=randread
bs=4k
iodepth=32
numjobs=4
stonewall
[randwrite-4k-qd32]
rw=randwrite
bs=4k
iodepth=32
numjobs=4
stonewall
[seqread-1m]
rw=read
bs=1m
iodepth=16
stonewall
[seqwrite-1m]
rw=write
bs=1m
iodepth=16
stonewall
```

For an NFS mount (RWX), use `ioengine=psync` and drop `direct=1`, or
record that direct I/O was used. [kbench](https://github.com/yasker/kbench)
runs comparable jobs, if you want results comparable with Longhorn's
published ones.

| # | Target | What it shows |
|---|---|---|
| 1 | **Baseline:** the same NVMe model, an LV on a spare device on one node (`hostPath`, or a `w8s-rwo-1` volume on its own node) | the hardware's ceiling |
| 2 | `w8s-rwo`, pod on a node **with** a replica | local reads, replicated writes: the DRBD cost |
| 3 | `w8s-rwo`, pod on the **diskless** third node | every I/O over the network |
| 4 | `w8s-rwo-1`, pod on its node | LINSTOR with no replication, compared with 1 |
| 5 | `w8s-rwx`, **1 client** on a node without the export | NFS on top of DRBD |
| 6 | `w8s-rwx`, **3 clients**, one per node, at the same time, each in its own directory | the single-server ceiling; report the aggregate |

**Node power-off test**
1. Start a `w8s-rwo` writer, and a `w8s-rwx` writer with 3 clients. Each
   writes timestamped records with `fsync`.
2. Find the node with the RWO pod and the node serving the NFS export.
   Use `linstor resource list` and the `linstor-csi-nfs` EndpointSlice.
3. Cut that node's power (BMC), not a graceful shutdown.
4. Measure:
   - the time until the RWO pod runs on another node and writes again
     (HA controller and kubelet eviction);
   - the time until RWX clients write again (Reactor promotion, Ganesha
     start, NFSv4 grace period);
   - records lost or duplicated (expected: none with protocol C and
     `fsync`);
   - DRBD state and resync time after the node comes back.
5. Repeat with the satellite pod deleted on a node without powering it
   off. With host networking, I/O should not stall.

## Sources

| What | Source |
|---|---|
| Operator chart 2.12.1 | `oci://ghcr.io/piraeusdatastore/piraeus-operator/piraeus:2.12.1`, OCI manifest `sha256:420dc18bd57faed1f10ac2ec5f1fb88399b8b4753e4ff0f3cb157090276a4e4c`, chart layer `sha256:26ab8f84c795c04738aeea48fef236b747ba721a5a3f2254581ed129d324b9f4`; source tag [v2.12.1](https://github.com/piraeusdatastore/piraeus-operator/tree/v2.12.1) |
| Talos changes, kernel modules | [docs/how-to/talos.md](https://github.com/piraeusdatastore/piraeus-operator/blob/v2.12.1/docs/how-to/talos.md) (https://piraeus.io/docs/v2/how-to/talos/), [drbd-loader.md](https://github.com/piraeusdatastore/piraeus-operator/blob/v2.12.1/docs/how-to/drbd-loader.md) |
| Component images and versions | the chart's `templates/config.yaml` and [CHANGELOG](https://github.com/piraeusdatastore/piraeus-operator/blob/v2.12.1/CHANGELOG.md) |
| Storage pools, LinstorCluster fields | [reference/](https://github.com/piraeusdatastore/piraeus-operator/tree/v2.12.1/docs/reference) |
| API TLS | [docs/how-to/api-tls.md](https://github.com/piraeusdatastore/piraeus-operator/blob/v2.12.1/docs/how-to/api-tls.md) |
| Host networking | [docs/how-to/drbd-host-networking.md](https://github.com/piraeusdatastore/piraeus-operator/blob/v2.12.1/docs/how-to/drbd-host-networking.md) |
| RWX design | linstor-csi [v1.13.2](https://github.com/piraeusdatastore/linstor-csi/tree/v1.13.2) `docs/design/read-write-many.md`, `nfs/` |

`crds/` holds the four CRDs of the operator chart's `templates/crds.yaml`,
cut byte for byte. `test/check.sh` compares them with the dependency.

## Upgrades

Helm installs `crds/` once and never upgrades it. A chart version with a
new operator first needs its CRDs applied:

```sh
kubectl apply --server-side -f crds/
helm upgrade storage ... -n piraeus-datastore
```

Upgrade DRBD by upgrading Talos, one node at a time. The extension
follows the Talos version. Let DRBD resync before you move to the next
node (`linstor resource list` shows all `UpToDate`).

## Uninstall

`helm uninstall` leaves these objects (`helm.sh/resource-policy: keep`),
and Helm never deletes `crds/`:
- the `LinstorCluster` and both `LinstorSatelliteConfiguration`s;
- the Talos LVM ConfigMap;
- the StorageClasses;
- the API TLS Secrets.

So an uninstall cannot take running volumes with it. To remove storage
from the cluster:

1. Delete every PVC of the w8s classes, and wait until
   `linstor resource-definition list` is empty.
2. Delete `linstorcluster/linstorcluster` and both satellite
   configurations. The operator removes LINSTOR.
3. `helm uninstall storage -n piraeus-datastore`.
4. Delete the StorageClasses, the Secrets and ConfigMap left in the
   namespace, the CRDs `*.piraeus.io`, and LINSTOR's own
   `*.internal.linstor.linbit.com`.
5. On each node, the `linstor_w8s` VG remains on the devices. Wipe it
   before you reuse them.

## What the installer must be allowed

- **Cluster-scoped:** CRDs, ClusterRole and ClusterRoleBinding, the
  ValidatingWebhookConfiguration, `LinstorCluster`,
  `LinstorSatelliteConfiguration`, StorageClass and VolumeSnapshotClass.
- **In the release namespace:** Deployment, ServiceAccount, Role,
  RoleBinding, Service, ConfigMap and Secret.
- **Indirectly, through the operator:** privileged DaemonSets with host
  devices, the host network and `hostIPC`.

Binding the operator's ClusterRole means the installer must hold those
rights itself. In practice that is a cluster admin.

## Not tested

- **No install on any cluster.** DRBD cannot run in kind or in a
  container, and no Talos cluster was available. What passes is
  `test/check.sh`:
  - the dependency pin and Chart.lock;
  - the CRDs byte for byte;
  - `helm lint`;
  - renders of the default, lab, snapshot and non-Talos variants;
  - every refused value.
- **The API TLS certificates** were checked offline only. `openssl
  verify` against the generated CA passes, and the SANs and key usage
  are right. The controller has not been seen accepting them.
- **RWX, failover, the Talos changes on this operator version, host
  networking with Cilium, and every performance figure** are untested.
  The benchmark plan above is the test.
- **Upgrades from one chart version to the next.** There is only one
  version.

## Not done here

- **A capability switch in the w8s agent** (in `w3t-se/w8s`), off by
  default, like `capabilities.apps.vmPlatform`. Without it the w8s
  catalog cannot install this chart.
- **A reference-architecture entry** in `w8s-cloud/reference-architectures`.
- **S3 object storage** (Garage or SeaweedFS), the hub cluster's own
  storage, and satellite `internalTLS`.
