# vagrantfiles

Vagrant environments I use in different projects or while learning different
software products: Oracle databases and clustering, Linux kernels, distributed
storage, Kubernetes, configuration management, and Windows. Everything is
driven by a `Vagrantfile` in its own directory, and the larger labs wrap the
common commands in a `./lab` helper.

## Contents

| Directory | What it builds | Provider / box | Provisioning |
|-----------|----------------|----------------|--------------|
| [rac-oracle](rac-oracle/) | Oracle 19c Real Application Clusters lab: two nodes, Grid Infrastructure, three-address SCAN and ASM on five iSCSI LUNs exported by a host LIO target | libvirt/QEMU, `generic/oracle8` | Bundled shell steps `01`–`07` via `./lab` |
| [dr-oracle](dr-oracle/) | Oracle 19c disaster-recovery lab: two data centres, each with its own iSCSI SAN array emulated by `targetcli`, block-replicated between the sites with DRBD (SRDF/SnapMirror/ActiveDR style) | libvirt/QEMU, `generic/oracle8` | Bundled shell steps `01`–`10` via `./lab` |
| [rhel-ha-oracle](rhel-ha-oracle/) | Two-node Red Hat HA cluster (Pacemaker + Corosync + `pcs`) with SBD fencing and an Oracle 19c single instance on shared iSCSI storage | libvirt/QEMU, `generic/oracle8` | Bundled shell steps `01`–`07` via `./lab` |
| [vcs-oracle](vcs-oracle/) | Two-node Veritas InfoScale (VCS) cluster with VXFEN I/O fencing and an Oracle 19c single instance on PR-capable iSCSI LUNs | libvirt/QEMU, `generic/oracle8` | Bundled shell steps `01`–`08` via `./lab` |
| [cephfs](cephfs/) | Ceph File System cluster lab: three nodes with three monitors, two managers, six OSDs and an active/standby MDS pair serving one CephFS volume to two client VMs | libvirt/QEMU, `generic/oracle9` | Bundled shell steps `01`–`04` via `./lab` |
| [k8s-cephfs](k8s-cephfs/) | CephFS + Kubernetes lab: a three-node Ceph cluster (three mons, two mgrs, six OSDs, active/standby MDS) and a three-node `kubeadm` cluster consuming CephFS through the ceph-csi driver, dynamic StorageClass provisioning and a three-replica ReadWriteMany Deployment | libvirt/QEMU, `generic/oracle9` | Bundled shell steps via `./lab` |
| [k8s-rook](k8s-rook/) | Kubernetes + Rook lab: three Oracle Linux 10 nodes run `kubeadm`, and Rook puts Ceph inside the cluster (3 mons, 2 mgrs, 6 OSDs from two raw disks per node, MDS pair) with RBD and CephFS StorageClasses consumed by a block pod and a three-replica shared-filesystem Deployment | libvirt/QEMU, `cloud-image/oracle-linux-10` | Bundled shell steps via `./lab` |
| [k8s-nfs](k8s-nfs/) | Three-node `kubeadm` cluster (one control plane, two workers, Flannel) plus an NFS server that exports one directory to those nodes only, consumed through a static PV/PVC by a three-replica Deployment | libvirt/QEMU, `generic/oracle9` | Bundled shell steps via `./lab` |
| [kubevirt-bmc](kubevirt-bmc/) | KubeVirt lab: a `kubeadm` cluster with KubeVirt, CDI and two virtual machines that each have their own KubeVirtBMC, driven over IPMI and Redfish from outside the cluster | libvirt/QEMU, `generic/oracle9` | Bundled shell steps via `./lab` |
| [multikernel](multikernel/) | Multikernel lab: one VM boots a multikernel host, sets aside a pool of CPUs and memory, and runs three more Linux kernels side by side, each with a container image as its root filesystem | libvirt/QEMU, `cloud-image/ubuntu-24.04` | Bundled shell steps via `./lab` |
| [oracle-11g](oracle-11g/) | Single-node Oracle Database 11g R2 installation | VirtualBox, `boxcutter/oel66` | Puppet (`manifests/base.pp`, `oracle` module) |
| [chef-workstation](chef-workstation/) | ChefDK workstation with `vim` | VirtualBox, `hashicorp/precise64` | `setupChefDk.sh` |
| [puppet-template](puppet-template/) | Puppet walkthrough that pulls a module from Puppet Forge and installs Elasticsearch | VirtualBox, `ubuntu/trusty64` | `apt-update.sh`, `install-puppet-modules.sh`, Puppet |
| [windows_2012_r2_standard](windows_2012_r2_standard/) | Windows Server 2012 R2 desktop VM | VirtualBox GUI, `opentable/win-2012r2-standard-amd64-nocm` | none (WinRM) |

