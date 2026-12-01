#!/usr/bin/env bash
# 01-base.sh - turns a VM into a Kubernetes/NFS lab node: host name and name
# resolution for every node of the lab, the dedicated lab interface, SELinux
# permissive, time synchronisation, the firewall policy of the node's role, and
# passwordless root SSH between the nodes.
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
: "${LAB_IP:?LAB_IP is not set}"
: "${LAB_NIC_MAC:?LAB_NIC_MAC is not set}"
: "${LAB_PUBLIC_NETWORK:?LAB_PUBLIC_NETWORK is not set}"
: "${LAB_K8S_NODES:?LAB_K8S_NODES is not set}"
: "${LAB_NFS_NODES:?LAB_NFS_NODES is not set}"

log "Preparing lab node $LAB_NODE ($LAB_ROLE)"

log "Setting the host name"
hostnamectl set-hostname "$LAB_NODE"

log "Writing name resolution for the lab nodes"
# kubelet, kubeadm and the NFS client all use the short names, and the box adds
# a "127.0.1.1 <name>" line that would resolve them to a loopback address.
HOSTS_BEGIN="# BEGIN k8s-lab"
HOSTS_END="# END k8s-lab"
sed -i "/^${HOSTS_BEGIN}$/,/^${HOSTS_END}$/d" /etc/hosts
lab_names=$(lab_all_nodes | paste -sd'|' -)
sed -i -E "/^127\.[0-9.]+[[:space:]]+.*\b(${lab_names})\b/d" /etc/hosts
{
  echo "$HOSTS_BEGIN"
  for name in $(lab_all_nodes); do
    printf '%s %s\n' "$(node_ip "$name")" "$name"
  done
  echo "$HOSTS_END"
} >> /etc/hosts

self_resolved=$(getent hosts "$LAB_NODE" | awk 'NR == 1 { print $1 }' || true)
[ "$self_resolved" = "$LAB_IP" ] \
  || die "$LAB_NODE resolves to ${self_resolved:-nothing}, expected $LAB_IP (check /etc/hosts)"
info "$LAB_NODE = $self_resolved, hostname -f says $(hostname -f)"

log "Relaxing SELinux"
setenforce 0 2>/dev/null || true
sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
info "SELinux permissive ($(getenforce 2>/dev/null || echo unknown))"

log "Configuring the firewall for a $LAB_ROLE node"
if [ "$LAB_ROLE" = nfs ]; then
  # nfs1 keeps firewalld: its rules are the second half of the whitelist, and
  # 04-nfs-server.sh opens 2049 (and rpcbind) to the cluster nodes only.
  systemctl enable --now firewalld >/dev/null 2>&1 || die "firewalld did not start"
  info "firewalld running, no NFS port is open yet"
else
  # kubeadm, the CNI and the kubelet need a broad, release-dependent port set
  # (6443, 10250, 2379-2380, 8472, the pod network, ...) on an isolated bridge.
  systemctl disable --now firewalld >/dev/null 2>&1 || true
  info "firewalld disabled"
fi

log "Tuning the kernel and the journal for a lab"
cat > /etc/sysctl.d/99-k8s-lab.conf <<'EOF'
vm.swappiness = 10
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 524288
EOF
sysctl --system >/dev/null 2>&1 || warn "some sysctl settings were rejected"

install -d -m 0755 /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-k8s-lab.conf <<'EOF'
[Journal]
# The kubelet and the containers are chatty, and the root disk is small.
SystemMaxUse=1G
EOF
systemctl restart systemd-journald >/dev/null 2>&1 || warn "could not restart systemd-journald"

log "Enabling time synchronisation"
# The kubelet refuses a clock that is too far from the control plane's, and the
# VMs share the host's clock, so chrony only has to keep the drift from
# accumulating over a long running lab.
systemctl enable --now chronyd >/dev/null 2>&1 || warn "chronyd did not start"
chronyc -a makestep >/dev/null 2>&1 || true

log "Configuring the lab interface"
LAB_NIC=$(configure_nic "$LAB_NIC_MAC" "$LAB_IP" pub "${LAB_FIREWALL_ZONE:-public}")

log "Setting up root SSH between the lab nodes"
install -d -m 0700 /root/.ssh
install -m 0600 "${LAB_STAGING:-/home/vagrant/k8s-lab}/lab_root_key" /root/.ssh/lab_root_key
lab_pub=$(ssh-keygen -y -f /root/.ssh/lab_root_key) || die "cannot read the shared lab key"
touch /root/.ssh/authorized_keys
grep -qxF "$lab_pub" /root/.ssh/authorized_keys || printf '%s\n' "$lab_pub" >> /root/.ssh/authorized_keys
chmod 0600 /root/.ssh/authorized_keys

SSH_BEGIN="# BEGIN k8s-lab"
SSH_END="# END k8s-lab"
touch /root/.ssh/config
chmod 0600 /root/.ssh/config
sed -i "/^${SSH_BEGIN}$/,/^${SSH_END}$/d" /root/.ssh/config
{
  echo "$SSH_BEGIN"
  printf 'Host %s\n' "$(lab_all_nodes | paste -sd' ' -)"
  echo "  IdentityFile /root/.ssh/lab_root_key"
  echo "  IdentitiesOnly yes"
  echo "  StrictHostKeyChecking accept-new"
  echo "  UserKnownHostsFile /root/.ssh/known_hosts"
  echo "$SSH_END"
} >> /root/.ssh/config

log "Disabling reverse DNS lookups in sshd"
# kubeadm fans out commands from the control plane, and every login would
# otherwise wait for a reverse lookup of the lab address to time out.
install -d -m 0755 /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/99-k8s-lab.conf <<'EOF'
# Written by 01-base.sh for the Kubernetes + NFS lab.
UseDNS no
EOF
if sshd -t 2>/dev/null; then
  systemctl reload sshd >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1 || true
  info "sshd reloaded with UseDNS no"
else
  rm -f /etc/ssh/sshd_config.d/99-k8s-lab.conf
  warn "sshd rejected the drop-in, it was removed"
fi

log "Verifying passwordless SSH to the other nodes"
# The nodes provision in parallel (./lab up uses --parallel), so a peer may
# still be working. A single-node bring-up is a normal debugging flow, so this
# warns rather than fails; ./lab cluster is the real gate.
peer_deadline=$((SECONDS + 420))
for name in $(lab_all_nodes); do
  [ "$name" = "$LAB_NODE" ] && continue
  remaining=$((peer_deadline - SECONDS))
  if [ "$remaining" -gt 0 ] && wait_until "$remaining" "ssh to $name" lab_ssh "$name" true; then
    info "root@$name: ok"
  else
    warn "root@$name does not accept the lab key yet"
  fi
done

export LAB_NIC
save_lab_env
mark_done base
log "Node $LAB_NODE prepared"
