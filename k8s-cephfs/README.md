# CephFS + Kubernetes lab: CephFS volumes through the ceph-csi driver

Three Oracle Linux 9 VMs form a Ceph cluster (three monitors, two managers, six
OSDs and an active/standby MDS pair) serving a CephFS file system, and a second
three-node `kubeadm` cluster consumes it through the **ceph-csi CephFS driver**.
The driver runs as a controller Deployment, a node-plugin DaemonSet and a set
of Kubernetes sidecars; a StorageClass provisions a CephFS subvolume
dynamically for a `PersistentVolumeClaim`, a second namespace binds a static
`PersistentVolume` to that same subvolume, and both namespaces run a
three-replica `Deployment` mounting the same `ReadWriteMany` volume on every
Kubernetes node.

It is built like the other cluster labs in this repository: everything is
declared in the `Vagrantfile`, and a `./lab` helper sequences the steps that
need more than one node.

```
                        lab network 10.90.1.0/24
  ┌────────────────┐   ┌────────────────┐   ┌────────────────┐
  │     ceph1      │   │     ceph2      │   │     ceph3      │
  │  10.90.1.11    │   │  10.90.1.12    │   │  10.90.1.13    │
  │ MON  MGR       │   │ MON  MGR       │   │ MON            │
  │ MDS  OSD×2     │   │ MDS  OSD×2     │   │      OSD×2     │
  └───────┬────────┘   └───────┬────────┘   └───────┬────────┘
          │ 8 GB + 8 GB        │ 8 GB + 8 GB        │ 8 GB + 8 GB
          └────────────────────┴────────────────────┘
                  CephFS file system "cephfs"
                         │              │
        mon 3300 / MDS / OSDs (cephx)   │
                         │              │
  ┌────────────────┐   ┌─▼──────────────┼─────────────┐   ┌────────────────┐
  │      k8s1      │   │      k8s2      │             │   │      k8s3      │
  │  10.90.1.21    │   │  10.90.1.22    │             │   │  10.90.1.23    │
  │ control plane  │   │     worker     │             │   │     worker     │
  │ CSI controller │   │ CSI node plugin│             │   │ CSI node plugin│
  │ CSI node plugin│   │  (ceph-fuse)   │             │   │  (ceph-fuse)   │
  └────────────────┘   └────────────────┘             └────────────────┘
```

## What gets built

| Component | Implementation |
|-----------|----------------|
| Ceph servers | `ceph1`, `ceph2`, `ceph3`: Oracle Linux 9, 4 GB and 2 vCPU each, one lab interface plus the libvirt management interface, two 8 GB OSD disks each |
| Ceph deployment | `cephadm` (Ceph Squid, 19.2.x) with every daemon in a rootful podman container managed through `ceph orch` |
| Ceph cluster | 3 monitors, 2 managers, 6 OSDs (BlueStore, size 3, `min_size` 2, CRUSH failure domain `host`), active/standby MDS pair |
| CephFS | `cephfs` file system: `cephfs_metadata` + `cephfs_data` pools, plus the `csi` subvolume group the CSI driver provisions into |
| CephX for CSI | `client.csi-cephfs` with the capabilities from the ceph-csi documentation — not an admin user; it may manage and mount subvolumes under `/volumes/csi` only |
| Kubernetes nodes | `k8s1` (control plane, 3 GB, 2 vCPU), `k8s2` and `k8s3` (workers, 2 GB, 2 vCPU) — Oracle Linux 9 |
| Kubernetes | `kubeadm` from `pkgs.k8s.io` (`v1.37` by default), `containerd.io` with the systemd cgroup driver, `kubelet`/`kubectl`, Flannel CNI (pod CIDR `10.244.0.0/16`) |
| CSI driver | ceph-csi v3.18.2 CephFS plugin: controller Deployment in namespace `ceph-csi` (ceph-csi controller + provisioner, attacher, resizer and snapshotter sidecars) and node-plugin DaemonSet on all three nodes (ceph-csi node plugin, registrar, liveness) |
| CSI configuration | ConfigMaps `ceph-csi-config` (fsid as `clusterID`, three monitor addresses, subvolumeGroup `csi`), `ceph-config`, `ceph-csi-encryption-kms-config`; Secret `csi-cephfs-secret`; CSIDriver object `cephfs.csi.ceph.com` |
| StorageClass | `cephfs-sc`: `provisioner: cephfs.csi.ceph.com`, `fsName: cephfs`, `mounter: fuse`, `reclaimPolicy: Delete`, `allowVolumeExpansion: true` |
| Claims | `cephfs-demo/cephfs-data` (2 Gi, `ReadWriteMany`) is dynamically provisioned through StorageClass `cephfs-sc`; `cephfs-app/cephfs-app-data` is a static claim (2 Gi, `ReadWriteMany`, `storageClassName: ""`) bound to static PV `cephfs-app-shared`, whose `rootPath` points at the same CephFS subvolume as the dynamic claim |
| Workloads | `Deployment` `web` in each namespace: three `nginx:alpine` replicas each, required anti-affinity so each lands on its own node, `/usr/share/nginx/html` on the shared CephFS subvolume (files written in one namespace are visible in the other) |
| Time sync | `chronyd` on every node; the VMs share the host clock, so no external NTP is needed for a lab |

