# Kubernetes + Rook lab: Ceph storage managed by Rook on Oracle Linux 10

Three Oracle Linux 10 VMs form a `kubeadm` cluster, and **Rook** runs a Ceph
cluster inside Kubernetes itself. Each node carries two raw 8 GB disks, so the
Rook operator turns six local devices into OSDs, runs three monitors (one per
node), two active/standby managers and an active/standby MDS pair. The
ceph-csi drivers give the cluster two Rook StorageClasses: `rook-ceph-block`
(RBD, `ReadWriteOnce`) and `rook-cephfs` (CephFS, `ReadWriteMany`). A single
Deployment consumes the block claim and a three-replica Deployment (one pod per
node) mounts the same CephFS volume on every node, so the difference between a
block volume and a shared filesystem is visible from inside the pods.

Unlike the `k8s-cephfs` lab, there is no separate Ceph server VM, no cephadm
and no Ceph package on the hosts: every Ceph daemon, the operator, the ceph-csi
drivers and the `ceph`/`rbd` CLI (the toolbox pod) are Kubernetes workloads in
namespace `rook-ceph`. The only host-level pieces Ceph needs are the `rbd` and
`ceph` kernel modules used by the CSI node plugins for krbd and kernel CephFS
mounts.

It is built like the other cluster labs in this repository: everything is
declared in the `Vagrantfile`, and a `./lab` helper sequences the steps that
need the cluster (or several nodes) to exist.

```
                       lab network 10.100.1.0/24
    ┌──────────────────┐  ┌──────────────────┐  ┌──────────────────┐
    │      k8s1        │  │      k8s2        │  │      k8s3        │
    │   10.100.1.11    │  │   10.100.1.12    │  │   10.100.1.13    │
    │ control-plane    │  │      worker      │  │      worker      │
    │                  │  │                  │  │                  │
    │ 2 x 8 GB raw     │  │ 2 x 8 GB raw     │  │ 2 x 8 GB raw     │
    └────────┬─────────┘  └────────┬─────────┘  └────────┬─────────┘
             │                     │                     │
             ▼                     ▼                     ▼
      Rook turns six raw local disks into Ceph OSDs; the operator
      schedules 3 mons, 2 mgrs and the MDS pair as pods on these nodes
             │
             ├── rook-ceph-block  (RBD,  size 3, ext4, ReadWriteOnce)
             └── rook-cephfs      (CephFS, size 3, kernel client, ReadWriteMany)
```

## What gets built

| Component | Implementation |
|-----------|----------------|
| Guest OS | Oracle Linux 10.1, `cloud-image/oracle-linux-10` Vagrant box (libvirt provider), UEK kernel 6.12 |
| Kubernetes nodes | `k8s1` (control plane, 6 GB, 2 vCPU), `k8s2` and `k8s3` (workers, 6 GB, 2 vCPU), one lab interface plus the libvirt management interface, two 8 GB OSD disks each |
| Kubernetes | `kubeadm` from `pkgs.k8s.io` (`v1.37` by default), `containerd.io` 2.4 with the systemd cgroup driver, `kubelet`/`kubectl`, Flannel CNI (pod CIDR `10.244.0.0/16`), control-plane taint removed so every node is schedulable |
| Rook | Rook `v1.21.4` operator and CRDs from the upstream `deploy/examples` manifests, plus the ceph-csi-operator v1.1.0 that v1.21 uses to deploy the CSI drivers |
| Ceph cluster | `CephCluster` `rook-ceph`: Ceph Tentacle `v20.2.5` image, 3 mons (one per node), 2 mgrs (active/standby), 6 OSDs (2 devices per node, BlueStore on raw `/dev/vdb` and `/dev/vdc`), dashboard enabled, Rook mgr module / orchestrator enabled, monitoring disabled |
| Kernel prerequisites | `kernel-uek-modules` (provides `rbd.ko`, `ceph.ko`, `nbd.ko`) and `kernel-uek-modules-extra-netfilter` (provides `xt_nfacct.ko` for kube-proxy iptables), then one reboot per node |
| Block storage | `CephBlockPool` `replicapool` (size 3, failure domain `host`) and StorageClass `rook-ceph-block` (`rook-ceph.rbd.csi.ceph.com`, ext4, features `layering,fast-diff,object-map,deep-flatten,exclusive-lock`, expansion enabled) |
| Shared filesystem | `CephFilesystem` `myfs` (`myfs-metadata` + `myfs-replicated`, size 3, host failure domain, active/standby MDS pair), `CephFilesystemSubVolumeGroup` `myfs-csi` with the `csi` group, StorageClass `rook-cephfs` (`rook-ceph.cephfs.csi.ceph.com`, `fsName: myfs`, `mounter: kernel`) |
| CSI drivers | ceph-csi-operator-managed `Driver` CRs `rook-ceph.rbd.csi.ceph.com` and `rook-ceph.cephfs.csi.ceph.com`: controller Deployments (2 replicas each, with provisioner/attacher/resizer/snapshotter sidecars) and node-plugin DaemonSets on all three nodes (hostNetwork, privileged; the container maps RBD devices and mounts CephFS with the host kernel) |
| Toolbox | Deployment `rook-ceph-tools` running the Ceph image with the inline Rook toolbox entrypoint; it is the lab's `ceph` and `rbd` CLI |
| Claims and workloads | `rook-demo/rbd-data` (1 Gi, `ReadWriteOnce`, StorageClass `rook-ceph-block`) + `Deployment` `rbd-web` (one nginx replica); `rook-demo/cephfs-data` (2 Gi, `ReadWriteMany`, StorageClass `rook-cephfs`) + `Deployment` `web` (three nginx replicas, required anti-affinity, one per node) |
| Dashboard | Ceph manager dashboard enabled with a self-signed certificate, published by an extra NodePort Service on `https://10.100.1.11:30443` (user `admin`, generated password in Secret `rook-ceph-dashboard-password`); the Rook orchestrator backend is enabled so its orchestrator views work |
| Time sync | `chronyd` on every node; the VMs share the host clock, so no external NTP is needed for a lab |

