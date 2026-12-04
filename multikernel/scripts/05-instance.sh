#!/usr/bin/env bash
# 05-instance.sh NAME - creates one kernel instance, loads the host kernel and
# a container image into it, boots it, and waits until it is running.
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

NAME=${1:-}
[ -n "$NAME" ] || die "usage: $0 NAME (known kernels: $LAB_INSTANCE_NAMES)"

CPUS=$(instance_env "$NAME" CPUS)
MEMORY=$(instance_env "$NAME" MEMORY)
IMAGE=$(instance_env "$NAME" IMAGE)
ENTRYPOINT=$(instance_env "$NAME" ENTRYPOINT)
[ -n "$CPUS" ] || die "unknown kernel '$NAME' (known kernels: $LAB_INSTANCE_NAMES)"
[ -r "$LAB_INITRD" ] || die "$LAB_INITRD is missing; run ./lab kerf first"

KERNEL=/boot/vmlinuz-$(uname -r)
LOG=/var/log/mk-lab/$NAME-console.log
install -d -m 0750 "$(dirname "$LOG")"

status=$(instance_status "$NAME")
if [ "$status" = failed ]; then
  warn "$NAME is marked failed, replacing it"
  kerf delete "$NAME" >/dev/null 2>&1 || true
  status=
fi

case "$status" in
  active)
    info "$NAME is already active"
    exit 0
    ;;
  "")
    log "Allocating $NAME: CPUs $CPUS, $MEMORY of the pool"
    kerf create "$NAME" --cpus="$CPUS" --memory="$MEMORY" 2>&1 | sed 's/^/    /' || {
      warn "the pool could not give $NAME its $CPUS CPUs and $MEMORY"
      warn "check ./lab status; ./lab cleanup frees everything"
      exit 1
    }
    ;;
  *)
    info "$NAME already exists ($(instance_status "$NAME")), reusing it"
    ;;
esac

if [ "$(instance_status "$NAME")" = ready ]; then
  log "Loading $KERNEL and the $IMAGE root filesystem into $NAME"
  kerf load "$NAME" --kernel="$KERNEL" --image="$IMAGE" \
    --initrd="$LAB_INITRD" --entrypoint="$ENTRYPOINT" 2>&1 | sed 's/^/    /' \
    || die "kerf load failed for $NAME"
fi

wait_active() {
  local _i
  for _i in $(seq 1 30); do
    [ "$(instance_status "$NAME")" = active ] && return 0
    sleep 1
  done
  return 1
}

log "Booting $NAME"
# The console is the only place a spawn explains itself, so the boot is
# recorded through kerf start --attach. script(1) supplies the terminal kerf
# wants, and the console is left the way the documentation says - Ctrl+]
# followed by "." - rather than by killing the client, which can take the
# instance down with it.
( sleep "${LAB_CONSOLE_SECONDS:-12}"; printf '\035.'; sleep 1 ) \
  | script -q -c "kerf start $NAME --attach" "$LOG" >/dev/null 2>&1 || true

if ! wait_active; then
  # The kernel booted (its console is in the log) but is not running any
  # more. Start it once more without the console: that separates a problem in
  # the entrypoint from a console client that was attached for too long.
  if [ "$(instance_status "$NAME")" = loaded ] && ! grep -q 'entrypoint is gone' "$LOG" 2>/dev/null; then
    warn "$NAME stopped when the console was detached, starting it again without one"
    kerf start "$NAME" 2>&1 | sed 's/^/    /' || true
  fi
  if ! wait_active; then
    echo
    warn "$NAME did not stay active (status: $(instance_status "$NAME")); its console ends with:"
    tr -d '\r' < "$LOG" | grep -v '^Script ' | tail -20 | sed 's/^/    /' >&2
    if grep -q 'entrypoint is gone' "$LOG" 2>/dev/null; then
      die "the entrypoint exited: it must be an absolute path that runs in the foreground without PATH"
    fi
    die "$NAME stopped although its entrypoint started; ./lab logs $NAME has the console"
  fi
fi

info "$NAME is active (console log: $LOG)"