Capacity is 6 × 8 GB raw, 16 GB usable with size 3. That is enough to show
subvolume provisioning, replication and recovery on a timescale of seconds.

## Requirements

* KVM (`/dev/kvm`), libvirt, QEMU and Vagrant 2.4+ with `vagrant-libvirt`
  (`vagrant plugin install vagrant-libvirt`; needs `libvirt-dev`, `libxml2-dev`,
  `zlib1g-dev`, `libxslt1-dev` and a compiler to build the plugin).
  Nothing on the host needs **sudo**: this lab has no iSCSI target.
* ~19 GB RAM free (3 × 4 GB for the Ceph servers plus 3 GB + 2 × 2 GB for the
  Kubernetes nodes) and ~60 GB disk for the sparse OSD volumes and the six root
  disks.
* **Internet access from the guests.** The provisioning downloads
  * the `ceph-common`, `cephadm`, `podman` and `lvm2` RPMs from
    `download.ceph.com` (~100 MB per Ceph server),
  * the Ceph container image (`quay.io/ceph/ceph:v19.2.x`, ~490 MB to download,
    ~1.4 GB on disk) on every Ceph server,
  * `containerd.io` from `download.docker.com` and `kubeadm`/`kubelet`/`kubectl`
    from `pkgs.k8s.io` on every Kubernetes node,
  * the Flannel manifest from GitHub (applied on `k8s1`),
  * the Kubernetes control-plane images from `registry.k8s.io`,
  * the ceph-csi images (`quay.io/cephcsi/cephcsi:v3.18.2` and the
    `registry.k8s.io/sig-storage` CSI sidecars) on all three Kubernetes nodes,
  * `nginx:alpine` from Docker Hub.

  No installation media has to be placed in this directory by hand.

`CEPH_K8S_LAB_MINOR` picks another Kubernetes minor release, for example
`CEPH_K8S_LAB_MINOR=v1.36 ./lab up`; use a minor that still has a
`pkgs.k8s.io/core:/stable:/<minor>` repository. Other knobs are
`CEPH_K8S_LAB_BOX`, `CEPH_K8S_LAB_CLUSTER`, `CEPH_K8S_LAB_POD_CIDR`,
`CEPH_K8S_LAB_FLANNEL`, `CEPH_K8S_LAB_FS`, `CEPH_K8S_LAB_CEPH_RELEASE`,
`CEPH_K8S_LAB_CEPH_MIRROR`, `CEPH_K8S_LAB_CEPH_IMAGE`,
`CEPH_K8S_LAB_DASHBOARD_PASSWORD`, `CEPH_K8S_LAB_MEMORY`,
`CEPH_K8S_LAB_CONTROL_MEMORY`, `CEPH_K8S_LAB_WORKER_MEMORY`,
`CEPH_K8S_LAB_CPUS`, `CEPH_K8S_LAB_OSD_DISKS` and `CEPH_K8S_LAB_OSD_DISK_SIZE`.

