# Kubernetes + NFS lab: three-node cluster, one NFS server, one shared volume

Three Oracle Linux 9 VMs form a `kubeadm` cluster — one control plane, two
workers — and a fourth VM exports a directory to **those three nodes and nobody
else**. The cluster mounts the export through a statically provisioned
`PersistentVolume`, so one `Deployment` puts a replica on every node and all
three replicas read and write the same directory at the same time.

The lab is built like the other cluster labs in this repository: everything is
declared in the `Vagrantfile`, and a `./lab` helper sequences the steps that need
more than one node.

```
                            lab network 10.70.1.0/24
  ┌────────────────┐   ┌────────────────┐   ┌────────────────┐
  │      k8s1      │   │      k8s2      │   │      k8s3      │
  │   10.70.1.11   │   │   10.70.1.12   │   │   10.70.1.13   │
  │ control plane  │   │     worker     │   │     worker     │
  │ apiserver etcd │   │    Flannel     │   │    Flannel     │
  │    Flannel     │   │                │   │                │
  └────────┬───────┘   └────────┬───────┘   └────────┬───────┘
           │                    │                    │
           └────────────────────┴────────────────────┘
                                │  NFSv4.1, mounted by the kubelet on every node
                      ┌───────────────────┐
                      │        nfs1       │
                      │     10.70.1.21    │
                      │ /srv/nfs/k8s-data │
                      │ export + firewalld│
                      └───────────────────┘
```

## What gets built

| Component | Implementation |
|-----------|----------------|
| Nodes | `k8s1` (control plane, 3 GB, 2 vCPU), `k8s2` and `k8s3` (workers, 2 GB, 2 vCPU) — Oracle Linux 9, one lab interface plus the libvirt management interface |
| Storage server | `nfs1`: Oracle Linux 9, 2 GB, 1 vCPU. Not a cluster member, so the storage stays outside the thing that consumes it |
| Kubernetes | `kubeadm` from `pkgs.k8s.io` (`v1.37` by default), `containerd.io` with the systemd cgroup driver, `kubelet`/`kubectl` |
| Network | Flannel, pod CIDR `10.244.0.0/16`, service CIDR `10.96.0.0/12`, VXLAN over the lab interface |
| Volume | The static `PersistentVolume` `nfs-k8s-data`: 5 Gi, `ReadWriteMany`, `Retain`, NFSv4.1 from `nfs1:/srv/nfs/k8s-data` |
| Claim | `PersistentVolumeClaim` `nfs-k8s-data` in namespace `nfs-demo`, pinned to the volume with `volumeName` |
| Workload | `Deployment` `web`: three `nginx:alpine` replicas, required anti-affinity so each one lands on its own node, `/usr/share/nginx/html` served from the claim |
| Access control | `/etc/exports` lists the three node addresses one by one, and firewalld opens `nfs`, `mountd` and `rpc-bind` for those same three addresses only |
| Time sync | `chronyd` on every node; the VMs share the host clock, so no external NTP is needed for a lab |

## Requirements

* KVM (`/dev/kvm`), libvirt, QEMU and Vagrant 2.4+ with `vagrant-libvirt`
  (`vagrant plugin install vagrant-libvirt`; needs `libvirt-dev`, `libxml2-dev`,
  `zlib1g-dev`, `libxslt1-dev` and a compiler to build the plugin).
  Nothing on the host needs **sudo**: this lab has no iSCSI target.
* ~9 GB RAM free (3 GB + 3 × 2 GB) and ~40 GB disk.
* **Internet access from the guests.** The provisioning downloads
  * the `containerd.io` and `nfs-utils` RPMs from `download.docker.com` and
    Oracle Linux's repositories,
  * `kubeadm`, `kubelet` and `kubectl` from `pkgs.k8s.io` (~90 MB per node),
  * the Flannel manifest from GitHub (applied on `k8s1`),
  * the control plane, Flannel and `nginx:alpine` images from
    `registry.k8s.io` and Docker Hub (well under 1 GB per node).

  Nothing has to be placed in this directory by hand, unlike the Oracle labs.

`K8S_LAB_MINOR` picks another Kubernetes minor release, for example
`K8S_LAB_MINOR=v1.36 ./lab up`; use a minor that still has a
`pkgs.k8s.io/core:/stable:/<minor>` repository. The other knobs are
`K8S_LAB_BOX`, `K8S_LAB_CLUSTER`, `K8S_LAB_POD_CIDR`, `K8S_LAB_FLANNEL`,
`K8S_LAB_CONTROL_MEMORY`, `K8S_LAB_WORKER_MEMORY`, `K8S_LAB_NFS_MEMORY`,
`K8S_LAB_CPUS` and `K8S_LAB_FIREWALL_ZONE`.

## Quick start