Capacity is 6 × 8 GB raw, about 16 GB usable at size 3 — small on purpose so
that PG recovery and rebalancing finish while you watch.

## Requirements

* KVM (`/dev/kvm`), libvirt, QEMU and Vagrant 2.4+ with `vagrant-libvirt`
  (`vagrant plugin install vagrant-libvirt`; needs `libvirt-dev`, `libxml2-dev`,
  `zlib1g-dev`, `libxslt1-dev` and a compiler to build the plugin).
  Nothing on the host needs **sudo**: this lab has no iSCSI target.
* ~18 GB RAM free (3 × 6 GB) and ~70 GB disk for the three 40 GB root overlays
  (sparse) and the six 8 GB OSD disks (also sparse).
* **Internet access from the guests.** Provisioning downloads
  * `containerd.io` from `download.docker.com` (EL10 repository) and
    `kubeadm`/`kubelet`/`kubectl`/`cri-tools` from `pkgs.k8s.io` on every node,
  * `kernel-uek-modules` and `kernel-uek-modules-extra-netfilter` from Oracle
    Linux's repositories on every node,
  * the Flannel manifest from GitHub (applied on `k8s1`),
  * the Rook `v1.21.4` manifests (`crds.yaml`, `common.yaml`,
    `csi-operator.yaml`, `operator.yaml`, `toolbox.yaml`) from
    `raw.githubusercontent.com` into `/opt/rook/v1.21.4` on `k8s1`,
  * the Kubernetes control-plane images from `registry.k8s.io`,
  * `docker.io/rook/ceph:v1.21.4` (operator and toolbox) from Docker Hub,
  * `quay.io/ceph/ceph:v20.2.5`, the ceph-csi image and sidecars
    (`quay.io/cephcsi/...`, `registry.k8s.io/sig-storage/...`) on all nodes,
  * `nginx:alpine` from Docker Hub.

  No installation media has to be placed in this directory by hand.

`ROOK_LAB_K8S_MINOR` picks another Kubernetes minor release, for example
`ROOK_LAB_K8S_MINOR=v1.36 ./lab up`; use a minor that still has a
`pkgs.k8s.io/core:/stable:/<minor>` repository. Other knobs are
`ROOK_LAB_BOX`, `ROOK_LAB_CLUSTER`, `ROOK_LAB_POD_CIDR`,
`ROOK_LAB_FLANNEL`, `ROOK_LAB_ROOK_VERSION`, `ROOK_LAB_CEPH_IMAGE`,
`ROOK_LAB_ROOT_DISK_GB`, `ROOK_LAB_CONTROL_MEMORY`, `ROOK_LAB_WORKER_MEMORY`,
`ROOK_LAB_CPUS`, `ROOK_LAB_OSD_DISKS` and `ROOK_LAB_OSD_DISK_SIZE`.

