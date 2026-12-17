# w8s charts

The Helm charts behind [w8s.cloud](https://w8s.cloud), published to
`oci://oci.w8s.cloud/charts`.

| Chart | What it is |
|---|---|
| [`w8s-agent`](charts/w8s-agent) | What you install in a cluster to connect it to w8s: the agent, its relay, a NATS leaf, Envoy Gateway and an OpenTelemetry Collector. |
| [`couchdb-replicated`](charts/couchdb-replicated) | A CouchDB per cluster, replicating between clusters over w8s exported Services, with a small app in front. The *CouchDB* reference architecture. |
| [`private-inference`](charts/private-inference) | An LLM on the GPUs of one cluster, used by name from all the others over exported Services. The *Inference* reference architecture. |
| [`w8s-vm-platform`](charts/w8s-vm-platform) | KubeVirt and CDI at pinned versions, optionally Multus and a lab StorageClass, for the VMs that cannot move to containers yet. Installed by a cluster admin. The *VMs on Kubernetes* reference architecture. |
| [`w8s-vm-import`](charts/w8s-vm-import) | One VM from vSphere (or an exported disk) into KubeVirt with CDI: its disks and a VirtualMachine. The *Move VMs from vSphere* reference architecture. |

Install the agent with the command the w8s app shows under **Clusters →
Connect a cluster**, or see the [documentation](https://docs.w8s.cloud).
The reference architectures that deploy the other two are in
[w8s-cloud/reference-architectures](https://github.com/w8s-cloud/reference-architectures).

## The vetted chart catalog

The Apps page also offers upstream charts as they come, at a version
somebody checked: one file per chart in [`catalog/`](catalog), built into
[`vetted/`](vetted) by `tools/import_charts.py`. To propose a chart, add a
file to `catalog/` in a pull request; [`catalog/README.md`](catalog/README.md)
says what a chart needs.

## Licence

Apache-2.0 (`LICENSE`). Each chart's dependencies keep their own licences.
