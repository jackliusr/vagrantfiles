#!/usr/bin/env bash
# 06-status.sh - prints the state of one lab node. Safe to run at any time,
# including before the cluster or the export exist.
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/k8s-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

load_lab_env
kubeconfig

section() { printf '\n== %s\n' "$*"; }

section "$LAB_NODE ($LAB_ROLE) - ${LAB_CLUSTER_NAME:-k8s-nfs-lab}"
printf '    address %s, lab network %s/24\n' "${LAB_IP:-?}" "${LAB_PUBLIC_NETWORK:-?}"
printf '    hostname -f: %s\n' "$(hostname -f 2>/dev/null || echo unknown)"
for name in $(lab_all_nodes); do
  if getent hosts "$name" >/dev/null 2>&1; then
    printf '    %-6s %s\n' "$name" "$(getent hosts "$name" | awk 'NR == 1 { print $1 }')"
  else
    printf '    %-6s does not resolve (run the base step)\n' "$name"
  fi
done

if [ "${LAB_ROLE:-}" = nfs ]; then
  section "NFS server"
  printf '    nfs-server: %s, firewalld: %s\n' \
    "$(systemctl is-active nfs-server 2>/dev/null || echo unknown)" \
    "$(systemctl is-active firewalld 2>/dev/null || echo unknown)"
  if command -v exportfs >/dev/null 2>&1; then
    # -s prints the table the server is actually using, one line per export.
    exportfs -s 2>/dev/null | sed 's/^/    /'
    printf '    directory %s: %s\n' "$LAB_NFS_PATH" \
      "$( [ -d "$LAB_NFS_PATH" ] && stat -c '%A %U:%G' "$LAB_NFS_PATH" || echo missing)"
    [ -d "$LAB_NFS_PATH" ] && ls -l "$LAB_NFS_PATH" 2>/dev/null | sed 's/^/    /'
  else
    printf '    nfs-utils is not installed (./lab nfs)\n'
  fi
  section "Whitelist"
  printf '    /etc/exports clients: %s\n' "$(nfs_client_ips | paste -sd' ' -)"
  if systemctl is-active --quiet firewalld 2>/dev/null; then
    firewall-cmd --zone="${LAB_FIREWALL_ZONE:-public}" --list-rich-rules 2>/dev/null | sed 's/^/    /'
    ss -ltn 2>/dev/null | awk 'NR == 1 || $4 ~ /:(2049|111)$/' | sed 's/^/    /'
  else
    printf '    firewalld is not running, only the export table limits the clients\n'
  fi
  exit 0
fi

section "Kubernetes components"
printf '    containerd: %s, kubelet: %s\n' \
  "$(systemctl is-active containerd 2>/dev/null || echo unknown)" \
  "$(systemctl is-active kubelet 2>/dev/null || echo unknown)"
if command -v kubeadm >/dev/null 2>&1; then
  printf '    kubeadm %s, %s\n' "$(kubeadm version -o short 2>/dev/null)" \
    "$(. /etc/os-release && echo "$PRETTY_NAME")"
  for f in /etc/sysconfig/kubelet /etc/default/kubelet \
    /etc/systemd/system/kubelet.service.d/90-k8s-lab.conf; do
    [ -r "$f" ] && grep -H 'node-ip\|KUBELET_EXTRA_ARGS' "$f" 2>/dev/null | sed 's/^/    /'
  done
else
  printf '    kubeadm is not installed (./lab provision %s k8s)\n' "$LAB_NODE"
fi
if command -v crictl >/dev/null 2>&1; then
  running=$(crictl ps -q 2>/dev/null | wc -l)
  printf '    crictl: %s containers running\n' "$running"
fi

section "NFS mounts on this node"
mounts=$(mount | awk '$5 == "nfs" || $5 ~ /^nfs4/')
if [ -n "$mounts" ]; then
  printf '%s\n' "$mounts" | sed -E 's/ on .* type /  on <kubelet path> type /' | sed 's/^/    /'
else
  printf '    no NFS mount: no pod using the claim is running here\n'
fi

if [ "${LAB_NODE:-}" != "${LAB_CONTROL_PLANE:-k8s1}" ]; then
  exit 0
fi

section "Cluster"
if ! kubectl_ready; then
  printf '    the API server does not answer (./lab cluster)\n'
  exit 0
fi
kubectl get nodes -o wide | sed 's/^/    /'

section "Cluster pods"
kubectl get pods -A -o wide | sed 's/^/    /'

section "Storage"
kubectl get pv "$LAB_PV" 2>/dev/null | sed 's/^/    /'
kubectl -n "$LAB_NAMESPACE" get pvc 2>/dev/null | sed 's/^/    /'

section "Deployment $LAB_DEPLOYMENT"
kubectl -n "$LAB_NAMESPACE" get deployment "$LAB_DEPLOYMENT" -o wide 2>/dev/null | sed 's/^/    /'
kubectl -n "$LAB_NAMESPACE" get pods -l app="$LAB_DEPLOYMENT" -o wide 2>/dev/null | sed 's/^/    /'
