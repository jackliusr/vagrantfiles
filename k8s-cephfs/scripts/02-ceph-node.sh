#!/usr/bin/env bash
# 02-ceph-node.sh - turns a prepared VM into a Ceph server: the Ceph package
# repository, ceph-common/cephadm, the container runtime cephadm deploys
# daemons with, and LVM for ceph-volume. Nothing is bootstrapped here; that is
# 03-ceph-cluster.sh on ceph1.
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
: "${LAB_CEPH_RELEASE:?LAB_CEPH_RELEASE is not set}"

[ "$LAB_ROLE" = ceph ] || die "02-ceph-node.sh configures a Ceph server, not a $LAB_ROLE"

log "Preparing Ceph server $LAB_NODE"

log "Enabling the Ceph $LAB_CEPH_RELEASE package repository"
# Oracle Linux reports itself as RHEL, which is what the Ceph packages are built
# for. The repository keeps its architecture and noarch packages apart, hence
# the two sections.
EL_VERSION=$(rpm -E %rhel 2>/dev/null || true)
case $EL_VERSION in
  '' | *[!0-9]*) EL_VERSION=$(. /etc/os-release && printf '%s' "${VERSION_ID%%.*}") ;;
esac
[ -n "$EL_VERSION" ] || die "cannot work out the EL major version"

LAB_CEPH_MIRROR=${LAB_CEPH_MIRROR:-https://download.ceph.com}
cat > /etc/yum.repos.d/ceph-lab.repo <<EOF
[ceph-lab]
name=Ceph $LAB_CEPH_RELEASE packages for \$basearch
baseurl=${LAB_CEPH_MIRROR%/}/rpm-${LAB_CEPH_RELEASE}/el${EL_VERSION}/\$basearch/
enabled=1
gpgcheck=1
gpgkey=${LAB_CEPH_MIRROR%/}/keys/release.asc

[ceph-lab-noarch]
name=Ceph $LAB_CEPH_RELEASE noarch packages
baseurl=${LAB_CEPH_MIRROR%/}/rpm-${LAB_CEPH_RELEASE}/el${EL_VERSION}/noarch/
enabled=1
gpgcheck=1
gpgkey=${LAB_CEPH_MIRROR%/}/keys/release.asc
EOF
info "repository: $LAB_CEPH_MIRROR/rpm-$LAB_CEPH_RELEASE/el$EL_VERSION"
rpm --import "${LAB_CEPH_MIRROR%/}/keys/release.asc" \
  || rpm --import https://download.ceph.com/keys/release.asc \
  || die "could not import the Ceph signing key - is this VM online?"

log "Installing the Ceph server packages"
# openssh is part of the transaction on purpose: the Ceph and container packages
# pull in a newer libcrypto than the base box's OpenSSH was built against, and
# sshd then refuses to start new sessions ("OpenSSL version mismatch"). Installing
# both in one transaction keeps the binaries and the library in step.
pkgs="ceph-common cephadm podman lvm2 chrony sg3_utils attr openssh openssh-clients openssh-server"
# shellcheck disable=SC2086
if ! dnf install -y $pkgs >/tmp/ceph-k8s-lab-dnf.log 2>&1; then
  tail -20 /tmp/ceph-k8s-lab-dnf.log >&2
  if grep -q '^Killed' /tmp/ceph-k8s-lab-dnf.log; then
    die "dnf was killed, almost certainly for memory: give the VM more RAM (CEPH_K8S_LAB_MEMORY)"
  fi
  die "package installation failed - check the network (CEPH_K8S_LAB_MIRROR) and that this VM is online"
fi
cephadm_version=$(cephadm version 2>/dev/null | awk '/^cephadm version/ { print $3 }' || true)
info "cephadm ${cephadm_version:-not found} on $(. /etc/os-release && echo "$PRETTY_NAME")"

log "Looking for the OSD disks"
# vagrant-libvirt appends the data disks after the root disk. Nothing is
# prepared here: cephadm takes whole devices that are unused, unpartitioned
# and unmounted, which is exactly what `lv.storage` creates.
lsblk -o NAME,SIZE,TYPE,MOUNTPOINT | sed 's/^/    /'
if [ "$(lsblk -dpno NAME | wc -l)" -lt 2 ]; then
  warn "only one whole disk found; OSDs need the extra disks from the Vagrantfile"
fi

save_lab_env
mark_done ceph
log "Node $LAB_NODE prepared as a Ceph server"
