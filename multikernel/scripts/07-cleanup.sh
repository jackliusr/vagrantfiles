#!/usr/bin/env bash
# 07-cleanup.sh [NAME...] - shuts down and deletes kernel instances. With names
# it touches only those; without names it removes every instance and returns
# the pool to the host.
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

if [ $# -gt 0 ]; then
  names=("$@")
else
  mapfile -t names < <(instance_names)
fi

for name in "${names[@]}"; do
  status=$(instance_status "$name")
  if [ -z "$status" ]; then
    info "$name does not exist"
    continue
  fi
  log "Removing $name ($status)"
  case "$status" in
    active|loaded)
      # A spawn that does not answer the shutdown request is stopped by
      # taking its CPUs away, which is what --force does.
      kerf kill "$name" >/dev/null 2>&1 || kerf kill --force "$name" >/dev/null 2>&1 || true
      ;;
  esac
  kerf unload "$name" >/dev/null 2>&1 || true
  kerf delete "$name" 2>&1 | sed 's/^/    /' || warn "could not delete $name"
done

if [ $# -eq 0 ]; then
  log "Returning the pool to the host"
  kerf init --cpus=none --memory=none 2>&1 | sed 's/^/    /' || warn "the pool was not released"
  info "online CPUs: $(cat /sys/devices/system/cpu/online)"
fi
