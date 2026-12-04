#!/usr/bin/env bash
# 03-kerf.sh - installs kerf, builds and loads the out-of-tree DAXFS module,
# and builds the small initramfs a spawned kernel needs. Runs on the
# multikernel kernel, so ./lab boot calls it right after the reboot.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/mk-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

require_root
require_mk_kernel
load_lab_env

save_lab_env

: "${LAB_KERF_TAG:?LAB_KERF_TAG is not set}"
: "${LAB_KERF_VERSION:?LAB_KERF_VERSION is not set}"

KERNEL=$(uname -r)
CACHE=/var/cache/mk-lab

# busybox_for_initramfs - the busybox the lab initramfs uses. It is the shell,
# mount and switch_root of a spawned kernel, so a binary that cannot start is
# worse than none. Ubuntu 24.04 has shipped a musl-linked busybox-static
# without the loader it asks for: the file is there, exec fails with ENOENT,
# and the initramfs would boot into nothing. Repair that first, and only fall
# back to the busybox that initramfs-tools ships when the repair fails.
busybox_for_initramfs() {
  local pkg candidate
  if [ -x /usr/bin/busybox ] && /usr/bin/busybox true >/dev/null 2>&1; then
    printf '%s\n' /usr/bin/busybox
    return 0
  fi

  for pkg in busybox-static busybox; do
    warn "/usr/bin/busybox does not run, reinstalling $pkg"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall "$pkg" >/dev/null 2>&1 || true
    if [ -x /usr/bin/busybox ] && /usr/bin/busybox true >/dev/null 2>&1; then
      printf '%s\n' /usr/bin/busybox
      return 0
    fi
  done

  for candidate in /usr/lib/initramfs-tools/bin/busybox /bin/busybox; do
    [ -x "$candidate" ] || continue
    if "$candidate" true >/dev/null 2>&1; then
      warn "using $candidate; /usr/bin/busybox is broken"
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  return 1
}

log "Installing kerf $LAB_KERF_VERSION"
KERF_DEB=$CACHE/kerf_${LAB_KERF_VERSION}_amd64.deb
if dpkg -s kerf >/dev/null 2>&1; then
  info "kerf is already installed"
else
  fetch "https://github.com/multikernel/kerf/releases/download/$LAB_KERF_TAG/kerf_${LAB_KERF_VERSION}_amd64.deb" \
    "$KERF_DEB"
  DEBIAN_FRONTEND=noninteractive apt-get install -y "$KERF_DEB"
fi
info "$(kerf --version)"
command -v dtc >/dev/null 2>&1 || warn "dtc is missing, ./lab dump needs it"

log "Building DAXFS for $KERNEL"
install -d -m 0750 "$LAB_STATE_DIR"
# DAXFS is what hands a container image to a spawned kernel as its root
# filesystem; kerf does not load or build it.
if [ -d /opt/daxfs/.git ]; then
  git -C /opt/daxfs pull --ff-only --quiet || warn "could not update /opt/daxfs, using the local tree"
else
  git clone --quiet https://github.com/multikernel/daxfs.git /opt/daxfs
fi
make -C /opt/daxfs -j"$(nproc)" >"$LAB_STATE_DIR/daxfs-build.log" 2>&1 \
  || { tail -20 "$LAB_STATE_DIR/daxfs-build.log" >&2; die "the DAXFS build failed"; }
DAXFS_KO=$(find /opt/daxfs -name daxfs.ko -print -quit)
[ -n "$DAXFS_KO" ] || die "the DAXFS build produced no daxfs.ko"
install -D -m 0644 "$DAXFS_KO" "$LAB_MODDIR/extra/daxfs.ko"
depmod -a "$KERNEL"
if lsmod | grep -q '^daxfs'; then
  info "daxfs is already loaded"
else
  modprobe daxfs
fi
lsmod | grep -q '^daxfs' || die "daxfs did not load"
info "daxfs $(modinfo -F version daxfs 2>/dev/null || echo loaded) loaded (the unsigned module taints the kernel)"
printf 'daxfs\n' > /etc/modules-load.d/multikernel-lab.conf

log "Building the lab initramfs"
# The released kernel builds DAXFS and the multikernel vsock transport as
# modules, and a spawned kernel has no module tree: the modules travel in an
# initramfs that mounts the daxfs root and switch_roots into it.
INITRD_SRC=/opt/mk-lab/initrd
rm -rf "$INITRD_SRC"
install -d "$INITRD_SRC/bin" "$INITRD_SRC/vsock" "$INITRD_SRC/proc" \
  "$INITRD_SRC/sys" "$INITRD_SRC/dev" "$INITRD_SRC/newroot"
BUSYBOX=$(busybox_for_initramfs) || die "no usable busybox (apt-get install --reinstall busybox-static)"
info "initramfs busybox: $BUSYBOX"
install -m 0755 "$BUSYBOX" "$INITRD_SRC/bin/busybox"
# The distribution busybox is dynamically linked, so the initramfs needs its
# interpreter and libraries at the same paths as the host. ldd also names the
# interpreter the binary asks for, which is not always the file that exists.
while read -r lib; do
  [ -e "$lib" ] || continue
  case "$lib" in
    /*) install -D -m 0755 "$lib" "$INITRD_SRC$lib" ;;
  esac
done < <(ldd "$BUSYBOX" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^\//) print $i }')
for applet in sh mount umount mkdir cat switch_root insmod sleep ls echo; do
  ln -sf busybox "$INITRD_SRC/bin/$applet"
done
chroot "$INITRD_SRC" /bin/busybox true \
  || die "the busybox in the initramfs does not run; it needs its libraries"
install -m 0644 "$DAXFS_KO" "$INITRD_SRC/daxfs.ko"
for module in vsock mk_transport; do
  path=$(modinfo -n "$module" 2>/dev/null) || die "no $module module for $KERNEL"
  install -m 0644 "$path" "$INITRD_SRC/vsock/$(basename "$path")"
done
install -m 0755 "$LAB_STAGING/initrd-init" "$INITRD_SRC/init"
( cd "$INITRD_SRC" && find . | cpio -o -H newc 2>/dev/null | gzip -9 ) > "$LAB_INITRD"
[ -s "$LAB_INITRD" ] || die "the initramfs was not created"
info "$LAB_INITRD ($(du -h "$LAB_INITRD" | cut -f1)) carries daxfs.ko, vsock.ko and mk_transport.ko"
info "kernel: $KERNEL, kerf: $(kerf --version | awk '{ print $3 }')"

mark_done kerf
log "kerf and the kernel modules are ready; next: ./lab pool"
