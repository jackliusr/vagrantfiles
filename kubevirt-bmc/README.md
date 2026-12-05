# KubeVirt + KubeVirtBMC lab: two servers with out-of-band management, no hardware

Three Oracle Linux 9 VMs form a `kubeadm` cluster, KubeVirt turns that cluster
into a hypervisor, and two "servers" run on it as virtual machines. Each server
gets its own **virtual BMC**: a `KubeVirtBMC` pod that speaks IPMI and Redfish
for exactly one VM. The lab is driven the way a data centre is — power on, power
off, reset, change the boot device, insert an ISO — and `kubectl` is only used to
*watch* what the BMC did.

```
                          lab network 10.80.1.0/24
  ┌──────────────────────────────────────────────────────────────────┐
  │  k8s1 10.80.1.11      k8s2 10.80.1.12      k8s3 10.80.1.13       │
  │  control plane        worker               worker                │
  │  KubeVirt virt-* pods, one virt-handler per node, Flannel        │
  │                                                                  │
  │  namespace bmc-lab                                               │
  │    ┌───────────────┐      ┌───────────────┐   virtual machines   │
  │    │     edge1     │      │     edge2     │                      │
  │    │ cirros + CD   │      │ cirros + CD   │                      │
  │    └───────┬───────┘      └───────┬───────┘                      │
  │    ┌───────┴───────┐      ┌───────┴───────┐   one BMC per VM     │
  │    │ edge1-virtbmc │      │ edge2-virtbmc │                      │
  │    └───────┬───────┘      └───────┬───────┘                      │
  └────────────┼──────────────────────┼──────────────────────────────┘
               │ NodePort             │ NodePort
    ipmitool ──┘ 623/udp              └── curl /redfish/v1 80/tcp
    from the host or any lab node — kubectl is not part of this path
```

## What gets built

| Component | Implementation |
|-----------|----------------|
| Nodes | `k8s1` (control plane, 4 GB, 2 vCPU), `k8s2` and `k8s3` (workers, 3 GB, 2 vCPU) — Oracle Linux 9, one lab interface plus the libvirt management interface |
| Kubernetes | `kubeadm` from `pkgs.k8s.io` (`v1.35` by default), `containerd.io` with the systemd cgroup driver, `kubelet`/`kubectl` |
| Network | Flannel, pod CIDR `10.244.0.0/16`, VXLAN over the lab interface |
| Hypervisor | KubeVirt `v1.10.0`: `virt-operator`, `virt-api`, `virt-controller`, one `virt-handler` per node, `useEmulation` off when the guest has `/dev/kvm` |
| Feature gate | `DeclarativeHotplugVolumes`, which is what lets a CD-ROM be added to a VM after it was created (virtual media) |
| Storage | `local-path-provisioner` as the default `StorageClass` and CDI `v1.67.0` for `DataVolume` imports |
| BMC | KubeVirtBMC `v0.12.0` plus cert-manager `v1.21.3`: one controller, and per VM a `virtbmc` Deployment, ServiceAccount, RoleBinding and NodePort Service |
| Servers | `edge1` and `edge2`: 1 vCPU, 256 MiB, a cirros container disk and an empty SATA CD-ROM drive, created with `runStrategy: Halted` |
| Credentials | Secret `bmc-credentials` in namespace `bmc-lab`, `admin` / `admin123` (lab only; the same values are in `./lab`) |
| Time sync | `chronyd` on every node; the VMs share the host clock, so no external NTP is needed for a lab |

## Requirements

* KVM (`/dev/kvm`), libvirt, QEMU and Vagrant 2.4+ with `vagrant-libvirt`.
  Nothing on the host needs **sudo**: there is no iSCSI target or other host
  storage in this lab.
* **Nested virtualisation.** KubeVirt runs QEMU *inside* the lab VMs, so each
  lab VM needs `/dev/kvm` and the CPU's `vmx`/`svm` flag. The `Vagrantfile`
  gives the guests `host-passthrough`, which passes them through, but the host
  must allow it:
  ```bash
  cat /sys/module/kvm_intel/parameters/nested   # Y or 1
  cat /sys/module/kvm_amd/parameters/nested     # Y or 1 (default on AMD)
  ```
  AMD hosts usually work as they are; Intel hosts may need
  `modprobe -r kvm_intel && modprobe kvm_intel nested=1`. If the guest ends up
  without `/dev/kvm`, `./lab kubevirt` still installs KubeVirt with
  `useEmulation: true` — every guest instruction is then emulated and a cirros
  boot takes minutes instead of seconds. `./lab status` reports which mode is
  in use.
