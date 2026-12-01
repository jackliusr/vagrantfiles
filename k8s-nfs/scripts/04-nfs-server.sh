#!/usr/bin/env bash
# 04-nfs-server.sh - runs on the NFS VM and publishes one directory to the three
# cluster nodes only: the export table names their addresses one by one, and
# firewalld opens 2049 (plus rpcbind and mountd for NFSv3 clients) for those
# same addresses and for nothing else.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/k8s-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

require_root
load_lab_env

: "${LAB_NODE:?LAB_NODE is not set}"
: "${LAB_ROLE:?LAB_ROLE is not set}"
: "${LAB_K8S_NODES:?LAB_K8S_NODES is not set}"
: "${LAB_NFS_PATH:?LAB_NFS_PATH is not set}"

[ "$LAB_ROLE" = nfs ] || die "04-nfs-server.sh configures the NFS server, not a $LAB_ROLE"
[ "$LAB_NODE" = "${LAB_NFS_SERVER:-$LAB_NODE}" ] || die "run the NFS step on $LAB_NFS_SERVER (./lab nfs)"

ZONE=${LAB_FIREWALL_ZONE:-public}
EXPORTS_BEGIN="# BEGIN k8s-lab"
EXPORTS_END="# END k8s-lab"

log "Installing the NFS server packages"
status=0
dnf install -y nfs-utils >/tmp/k8s-lab-nfs.log 2>&1 || status=$?
if [ "$status" -ne 0 ]; then
  tail -20 /tmp/k8s-lab-nfs.log >&2
  # The OOM killer leaves no trace in dnf's own log, only in the kernel log.
  if [ "$status" -eq 137 ] || journalctl -k -n 200 --no-pager 2>/dev/null | grep -qi 'killed process'; then
    die "dnf was killed, almost certainly for memory: give the VM more RAM (K8S_LAB_NFS_MEMORY)"
  fi
  die "could not install nfs-utils - is this VM online?"
fi
info "$(rpm -q nfs-utils)"

log "Creating the exported directory"
install -d -m 0777 "$LAB_NFS_PATH"
# no_root_squash below means root in a pod writes as root here, which is what
# the nginx image needs; the directory is world writable so a non-root container
# can write as well.
info "$LAB_NFS_PATH ($(stat -c '%A %U:%G' "$LAB_NFS_PATH"))"

log "Writing /etc/exports and whitelisting the cluster nodes"
# Every cluster node is named explicitly. There is no subnet-wide entry and no
# default client, so a fourth VM on the same bridge cannot mount the export.
clients=$(for ip in $(nfs_client_ips); do nfs_client_option "$ip"; done | paste -sd' ' -)
sed -i "/^${EXPORTS_BEGIN}$/,/^${EXPORTS_END}$/d" /etc/exports
{
  echo "$EXPORTS_BEGIN"
  printf '# Kubernetes nodes only - see ./lab whitelist\n'
  printf '%s %s\n' "$LAB_NFS_PATH" "$clients"
  echo "$EXPORTS_END"
} >> /etc/exports
sed -n "/^${EXPORTS_BEGIN}$/,/^${EXPORTS_END}$/p" /etc/exports | sed 's/^/    /'

systemctl enable --now nfs-server >/dev/null 2>&1 || die "nfs-server did not start"
exportfs -ra || die "exportfs rejected /etc/exports"
systemctl is-active --quiet nfs-server || die "nfs-server is not running"

# SELinux is permissive in this lab, but a boolean that says "this export is
# meant to be read and written" costs nothing and keeps a stricter host working.
setsebool -P nfs_export_all_rw 1 >/dev/null 2>&1 || true

log "Opening the NFS ports to the cluster nodes only (firewalld zone $ZONE)"
systemctl is-active --quiet firewalld \
  || die "firewalld is not running on $LAB_NODE; the whitelist would be export-only"
open_to() {
  local ip=$1 service=$2 rule
  rule=$(printf 'rule family="ipv4" source address="%s/32" service name="%s" accept' "$ip" "$service")
  firewall-cmd --permanent --zone="$ZONE" --remove-rich-rule="$rule" >/dev/null 2>&1 || true
  firewall-cmd --permanent --zone="$ZONE" --add-rich-rule="$rule" >/dev/null
}
for ip in $(nfs_client_ips); do
  for service in nfs mountd rpc-bind; do
    open_to "$ip" "$service"
  done
  info "$ip: nfs, mountd, rpc-bind open"
done
firewall-cmd --reload >/dev/null || die "firewalld could not reload the new rules"

log "Verifying the whitelist"
missing=0
for ip in $(nfs_client_ips); do
  for service in nfs mountd rpc-bind; do
    if ! firewall-cmd --zone="$ZONE" --query-rich-rule="$(printf 'rule family="ipv4" source address="%s/32" service name="%s" accept' "$ip" "$service")" >/dev/null 2>&1; then
      warn "missing firewall rule for $ip/$service"
      missing=1
    fi
  done
done
[ "$missing" -eq 0 ] || die "the firewall whitelist is incomplete"
info "export table:"
exportfs -v | sed 's/^/    /'
info "rich rules:"
firewall-cmd --zone="$ZONE" --list-rich-rules | sed 's/^/    /'

save_lab_env
mark_done nfs
log "$LAB_NODE exports $LAB_NFS_PATH to $(nfs_client_ips | paste -sd' ' -)"