Each directory has its own README; the labs built on libvirt document their
network layout, provisioning steps, verification, failover demos and
troubleshooting in detail.

## Cluster labs (libvirt)

`rhel-ha-oracle` and `vcs-oracle` follow the same pattern: two Oracle Linux 8.9
VMs on libvirt, shared storage exported over iSCSI from an **LIO target on the
host** (so SCSI-3 persistent reservations work and the data survives
`vagrant destroy`), and cluster software that needs both nodes up applied as a
separate step.

### Requirements

* KVM (`/dev/kvm`), libvirt, QEMU, `targetcli-fb` and `iscsi-initiator-utils`
  on the host. `./host/lio-target.sh` needs **sudo**.
* Vagrant 2.4.3+ with `vagrant-libvirt`
  (`vagrant plugin install vagrant-libvirt`; needs `libvirt-dev`, `libxml2-dev`,
  `zlib1g-dev`, `libxslt1-dev` and a compiler to build the plugin).
* ~10 GB RAM free (2 VMs x 4 GB) and ~30 GB disk.
* Oracle 19c media (`LINUX.X64_193000_db_home.zip`) placed in the lab's
  `software/` directory. Oracle and Veritas downloads are not redistributable,
  so they are **not** in this repository. Missing media only skips the matching
  provisioning step, so `vagrant up` still produces working nodes.

`cephfs`, `k8s-cephfs`, `k8s-rook`, `k8s-nfs` and `kubevirt-bmc` have no
host-side storage to set up and need no sudo on the host, but their guests do
need internet access: the Ceph RPMs come from `download.ceph.com` and cephadm
pulls the Ceph container image from `quay.io`, while the Kubernetes labs install
`containerd.io` and kubeadm from `download.docker.com` and `pkgs.k8s.io` and
pull images from `registry.k8s.io`, `quay.io`, `ghcr.io`, `gcr.io` and Docker
Hub, and the CephFS CSI lab pulls the ceph-csi images from `quay.io`. The
`k8s-rook` lab also downloads the Rook manifests from `raw.githubusercontent.com`
and installs Oracle Linux 10's `kernel-uek-modules` and
`kernel-uek-modules-extra-netfilter` packages.
See [cephfs/README.md](cephfs/README.md) for the 16 GB / 40 GB sizing,
[k8s-cephfs/README.md](k8s-cephfs/README.md) for the 19 GB / 60 GB one,
[k8s-rook/README.md](k8s-rook/README.md) for the 18 GB / 70 GB one,
[k8s-nfs/README.md](k8s-nfs/README.md) for the 9 GB / 40 GB one and
[kubevirt-bmc/README.md](kubevirt-bmc/README.md) for the 11 GB one and its
nested-virtualisation requirement.

### rhel-ha-oracle

Pacemaker/Corosync cluster with SBD (storage-based death) fencing on a dedicated
iSCSI LUN and an `ora` resource group that moves the LVM volume group,
filesystem, floating service IP (`10.20.3.100`), listener and database.

```bash
cd rhel-ha-oracle
./lab up        # iSCSI target + two provisioned nodes (ha1, ha2)
./lab cluster   # Pacemaker cluster, SBD fencing, ora resource group
./lab status    # storage, quorum, fencing and resource state
./lab crash     # power off a node (default ha1) to watch fencing and failover
```