* ~11 GB RAM free (4 GB + 2 × 3 GB). The Oracle Linux box asks for a 128 GB
  disk per VM, but it is a thin-provisioned qcow2, so only what the guests
  write (a few GB each) is actually used.
* **Internet access from the guests.** The provisioning downloads
  * `containerd.io` from `download.docker.com`, `kubeadm`/`kubelet`/`kubectl`
    from `pkgs.k8s.io`, and `ipmitool`/`jq` from Oracle Linux's repositories,
  * the Flannel manifest from GitHub,
  * the KubeVirt, CDI, cert-manager, KubeVirtBMC and local-path images from
    `quay.io`, `registry.k8s.io`, `gcr.io` and Docker Hub (several GB in total
    across the three nodes),
  * `virtctl` from the KubeVirt release page,
  * the Tiny Core ISO from `tinycorelinux.net` when `./lab media` runs.

  Nothing has to be placed in this directory by hand.

`KUBEVIRT_LAB_K8S_MINOR` picks another Kubernetes minor release, for example
`KUBEVIRT_LAB_K8S_MINOR=v1.34 ./lab up`; use one of the three minor releases
the KubeVirt version was tested against. The other knobs are
`KUBEVIRT_LAB_BOX`, `KUBEVIRT_LAB_CLUSTER`, `KUBEVIRT_LAB_POD_CIDR`,
`KUBEVIRT_LAB_FLANNEL`, `KUBEVIRT_LAB_CPU_MODE`,
`KUBEVIRT_LAB_CONTROL_MEMORY`, `KUBEVIRT_LAB_WORKER_MEMORY`,
`KUBEVIRT_LAB_CPUS`, and one version variable per component:
`KUBEVIRT_LAB_KUBEVIRT_VERSION`, `KUBEVIRT_LAB_KUBEVIRTBMC_VERSION`,
`KUBEVIRT_LAB_CDI_VERSION`, `KUBEVIRT_LAB_CERTMANAGER_VERSION` and
`KUBEVIRT_LAB_LOCALPATH_VERSION`. `KUBEVIRT_LAB_MEDIA_URL` changes the ISO
`./lab media` inserts.

## Quick start

```bash
cd kubevirt-bmc
./lab up         # three provisioned VMs (k8s1-3): base + runtime packages
./lab cluster    # kubeadm init, Flannel, join k8s2 and k8s3 (~5-10 min)
./lab install    # KubeVirt + CDI + storage, then cert-manager + KubeVirtBMC, then the VMs
./lab status     # nodes, KubeVirt, VMs, BMCs and the two NodePort endpoints
```

`./lab install` is `kubevirt`, `bmc` and `vms` in that order. Then drive the
servers:

```bash
./lab demo        # power on edge1 through IPMI, check it over Redfish, force it off
./lab media edge1 # insert a Tiny Core ISO over Redfish and boot from it
./lab eject edge1 # detach the media again
./lab ipmi edge1 chassis power on
./lab redfish edge1 GET /redfish/v1/Systems/1
./lab endpoints   # the IPMI and Redfish address of every BMC
```

## What each provisioning step does

