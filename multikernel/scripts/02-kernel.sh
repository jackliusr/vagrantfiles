#!/usr/bin/env bash
# 02-kernel.sh - installs the multikernel kernel and its headers, makes it the
# boot default, and verifies that the options the lab depends on are enabled.
# The package only takes effect after a reboot, which ./lab boot does.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/mk-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

require_root
load_lab_env

save_lab_env

: "${LAB_KERNEL_TAG:?LAB_KERNEL_TAG is not set}"
: "${LAB_KERNEL_RELEASE:?LAB_KERNEL_RELEASE is not set}"
: "${LAB_KERNEL_DEB_VERSION:?LAB_KERNEL_DEB_VERSION is not set}"

RELEASE=$LAB_KERNEL_RELEASE
BASE=https://github.com/multikernel/linux/releases/download/$LAB_KERNEL_TAG
CACHE=/var/cache/mk-lab
IMAGE_NAME=linux-image-${RELEASE}_${LAB_KERNEL_DEB_VERSION}_amd64.deb
HEADERS_NAME=linux-headers-${RELEASE}_${LAB_KERNEL_DEB_VERSION}_amd64.deb

log "Installing the multikernel kernel $RELEASE"
if dpkg -s "linux-image-$RELEASE" >/dev/null 2>&1; then
  info "$RELEASE is already installed"
else
  fetch "$BASE/$IMAGE_NAME" "$CACHE/$IMAGE_NAME"
  fetch "$BASE/$HEADERS_NAME" "$CACHE/$HEADERS_NAME"
  # The image deb carries the modules, the headers deb is what the DAXFS
  # module is built against, and the deb maintainer scripts run
  # /etc/kernel/postinst.d, which generates the initramfs and updates GRUB.
  DEBIAN_FRONTEND=noninteractive apt-get install -y "$CACHE/$IMAGE_NAME" "$CACHE/$HEADERS_NAME"
fi

[ -r "/boot/vmlinuz-$RELEASE" ] || die "/boot/vmlinuz-$RELEASE is missing after the install"
[ -r "/boot/config-$RELEASE" ] || die "/boot/config-$RELEASE is missing after the install"

log "Verifying the kernel configuration"
missing=
for opt in CONFIG_MULTIKERNEL CONFIG_MKTTY CONFIG_MEMORY_HOTPLUG \
           CONFIG_MEMORY_HOTREMOVE CONFIG_CONTIG_ALLOC; do
  grep -qx "$opt=y" "/boot/config-$RELEASE" || missing="$missing $opt=y"
done
# kerf exec talks to the spawn over vsock, so the transport has to exist.
grep -qx 'CONFIG_VSOCKETS=m' "/boot/config-$RELEASE" \
  || grep -qx 'CONFIG_VSOCKETS=y' "/boot/config-$RELEASE" \
  || missing="$missing CONFIG_VSOCKETS"
grep -qx 'CONFIG_MULTIKERNEL_VSOCKETS=m' "/boot/config-$RELEASE" \
  || grep -qx 'CONFIG_MULTIKERNEL_VSOCKETS=y' "/boot/config-$RELEASE" \
  || missing="$missing CONFIG_MULTIKERNEL_VSOCKETS"
[ -z "$missing" ] || die "the kernel is missing:$missing"
info "CONFIG_MULTIKERNEL, CONFIG_MKTTY, memory hotplug and vsock are enabled"

log "Making $RELEASE the boot default"
# GRUB sorts kernels by version and the multikernel kernel (7.x) is the newest,
# so the top-level entry selects it. A console on ttyS0 also puts the boot on
# the libvirt serial port, which is what `virsh console` shows. movablecore
# gives the kernel a large contiguous movable zone, which is what the pool is
# carved from: without it a 12 GB guest hands over about 3.25 GB.
install -d -m 0755 /etc/default/grub.d
cat > /etc/default/grub.d/99-multikernel-lab.cfg <<'EOF'
# Written by 02-kernel.sh for the multikernel lab.
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_TIMEOUT_STYLE=menu
GRUB_CMDLINE_LINUX_DEFAULT="console=tty0 console=ttyS0,115200n8 movablecore=9G"
EOF
update-grub >/dev/null

default_kernel=$(awk '
  /^menuentry /            { found = 1 }
  found && /vmlinuz-/      { for (i = 1; i <= NF; i++) if ($i ~ /vmlinuz-/) { print $i; exit } }
' /boot/grub/grub.cfg)
case "$default_kernel" in
  *"$RELEASE"*) info "the default entry boots $default_kernel" ;;
  *) die "the default GRUB entry is ${default_kernel:-unknown}, not $RELEASE" ;;
esac

mark_done kernel
log "Kernel $RELEASE installed; run ./lab boot to reboot into it"