`download.ceph.com` is slow from some networks. Any mirror of it works:

```bash
CEPH_K8S_LAB_CEPH_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/ceph ./lab up
```

## Quick start

```bash
cd k8s-cephfs
./lab up        # six provisioned VMs (ceph1-3, k8s1-3)
./lab ceph      # Ceph cluster, CephFS, CSI subvolume group and CephX user (~5-25 min)
./lab cluster   # kubeadm init, Flannel, join k8s2 and k8s3 (~5-15 min)
./lab csi       # CephFS CSI driver, ConfigMaps, Secret and StorageClass
./lab storage   # two namespaces sharing one dynamic CephFS subvolume
./lab status    # Ceph, Kubernetes, CSI and mount state on every node
```

`./lab install` runs the middle four steps in one go.

Then look at it:

```bash
./lab kubectl -n cephfs-demo get pods -o wide      # one replica per node
./lab kubectl -n cephfs-demo get pvc cephfs-data -o wide
./lab kubectl -n cephfs-app get pods -o wide       # separate namespace, same CephFS subvolume
./lab kubectl -n cephfs-app get pvc cephfs-app-data -o wide
./lab kubectl get pv cephfs-app-shared -o yaml     # static PV pointing at the dynamic claim's subvolume
./lab kubectl get storageclass cephfs-sc -o yaml
./lab kubectl -n ceph-csi get pods -o wide         # CSI controller and node plugin
./lab demo                                         # shared file across namespaces, subvolume quota
```

The Ceph dashboard is at `https://10.90.1.11:8443` with `admin` /
`Ceph12345` (change it with `CEPH_K8S_LAB_DASHBOARD_PASSWORD` before the first
`./lab ceph`).

## What each provisioning step does

| Step | Script | What it does |
|------|--------|--------------|
| `base` | `scripts/01-base.sh` | Host name, `/etc/hosts` for all six nodes, the 10.90.1.0/24 interface, SELinux permissive and firewalld off, sysctls, journal size cap, `chronyd`, the shared lab SSH key and passwordless root SSH between all nodes |
| `ceph` | `scripts/02-ceph-node.sh` | Runs on each Ceph server: the Ceph Squid repository, signing key and `ceph-common`/`cephadm`/`podman`/`lvm2`/`sg3_utils`, then shows the OSD disks |
| `k8s` | `scripts/02-k8s-node.sh` | Runs on each Kubernetes node: swap off, `overlay`/`br_netfilter`/`fuse` modules and bridge sysctls, `containerd.io` with `SystemdCgroup = true` and the kubeadm pause image, `kubeadm`/`kubelet`/`kubectl`/`cri-tools` from `pkgs.k8s.io`, `--node-ip` pinned to the lab address |
| `ceph-cluster` | `scripts/03-ceph-cluster.sh` | Runs on `ceph1`: `cephadm bootstrap`, adds ceph2/ceph3, spreads the monitors, places two managers, creates six OSDs from the spare disks, creates the CephFS pools/file system and the active/standby MDS pair, creates subvolume group `csi` and authorises `client.csi-cephfs` |
| `k8s-cluster` | `scripts/04-k8s-cluster.sh` | Runs on `k8s1`: `kubeadm init`, kubeconfig for root and `vagrant`, control-plane taint removed, Flannel, then `kubeadm token create --print-join-command` executed on each worker over root SSH |
| `csi` | `scripts/05-csi.sh` | Runs on `k8s1`: reads fsid, monitors and the `client.csi-cephfs` key from `ceph1`, creates namespace `ceph-csi`, the two CSI ConfigMaps and the Secret, applies the bundled ceph-csi v3.18.2 RBAC/CSIDriver/controller Deployment/node-plugin DaemonSet, waits for the rollouts, and creates StorageClass `cephfs-sc` |
| `storage` | `scripts/06-storage.sh` | Runs on `k8s1`: creates namespace `cephfs-demo` with `manifests/pvc.yaml` + `manifests/deployment.yaml`; reads the dynamic claim's volumeHandle and `ceph fs subvolume getpath`, renders `manifests/pv-app.yaml.tmpl` with that rootPath, clusterID and fsName, then creates namespace `cephfs-app` with `manifests/pvc-app.yaml` + `manifests/deployment-app.yaml`; waits for both claims to bind and both rollouts |
| `status` | `scripts/07-status.sh` | Read-only report for any node: on every Ceph server its daemons and disks, plus hosts, CephFS, CSI subvolumes and capacity on `ceph1`; on Kubernetes nodes components and CephFS mounts, plus nodes/pods/CSI/PV/PVC/Deployment on the control plane |

