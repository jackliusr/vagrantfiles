#!/usr/bin/env bash
# 08-initrd.sh [NAME] - boots a kernel the conventional way: from the lab
# initramfs alone, with no container image and no DAXFS root. The initramfs
# shell is the whole system there, and kerf exec does not apply because the
# spawn runs no kerf-init.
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

NAME=${1:-initrd}
CPUS=${LAB_INITRD_CPUS:-7}
MEMORY=${LAB_INITRD_MEMORY:-1GB}
LOG=/var/log/mk-lab/$NAME-console.log
install -d -m 0750 "$(dirname "$LOG")"
[ -r "$LAB_INITRD" ] || die "$LAB_INITRD is missing; run ./lab kerf first"

status=$(instance_status "$NAME")
if [ "$status" = failed ]; then
  warn "$NAME is marked failed, replacing it"
  kerf delete "$NAME" >/dev/null 2>&1 || true
  status=
fi

case "$status" in
  active)
    info "$NAME is already active; ./lab console $NAME attaches to it"
    exit 0
    ;;
  "")
    log "Allocating $NAME: CPUs $CPUS, $MEMORY of the pool"
    kerf create "$NAME" --cpus="$CPUS" --memory="$MEMORY" 2>&1 | sed 's/^/    /' \
      || die "the pool has no room for $NAME; ./lab stop NAME frees a kernel"
    ;;
  *)
    info "$NAME already exists ($(instance_status "$NAME")), reusing it"
    ;;
esac

if [ "$(instance_status "$NAME")" = ready ]; then
  log "Loading the kernel with the initramfs only"
  kerf load "$NAME" --kernel="/boot/vmlinuz-$(uname -r)" --initrd="$LAB_INITRD" \
    2>&1 | sed 's/^/    /' || die "kerf load failed for $NAME"
fi

log "Booting $NAME"
# Leave the console with Ctrl+] and "." (the documented detach) instead of
# killing the client, which can stop the instance with it.
( sleep "${LAB_CONSOLE_SECONDS:-12}"; printf '\035.'; sleep 1 ) \
  | script -q -c "kerf start $NAME --attach" "$LOG" >/dev/null 2>&1 || true

status=$(instance_status "$NAME")
for _ in $(seq 1 20); do
  [ "$status" = active ] && break
  sleep 1
  status=$(instance_status "$NAME")
done

if [ "$status" != active ]; then
  tr -d '\r' < "$LOG" | grep -v '^Script ' | tail -20 | sed 's/^/    /' >&2
  die "$NAME did not stay active (status: ${status:-gone})"
fi

info "$NAME is active with the initramfs as its only filesystem"
info "console log: $LOG"
info "kerf exec does not work here: the spawn runs no kerf-init to listen for it"
