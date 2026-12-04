# Multikernel lab

Several independent Linux kernels running side by side on one machine, without
a hypervisor. This lab turns a single Ubuntu 24.04 VM into a multikernel host
and then boots extra kernels in it, each owning its own CPUs, its own memory
and a container image as its root filesystem.

It follows the upstream
[getting-started guide](https://multikernel.io/getting-started.html) and wires
its steps into `./lab`, so the whole flow is reproducible:

```bash
cd multikernel
./lab up          # create and provision the VM (mk1)
./lab install     # kernel + reboot + kerf + DAXFS + pool + three kernels
./lab status      # what the host pool and each kernel looks like
```

## What it builds

| Piece | Where it lives |
|-------|----------------|
| **Host kernel** | `7.0.14-mk6` from the [multikernel releases](https://github.com/multikernel/linux/releases), built with `CONFIG_MULTIKERNEL` and `CONFIG_MKTTY`, booted by GRUB |
| **Resource pool** | CPUs 4-7 and 4 GB of memory, carved out of the running host at runtime |
| **Kernel `web`** | CPUs 4-5, 1 GB, `httpd:latest` as root filesystem, Apache in the foreground |
| **Kernel `api`** | CPU 6, 1 GB, `redis:7-alpine`, `redis-server` in the foreground |
| **Kernel `shell`** | CPU 7, 1 GB, `alpine:3.21`, a `sleep` that keeps the kernel alive |
| **`kerf`** | The tool that manages the pool and the instance lifecycle |
| **DAXFS** | The out-of-tree filesystem that carries a container image to a spawned kernel |

```
Ubuntu 24.04 VM (libvirt, 8 vCPU, 12 GB RAM)
└── host kernel 7.0.14-mk6, CPUs 0-3
    ├── pool: CPUs 4-7, 4 GB, one contiguous chunk
    ├── kernel web    ── 2 CPUs, 1 GB, httpd:latest  (Apache :80 inside)
    ├── kernel api    ── 1 CPU,  1 GB, redis:7-alpine
    └── kernel shell  ── 1 CPU,  1 GB, alpine
```

Each spawned kernel has its own scheduler, its own network stack and its own
view of its devices; `sudo kerf exec web ...` reaches it over vsock, the same
way `docker exec` reaches a container. Nothing configures the spawn's network
for it, which is why `./lab net api` has to bring loopback up before Redis
answers.

## Requirements

* KVM (`/dev/kvm`), libvirt and Vagrant 2.4+ with `vagrant-libvirt`.
* About 14 GB of free RAM and 10 GB of free disk. The VM is created with
  12 GB of RAM and a 40 GB virtual disk, and the disk image grows to about
  3 GB once `up` and `install` have run.
* Internet access from the VM: the kernel and kerf debs come from GitHub
  releases, the build tooling from the Ubuntu archive, and the container
  images from Docker Hub.
* x86_64: the prebuilt packages exist for `amd64` only. On arm64 the kernel
  and kerf have to be built from source.

## The lab step by step

### 1. Boot the multikernel host

```bash
./lab up        # VM, toolchain, Docker, busybox, dtc
./lab kernel    # installs the kernel package and makes it the GRUB default
./lab boot      # reboots into it, then installs kerf, DAXFS and the initramfs
```

`./lab kernel` verifies the installed kernel really has `CONFIG_MULTIKERNEL`,
`CONFIG_MKTTY`, the memory hotplug options and the vsock transport, and sets
`movablecore=9G` on the boot command line. That parameter is what gives the
kernel a large enough contiguous movable zone to carve the pool from: without
it a 12 GB guest hands over about 3.25 GB, which is not enough for the three
kernels of this lab.

After the reboot, `uname -r` reports `7.0.14-mk6` and the kernel log says:

```
Multikernel messaging system initialized
Initializing multikernel hotplug subsystem
Multikernel support initialized
```

### 2. Set aside the resource pool

```bash
./lab pool
```

```
CPUs:       4 cpus: [4, 5, 6, 7]
Memory:     4.00 GB, Chunk 0x1eb800000 node 0
Pool Avail: 4.00 GB
```

Everything in the pool leaves the host: `nproc` drops to 4 and
`/sys/devices/system/cpu/online` becomes `0-3`. The pool is runtime state, so a
reboot gives the CPUs and memory back and `./lab pool` has to run again.

The size is not free-form, see [Sizing](#sizing-the-pool) below.

### 3. Boot a kernel from a container image

```bash
./lab instances web      # one kernel, or just `./lab instances` for all three
```

That is the three commands of the guide in one step:

```bash
sudo kerf create web --cpus=4-5 --memory=1GB
sudo kerf load   web --kernel=/boot/vmlinuz-$(uname -r) --image=httpd:latest \
                      --initrd=/boot/initramfs-mk-lab.img \
                      --entrypoint="/usr/local/apache2/bin/httpd -DFOREGROUND"
sudo kerf start  web
```

`kerf load --image` unpacks the container image into a DAXFS image in pool
memory, and the spawned kernel mounts that as `/`. The lab records the boot
console in `/var/log/mk-lab/web-console.log`; it is also the first thing to
read when a kernel does not stay up:

```bash
./lab logs web
```

### 4. Run several kernels at once

```bash
./lab instances          # web, api and shell
./lab status
```

Each kernel shows up with its own resources, its own uptime and its own
`/proc`:

```
== Kernel web (active)
    cpus = <0x0 0x4 0x0 0x5>;      uptime: 57 s, cpus: 2, memory: 0.94 GB
== Kernel api (active)
    cpus = <0x0 0x6>;              uptime: 41 s, cpus: 1, memory: 0.94 GB
== Kernel shell (active)
    cpus = <0x0 0x7>;              uptime: 21 s, cpus: 1, memory: 0.94 GB
```

Run something in one of them, the way `docker exec` works:

```bash
./lab exec web /usr/local/apache2/bin/httpd -v
./lab exec api /usr/local/bin/redis-server --version
./lab exec shell /bin/cat /proc/cpuinfo
```

A spawned kernel also gets its own network stack, and that stack starts empty:
loopback is down, so Redis is listening but not reachable until the interface is
brought up.

```bash
./lab exec api /usr/local/bin/redis-cli ping   # Network unreachable
./lab net api                                  # bring loopback up inside the kernel
./lab exec api /usr/local/bin/redis-cli ping   # PONG
```

Attach to a console, and press `Ctrl+]` then `.` to detach:

```bash
./lab console web
```

### 5. Resize and inspect a running kernel

```bash
./lab update web --cpus=4          # drop one CPU from the running kernel
./lab update web --cpus=4-5        # and give it back
./lab dump web                     # the kernel's own device tree
./lab dump                         # the pool's device tree
```

`kerf update` changes CPUs, memory and devices of a live instance. Memory moves
in whole pool regions, so on this VM the only useful sizes are multiples of
1 GB.

### 6. Boot conventionally, from an initramfs

```bash
./lab stop shell        # frees one CPU and one GB for the next kernel
./lab initrd
./lab logs initrd       # the initramfs shell
```

No container image and no DAXFS: the initramfs is the whole system and the
kernel drops to a busybox shell. `kerf exec` does not work here, because
there is no `kerf-init` inside to listen for it — the console is the way in.

### 7. Clean up

```bash
./lab stop web                  # one kernel
./lab cleanup                   # every kernel, then the pool goes back
./lab halt                      # or just power the VM off
./lab clean                     # destroy the VM entirely
```

## How it works

**Host and spawns share one kernel image.** `kerf load` loads
`/boot/vmlinuz-$(uname -r)` into the instance with `kexec_file_load()`, in
multikernel mode, with the instance's device tree as the boot tree. The host
kernel keeps the device tree that describes the pool and every instance, and
`kerf` edits it through overlays in `/sys/fs/multikernel/overlays/new`. You can
read the same trees with `kerf dump --dts` or

```bash
dtc -I dtb -O dts /sys/fs/multikernel/device_tree
```

**DAXFS is a module, so spawned kernels get an initramfs.** Upstream documents
that a spawn needs DAXFS either built in or in an initramfs. The released
kernel builds it as a module, so `./lab kerf` compiles `daxfs.ko`, installs it
for the host, and builds `/boot/initramfs-mk-lab.img` from
[files/initrd-init](files/initrd-init): busybox, `daxfs.ko`, `vsock.ko`,
`mk_transport.ko`. That init loads the modules, mounts the DAXFS image that
`kerf load` built, and `switch_root`s into `/.kerf-init`.

**`kerf exec` is vsock, not SSH.** `kerf-init` is PID 1 inside the container
image. It opens a vsock listener on the multikernel transport and runs the
image entrypoint; `kerf exec` connects to that listener. An initramfs that
does not ship `vsock.ko` and `mk_transport.ko` boots the kernel fine but leaves
`kerf exec` failing with `Address family not supported by protocol`.

## Sizing the pool

Three kernel constraints shape the numbers in the [Vagrantfile](Vagrantfile):

1. **The pool is one contiguous run of physical memory.** The kernel takes it
   out of the host with `alloc_contig_range()`, so it cannot be larger than the
   biggest free range. A fresh 12 GB guest offers about 3.25 GB; the
   `movablecore=9G` boot parameter leaves the kernel 3 GB and turns the rest
   into a movable zone that offers about 8 GB, and the lab takes 4 GB of it.
   If the request fails, `./lab pool` retries once with
   `MK_LAB_POOL_FALLBACK` (3 GB) and says so.
2. **Instances take whole regions, about 1 GB each.** `kerf update` refuses a
   memory change that would leave an instance in a partial region, and
   `kerf create` reserves whole regions too. That is why every kernel here has
   exactly 1 GB.
3. **The pool also holds what the kernels need besides their RAM.** Each DAXFS
   image (`httpd:latest` is about 190 MB) and each loaded kernel image (about
   56 MB) is allocated from the pool. Three 1 GB kernels therefore use about
   3.4 GB of the 4 GB pool, and the pool's own device tree takes another
   100 KB.

To run bigger kernels, raise `MK_LAB_MEMORY` and `MK_LAB_POOL_MEMORY`
together; the instance sizes are in `INSTANCES` in the Vagrantfile.

```bash
MK_LAB_MEMORY=16384 MK_LAB_POOL_MEMORY=6GB ./lab clean
MK_LAB_MEMORY=16384 MK_LAB_POOL_MEMORY=6GB ./lab up
MK_LAB_MEMORY=16384 MK_LAB_POOL_MEMORY=6GB ./lab install
```

## Troubleshooting

| Symptom | Cause and fix |
|---------|----------------|
| `./lab boot` boots the old kernel | Check `/etc/default/grub.d/99-multikernel-lab.cfg` and rerun `./lab kernel`. The default entry is entry 0, the newest kernel. |
| `kerf init` fails with `Cannot allocate memory` | The requested size has no single free range. Reboot (`./lab boot`) and retry, lower `MK_LAB_POOL_MEMORY`, or raise `movablecore`. |
| `kerf create` fails with `exceeds available pool` | The pool is already mostly allocated, including the DAXFS images. `./lab status` shows the free memory; free a kernel with `./lab stop NAME`. |
| A kernel goes straight back to `loaded` | Its entrypoint exited. `./lab logs NAME` shows the console: the entrypoint must be an absolute path, run in the foreground, and not rely on `PATH` (kerf runs it with an empty environment). |
| Apache fails with `getaddrinfo fail` | A musl image without `/etc/resolv.conf` cannot resolve its own name. Use a glibc-based image (`httpd:latest`, not `httpd:alpine`), as the lab does. |
| `kerf exec` says the instance is not active | The spawn is not running; start it with `./lab instances NAME`. |
| `kerf exec` fails with `Address family not supported` | The spawn has no vsock transport: its initramfs must carry `vsock.ko` and `mk_transport.ko`, which `./lab kerf` does. |
| `install: cannot stat '/lib/ld-musl-x86_64.so.1'` | Ubuntu 24.04's `busybox-static` is a musl-linked binary whose loader it does not ship, so it cannot run and the initramfs build stops on the library it asks for. `./lab kerf` detects that, reinstalls `busybox-static` and retries, so re-running `./lab install` is enough. |
| `daxfs: module verification failed` | Expected: the module is out of tree and unsigned, so it taints the kernel. |

## Notes

* The kernel, headers and kerf packages are pinned in the
  [Vagrantfile](Vagrantfile) (`MK_LAB_KERNEL_TAG`, `MK_LAB_KERF_TAG`, …).
* `./lab instances` pulls the container images on first use (Docker Hub).
* The pool, the instances and the DAXFS images all live in RAM and disappear on
  reboot; the VM keeps only the kernel package, kerf, DAXFS and the initramfs.
* Upstream documentation: [getting started](https://multikernel.io/getting-started.html),
  [how it works](https://multikernel.io/how-it-works.html),
  [technology](https://multikernel.io/technology.html),
  [multikernel/linux](https://github.com/multikernel/linux),
  [multikernel/kerf](https://github.com/multikernel/kerf),
  [multikernel/daxfs](https://github.com/multikernel/daxfs).
