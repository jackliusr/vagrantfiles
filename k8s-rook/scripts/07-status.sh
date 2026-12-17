#!/usr/bin/env bash
# 07-status.sh - prints the state of one lab node. Safe to run at any time,
# including before Kubernetes or Rook exists.
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/k8s-rook-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

load_lab_env
kubeconfig

section() { printf '\n== %s\n' "$*"; }

# shellcheck disable=SC2153  # LAB_ROLE comes from /etc/rook-k8s-lab/lab.env.
section "$LAB_NODE ($LAB_ROLE) - ${LAB_CLUSTER_NAME:-rook-lab}"
printf '    address %s, lab network %s/24\n' "${LAB_IP:-?}" "${LAB_PUBLIC_NETWORK:-?}"
printf '    hostname -f: %s, kernel %s\n' "$(hostname -f 2>/dev/null || echo unknown)" "$(uname -r)"
printf '    os: %s\n' "$(. /etc/os-release && echo "$PRETTY_NAME")"
for name in $(lab_all_nodes); do
  address=$(getent ahostsv4 "$name" 2>/dev/null | awk 'NR == 1 { print $1 }')
  if [ -n "$address" ]; then
    printf '    %-6s %s\n' "$name" "$address"
  else
    printf '    %-6s does not resolve (run the base step)\n' "$name"
  fi
done

section "Kernel modules (rbd, ceph, fuse for ceph-csi; nf_conntrack, xt_nfacct for kube-proxy)"
for module in rbd ceph fuse nf_conntrack xt_nfacct; do
  if modinfo "$module" >/dev/null 2>&1; then
    if lsmod | awk '{ print $1 }' | grep -qx "$module"; then
      printf '    %-12s available and loaded\n' "$module"
    else
      printf '    %-12s available, not loaded\n' "$module"
    fi
  else
    printf '    %-12s NOT available in the running kernel (kernel-uek-modules missing, or no reboot yet)\n' "$module"
  fi
done

section "Disks and mounts"
# The nbd module creates 16 empty devices that would bury the real disks.
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT |
  grep -vE '^nbd[0-9]+[[:space:]]+0B' | sed 's/^/    /'
mounts=$(mount 2>/dev/null | grep -E ' type (ceph|ceph-fuse|fuse\.ceph-fuse) ' || true)
if [ -n "$mounts" ]; then
  printf '\n    CephFS mounts:\n'
  printf '%s\n' "$mounts" | sed -E 's/ on .* type /  on <kubelet path> type /' | sed 's/^/      /'
else
  printf '\n    no kernel CephFS mount: no CephFS pod is running here\n'
fi
if lsblk -o NAME 2>/dev/null | grep -q '^rbd'; then
  printf '    RBD devices mapped on this node:\n'
  lsblk -o NAME,SIZE,TYPE,MOUNTPOINT 2>/dev/null | awk '/^rbd/ { print "      " $0 }'
else
  printf '    no RBD device mapped on this node\n'
fi

section "Kubernetes components"
printf '    containerd: %s, kubelet: %s\n' \
  "$(systemctl is-active containerd 2>/dev/null || echo unknown)" \
  "$(systemctl is-active kubelet 2>/dev/null || echo unknown)"
if command -v kubeadm >/dev/null 2>&1; then
  printf '    kubeadm %s\n' "$(kubeadm version -o short 2>/dev/null)"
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

section "Rook"
if ! kubectl -n "$ROOK_NAMESPACE" get cephcluster rook-ceph >/dev/null 2>&1; then
  printf '    Rook is not installed (./lab rook)\n'
  exit 0
fi
kubectl -n "$ROOK_NAMESPACE" get cephcluster rook-ceph 2>/dev/null | sed 's/^/    /'
kubectl -n "$ROOK_NAMESPACE" get pods -o wide 2>/dev/null | sed 's/^/    /'
if toolbox_ready; then
  printf '\n    ceph -s:\n'
  ceph_toolbox -s 2>/dev/null | sed 's/^/      /'
  printf '\n    ceph osd tree:\n'
  ceph_toolbox osd tree 2>/dev/null | sed 's/^/      /'
  printf '\n    ceph df:\n'
  ceph_toolbox df 2>/dev/null | sed 's/^/      /'
  printf '\n    ceph orch status:\n'
  ceph_toolbox orch status 2>/dev/null | sed 's/^/      /'
else
  printf '    toolbox pod is not available; ceph CLI reports are skipped\n'
fi

section "StorageClasses and CSI drivers"
kubectl get csidriver 2>/dev/null | sed 's/^/    /'
kubectl get storageclass 2>/dev/null | sed 's/^/    /'

section "Storage"
kubectl get pv 2>/dev/null | sed 's/^/    /'
if kubectl -n "$LAB_NAMESPACE" get pvc >/dev/null 2>&1; then
  printf '\n    namespace %s\n' "$LAB_NAMESPACE"
  kubectl -n "$LAB_NAMESPACE" get pvc 2>/dev/null | sed 's/^/    /'
  for spec in "$LAB_RBD_DEPLOYMENT:$LAB_RBD_PVC" "$LAB_CEPHFS_DEPLOYMENT:$LAB_CEPHFS_PVC"; do
    deployment=${spec%%:*}
    printf '\n    Deployment %s\n' "$deployment"
    kubectl -n "$LAB_NAMESPACE" get deployment "$deployment" -o wide 2>/dev/null | sed 's/^/    /'
    kubectl -n "$LAB_NAMESPACE" get pods -l "app=$deployment" -o wide 2>/dev/null | sed 's/^/    /'
  done
else
  printf '    namespace %s does not exist yet (./lab workloads)\n' "$LAB_NAMESPACE"
fi

section "Dashboard"
printf '    https://%s:%s (user admin; password: ./lab dashboard)\n' \
  "${LAB_CONTROL_PLANE_IP:-?}" "${LAB_DASHBOARD_PORT:-30443}"