The instance runs on one node at a time; `sudo su - oracle` on that node gives
you `sqlplus` with `ORACLE_SID=orcl` already set. From the host,
`sqlplus system/Oracle123@//10.20.3.100:1521/orcl` works through the client
bridge.

### vcs-oracle

Veritas InfoScale 7.4.2 cluster with LLT/GAB heartbeats and an `ora_sg` service
group. With Foundation/Enterprise media (which adds VxVM) I/O fencing (VXFEN)
is enabled with three coordinator disks; with Availability-only media the
cluster runs unfenced.

```bash
cd vcs-oracle
cp /path/to/InfoScale_Availability_7.4.2_Linux.tar.gz software/
cp /path/to/vxlic.key software/            # optional license
./lab up        # iSCSI target + two provisioned nodes (vcs1, vcs2)
./lab cluster   # fencing + VCS cluster + ora_sg
./lab status    # storage, fencing, cluster and database state
./lab switch    # move ora_sg to a node (default vcs2)
```

Connect from the host or either node with
`sqlplus system/Oracle123@//10.10.3.100:1521/orcl`.

In both labs `./lab` also supports `ssh [node]`, `provision NODE STEP`,
`storage [setup|status|teardown]`, `destroy` (keeps the LUN images) and `clean`
(deletes `.storage/` and `.runtime/` as well).

### cephfs