### Why the Oracle Linux 10 box needs special handling

Two Oracle Linux 10 details are handled automatically by the scripts and are
easy to trip over on a manual installation:

1. **The cloud image has a 40 GB partition layout but reports a 10 GB
   virtual size in its box metadata.** Without `lv.machine_virtual_size = 40`
   the guest sees a truncated disk, cannot read the partition table and stops
   in the initramfs waiting for `/dev/mapper/vg_main-lv_root`. The
   `Vagrantfile` grows the overlay to 40 GB for every node.
2. **The cloud image ships only `kernel-uek-modules-core`.** That kernel has
   neither `rbd.ko` nor `ceph.ko` (needed by the ceph-csi node plugins for krbd
   and kernel CephFS mounts) nor `xt_nfacct.ko` (used by kube-proxy's iptables
   rules). `02-k8s-node.sh` installs `kernel-uek-modules` and
   `kernel-uek-modules-extra-netfilter`; both drag in a matching newer
   `kernel-uek-core`, so the Vagrantfile has a `reboot` provisioner after the
   Kubernetes node step. After the reboot the nodes run
   `6.12.0-209.119.7.1.el10uek.x86_64` (the exact build depends on the Oracle
   Linux repository at run time) with `rbd`, `ceph`, `fuse`, `nf_conntrack`
   and `xt_nfacct` loaded from `/etc/modules-load.d/k8s.conf`.

## Quick start

```bash
cd k8s-rook
./lab up         # three OL10 nodes: base, kubeadm packages, kernel-module reboot (~8-15 min)
./lab cluster    # kubeadm init, Flannel, join k8s2 and k8s3 (~3-6 min)
./lab rook       # operator, ceph-csi-operator, 3 mons, 2 mgrs, 6 OSDs (~8-20 min first pull)
./lab storage    # RBD pool + StorageClass and CephFS + csi subvolume group + StorageClass
./lab workloads  # RBD claim/pod and CephFS claim/three-replica Deployment
./lab status     # kernel modules, disks, mounts, cluster, Rook and storage state
```

`./lab install` runs `cluster`, `rook`, `storage` and `workloads` in order.

Then look at it:

```bash
./lab status                                   # all three nodes plus the cluster-wide report
./lab kubectl -n rook-ceph get pods -o wide    # Rook operator, mons, mgrs, OSDs, MDSes, CSI pods
./lab kubectl -n rook-demo get pods -o wide    # rbd-web on one node, web on all three
./lab ceph-cli -s                              # ceph status inside the toolbox pod
./lab ceph-cli osd tree                        # six OSDs, two under each host
./lab demo                                     # end-to-end proof of both StorageClasses
./lab dashboard                                # dashboard URL and generated admin password
```

Access the dashboard from the host at `https://10.100.1.11:30443` (accept the
self-signed certificate; user `admin`, password from `./lab dashboard`).

`./lab ceph-cli` runs `ceph` in the toolbox pod (`./lab ceph-cli -s` shows the
cluster status, `./lab ceph-cli osd df` shows per-OSD usage). `./lab toolbox`
opens a shell in that pod, and `./lab ssh [node]` opens a shell on a node.
`./lab kubectl` runs kubectl on `k8s1`; interactive commands such as
`./lab kubectl -n rook-demo exec -it <pod> -- sh` keep a real TTY.

## What each provisioning step does