`base`, `ceph` and `k8s` run during `vagrant up`; the rest need every node (or
each other), so they are `run: "never"` provisioners that `./lab` launches. All
of them are safe to re-run from where they stopped.

## How it fits together

### From pod to OSD: the CephFS data path

A pod that mounts the PVC gets a `ceph-fuse` mount on its node, created by the
ceph-csi node plugin:

```
pod mount /usr/share/nginx/html
  └─ kubelet bind mount at /var/lib/kubelet/pods/<uid>/volumes/kubernetes.io~csi/<pv>/mount
       └─ ceph-fuse (started by the csi-cephfsplugin pod in namespace ceph-csi)
            └─ MDS (namespace, metadata, sessions)  →  OSDs (file data)
```

The controller plugin is the other half: when a PVC appears, it calls the
Ceph volumes module to create a subvolume under `/volumes/csi/` and stores the
CSI metadata needed to map the PV back to it. It does not carry file data.
That is why the provisioner Deployment can run in pod networking while the node
plugin runs `hostNetwork: true` and privileged: only the node plugin creates
mounts.

### CephX user, subvolume group and capabilities

The CSI driver does not use the Ceph admin key. `./lab ceph` creates a
dedicated user and subvolume group, and `./lab csi` puts that key into the
`csi-cephfs-secret` Secret (the key is never printed):

```
ceph fs subvolumegroup create cephfs csi

ceph auth get-or-create client.csi-cephfs \
  mon "allow r fsname=cephfs" \
  osd "allow rwx tag cephfs metadata=cephfs, allow rw tag cephfs data=cephfs" \
  mds "allow r fsname=cephfs path=/volumes, allow rws fsname=cephfs path=/volumes/csi" \
  mgr "allow rw"
```

Each capability is there for one caller:

* `mgr allow rw` lets the controller use the `volumes` module to create,
  resize and delete subvolumes.
* `mon allow r fsname=cephfs` lets the user and the plugins read the map for
  this file system only.
* `osd ... tag cephfs metadata=cephfs, ... tag cephfs data=cephfs` allows I/O
  against the two pools of this file system only, not the whole cluster.
* `mds ... path=/volumes` lets the node plugin mount the subvolume tree; the
  narrower `path=/volumes/csi` with `s` (snapshot) lets the controller manage
  subvolumes in the group.

The subvolume group has to exist before the first PVC, or the claim stays
`Pending`; `./lab ceph` creates it and `./lab csi` checks for it before
deploying the driver.

### Why the StorageClass forces `mounter: fuse`

Ceph Squid issues CephX keys with the `aes256k` cipher by default, while the
Oracle Linux 9 5.14 kernel's Ceph client only implements AES-128 and rejects
`aes256k` with `Unknown error 524` (`ENOTSUPP`). The ceph-csi image ships
`ceph-fuse`, so the lab sets `mounter: fuse` in the StorageClass and the node
plugin mounts each subvolume through FUSE. The mount has the same CephFS
semantics as a kernel mount; only throughput goes through a userspace daemon.
See [../cephfs/README.md](../cephfs/README.md) for the detailed explanation.

### The CSI configuration

`./lab csi` fills the configuration from the live Ceph cluster over the lab SSH
key, so there are no addresses or keys to paste by hand:

* `ceph-csi-config` ConfigMap: `clusterID` = `ceph fsid` (stable for the life
  of the cluster, also used by the StorageClass), `monitors` = the three
  monitor `msgr2` addresses (`10.90.1.11:3300`, ...), and
  `cephFS.subvolumeGroup: csi`.
