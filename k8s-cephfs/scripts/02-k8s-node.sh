#!/usr/bin/env bash
# 02-k8s-node.sh - turns a prepared VM into a Kubernetes node: swap off, the
# kernel modules and sysctls the CNI and the CephFS FUSE mounter need,
# containerd with the systemd cgroup driver, and kubeadm/kubelet/kubectl from
# the pkgs.k8s.io repository.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/k8s-cephfs-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

require_root
load_lab_env

: "${LAB_NODE:?LAB_NODE is not set}"
: "${LAB_ROLE:?LAB_ROLE is not set}"
: "${LAB_IP:?LAB_IP is not set}"
: "${LAB_K8S_MINOR:?LAB_K8S_MINOR is not set}"

[ "$LAB_ROLE" != ceph ] || die "02-k8s-node.sh does not configure a Ceph server"

log "Preparing Kubernetes node $LAB_NODE ($LAB_ROLE)"

log "Disabling swap"
# The kubelet refuses to start on a node with swap enabled, and the feature gate
# that allows it is still beta.
swapoff -a || die "cannot disable swap"
sed -i -E 's@^([^#].*[[:space:]]swap[[:space:]].*)@#\1@' /etc/fstab
awk '$3 == "swap" && $1 !~ /^#/ { found = 1 } END { exit found }' /etc/fstab \
  || die "a swap entry survived in /etc/fstab"
info "swap off, /etc/fstab cleaned"

log "Loading the kernel modules the CNI and the CSI node plugin need"
# fuse is for ceph-fuse, which the ceph-csi node plugin runs for CephFS mounts.
cat > /etc/modules-load.d/k8s.conf <<'EOF'
overlay
br_netfilter
fuse
EOF
modprobe overlay
modprobe br_netfilter
modprobe fuse

cat > /etc/sysctl.d/99-kubernetes.conf <<'EOF'
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOF
sysctl --system >/dev/null 2>&1 || warn "some sysctl settings were rejected"
info "iptables sees bridged traffic, IPv4 forwarding on"

log "Enabling the containerd repository"
# containerd.io comes from the Docker CE repository: it is built for EL9 and
# ships runc, which saves assembling a runtime from upstream tarballs.
cat > /etc/yum.repos.d/containerd-lab.repo <<'EOF'
[containerd-lab]
name=containerd.io from the Docker CE repository
baseurl=https://download.docker.com/linux/centos/9/$basearch/stable
enabled=1
gpgcheck=1
gpgkey=https://download.docker.com/linux/centos/gpg
EOF

log "Enabling the Kubernetes $LAB_K8S_MINOR repository"
cat > /etc/yum.repos.d/kubernetes.repo <<EOF
[kubernetes]
name=Kubernetes $LAB_K8S_MINOR
baseurl=https://pkgs.k8s.io/core:/stable:/$LAB_K8S_MINOR/rpm/
enabled=1
gpgcheck=1
gpgkey=https://pkgs.k8s.io/core:/stable:/$LAB_K8S_MINOR/rpm/repodata/repomd.xml.key
# The packages of a minor release are version-locked; --disableexcludes lets the
# install below override this.
exclude=kubelet kubeadm kubectl cri-tools kubernetes-cni
EOF

log "Installing containerd, kubeadm, kubelet, kubectl and cri-tools"
if ! dnf install -y containerd.io >/tmp/ceph-k8s-lab-dnf.log 2>&1; then
  tail -20 /tmp/ceph-k8s-lab-dnf.log >&2
  if grep -q '^Killed' /tmp/ceph-k8s-lab-dnf.log; then
    die "dnf was killed, almost certainly for memory: give the VM more RAM (CEPH_K8S_LAB_*_MEMORY)"
  fi
  die "package installation failed - is this VM online?"
fi
# cri-tools is in the same repository but excluded from normal installs, hence
# the explicit --disableexcludes: crictl is the only way to look at the runtime
# from the node when the API server is the thing that is broken.
if ! dnf install -y kubelet kubeadm kubectl cri-tools --disableexcludes=kubernetes \
  >>/tmp/ceph-k8s-lab-dnf.log 2>&1; then
  tail -20 /tmp/ceph-k8s-lab-dnf.log >&2
  die "could not install the Kubernetes packages - is pkgs.k8s.io reachable?"
