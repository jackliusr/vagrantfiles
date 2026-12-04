#!/usr/bin/env bash
# 06-status.sh - prints the host kernel, the resource pool, and what each
# spawned kernel sees of its own CPUs and memory. Safe to run at any time.
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/mk-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

load_lab_env

section() { printf '\n== %s\n' "$*"; }

section "Host kernel"
printf '    %s on %s\n' "$(uname -r)" "${LAB_NODE:-?}"
if [ -r "/boot/config-$(uname -r)" ]; then
  printf '    multikernel: %s, mktty: %s, vsock transport: %s\n' \
    "$(awk -F= '/^CONFIG_MULTIKERNEL=/ { print $2 }' "/boot/config-$(uname -r)")" \
    "$(awk -F= '/^CONFIG_MKTTY=/ { print $2 }' "/boot/config-$(uname -r)")" \
    "$(awk -F= '/^CONFIG_MULTIKERNEL_VSOCKETS=/ { print $2 }' "/boot/config-$(uname -r)")"
fi
printf '    online CPUs: %s, processes: %s\n' \
  "$(cat /sys/devices/system/cpu/online)" "$(nproc)"
printf '    memory: %s total, %s available\n' \
  "$(awk '/MemTotal/ { printf "%.1f GB", $2 / 1048576 }' /proc/meminfo)" \
  "$(awk '/MemAvailable/ { printf "%.1f GB", $2 / 1048576 }' /proc/meminfo)"
printf '    daxfs module: %s\n' "$(lsmod | awk '$1 == "daxfs" { print "loaded" }' | grep . || echo 'not loaded')"
printf '    kerf: %s\n' "$(kerf --version 2>/dev/null || echo 'not installed (./lab kerf)')"

section "Resource pool and kernels"
if kerf show >/dev/null 2>&1; then
  kerf show | sed 's/^/    /'
else
  printf '    no pool yet (./lab pool)\n'
fi

for name in $(instance_names); do
  status=$(instance_status "$name")
  section "Kernel $name ($status)"
  kerf dump --dts "$name" 2>/dev/null \
    | awk '/memory-bytes|cpus =/ { print "    " $0 }'
  if [ "$status" != active ]; then
    printf '    not running; its console log is /var/log/mk-lab/%s-console.log\n' "$name"
  elif timeout 5 kerf exec "$name" /bin/cat /proc/uptime >/dev/null 2>&1; then
    printf '    uptime: %s s, cpus: %s, memory: %s\n' \
      "$(kerf exec "$name" /bin/cat /proc/uptime 2>/dev/null | awk '{ printf "%d", $1 }')" \
      "$(kerf exec "$name" /bin/cat /proc/cpuinfo 2>/dev/null | grep -c '^processor')" \
      "$(kerf exec "$name" /bin/cat /proc/meminfo 2>/dev/null | awk '/MemTotal/ { printf "%.2f GB", $2 / 1048576 }')"
    printf '    pid 1: %s\n' \
      "$(kerf exec "$name" /bin/cat /proc/1/cmdline 2>/dev/null | tr '\0' ' ')"
  else
    # No kerf-init inside: an initramfs-only boot answers on its console only.
    printf '    running without kerf-init (no exec); console log: /var/log/mk-lab/%s-console.log\n' "$name"
  fi
done