* `ceph-config` ConfigMap: a minimal `ceph.conf` with CephX required, mounted at
  `/etc/ceph` in the CSI pods.
* `ceph-csi-encryption-kms-config` ConfigMap: empty `{}`; the v3.18 manifests
  mount it even when encryption is unused.
* `csi-cephfs-secret` Secret: `userID: csi-cephfs` and the key generated by
  `./lab ceph`, in namespace `ceph-csi`. The StorageClass references the same
  Secret for provisioning, expansion, controller publish and node stage.

The driver manifests in `manifests/csi/` are the upstream ceph-csi v3.18.2
CephFS deployment YAMLs, pinned so the lab is reproducible; the only change is
that the namespaced objects and bindings live in `ceph-csi` instead of
`default`.

### The storage chain: dynamic provisioning, then a static PV for the second namespace

`manifests/pvc.yaml` (namespace `cephfs-demo`, claim `cephfs-data`) names
`storageClassName: cephfs-sc`, requests 2 Gi with `ReadWriteMany`, and has no
`volumeName` or static PV:

* The ceph-csi controller creates a CephFS subvolume named `csi-vol-<uuid>` in
  subvolume group `csi`, sets `ceph.quota.max_bytes` to the requested 2 Gi, and
  creates a dynamic PV object pointing at it.
* `manifests/pv-app.yaml.tmpl` renders the cluster-scoped static PV
  `cephfs-app-shared` for the `cephfs-app` namespace. `./lab storage` fills in
  the Ceph fsid (`clusterID`), the file system name (`fsName`) and the
  `rootPath` returned by `ceph fs subvolume getpath` for that same subvolume,
  with `staticVolume: "true"` and `mounter: fuse` — the same CSI attributes the
  StorageClass uses. `manifests/pvc-app.yaml` is a static claim
  (`storageClassName: ""`, `volumeName: cephfs-app-shared`) bound to that PV.
* Both namespaces therefore mount the identical CephFS subvolume: the three
  replica pods in `cephfs-demo` and the three in `cephfs-app` see the same
  files, the same inodes and the same 2 GiB quota set on the subvolume.
* `ReadWriteMany` is what CephFS provides: all six pods across the three nodes
  mount the shared subvolume at the same time.
* The dynamic PV is `Delete` (the StorageClass policy): deleting the
  `cephfs-demo/cephfs-data` claim deletes the shared subvolume and breaks the
  static PV in `cephfs-app`. The static PV itself is `Retain`, and ceph-csi
  does not delete subvolumes for static PVs. Copy data out or delete both
  namespaces together.
* `allowVolumeExpansion: true` works on the dynamic claim: edit its size (for
  example to 4 Gi) and the csi-resizer grows the shared subvolume's quota; both
  namespaces see the new limit. Static PVCs cannot be resized through
  ceph-csi.

`./lab demo` shows the result from both sides: inside `cephfs-demo` the file
written by one replica is read by another with the same inode; a pod in
`cephfs-app` reads the same file with the same inode and removing it there
removes it from `cephfs-demo` too. On `ceph1`, `ceph fs subvolume ls cephfs
--group_name csi` and `ceph fs subvolume info` show the single shared subvolume
and its 2 GiB quota.

## Verification

```bash
./lab status
./lab demo
./lab kubectl -n cephfs-demo get pvc cephfs-data -o wide
./lab kubectl -n cephfs-app get pvc cephfs-app-data -o wide
./lab kubectl -n ceph-csi get pods -o wide
./lab kubectl get csidriver cephfs.csi.ceph.com
./lab ceph-cli fs subvolume ls cephfs --group_name csi
./lab ceph-cli fs status cephfs
```

