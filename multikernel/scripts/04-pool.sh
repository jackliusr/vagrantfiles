#!/usr/bin/env bash
# 04-pool.sh - sets aside the CPUs and memory the other kernels are allocated
# from. The kernel carves the pool out of a single contiguous range, so the
# size is not free-form: the lab asks for the configured size and falls back
# to a smaller one that still fits.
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

: "${LAB_POOL_CPUS:?LAB_POOL_CPUS is not set}"
: "${LAB_POOL_MEMORY:?LAB_POOL_MEMORY is not set}"
: "${LAB_POOL_FALLBACK:?LAB_POOL_FALLBACK is not set}"

# grow_pool SIZE - shape the pool, releasing what is left first when the
# kernel cannot reach the size from the current pool.
grow_pool() {
  local size=$1
  kerf init --cpus="$LAB_POOL_CPUS" --memory="$size" 2>&1 | sed 's/^/    /' && return 0
  # A pool left behind by a failed attempt can have a half-written device tree,
  # and then every later command fails to parse it: start from a clean slate.
  kerf init --cpus=none --memory=none >/dev/null 2>&1 || true
  kerf init --cpus="$LAB_POOL_CPUS" --memory="$size" 2>&1 | sed 's/^/    /'
}

log "Pooling CPUs $LAB_POOL_CPUS and $LAB_POOL_MEMORY"
chosen=$LAB_POOL_MEMORY
if ! grow_pool "$chosen"; then
  warn "$chosen could not be pooled on this boot"
  chosen=$LAB_POOL_FALLBACK
  warn "falling back to $chosen; that leaves room for one kernel fewer"
  grow_pool "$chosen" || die "the pool could not be created; reboot with ./lab boot and try again"
fi

pool_bytes=$(kerf show 2>/dev/null \
  | awk -F'[()]' '/Pool Available:/ { split($2, a, " "); print a[1]; exit }')
[ -n "${pool_bytes:-}" ] || die "kerf show reports no pool; check dmesg"
info "pool: $chosen from CPUs $LAB_POOL_CPUS, $(awk -v b="$pool_bytes" 'BEGIN { printf "%.2f GB", b / 1073741824 }') available"

save_lab_env

# The pool hands memory out in whole regions of about 1 GB, and the instance
# allocations have to stay below the pool size because the pool's own device
# tree lives in the memory it manages.
wanted=0
for name in $LAB_INSTANCE_NAMES; do
  size=$(instance_env "$name" MEMORY)
  case "$size" in
    *GB) wanted=$((wanted + ${size%GB} * 1024 * 1024 * 1024)) ;;
    *MB) wanted=$((wanted + ${size%MB} * 1024 * 1024)) ;;
  esac
done
if [ "$wanted" -ge "$pool_bytes" ]; then
  warn "the kernels of this lab ($((wanted / 1073741824)) GB in total) do not fit in the pool"
  warn "raise MK_LAB_POOL_MEMORY before ./lab up, or start fewer kernels"
fi

kerf show | sed 's/^/    /'
mark_done pool
log "Pool ready; next: ./lab instances"