| Step | Script | What it does |
|------|--------|--------------|
| `base` | `scripts/01-base.sh` | Host name, `/etc/hosts` for the three nodes, the 10.80.1.0/24 interface, SELinux permissive, journal size cap, `chronyd`, firewalld off (kubeadm and the NodePort BMCs need a broad port set on an isolated bridge), the shared lab SSH key and passwordless root SSH between the nodes |
| `k8s` | `scripts/02-k8s-node.sh` | Swap off, `overlay`/`br_netfilter` and the bridge sysctls, `containerd.io` with `SystemdCgroup = true` and the kubeadm pause image, the Kubernetes packages, `ipmitool`/`jq`/`curl` as BMC clients, `/dev/kvm` detection (`LAB_KVM`), `--node-ip` pinned to the lab address, and a check that the OpenSSL upgrade which `ipmitool` can drag in did not leave a broken `sshd` behind |
| `cluster` | `scripts/03-cluster.sh` | Runs on `k8s1`: `kubeadm init`, kubeconfig for root and `vagrant`, control-plane taint removed (a single control plane cannot lose quorum, and the VMs should be free to land anywhere), Flannel, then `kubeadm token create --print-join-command` executed on each worker over root SSH |
| `kubevirt` | `scripts/04-kubevirt.sh` | Runs on `k8s1`: local-path provisioner as the default `StorageClass`, CDI, the KubeVirt operator (server-side apply — the v1.10 CRD is larger than the client-side annotation limit), a KubeVirt CR with `DeclarativeHotplugVolumes` and the right `useEmulation`, waits for `virt-handler` on every node, then installs `virtctl` |
| `bmc` | `scripts/05-bmc.sh` | Runs on `k8s1`: cert-manager, then the KubeVirtBMC release manifest (CRD, controller, webhook certificates), then waits for the controller, the serving certificate and the `VirtualMachineBMC` CRD |
| `vms` | `scripts/06-vms.sh` | Runs on `k8s1`: namespace `bmc-lab`, the `bmc-credentials` Secret, `manifests/edge1.yaml` and `manifests/edge2.yaml` (one VirtualMachine and one VirtualMachineBMC each), then waits for every BMC Deployment and Service and prints its NodePorts |
| `status` | `scripts/07-status.sh` | Read-only report for any node: `/dev/kvm` and virt-handler/virt-launcher containers on that node; on the control plane the cluster, KubeVirt, cert-manager, CDI, VMs, VMIs, BMCs, media and the out-of-band endpoints |

`base` and `k8s` run during `vagrant up`; `cluster`, `kubevirt`, `bmc` and
`vms` need the previous ones, so they are `run: "never"` provisioners that
`./lab` launches. All of them are safe to re-run. `./lab provision NODE STEP`
and `./lab sync` re-upload `scripts/` and `manifests/` first, because the VMs
get those directories from file provisioners at `vagrant up` time.

## The out-of-band path

A BMC is not the hypervisor: it is a small appliance with its own address that
happens to control the machine next to it. The lab keeps that separation.

* Each `VirtualMachineBMC` is reconciled into a `virtbmc` pod and a `Service` of
  type `NodePort`. The BMC is therefore reachable at
  `10.80.1.11:<nodePort>/udp` (IPMI) and `http://10.80.1.11:<nodePort>`
  (Redfish) from any machine on the lab network, including the host — the
  cluster's pod network is not involved.
* The clients are `ipmitool` (installed on the nodes) and `curl`, both running
  on `k8s1` for convenience. Nothing in `./lab demo` calls `kubectl` to change
  power state; `kubectl` only reports what happened.
* The BMC authenticates against the `bmc-credentials` Secret. Both protocols use
  the same `admin` / `admin123`; Redfish also supports sessions, `ipmitool -I
  lanplus` uses IPMI 2.0 (RMCP+).

What each BMC action becomes in KubeVirt:

| BMC action | KubeVirt effect |
|------------|-----------------|
| `chassis power on`, Redfish `ResetType: On` | `runStrategy: Always`, the `VirtualMachineInstance` is created |
| `chassis power off`, `ForceOff`, `ForceRestart` | the VMI is stopped immediately, `runStrategy` returns to `Halted` |
| `chassis power soft`, `GracefulShutdown`, `GracefulRestart` | ACPI shutdown/reboot request to the guest |
| `chassis power cycle` | stop, then start |
| `chassis bootdev pxe\|disk\|cdrom [options=persistent,efiboot]`, Redfish `Boot.BootSourceOverrideTarget` | `bootOrder` is patched on the disks/interfaces of the VM template, and the original order is recorded in `VirtualMachineBMC.status.bootOverride` so a one-shot override can be undone |
| Redfish `VirtualMedia.InsertMedia` | a CDI `DataVolume` downloads the ISO, and the volume is hot-plugged into the VM's `cdrom` device |
| Redfish `VirtualMedia.EjectMedia` | the hot-plugged volume is removed again |

`./lab demo` shows the first, third and fifth rows, plus the boot flags read
back with `ipmitool chassis bootparam get 5`.

A one-shot override is applied to the *VM template*, so it takes effect the next
time the VMI is created. That is why the demo changes the boot device while the
machine runs and then powers it off: the next power-on would use it, and
`chassis bootdev none` clears it again.

## Virtual media

`./lab media edge1` is the second half of a BMC's job: making a machine boot
something that is not on its disk.

1. Redfish `VirtualMedia.InsertMedia` with an HTTP(S) URL. The virtbmc pod asks
   CDI for a `DataVolume` and forces the import to start even though the VM is
   stopped.