`./lab demo` lists `/usr/share/nginx/html` from each pod of `cephfs-demo` (every
replica sees the other replicas' `hello-<pod>.txt`), writes a timestamped file
through one pod, reads it back through another, compares the inodes, shows `df`
inside a pod, shows the static PV and pods in `cephfs-app`, proves the file
written in `cephfs-demo` is read with the same inode by a pod in `cephfs-app`
and disappears from `cephfs-demo` when removed in `cephfs-app`, prints the
shared CephFS subvolume and quota ceph-csi applied, and counts the `ceph-fuse`
mounts on the three Kubernetes nodes (each node has the staging `globalmount`
plus the pod's bind mount).

The CSI side can be inspected directly:

```bash
./lab kubectl -n ceph-csi logs ds/csi-cephfsplugin -c csi-cephfsplugin
./lab kubectl -n ceph-csi describe pod -l app=csi-cephfsplugin-provisioner
./lab ssh k8s2     # then: mount | grep -i ceph
```

## Things to try

* `./lab kubectl -n cephfs-demo scale deploy/web --replicas=1`, delete the pod,
  scale back up: the init container finds the other replicas' files still in
  the subvolume, because the data never lived in the pod.
* `./lab kubectl -n cephfs-demo rollout restart deploy/web` — the new pods mount
  the same CephFS subvolume again.
* Delete and recreate the claim:
  `./lab kubectl -n cephfs-demo delete pvc cephfs-data`,
  `./lab kubectl -n cephfs-demo delete pod -l app=web`, then `./lab storage`.
  The old subvolume is deleted with the claim and a new one is created with its
  own quota.
* Grow the volume after scaling the pods down:
  `./lab kubectl -n cephfs-demo patch pvc cephfs-data -p '{"spec":{"resources":{"requests":{"storage":"4Gi"}}}}'`
  then watch `./lab ceph-cli fs subvolume ls cephfs --group_name csi` and the
  PV capacity.
* Add a fourth workload that mounts the same claim read-only and reads the
  files the web pods write.
* `./lab ceph-cli -s` while stopping one Ceph server: with three monitors and
  size 3 the file system stays writable, and the CSI controller can keep
  provisioning as long as a majority of monitors is up.

## Limitations of this lab

* One Kubernetes control plane: no etcd quorum, no API server HA. Losing `k8s1`
  stops the cluster until it is back.
* The Ceph cluster has three servers and six small OSD disks, and the public
  and cluster networks are the same 10.90.1.0/24 segment. Recovery finishes in
  seconds, so the interesting "watch it heal" phase is short, and
  `PG_AVAILABILITY` warnings appear while an OSD is out because there is no
  spare capacity to move data to.
* The monitoring stack (Prometheus, Grafana, Alertmanager) is skipped with
  `--skip-monitoring-stack`; it needs several GB of RAM per server.
* SELinux is permissive and firewalld is off on every node instead of opening
  the Ceph, Kubernetes and CSI port ranges piecemeal.
* Every Ceph daemon runs as a rootful podman container on the VM's own disk,
  managed by cephadm; only the ceph CLI comes from an RPM.
* CephFS mounts use `ceph-fuse` inside the ceph-csi image, not the kernel
  client, because of the Squid `aes256k` CephX keys described above. Throughput
  goes through the userspace FUSE daemon.
* One CephX identity (`client.csi-cephfs`) is used by both the controller and
  the node plugin, exactly as the ceph-csi capabilities guide shows. Production
  deployments usually split provisioning and node-mount identities and rotate
  the secret separately.
* The snapshotter sidecar is deployed with the upstream manifests, but the
  VolumeSnapshot CRDs and a VolumeSnapshotClass are not installed; snapshots
  are left as an exercise. Encryption is also off (the KMS ConfigMap is empty).
* `cephfs-app` shares the subvolume by static PV/PVC, so ceph-csi supports
  mount/unmount (and read/write) for it but not resize, snapshot or clone on
  that static PV. Deleting the `cephfs-demo` dynamic claim deletes the shared
  subvolume under the StorageClass `Delete` policy while the static PV stays
  `Retain`; remove both namespaces together or copy the data first.
* The control-plane taint is removed so all three Kubernetes nodes run pods.
  Do not copy that habit into a multi-control-plane cluster.

## Troubleshooting

Run `./lab status` first; it prints both clusters and the CSI/storage view
without changing anything.

| Symptom | Where to look |
|---------|---------------|
| `./lab ceph` stops at bootstrap | `/var/log/ceph/cephadm.log` and `journalctl -u ceph-*` on `ceph1`; almost always an image pull failure |
| A Ceph host stays `Offline` in `ceph orch host ls` | `lab_ssh ceph2 true` from `ceph1`; the cephadm key in `/etc/ceph/ceph.pub` must be in root's `authorized_keys` on the peer |
| No OSDs created | `./lab ceph-cli orch device ls --wide` — a device that still has a partition, LVM metadata or a file system is refused. `wipefs -a /dev/vdb` on the host and re-run `./lab ceph` |
| A CSI pod is stuck in `ContainerCreating` | `./lab kubectl -n ceph-csi describe pod ...`: a missing ConfigMap (`ceph-csi-config`, `ceph-config`, `ceph-csi-encryption-kms-config`) or an image pull failure. Re-run `./lab csi` |
| The PVC stays `Pending` | `./lab kubectl -n cephfs-demo describe pvc cephfs-data` and `./lab kubectl -n ceph-csi logs deploy/csi-cephfsplugin-provisioner -c csi-cephfsplugin`. Common causes: `client.csi-cephfs` missing or lacking capabilities (re-run `./lab ceph`), subvolume group `csi` missing, or a wrong monitor list |
| `cephfs-app/cephfs-app-data` stays `Pending` | `./lab kubectl get pv cephfs-app-shared` and `describe pvc`. The static PVC requests 2 Gi `ReadWriteMany` with `volumeName: cephfs-app-shared`; the PV must hold the same capacity, access mode and a `rootPath` that exists on the Ceph cluster. Re-run `./lab storage` to re-render the PV from the live subvolume path |
| Pods stuck `ContainerCreating` with a mount error | `./lab kubectl -n cephfs-demo describe pod ...` shows the CSI node plugin event; check `./lab kubectl -n ceph-csi logs ds/csi-cephfsplugin -c csi-cephfsplugin`. `mount -t ceph ... Unknown error 524` means the mount went through the kernel client instead of `mounter: fuse` |
| ceph-fuse fails in the node plugin | Confirm `fuse` is loaded and `/dev/fuse` exists on the node (`lsmod | grep fuse`, `ls -l /dev/fuse`); `02-k8s-node.sh` loads the module |
| `ceph -s` says `AUTH_INSECURE_SERVICE_TICKETS` | The cluster is issuing non-default weak keys; this lab keeps Squid's secure default and mounts through FUSE |
| A pod is `Pending` with `didn't match pod anti-affinity rules` | Fewer than three `Ready` Kubernetes nodes; the Deployment needs one node per replica |
| A node stays `NotReady` | `vagrant ssh k8s2 -c 'sudo journalctl -u kubelet -n 100'`, and `sudo crictl ps` to see whether containerd runs |
| A node registered `192.168.121.x` instead of its lab address | `--node-ip` did not reach the kubelet: check `/etc/sysconfig/kubelet` (or the `90-k8s-lab.conf` drop-in), re-run `./lab provision k8s2 k8s`, then rejoin |
| `dnf` is killed during provisioning | Not enough RAM: raise `CEPH_K8S_LAB_MEMORY`, `CEPH_K8S_LAB_CONTROL_MEMORY` or `CEPH_K8S_LAB_WORKER_MEMORY` |
| Health warning `clock skew` | The VMs share the host clock; `chronyc tracking` shows whether NTP is reachable |

Logs for the Ceph daemons: `./lab ssh ceph2` followed by
`sudo journalctl -u 'ceph-*' -n 100`. CSI logs are in namespace `ceph-csi`:
`./lab kubectl -n ceph-csi logs ds/csi-cephfsplugin -c csi-cephfsplugin` and
`./lab kubectl -n ceph-csi logs deploy/csi-cephfsplugin-provisioner -c csi-cephfsplugin`.

## Teardown

```bash
./lab halt      # stop the VMs, keep both clusters and the storage
./lab destroy   # delete the VMs (both clusters and the data go with them)
./lab clean     # destroy and remove .runtime/ (the shared lab SSH key)
```

Everything the lab creates lives in the VMs and in `.runtime/`, so there is no
host-side state to clean up. The Ceph data is on the OSD disks attached to the
Ceph VMs and disappears with `./lab destroy`.