```bash
cd k8s-nfs
./lab up        # four provisioned VMs (k8s1-3, nfs1) — base + runtime packages
./lab nfs       # export the directory and whitelist the three cluster nodes
./lab cluster   # kubeadm init, Flannel, join k8s2 and k8s3 (~5-15 min)
./lab storage   # namespace, PV, PVC, Deployment
./lab status    # nodes, pods, volume, claim and export state
```

`./lab install` runs the middle three steps in one go.

Then look at it:

```bash
./lab kubectl -n nfs-demo get pods -o wide     # one replica per node
./lab demo                                     # write through one pod, read through another
./lab whitelist                                # export table, firewall rules, port probe
./lab kubectl -n nfs-demo get pvc nfs-k8s-data -o wide
```

## What each provisioning step does

| Step | Script | What it does |
|------|--------|--------------|
| `base` | `scripts/01-base.sh` | Host name, `/etc/hosts` for all four nodes, the 10.70.1.0/24 interface, SELinux permissive, journal size cap, `chronyd`, firewall policy (off on the cluster nodes, kept on `nfs1`), the shared lab SSH key and passwordless root SSH between the nodes |
| `k8s` | `scripts/02-k8s-node.sh` | Swap off, `overlay`/`br_netfilter` plus the bridge sysctls, `containerd.io` with `SystemdCgroup = true` and the `kubeadm` pause image, `kubeadm`/`kubelet`/`kubectl` from `pkgs.k8s.io`, `nfs-utils` for the NFS mount, `--node-ip` pinned to the lab address |
| `cluster` | `scripts/03-cluster.sh` | Runs on `k8s1`: `kubeadm init`, kubeconfig for root and `vagrant`, control-plane taint removed (a single control plane cannot lose quorum and the lab wants a replica per node), Flannel, then `kubeadm token create --print-join-command` executed on each worker over root SSH |
| `nfs` | `scripts/04-nfs-server.sh` | Runs on `nfs1`: `nfs-utils`, `/srv/nfs/k8s-data`, the `/etc/exports` block naming the three node addresses, `exportfs -ra`, and the firewalld rich rules that open `nfs`/`mountd`/`rpc-bind` to those addresses |
| `storage` | `scripts/05-storage.sh` | Runs on `k8s1`: namespace, `manifests/pv.yaml`, `manifests/pvc.yaml` (waits for `Bound`), `manifests/deployment.yaml`, then waits for the rollout |
| `status` | `scripts/06-status.sh` | Read-only report for any node: components and NFS mounts on the cluster nodes, export table and whitelist on `nfs1`, nodes/pods/PV/PVC/Deployment on the control plane |

`base` and `k8s` run during `vagrant up`; `nfs`, `cluster` and `storage` need
every node (and each other), so they are `run: "never"` provisioners that `./lab`
launches. All of them are safe to re-run.

## How the whitelist works

Both halves name the same three addresses, and neither has a subnet-wide or
wildcard entry:

```
# /etc/exports on nfs1
/srv/nfs/k8s-data 10.70.1.11(rw,sync,no_subtree_check,no_root_squash) \
                  10.70.1.12(...) 10.70.1.13(...)

# firewalld, zone public
rule family="ipv4" source address="10.70.1.11/32" service name="nfs" accept
... mountd, rpc-bind, and the same three services for .12 and .13
```

The export table decides which clients may mount; the firewall decides which
clients can even reach the port. `./lab whitelist` shows both and probes port
2049 from two places: `k8s1`, which is whitelisted and answers `open`, and the
host's bridge address `10.70.1.1`, which sits on the same subnet but is **not**
whitelisted and comes back `blocked`. That is the whole point of the fourth VM
being separate from the cluster.

`no_root_squash` is deliberate: the pod process is root inside the container
(that is how `nginx:alpine` starts), and without it the init container could not
write the directory. The export is only reachable from the three nodes, so the
practical exposure is the cluster itself, not the lab network.

## The storage chain

`manifests/pv.yaml` → `manifests/pvc.yaml` → `manifests/deployment.yaml`.

* The PV is **static**: `storageClassName: ""` means no controller will try to
  provision it dynamically, and a default StorageClass cannot claim the PVC.
* The PVC pins itself to that one volume with `volumeName`, so the binding cannot
  drift if more volumes appear.
* 5 Gi is a scheduling label only — NFS does not enforce capacity. The number has
  to match on both sides for the binding to succeed.
* `ReadWriteMany` is what the workload needs: three pods on three nodes write the
  same directory concurrently. A block volume (EBS-like) would only allow
  `ReadWriteOnce`.
* `Retain` keeps the PV object if the claim is deleted, because the data lives on
  `nfs1` and deleting a Kubernetes object must not imply deleting it.
* The Deployment uses required anti-affinity, so it needs one node per replica.
  The lab has exactly three schedulable nodes (`./lab cluster` removes the
  control-plane taint) and `maxSurge: 0`, so a rollout never asks for four pods.