fi
kubeadm_version=$(kubeadm version -o short 2>/dev/null || true)
[ -n "$kubeadm_version" ] || die "kubeadm is not on PATH after the install"
info "kubeadm $kubeadm_version on $(. /etc/os-release && echo "$PRETTY_NAME")"

log "Configuring containerd"
install -d -m 0755 /etc/containerd
containerd config default > /etc/containerd/config.toml
# The Oracle Linux 9 kernel uses cgroup v2, and the kubelet's default cgroup
# driver is systemd: containerd must agree or every pod fails to start.
sed -i 's/^\([[:space:]]*SystemdCgroup = \)false$/\1true/' /etc/containerd/config.toml
grep -qE '^[[:space:]]*SystemdCgroup = true$' /etc/containerd/config.toml \
  || die "could not switch containerd to the systemd cgroup driver"
# containerd pulls the sandbox (pause) image itself, so it has to be the one
# this kubeadm release expects.
pause_image=$(kubeadm config images list 2>/dev/null | grep '/pause:' | head -n1 || true)
if [ -n "$pause_image" ]; then
  sed -i "s#^\([[:space:]]*sandbox_image = \).*#\1\"$pause_image\"#" /etc/containerd/config.toml
  info "sandbox image $pause_image"
else
  warn "could not work out the pause image from kubeadm; keeping the containerd default"
fi
systemctl enable --now containerd >/dev/null 2>&1 || die "containerd did not start"
systemctl is-active --quiet containerd || die "containerd is not running"
info "containerd $(containerd --version | awk '{ print $3 }') running"

cat > /etc/crictl.yaml <<'EOF'
# Written by 02-k8s-node.sh, so crictl works without extra flags.
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
timeout: 10
EOF

log "Pinning the node address to the lab network"
# Adapter 1 carries the default route, so without this the kubelet would
# register the NAT address and Flannel would run its VXLAN over it.
#
# --node-ip is a kubelet flag, not a kubeadm one, so it goes into the
# environment file that the kubelet unit sources (kubeadm's drop-in reads
# /etc/sysconfig/kubelet, other packaging uses /etc/default/kubelet).
kubelet_env=""
for candidate in /etc/sysconfig/kubelet /etc/default/kubelet; do
  if systemctl cat kubelet 2>/dev/null | grep -q "EnvironmentFile=-$candidate"; then
    kubelet_env=$candidate
    break
  fi
done
if [ -n "$kubelet_env" ]; then
  cat > "$kubelet_env" <<EOF
# Written by 02-k8s-node.sh: register the lab address, not the NAT one.
KUBELET_EXTRA_ARGS="--node-ip=$LAB_IP"
EOF
  info "kubelet reads $kubelet_env (--node-ip=$LAB_IP)"
else
  install -d -m 0755 /etc/systemd/system/kubelet.service.d
  cat > /etc/systemd/system/kubelet.service.d/90-k8s-lab.conf <<EOF
# Written by 02-k8s-node.sh: the kubelet unit does not source an environment
# file, so the lab address is passed through a drop-in of its own.
[Service]
Environment="KUBELET_EXTRA_ARGS=--node-ip=$LAB_IP"
EOF
  info "kubelet drop-in 90-k8s-lab.conf (--node-ip=$LAB_IP)"
fi
systemctl daemon-reload >/dev/null 2>&1 || true

# kubeadm writes the kubelet configuration before the kubelet can do anything
# useful, so starting it now just crashloops until ./lab cluster runs. Enabling
# it is what the kubeadm preflight checks look at.
systemctl enable --now --no-block kubelet >/dev/null 2>&1 || true
systemctl restart kubelet >/dev/null 2>&1 || true
info "kubelet enabled (idle until the node joins a cluster)"

save_lab_env
mark_done k8s
log "Node $LAB_NODE prepared for Kubernetes"