2. CDI's importer downloads the ISO into a 20 MB `PersistentVolumeClaim` on the
   default `StorageClass` (`local-path`). `./lab media` waits for the
   `DataVolume` to reach `Succeeded`.
3. Redfish `Boot.BootSourceOverrideTarget: Cd` sets the CD-ROM to boot order 1.
4. IPMI `chassis power on` starts the VM, and the VMI comes up with
   `cdrom` first, the tray closed and the ISO attached.

The `VirtualMachineBMC` asks for `volumeMode: Filesystem` on purpose:
`local-path` provisions a directory, not a raw block device, and the upstream
default (`Block`) would never bind there. The VM declares the empty `cdrom`
device in `manifests/edge1.yaml` because hot-plug needs a device to plug into.

Tiny Core draws its console on the emulated screen, so `./lab console` stays
silent while it runs. `./lab eject edge1` followed by a power cycle brings the
VM back to its cirros disk, whose serial console `./lab console edge1` does
show.

## The `./lab` helper

| Command | What it does |
|---------|--------------|
| `up` | `vagrant up --parallel`: create the three VMs and run `base` + `k8s` |
| `cluster` | Control plane, CNI and the two joins |
| `kubevirt` | Storage, CDI, KubeVirt and `virtctl` |
| `bmc` | cert-manager and the KubeVirtBMC controller |
| `vms` | Namespace, credentials, the two VMs and their BMCs |
| `install` | `kubevirt` + `bmc` + `vms` |
| `status` / `endpoints` | Read-only reports |
| `demo` | Powered-off → IPMI power on → Redfish check → boot override → Redfish force off |
| `media [vm]` / `eject [vm]` | Insert an ISO and boot from it / detach it |
| `ipmi VM ARGS...` | `ipmitool -I lanplus` against one BMC, for example `ipmi edge2 chassis power status` |
| `redfish VM METHOD PATH [JSON]` | Raw Redfish call, for example `redfish edge1 PATCH /redfish/v1/Systems/1 '{"Boot":{"BootSourceOverrideEnabled":"Disabled"}}'` |
| `console [vm]` / `virtctl ...` | `virtctl console` / any other `virtctl` command on `k8s1` |
| `kubectl [args]` / `ssh [node]` | `kubectl` on `k8s1` (default `get nodes -o wide`) / a shell on a node |
| `sync` / `provision NODE STEP` | Re-upload `scripts/` and `manifests/`, optionally re-run one provisioning step |
| `halt` / `destroy` / `clean` | Stop the VMs / destroy them / also remove `.runtime/` |

## Troubleshooting

* **`./lab status` says `no /dev/kvm`.** The host has nested virtualisation
  off, or the guest CPU is not `host-passthrough`. Fix the host, then
  `./lab destroy && ./lab up`. KubeVirt still works with `useEmulation: true`,
  it is just slow.
* **A VMI stays in `Scheduling`.** Usually the cirros container disk is still
  being pulled: `./lab kubectl -n bmc-lab describe vmi edge1` and
  `./lab kubectl -n bmc-lab get events --sort-by=.lastTimestamp`.
* **`VirtualMachineBMC` is rejected by the webhook.** cert-manager has to be
  serving before the admission webhook can be called; `./lab bmc` waits for the
  controller and the serving certificate. Re-run it and then `./lab vms`.
* **A `DataVolume` never leaves `Pending`.** `kubectl get storageclass` must show
  `local-path` as default, the CDI pods must be running, and the importer pod
  needs internet access to the ISO URL.
* **`./lab ipmi` says the port is missing.** The BMC Service has not been
  created yet: `./lab kubectl -n bmc-lab get virtualmachinebmc`, then
  `./lab vms`. NodePorts are allocated by Kubernetes, so they change when a
  Service is recreated; `./lab endpoints` always reads the current ones.
* **`kubectl apply` of the KubeVirt operator fails with a long annotation.** Use
  `--server-side`; the lab does, because the v1.10 CRD exceeds the 256 KiB
  client-side apply limit.
* **`sshd` stops accepting connections after provisioning.** Installing
  `ipmitool` can pull an `openssl-libs` newer than the running `sshd` was built
  against; new sessions then die with `OpenSSL version mismatch`. `02-k8s-node.sh`
  tests a fresh loopback connection after the package installs and upgrades the
  SSH packages when it breaks, so this should not happen. If a node is already
  locked out, the lab VMs are disposable: `./lab destroy && ./lab up`, then
  `./lab cluster` and `./lab install` again.