Ceph's own distributed file system: three Oracle Linux 9 nodes run three
monitors, two managers and six OSDs (two 8 GB disks each, size 3 pools with the
host as the CRUSH failure domain), and one active plus one standby MDS serve a
`cephfs` volume. Two client VMs mount it on `/mnt/cephfs` with `ceph-fuse` (the
9.3 kernel client cannot read Squid's default `aes256k` cephx keys), each with
its own CephX user, so the difference between the cluster, the file system and
its consumers is visible as separate machines.

```bash
cd cephfs
./lab up        # five provisioned VMs (ceph1-3, client1, client2)
./lab cluster   # cephadm bootstrap, mons, mgrs, OSDs, MDS pair, CephFS
./lab client    # join both clients and mount /mnt/cephfs on each
./lab status    # health, daemons, PGs, OSD tree, mount state
./lab demo      # shared files, snapshots, quotas, subvolumes, self-healing
./lab crash ceph2   # lose a node; writes keep working
./lab recover ceph2 # and heal
```

Capacity is 6 x 8 GB raw, 16 GB usable at size 3 — small on purpose, so
rebalancing and recovery finish while you watch. `./lab bench` measures RADOS
and CephFS throughput, and the dashboard is on `https://10.60.1.11:8443`.

### k8s-nfs

A Kubernetes cluster with storage that lives outside it: three Oracle Linux 9
nodes run a `kubeadm` control plane and two workers on Flannel, and a fourth VM
is a plain NFS server. The export names the three node addresses in
`/etc/exports` and firewalld opens `nfs`, `mountd` and `rpc-bind` to those same
addresses, so the host bridge (`10.70.1.1`), a client added later or any other
VM in the lab cannot mount it. On the cluster the export becomes a static
`ReadWriteMany` PersistentVolume and a claim, and a three-replica `nginx`
Deployment with required anti-affinity puts one pod on each node — every pod
writes the same directory, which is the difference between `ReadWriteMany` and
`ReadWriteOnce` made visible.

```bash
cd k8s-nfs
./lab up        # four provisioned VMs (k8s1-3, nfs1)
./lab nfs       # export /srv/nfs/k8s-data, whitelist the three nodes
./lab cluster   # kubeadm init, Flannel, join k8s2 and k8s3
./lab storage   # namespace, PV, PVC, Deployment
./lab status    # nodes, pods, volume, claim, export table
./lab demo      # write through one pod, read through another
./lab whitelist # export table, firewall rules, port 2049 probe
```

`./lab install` runs `nfs`, `cluster` and `storage` in order.

### k8s-cephfs

CephFS consumed by Kubernetes the way it is consumed in production: through the
**ceph-csi** driver. Three Oracle Linux 9 VMs run the Ceph cluster (three
monitors, two managers, six OSDs and an active/standby MDS pair serving the
`cephfs` file system with a `csi` subvolume group and a least-privilege
`client.csi-cephfs` CephX user), and three more VMs run a `kubeadm` cluster
with Flannel. `./lab csi` deploys the ceph-csi v3.18.2 CephFS controller
Deployment and node-plugin DaemonSet, the ConfigMaps and Secret it needs and a
StorageClass whose `mounter: fuse` works around the Oracle Linux 9 kernel's
lack of Squid's default `aes256k` CephX keys. A PVC dynamically provisions one
CephFS subvolume (2 GiB quota); a second namespace (`cephfs-app`) binds a static
PV to that same subvolume, and both namespaces run a three-replica Deployment
mounting it `ReadWriteMany` on every node.

```bash
cd k8s-cephfs
./lab up        # six provisioned VMs (ceph1-3, k8s1-3)
./lab ceph      # Ceph cluster, CephFS, CSI subvolume group and CephX user
./lab cluster   # kubeadm init, Flannel, join k8s2 and k8s3
./lab csi       # ceph-csi CephFS driver, ConfigMaps, Secret, StorageClass
./lab storage   # two namespaces sharing one CephFS subvolume, each with a three-replica Deployment
./lab status    # Ceph, Kubernetes, CSI, PV/PVC and mount state
./lab demo      # shared file across pods, subvolume quota, ceph-fuse mounts
```

`./lab install` runs `ceph`, `cluster`, `csi` and `storage` in order, and
`./lab ceph-cli -s` runs a ceph command on `ceph1`. The dashboard is at
`https://10.90.1.11:8443`; see [k8s-cephfs/README.md](k8s-cephfs/README.md)
for the storage chain, the CSI configuration and the troubleshooting.

### k8s-rook

Ceph run by Kubernetes instead of beside it, on Oracle Linux 10. Three
Oracle Linux 10 VMs form a `kubeadm` cluster and Rook v1.21.4 runs a Ceph
Tentacle cluster in namespace `rook-ceph`: three monitors (one per node), two
managers, six OSDs from two raw 8 GB disks per node, and an active/standby MDS
pair. Rook's ceph-csi-operator deploys the RBD and CephFS CSI drivers; the
StorageClasses `rook-ceph-block` and `rook-cephfs` provision a
`ReadWriteOnce` 1 GiB block volume for one pod and a `ReadWriteMany` 2 GiB
CephFS subvolume shared by three replicas (one per node). The lab's scripts
handle the Oracle Linux 10 cloud image details (40 GB disk metadata, missing
`rbd`/`ceph`/`xt_nfacct` kernel modules and the reboot they need), use `aes`
CSI keys with muted Ceph health warnings for the 6.12 kernel client, and
work around Ceph 20's `fs new` needing `--force` on Rook's pre-tagged pools.

```bash
cd k8s-rook
./lab up         # three OL10 nodes, kubeadm packages, kernel-module reboot
./lab cluster    # kubeadm init, Flannel, join k8s2 and k8s3
./lab rook       # Rook operator, ceph-csi-operator, 3 mons, 2 mgrs, 6 OSDs
./lab storage    # RBD pool/StorageClass and CephFS/subvolume group/StorageClass
./lab workloads  # RBD claim+pod and CephFS claim+three-replica Deployment
./lab status     # modules, disks, mounts, cluster, Rook, StorageClasses, PVCs
./lab demo       # block volume, shared CephFS inode and Ceph-side view
```

`./lab install` runs `cluster`, `rook`, `storage` and `workloads` in order;
`./lab ceph-cli -s` runs `ceph` in the toolbox pod and `./lab dashboard` prints
the dashboard URL (`https://10.100.1.11:30443`) and generated admin password.
See [k8s-rook/README.md](k8s-rook/README.md) for the Rook architecture, the
Oracle Linux 10 workarounds and the troubleshooting.

## Virtualisation lab (libvirt)

### kubevirt-bmc

KubeVirt on a three-node `kubeadm` cluster, with out-of-band management added
back. Two virtual machines (`edge1`, `edge2`) run as KubeVirt VMIs, and each one
has its own `VirtualMachineBMC`: a small pod that answers IPMI on UDP 623 and
Redfish over HTTP for that machine alone, exposed on the lab network with a
NodePort. Powering a server on, resetting it, changing its boot device and
inserting an ISO are all done over those two protocols; `kubectl` is only used
to watch the result.

```bash
cd kubevirt-bmc
./lab up        # three provisioned VMs (k8s1-3)
./lab cluster   # kubeadm init, Flannel, join k8s2 and k8s3
./lab install   # KubeVirt + CDI + storage, cert-manager + KubeVirtBMC, the two VMs
./lab status    # nodes, KubeVirt, VMs, BMCs and their NodePorts
./lab demo      # power edge1 on over IPMI, check it over Redfish, force it off
./lab media edge1   # insert a Tiny Core ISO over Redfish and boot from it
```

The guests need `/dev/kvm`, so the host must allow nested virtualisation; the
`Vagrantfile` already passes `host-passthrough` through to them. Without it
KubeVirt falls back to emulation, which the lab reports but is far too slow to
be useful. CDI and the local-path provisioner are only there because
KubeVirtBMC's virtual media imports an ISO into a `DataVolume`; see
[kubevirt-bmc/README.md](kubevirt-bmc/README.md) for the two-protocol walkthrough
and the troubleshooting.

## Kernel lab (libvirt)

### multikernel

Several independent Linux kernels on one machine, without a hypervisor. A
single Ubuntu 24.04 VM reboots into the multikernel kernel
(`CONFIG_MULTIKERNEL`), sets aside CPUs 4-7 and 4 GB of memory as a resource
pool, and boots three more kernels out of that pool. Each one gets its own
CPUs, its own memory and a container image as its root filesystem, and `kerf`
reaches it over vsock the way `docker exec` reaches a container.

```bash
cd multikernel
./lab up        # VM, toolchain, Docker, busybox
./lab install   # kernel + reboot + kerf + DAXFS + pool + three kernels
./lab status    # host pool, plus each kernel's CPUs, memory and uptime
./lab exec web /usr/local/apache2/bin/httpd -v
./lab console api
./lab cleanup   # kernels gone, pool back to the host
```

The lab is built from [multikernel.io/getting-started](https://multikernel.io/getting-started.html).
Three details make it work inside a VM: the private `initramfs-mk-lab.img`
carries `daxfs.ko` and the multikernel vsock transport (the released kernel
builds both as modules), the VM boots with `movablecore=9G` so the pool has a
contiguous range to take, and every kernel is 1 GB because the pool is handed
out in whole 1 GB regions. See [multikernel/README.md](multikernel/README.md)
for the step-by-step labs, the sizing rules and the troubleshooting.

## Disaster recovery lab (libvirt)

### dr-oracle

Oracle Database DR the storage-replication way: two data centres, each with its
own SAN array, and the arrays copy every block between the sites. The arrays are
Linux VMs (`targetcli` front end, DRBD back end) so both halves of a SAN
replication product are visible and controllable, and the DR site recovers by
opening the replicated filesystems and letting Oracle perform instance crash
recovery.

```bash
cd dr-oracle
ln -s ../../rhel-ha-oracle/software/LINUX.X64_193000_db_home.zip software/
./lab up          # db1, db2, san1, san2 (~17 GB RAM)
./lab storage     # DRBD link, iSCSI exports, LUNs on both hosts
./lab database    # create the database at site A, validate the DR site
./lab status      # DRBD roles, mounts, VIP, instance state
./lab switchover  # planned DR: clean stop, demote, promote, open at site B
./lab failover    # unplanned: power off site A, promote site B, crash recovery
./lab recover     # resync the returned site and switch back
```

`./lab sql "select * from dr_test;"` queries the active site through the floating
address `10.50.40.100:1521`, and `./lab mode async` / `./lab wan 20ms` show what
asynchronous replication and a slow WAN do to the data-loss window.

## RAC lab (libvirt)

### rac-oracle

A two-node RAC cluster: Grid Infrastructure 19c (Clusterware + ASM), node VIPs,
a three-address SCAN served by DNS, and a policy-managed database on `+DATA`.
The five shared LUNs (three for OCR/voting, one DATA, one FRA) come from an LIO
iSCSI target on the host, and each one is presented as `/dev/asm-diskN` through
udev rules that match the LUN's own name.

```bash
cd rac-oracle
./lab up        # host LUNs + two prepared nodes (rac1, rac2)
./lab scan      # publish rac-scan.lab (3 A records) on the lab network (sudo)
./lab status    # storage, ASM devices, DNS, cluster state
./lab grid      # needs LINUX.X64_193000_grid_home.zip in software/
./lab install   # grid + asm + db-software + database
./lab sql "select instance_name, host_name from v\$instance;"
```

RAC needs **two** Oracle homes (Grid Infrastructure and Database), so the grid
zip is the one hard prerequisite. Without it the lab still produces two fully
prepared nodes and `./lab grid` says exactly what is missing.

## Other environments

### oracle-11g

Installs Oracle Database 11g R2 on `boxcutter/oel66` with Puppet. The
`Vagrantfile` names the VM `oracle`, forwards port 1521 (listener) and 1158
(Enterprise Manager), enables X11 forwarding, and reserves 2 GB of RAM.
`setupPuppet.sh` installs Puppet from the Puppet Labs EL6 repository, then
`manifests/base.pp` applies the bundled `oracle` module with `ORACLE_SID=orcl`,
`ORACLE_ROOT=/oracle` and a password you should change in the manifest.

Before `vagrant up`, put the install media in `modules/oracle/files`:

* `linux.x64_11gR2_database_1of2.zip`
* `linux.x64_11gR2_database_2of2.zip`

The module also runs the 11.2.0.1 CVU fixup scripts from
`CVU_11.2.0.1.0_vagrant/`, creates `/etc/init.d/oracle`, and enables the
instance in `/etc/oratab`.

### chef-workstation

Ubuntu `precise64` VM whose `setupChefDk.sh` installs
`chefdk_0.6.2-1_amd64.deb` from the synced folder, plus `vim`. Drop that
package into this directory before provisioning.

### puppet-template

Ubuntu `trusty64` template derived from
[Jeroen Reijn's vagrants](https://github.com/jreijn/vagrants). It runs
`apt-get update`, installs the `elasticsearch-elasticsearch` module (0.4.0) from
Puppet Forge in `install-puppet-modules.sh`, and then applies
`manifests/default.pp`, which installs Elasticsearch 1.3.2 with the
`elasticsearch-head` plugin on `0.0.0.0`.

### windows_2012_r2_standard

VirtualBox VM with a GUI (`opentable/win-2012r2-standard-amd64-nocm`), 2 vCPUs,
8 GB RAM and 256 MB of video memory, reached over WinRM. VirtualBox Guest
Additions are updated only when the host is Windows.

## Notes

* `.vagrant/` directories and the installer media directories
  (`rhel-ha-oracle/software/`, `vcs-oracle/software/`) are git-ignored.
* The Oracle cluster labs use `generic/oracle8` (Oracle Linux 8.9) by default;
  the Oracle 19c base release cannot be built on Oracle Linux 9 (glibc 2.34).
  The `cephfs` lab uses `generic/oracle9` because the current Ceph packages
  (`cephadm`, `ceph-common`) are only built for EL9, and `k8s-cephfs`,
  `k8s-nfs` and `kubevirt-bmc` use the same box so the EL9 labs share one image.
  `k8s-rook` uses `cloud-image/oracle-linux-10` (Oracle Linux 10.1, UEK kernel
  6.12) and grows the box's 40 GB disk back in the Vagrantfile; its
  `kernel-uek-modules` and `kernel-uek-modules-extra-netfilter` packages are
  installed by the provisioning and need one reboot per node.
* `multikernel` is the only lab that runs on Ubuntu: the multikernel packages
  are built against glibc 2.38, which the Oracle Linux 8/9 boxes do not have.
  It asks libvirt for a 12 GB VM with a 40 GB disk, and its pool and kernels
  only exist until the VM reboots.
* Licensed under the [MIT License](LICENSE.md).