| Step | Where | What it does |
|------|-------|--------------|
| `scripts/01-base.sh` | every node | host name, `/etc/hosts` for the three nodes, the `10.100.1.0/24` lab interface, SELinux permissive, firewalld disabled, journal cap, `chronyd`, shared root SSH key, sshd `UseDNS no` |
| `scripts/02-k8s-node.sh` | every node | swap off; installs `kernel-uek-modules` and `kernel-uek-modules-extra-netfilter`; writes `/etc/modules-load.d/k8s.conf` (`overlay`, `br_netfilter`, `nf_conntrack`, `xt_nfacct`, `fuse`, `rbd`, `ceph`); containerd with the systemd cgroup driver; `kubeadm`/`kubelet`/`kubectl`/`cri-tools` from `pkgs.k8s.io`; `--node-ip` on the lab interface |
| `reboot` provisioner | every node (once) | reboots onto the kernel with `rbd.ko`, `ceph.ko` and `xt_nfacct.ko` (see above) |
| `scripts/03-cluster.sh` | `k8s1` | `kubeadm init` on `10.100.1.11`, remove the control-plane taint, Flannel, `kubeadm join` on `k8s2` and `k8s3` over the lab SSH key, wait for all nodes Ready |
| `scripts/04-rook.sh` | `k8s1` | checks `rbd`/`ceph` on every node; downloads the Rook v1.21.4 manifests to `/opt/rook/v1.21.4`; applies `crds.yaml`, `common.yaml`, `csi-operator.yaml`, `operator.yaml`; applies the `CephCluster` and toolbox with the Ceph image from `ROOK_LAB_CEPH_IMAGE`; applies the dashboard NodePort Service; waits for `HEALTH_OK`, 3 mons in quorum, 6 OSDs up and in, the Rook orchestrator backend and the RBD/CephFS CSI controllers and node plugins |
| `scripts/05-storage.sh` | `k8s1` | applies `CephBlockPool` `replicapool` + StorageClass `rook-ceph-block`; applies `CephFilesystem` `myfs`, `CephFilesystemSubVolumeGroup` `myfs-csi` + StorageClass `rook-cephfs`; works around Ceph 20's `fs new` needing `--force` (see below); waits for the filesystem, `csi` subvolume group and active MDS |
| `scripts/06-workloads.sh` | `k8s1` | creates namespace `rook-demo`; applies the RBD claim and `rbd-web`; applies the CephFS claim and three-replica `web`; waits for both claims Bound and both rollouts complete |
| `scripts/07-status.sh` | every node (`k8s1` adds cluster-wide) | kernel modules, disks, RBD/CephFS mounts, kubelet/containerd, cluster nodes/pods, Rook CephCluster + ceph status + OSD tree + df + orchestrator status, CSI drivers, StorageClasses, PV/PVCs, Deployments |

`./lab provision NODE STEP` re-runs a single provisioner (`base`, `k8s`,
`reboot`, `cluster`, `rook`, `storage`, `workloads`, `status`), for example
`./lab provision k8s1 rook`.

## How it fits together

### Rook in one picture

Rook is a Kubernetes operator that turns a `CephCluster` custom resource into
the pods and configuration of a Ceph cluster:

1. **Rook operator** (`deployment/rook-ceph-operator`) watches the CRDs and
   creates the mon, mgr, OSD, MDS and crashcollector Deployments, the CephX
   users and the Ceph configuration.
