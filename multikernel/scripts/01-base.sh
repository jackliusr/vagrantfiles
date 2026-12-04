#!/usr/bin/env bash
# 01-base.sh - turns the VM into a multikernel lab host: the build toolchain
# and the kernel headers the out-of-tree DAXFS module needs, Docker (kerf
# builds the DAXFS image from a container image), the busybox the lab
# initramfs carries, and the Kerf dependencies.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/mk-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

require_root
load_lab_env

: "${LAB_NODE:?LAB_NODE is not set}"

log "Preparing lab host $LAB_NODE"
hostnamectl set-hostname "$LAB_NODE"
info "hostname -f: $(hostname -f 2>/dev/null || echo unknown)"

log "Keeping the distribution kernel upgrades out of the lab"
# The lab installs its own kernel and pins it as the boot default; an
# unattended upgrade would add another entry and could overtake it.
systemctl disable --now unattended-upgrades >/dev/null 2>&1 || true
systemctl mask --now apt-daily.timer apt-daily-upgrade.timer unattended-upgrades \
  >/dev/null 2>&1 || true
info "unattended-upgrades and the apt timers are disabled"

log "Installing the toolchain and the Kerf dependencies"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
# The kerf package depends on python3-{click,yaml,pyudev,cryptography,libfdt,
# zstandard,lz4}; they all come from main/universe.
apt-get install -y --no-install-recommends \
  build-essential git curl ca-certificates cpio busybox kmod \
  device-tree-compiler docker.io \
  python3-click python3-yaml python3-pyudev python3-cryptography \
  python3-libfdt python3-zstandard python3-lz4
info "$(. /etc/os-release && echo "$PRETTY_NAME"), gcc $(gcc -dumpfullversion), docker $(docker --version | awk '{ print $3 }' | tr -d ,)"

log "Starting Docker"
# kerf shells out to the docker CLI to pull the image and unpack its rootfs.
systemctl enable --now docker >/dev/null 2>&1 || die "docker did not start"
for _ in $(seq 1 30); do docker info >/dev/null 2>&1 && break; sleep 1; done
docker info >/dev/null 2>&1 || die "the Docker daemon does not answer"
usermod -aG docker vagrant
info "docker $(docker info --format '{{ .ServerVersion }}') is running"

log "Sizing the journal"
install -d -m 0755 /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-mk-lab.conf <<'EOF'
[Journal]
# The kernel package and the container images are large; keep the log small.
SystemMaxUse=512M
EOF
systemctl restart systemd-journald >/dev/null 2>&1 || warn "could not restart systemd-journald"

log "Recording the lab environment"
save_lab_env
mark_done base
log "Lab host $LAB_NODE prepared; next: ./lab kernel"