This lab uses the in-tree NFS volume type on purpose: the goal is to see PV/PVC
binding, not to deploy a CSI driver. A production cluster would run
`csi-driver-nfs` (or a storage appliance's driver) to get dynamic provisioning,
per-PVC quotas and snapshots.

## Verification

```bash
./lab status                  # everything, node by node
./lab demo                    # the shared directory, through three pods
./lab whitelist               # the export and the firewall, including a refusal
./lab kubectl -n nfs-demo get pvc nfs-k8s-data -o wide
```

`./lab demo` lists `/usr/share/nginx/html` from each pod (every replica sees the
other replicas' `hello-<pod>.txt`), writes a timestamped file through one pod,
reads it back through another, and finds the same file on `nfs1`. The mount is
also visible from the node:

```bash
./lab kubectl -n nfs-demo exec deploy/web -- df -h /usr/share/nginx/html
mount | grep nfs                       # inside a node: /var/lib/kubelet/pods/.../nfs-k8s-data
```

## Things to try

* `./lab kubectl -n nfs-demo scale deploy/web --replicas=1`, delete the pod,
  scale back up: the init container finds the other replicas' files still there,
  because the data never lived in the pod.
* `./lab kubectl -n nfs-demo rollout restart deploy/web` — a new set of pods
  mounts the same export.
* Delete and recreate the claim: the PV stays `Released`/`Available` with its
  data (`Retain`), and `./lab storage` binds a new claim to it again.
* `./lab kubectl cordon k8s3` then `./lab kubectl -n nfs-demo delete pod -l app=web`:
  with three replicas and two schedulable nodes the third pod stays `Pending`
  with an anti-affinity message — the constraint is real, not decoration.
* Script the whitelist from outside: `vagrant ssh k8s1 -c 'sudo showmount -e nfs1'`
  works, the same command from the host does not.

## Limitations of this lab

* One control plane: no etcd quorum, no API server HA. Losing `k8s1` stops the
  cluster until it is back.
* `nfs1` is a single point of failure for the volume, and the PV mounts with
  `hard`: while the server is down the pods that use the directory block instead
  of returning I/O errors. That is the correct trade-off for data integrity, but
  it means `kubectl delete pod` on those pods waits too.
* No capacity enforcement, no snapshots, no dynamic provisioning — see above.
* firewalld is disabled on the cluster nodes: kubeadm, Flannel and the kubelet
  need a broad, release-dependent port set on an isolated bridge. Only `nfs1`
  keeps a firewall, because that is where the whitelist is.
* The control-plane taint is removed so all three nodes run pods. Do not copy
  that habit into a multi-control-plane cluster.

## Troubleshooting

| Symptom | Where to look |
|---------|---------------|
| A pod is `Pending` with `didn't match pod anti-affinity rules` | Fewer than three `Ready` nodes: `./lab kubectl get nodes`; the deployment needs one node per replica |
| Pods stuck in `ContainerCreating` | `./lab kubectl -n nfs-demo describe pod ...` — the events show `mount.nfs: access denied by server` (address not whitelisted) or a timeout (firewall, or `nfs1` down). From the node: `showmount -e nfs1` |
| `mount.nfs: Connection timed out` | `./lab nfs` again if the node addresses changed; `./lab status` shows the export table and rules |
| A node stays `NotReady` | `vagrant ssh k8s2 -c 'sudo journalctl -u kubelet -n 100'`, and `sudo crictl ps` to see whether containerd runs |
| A node registered `192.168.121.x` instead of its lab address | `--node-ip` did not reach the kubelet: check `/etc/sysconfig/kubelet` (or the `90-k8s-lab.conf` drop-in), re-run `./lab provision k8s2 k8s`, then rejoin |
| Flannel pods `CrashLoopBackOff` | `br_netfilter` and `net.ipv4.ip_forward` — both set in `02-k8s-node.sh`; check `sysctl net.bridge.bridge-nf-call-iptables` |
| `dnf` is killed during provisioning | Not enough RAM: raise `K8S_LAB_WORKER_MEMORY` / `K8S_LAB_CONTROL_MEMORY` |
| The claim stays `Pending` | `./lab kubectl describe pvc -n nfs-demo nfs-k8s-data`: size, access mode or `storageClassName` differ from the PV |

## Teardown

```bash
./lab halt      # stop the VMs, keep the cluster and the files
./lab destroy   # delete the VMs (and with nfs1, the exported directory)
./lab clean     # destroy and remove .runtime/ (the shared lab SSH key)
```

The `Retain` reclaim policy protects the PV object inside the cluster; it cannot
protect the data from deleting the VM that holds it. Take a VM snapshot or copy
`/srv/nfs/k8s-data` out of `nfs1` first if it matters.