2. **ceph-csi-operator** (part of Rook v1.21's `csi-operator.yaml`) watches the
   `Driver` CRs `rook-ceph.rbd.csi.ceph.com` and
   `rook-ceph.cephfs.csi.ceph.com` and creates their controller Deployments and
   node-plugin DaemonSets, plus the `CephConnection` and `ClientProfile` CRs
   that tell ceph-csi where the monitors are and which CephX users to use.
3. **Mons, mgrs and OSDs** are pods. Each mon keeps its data on the node at
   `/var/lib/rook` (hostPath); each OSD pod is bound to one raw device on its
   node, prepared by an `osd-prepare` Job that runs `ceph-volume` in the Ceph
   container. `ceph-volume` formats the whole device with LVM and BlueStore —
   the `lsblk` in `./lab status` shows `vdb`/`vdc` as `ceph_bluestore`.
4. **The toolbox pod** runs the Ceph image with the mon endpoints and the admin
   keyring mounted, so `ceph` and `rbd` work inside the cluster without a host
   install.

### The Ceph cluster

* `mon.count: 3`, one per node (`allowMultiplePerNode: false`); mon `a` on
  `k8s1`, `b` on `k8s2`, `c` on `k8s3` as the scheduler places them.
* `mgr.count: 2`, one active and one standby (`mgr a(active), standbys: b`).
* `mgr.modules: rook true`: the Rook mgr module is the Ceph orchestrator
  backend. Rook enables the module and runs `ceph orch set backend rook`, so
  `ceph orch status` reports `Backend: rook` / `Available: Yes` and the
  dashboard does not show `Orchestrator is unavailable`. Rook's own example
  manifest leaves this module off by default; this lab enables it because the
  dashboard relies on it.
* `storage.nodes` lists `k8s1`, `k8s2` and `k8s3`, each with devices `vdb`
  and `vdc`. Rook requires the node `name` to match the node's
  `kubernetes.io/hostname` label, which kubeadm sets to the node name.
* `osd_pool_default_size: 3`, with pools using `failureDomain: host`, so the
  three copies of every object land on three different VMs.
* `osd_memory_target: 1073741824` and explicit requests/limits keep the six OSD
  pods, two mons, two mgrs and the CSI pods inside 6 GB nodes. The mons and
  OSDs are deliberately modest: this is a teaching cluster, not a sizing
  reference.
* `monitoring.enabled: false` and `metricsDisabled: true`: there is no
  Prometheus in the lab, so the exporter pods are skipped. The dashboard is
  enabled.
* `security.cephx.csi.keyType: aes`: see below.

### Why the Ceph image is `v20.2.5`, not `v20.2.4`

Rook v1.21.4 force-disables the `rook` mgr module on Ceph `v20.2.2` through
`v20.2.4` (v20.2.2 leaks mgr memory; v20.2.3 and v20.2.4 crash the mgr).
That module registers the Rook orchestrator, so on `v20.2.4` `ceph orch status`
fails with `No orchestrator configured (try 'ceph orch set backend')` and the
dashboard banner says `Orchestrator is unavailable`. The `CephCluster` therefore
pins `quay.io/ceph/ceph:v20.2.5` and enables `mgr.modules: rook true`; keep both
when changing the Ceph image. `04-rook.sh` substitutes `ROOK_LAB_CEPH_IMAGE`
into both the `CephCluster` and the toolbox so the daemons and the CLI stay on
the same tag.

### Why the CSI key type is `aes`, and why health is still `HEALTH_OK`

Ceph Tentacle's default CephX key type is `aes256k`. The Oracle Linux 10 UEK
kernel 6.12 kernel Ceph/RBD client does not implement `aes256k` and rejects
mounts or RBD mappings with such keys. Setting
`security.cephx.csi.keyType: aes` makes the four ceph-csi users
(`client.csi-rbd-node`, `client.csi-rbd-provisioner`,
`client.csi-cephfs-node`, `client.csi-cephfs-provisioner`) use ordinary `aes`
keys, which the kernel handles. Ceph then reports the four
`AUTH_INSECURE_*` warnings. The `CephCluster` manifest mutes exactly those
warnings under `healthCheck.muteHealthWarning`, so `ceph -s` reports
`HEALTH_OK` and prints them only as muted. Remove the mutes and use a kernel
with `aes256k` support if you want to see why they exist.

### Why `mounter: kernel` works

Because the UEK kernel has `ceph.ko` after the reboot provisioner. The ceph-csi
CephFS node plugin mounts with the kernel client (`type ceph` in `mount`) rather
than `ceph-fuse`, and kernel 6.12 enforces CephFS subvolume quotas: the 2 Gi
claim shows `2.0G` in `df -h` inside the pods. RBD is mapped with the kernel
RBD driver (`krbd`), which is why `/dev/rbd0` appears in `lsblk` on the node
running `rbd-web`.

### Why `./lab storage` creates CephFS with `--force`

Rook creates the `myfs-metadata` and `myfs-replicated` pools, tags them with the
`cephfs` application and then runs `ceph fs new myfs myfs-metadata
myfs-replicated`. In Ceph 20 (Tentacle), `fs new` refuses pools that already
carry the `cephfs` application tag unless `--force` is passed; Rook v1.21.4
does not pass the flag, so its file controller logs
`failed enabling ceph fs "myfs": exit status 22` and leaves the `CephFilesystem`
in `Failure`. `05-storage.sh` waits for the operator to create the two pools,
runs `ceph fs new ... --force` once through the toolbox, annotates the
`CephFilesystem` so the operator reconciles it again, and then waits for Ready.
The result is identical to what Rook would have built; the script simply
supplies the flag Ceph 20 wants. A future Rook release that passes `--force`
will not hit this path (`ceph fs ls` already shows the filesystem, so the
workaround is skipped).

### The storage chain

```
CephCluster rook-ceph
  └─ OSDs on k8s1/k8s2/k8s3 (vdb, vdc)

Block path
  CephBlockPool replicapool (size 3, host)
    └─ StorageClass rook-ceph-block
         └─ PVC rook-demo/rbd-data (1 Gi, ReadWriteOnce)
              └─ Deployment rbd-web (1 replica)
                   └─ /dev/rbd0 ext4 on the node, mounted at /usr/share/nginx/html

File path
  CephFilesystem myfs  (myfs-metadata + myfs-replicated, size 3, host)
    ├─ CephFilesystemSubVolumeGroup myfs-csi  (group name "csi")
    └─ StorageClass rook-cephfs (fsName myfs, mounter kernel)
         └─ PVC rook-demo/cephfs-data (2 Gi, ReadWriteMany)
              └─ Deployment web (3 replicas, anti-affinity)
                   └─ kernel CephFS mount (type ceph, quota 2 Gi) on all three nodes
```

The RBD claim is `ReadWriteOnce` and the pod is a single replica with the
`Recreate` strategy: a ReadWriteOnce RBD image is attached to one node at a
time, so a rolling update would leave the replacement waiting for the old
attachment. The CephFS claim is `ReadWriteMany`; all three `web` pods mount the
same subvolume and see the same files and inodes.

### Rook's CSI configuration

Rook v1.21 does not use the hand-written csi-config ConfigMap/Secret pair of
older labs. The `csi-operator.yaml` manifests install the ceph-csi-operator and
the `operator.yaml` defines `OperatorConfig ceph-csi-operator-config` and the
two `Driver` CRs. Rook's operator creates a `CephConnection` and
`ClientProfile` for the cluster, and its own secrets
(`rook-csi-rbd-node`, `rook-csi-rbd-provisioner`,
`rook-csi-cephfs-node`, `rook-csi-cephfs-provisioner`). The StorageClasses in
this lab reference those secret names exactly as the Rook examples do.

## Verification

```bash
./lab status
./lab kubectl -n rook-ceph get cephcluster rook-ceph
./lab ceph-cli -s                     # HEALTH_OK, 3 mons, 2 mgrs, 6 osds up/in
./lab ceph-cli orch status           # Backend: rook, Available: Yes
./lab ceph-cli osd tree               # two OSDs under each of k8s1, k8s2, k8s3
./lab ceph-cli df                     # 4 pools, all PGs active+clean, ~16 GB usable
./lab kubectl -n rook-demo get pvc,pods -o wide
```

`./lab demo` proves both paths from inside the pods:

* prints `ceph -s` and the OSD tree (six OSDs, two per host);
* for the RBD claim: shows the PV, the pod and `df -Th` (`/dev/rbd0`, `ext4`,
  about 1 GiB), writes and reads a file in the pod, lists the RBD image
  `csi-vol-…` and its `rbd info` (`size 1 GiB`, expanded image features), then
  removes the file;
* for the CephFS claim: shows the three pods one per node, lists the same
  directory from every pod, writes a file through one pod and reads the same
  inode through another, shows `df -Th` (`ceph`, 2.0G quota), removes the file
  through one pod and confirms it is gone from another;
* shows `ceph fs status myfs` (one active MDS plus a standby-replay MDS) and
  the `csi` subvolume list;
* counts kernel CephFS mounts and mapped RBD devices on each node;
* prints the dashboard URL.

### Things to try

* **Lose a node.** `vagrant halt k8s3`, then `./lab ceph-cli -s`: one mon is
  down (quorum is still 2/3), the OSDs on that host go out, and PGs become
  degraded but remain available because the pools are size 3 and the OSDs on
  the other two hosts still hold two copies. `./lab demo` still works for the
  surviving CephFS pods and the RBD pod. `vagrant up k8s3` and wait; the OSDs
  rejoin and the PGs return to `active+clean`. (The lab's pools have
  `min_size 2`, so one host loss keeps I/O running; do not do this on a
  production cluster without planning.)
* **Kill an OSD pod.** `./lab kubectl -n rook-ceph delete pod -l
  rook_cluster=rook-ceph,ceph_daemon_type=osd --field-selector
  status.phase=Running` (or a single pod name): Rook's OSD Deployment restarts
  it and the OSD rejoins; `ceph -s` shows the brief recovery.
* **Watch a PVC be carved out of Ceph.** Create a small claim with
  `./lab kubectl -n rook-demo apply -f -` or inspect the existing one with
  `./lab ceph-cli osd pool ls detail` and `./lab ceph-cli fs subvolume ls myfs
  --group_name csi` before and after creating or deleting a PVC.
* **Change the default pool size** in `manifests/rbd-storage.yaml` (for
  example to size 2) and re-apply; Rook reconciles the `CephBlockPool`, though
  on a 3-host cluster size 3 is what shows host failure domain best.
* **Add object storage.** A `CephObjectStore` and an `ObjectBucketClaim` from
  the Rook examples turn the same cluster into an S3 endpoint (RGW); it is not
  part of this lab so that the three-node memory budget stays comfortable.
* **Inspect the dashboard** at `https://10.100.1.11:30443` — cluster health,
  OSDs, pools, filesystems and the CSI drivers.

## Limitations of this lab

* One `kubeadm` control plane, not HA; the control-plane taint is removed so
  all three nodes are schedulable. Losing `k8s1` stops the API server even
  though Ceph would keep two mons in quorum.
* The lab sets SELinux to permissive and disables firewalld on the isolated
  `10.100.1.0/24` bridge. Rook's hostPath mounts, privileged CSI node plugins
  and kubeadm open a wide, release-dependent port set.
* Six 8 GB OSDs are tiny. Ceph's reports show about 16 GB usable; the OSD
  memory target is reduced to 1 GiB and the containers have modest limits,
  which is appropriate for a teaching cluster only.
* Monitoring/Prometheus is disabled (`monitoring.enabled: false`,
  `metricsDisabled: true`), so the exporter pods and Prometheus metrics are
  absent from the dashboard; the orchestrator (including "Physical Disks") is
  available through the Rook mgr module.
* The lab uses the kernel RBD/CephFS clients. A kernel without `rbd`/`ceph`
  modules would need `mounter: rbd-nbd` or `cephFsClientType: fuse` and the
  `nbd` module instead.
* Rook v1.21.4's CephFS creation path lacks the `--force` Ceph 20 wants for
  pre-tagged pools; `05-storage.sh` handles it, but keep it in mind if you
  upgrade Rook.
* The dashboard password is generated by Rook on first start and stored in
  Secret `rook-ceph-dashboard-password`; it is not a fixed lab password.

## Troubleshooting

| Symptom | Cause and fix |
|---------|---------------|
| `./lab up` fails with `No such file or directory @ dir_initialize - .../.vagrant/machines/k8sX/libvirt` | A previous interrupted or failed `vagrant up` left a libvirt domain (and its disk volumes) behind without a usable `.vagrant/machines/<node>/libvirt` entry; vagrant-libvirt's cleanup then crashes on the missing directory. `./lab up` now removes stale lab domains and volumes with `virsh` before starting (and creates `k8s1` first so the shared `rook-pub` network exists before the parallel creates). If it still happens, `./lab clean` now handles the same stale state and removes `.vagrant`. |
| The VM never gets an IP after `vagrant up`; console stops right after `virtio_blk ... [vda]` and `/dev/mapper/vg_main-lv_root` never appears | The `cloud-image/oracle-linux-10` box metadata says `virtual_size: 10` while the image is partitioned for 40 GB, so the overlay disk is truncated and the kernel cannot read the partition table. The Vagrantfile sets `lv.machine_virtual_size = 40`; do not remove it. |
| `modprobe: FATAL: Module rbd not found` (or `ceph`, `xt_nfacct`) in the console/logs | The cloud image only ships `kernel-uek-modules-core`. Run `./lab provision NODE k8s` on each node and `./lab provision NODE reboot`, or destroy and `./lab up` again; check the module lines in `./lab status`. |
| Flannel or kube-proxy crashloops with `open /proc/sys/net/netfilter/nf_conntrack_max: no such file` | `nf_conntrack` is not loaded; `02-k8s-node.sh` puts it in `/etc/modules-load.d/k8s.conf` and loads it immediately. On an existing node run `sudo modprobe nf_conntrack` (the kube-proxy pod then needs to be restarted: `kubectl -n kube-system delete pod -l k8s-app=kube-proxy`). |
| kube-proxy logs `Extension nfacct revision 0 not supported, missing kernel module?` or `RULE_APPEND failed ... KUBE-FORWARD`, and service IPs are unreachable | `xt_nfacct.ko` comes from `kernel-uek-modules-extra-netfilter`; install it, `modprobe xt_nfacct`, add `xt_nfacct` to `/etc/modules-load.d/k8s.conf` and restart kube-proxy. `02-k8s-node.sh` does all of this on a fresh lab. |
| `CephFilesystem` is `Failure`; operator logs `failed enabling ceph fs "myfs": exit status 22` | Ceph 20's `fs new` needs `--force` on pools Rook already tagged `cephfs`. `05-storage.sh` creates it with `ceph fs new myfs myfs-metadata myfs-replicated --force` and annotates the CR; manually: run the command in the toolbox, then `kubectl -n rook-ceph annotate --overwrite cephfilesystem myfs rook.io/reconcile-trigger=$(date +%s)`. |
| `ceph health` shows `HEALTH_WARN ... insecure key types` despite `HEALTH_OK` in the dashboard | Expected: the OL10 kernel 6.12 client needs `aes` CSI keys. The warnings are muted in `manifests/cluster.yaml`; `./lab ceph-cli -s` shows them as muted. |
| `ceph fs status`/scripts hang or `ceph fs get` behaves oddly | The Ceph CLI prints ANSI colour codes and some subcommands wait on MDS state when a filesystem is being created. The lab scripts parse `ceph fs status --format json` and `ceph fs ls` instead; use `--format json` in ad-hoc scripts too. |
| `rook-ceph-crashcollector-k8s1-*` stays `Pending` with `Insufficient cpu` | The node has 2 vCPU; check `kubectl describe node k8s1`. The lab's resource requests in `manifests/cluster.yaml` are sized for 2 vCPU; if you raised the CSI or other requests, increase `ROOK_LAB_CPUS` or lower them. |
| A PVC stays `Pending` | `kubectl -n rook-demo describe pvc <name>`, `kubectl -n rook-ceph get pods`, and the ceph-csi controller logs in namespace `rook-ceph` show the reason. Common ones: CSI node plugins not Ready, the `CephFilesystem` not Ready, or the RBD pool not Ready. |
| `rbd: error opening image` or `ceph rbd ...` returns EINVAL | `rbd` is a separate binary in the toolbox, not a `ceph` subcommand. Use `./lab toolbox rbd ls replicapool` or `./lab ceph-cli` only for `ceph` commands. |
| `./lab rook` fails at `wait_until ... Ceph to report HEALTH_OK` | Inspect `./lab kubectl -n rook-ceph get pods`, `./lab ceph-cli -s`, and `./lab kubectl -n rook-ceph logs deployment/rook-ceph-operator`. Most often an image pull is still running (the first pull of `quay.io/ceph/ceph:v20.2.5` is about 1.5 GB per node) or an OSD disk was not blank. |
| Dashboard says `Orchestrator is unavailable: No orchestrator configured (try 'ceph orch set backend')`, or `./lab ceph-cli orch status` fails with `Error ENOENT: No orchestrator configured` | The `rook` mgr module, which is the orchestrator backend, is disabled or force-disabled. Rook v1.21.4 force-disables it on Ceph `v20.2.2`–`v20.2.4`; use the `v20.2.5` image and `mgr.modules: rook true` from `manifests/cluster.yaml`. On an existing lab, upload the manifests (`vagrant upload manifests /home/vagrant/k8s-rook-lab/manifests k8s1`), apply the cluster (`./lab kubectl apply -f /home/vagrant/k8s-rook-lab/manifests/cluster.yaml`) and wait for the rolling Ceph upgrade; `./lab ceph-cli mgr module ls` should then list `rook` as enabled. |
| `./lab storage` prints a CSIDriver warning | Harmless if it is transient; the ceph-csi-operator registers `rook-ceph.rbd.csi.ceph.com` and `rook-ceph.cephfs.csi.ceph.com` shortly after the Driver CRs settle. `./lab status` shows the final state. |
| Dashboard shows a certificate warning / 404 | Self-signed certificate (expected); use `https://10.100.1.11:30443`. The NodePort service targets the active mgr; if the password changed or was regenerated, read it again with `./lab dashboard`. |
| Editing a manifest does not change what `./lab` applies | The manifests are uploaded into the VM at `/home/vagrant/k8s-rook-lab/manifests` during `vagrant up`. Re-upload with `vagrant upload manifests /home/vagrant/k8s-rook-lab/manifests k8s1` (or run `vagrant provision k8s1 --provision-with lab-manifests`) before re-running the step. |

## Teardown

```bash
./lab halt      # stop the VMs, keeping the clusters and Ceph data
./lab destroy   # destroy the three VMs and their disks
./lab clean     # destroy the VMs and remove .runtime/ (the shared lab SSH key)
```

`./lab up` rebuilds the lab from scratch; the first `./lab rook` will pull the
Ceph and ceph-csi images again.
