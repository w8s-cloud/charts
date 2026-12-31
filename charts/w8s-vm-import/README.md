# w8s-vm-import

Reference flow: bring one virtual machine into KubeVirt, from vSphere or
from an exported disk image, using CDI. There is no migration operator. The
*Move VMs from vSphere* reference architecture.

This is the second path. The first is to move the software off the VM
(see *Move an app off a VM* in the w8s docs). Use this chart for a VM that
cannot move yet, and give it an exit date.

## Why not Forklift

Forklift (upstream of Red Hat's Migration Toolkit for Virtualization)
moves VMs in bulk and warm. Off OpenShift, though, it installs only
through OLM, and its images carry rolling tags. Adding OLM means adding a
second operator manager to every cluster. For a VM at a time, CDI does
the copy itself. CDI is already part of `w8s-vm-platform`, so this chart
adds nothing to the cluster beyond the VM.

What you give up compared with Forklift:

- **Warm migration.** The VM is off for the whole copy.
- **Guest conversion.** virt-v2v installs virtio drivers and removes VMware
  Tools. This chart does neither. That is why it defaults to SATA disks and
  an e1000e NIC, which a VMware guest boots with as it is.
- **Bulk plans.** One release per VM.

When a customer needs warm, bulk moves, Forklift belongs in their spike.
It is installed by them or by us, outside w8s.

## Before you start

**On the cluster**

- `w8s-vm-platform` (KubeVirt and CDI), and a default StorageClass with
  room for the VM's disks.
- From w8s: the cluster's agent installed with `capabilities.apps.vms=true`
  (agent 0.46.14 or later), or the install fails on the VM's kinds.

**What the cluster must reach** (all outbound; nothing comes in)

| Source | From | To | Port |
|---|---|---|---|
| vddk | CDI's importer pods | vCenter | 443 |
| vddk | CDI's importer pods | every ESXi host holding the VM's disks | 902 (VDDK reads the disk from the host, not through vCenter) |
| vddk | the nodes | the registry holding your VDDK image | 443 |
| http | CDI's importer pods | the server holding the exported image | 443 |

A NetworkPolicy or egress firewall in front of the namespace has to let
these through. Copying is as fast as the slowest of them: plan for the
size of the disks, not of the data on them.

**Where to find each value** (vddk)

| Value | Where |
|---|---|
| `vddk.uuid` | The VM's BIOS UUID: PowerCLI `(Get-VM name).ExtensionData.Config.Uuid`, or RVTools' *VM UUID* column. Not the instance UUID. |
| `vddk.thumbprint` | `openssl s_client -connect <vcenter>:443 </dev/null 2>/dev/null \| openssl x509 -noout -fingerprint -sha1`, the part after `=`. |
| `disks[].backingFile` | The VM's *Edit settings* → hard disk → *Disk File*, or RVTools' *vDisk* tab, *Path*: `[datastore1] journal/journal.vmdk`. |
| `disks[].size` | The disk's provisioned size, rounded up to whole Gi. |
| `firmware` | *Edit settings* → *VM Options* → *Boot Options* → *Firmware*. |
| `macAddress` | *Edit settings* → network adapter → *MAC Address*, if a licence or DHCP reservation needs it. |

**The vCenter credentials** are a Secret in the VM's namespace, created
before the install, never a value (values are kept in the deployment's
record). A read-only role on the VM is enough, plus *Virtual machine →
Provisioning → Allow disk access* and *Allow read-only disk access*.

```sh
kubectl -n journal create secret generic vcenter-readonly \
  --from-literal=accessKeyId='svc-import@vsphere.local' \
  --from-literal=secretKey='...'
```

w8s will take these in the deploy form instead and create the Secret
itself; until it does, this is the one step outside w8s.

`values.schema.json` checks the values before anything is installed: a
missing disk, a vddk value left empty or a disk without its path or URL
stops the install with the field named.

## Steps

1. Install `w8s-vm-platform` on the cluster.
2. Power the VM off in vSphere. Keep it: it is the way back.
3. Choose a source:
   - **vddk**: CDI reads each disk straight from vCenter. You need a
     read-only vCenter account in a Secret (keys `accessKeyId` and
     `secretKey`), vCenter's certificate thumbprint, and an image with
     VMware's VDDK in it. You build that image yourself; VMware's licence
     does not let us ship it.
   - **http**: export the disks, convert them to qcow2 with
     `qemu-img convert -O qcow2`, and serve them over HTTPS.
4. Install one release per VM, with its disks listed boot disk first:

   ```yaml
   # journal.values.yaml
   source: vddk
   vddk:
     url: https://vcenter.example.com/sdk
     uuid: 4214d1a5-...
     thumbprint: "AA:BB:..."
     secretName: vcenter-readonly
     initImageURL: registry.example.com/vddk:8.0.3
   disks:
     - name: root
       size: 40Gi
       backingFile: "[datastore1] journal/journal.vmdk"
   ports:
     - name: http
       port: 80
   ```

   ```sh
   helm install journal oci://oci.w8s.cloud/charts/w8s-vm-import \
     --version 0.1.1 -n journal -f journal.values.yaml
   ```

5. Wait for each DataVolume to reach `Succeeded`, then start the VM:
   `virtctl start journal` (or set `runStrategy: Always`).
6. Publish it like any other Service: an `HTTPRoute` to the Service.

From w8s, this chart installs as an app on a cluster whose agent allows
VMs (`capabilities.apps.vms`). It creates only DataVolumes, a
VirtualMachine and a Service.

## Values

| Value | Default | |
|---|---|---|
| `name` | the release name | the VM's name |
| `source` | `http` | `vddk` or `http` |
| `vddk.url`, `uuid`, `thumbprint`, `secretName`, `initImageURL` | | all required for `vddk` |
| `disks[]` | | `name`, `size`, and `backingFile` (vddk) or `url` (http); boot disk first |
| `storageClassName` | the default | |
| `cpu.cores`, `memory` | `2`, `4Gi` | |
| `firmware` | `bios` | `bios` or `efi`, as in vSphere |
| `diskBus`, `nicModel` | `sata`, `e1000e` | switch to `virtio` once its drivers are in the guest |
| `network` | `pod` | `pod` (masqueraded), or a Multus NetworkAttachmentDefinition to keep the VM's VLAN address |
| `macAddress` | | keep the vSphere MAC, for licences or DHCP reservations |
| `runStrategy` | `Halted` | `Always` starts the VM after import |
| `ports[]` | | a Service in front of the VM (pod network only) |

The DataVolumes carry `helm.sh/resource-policy: keep`: uninstalling the
release removes the VM, not its disks.

## Not verified

The chart has only been rendered and linted (`helm template`, `helm lint`),
not installed. The http source will be tested in the w8s demo's *move a VM*
act. The vddk source needs a real vCenter and has not been tested; nor have
the vCenter privileges and ports listed above, which follow what CDI and
Forklift document for VDDK.
