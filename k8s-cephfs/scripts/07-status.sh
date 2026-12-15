#!/usr/bin/env bash
# 07-status.sh - prints the state of one lab node. Safe to run at any time,
# including before the Ceph or Kubernetes cluster exists.
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/k8s-cephfs-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

load_lab_env
kubeconfig

section() { printf '\n== %s\n' "$*"; }

# shellcheck disable=SC2153  # LAB_ROLE comes from /etc/ceph-k8s-lab/lab.env.
section "$LAB_NODE ($LAB_ROLE) - ${LAB_CLUSTER_NAME:-ceph-k8s-lab}"
printf '    address %s, lab network %s/24\n' "${LAB_IP:-?}" "${LAB_PUBLIC_NETWORK:-?}"
printf '    hostname -f: %s\n' "$(hostname -f 2>/dev/null || echo unknown)"
for name in $(lab_all_nodes); do
  address=$(getent ahostsv4 "$name" 2>/dev/null | awk 'NR == 1 { print $1 }')
  if [ -n "$address" ]; then
    printf '    %-6s %s\n' "$name" "$address"
  else
    printf '    %-6s does not resolve (run the base step)\n' "$name"
  fi
done

if [ "${LAB_ROLE:-}" = ceph ]; then
  section "Ceph daemons on this node"
  if systemctl list-units --no-legend --plain 'ceph-*' 2>/dev/null | grep -q .; then
    systemctl list-units --no-legend --plain --type service 'ceph-*' 2>/dev/null |
      awk '{ printf "    %-55s %s %s\n", $1, $3, $4 }'
  else
    printf '    no ceph-* systemd units (the Ceph cluster step has not run here)\n'
  fi
  section "Disks"
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT | sed 's/^/    /'
  if [ "${LAB_NODE:-}" != "${LAB_BOOTSTRAP_HOST:-ceph1}" ]; then
    printf '\n    cluster-wide Ceph report is printed on %s\n' "${LAB_BOOTSTRAP_HOST:-ceph1}"
    exit 0
  fi
  if ! ceph_ready; then
    section "Ceph cluster"
    printf '    %s/ceph.conf is not usable here\n' "$CEPH_CONF_DIR"
    printf '    run ./lab ceph (on %s) first\n' "${LAB_BOOTSTRAP_HOST:-ceph1}"
    exit 0
  fi
  section "Ceph cluster health"
  ceph -s | sed 's/^/    /'
  section "Ceph hosts and daemons"
  ceph orch host ls | sed 's/^/    /'
  printf '\n'
  ceph orch ps | sed 's/^/    /'
  section "CephFS"
  ceph fs status "$LAB_FS_NAME" 2>&1 | sed 's/^/    /'
  ceph fs ls 2>&1 | sed 's/^/    /'
  if ceph fs subvolumegroup getpath "$LAB_FS_NAME" "${LAB_CSI_SUBVOLUME_GROUP:-csi}" >/dev/null 2>&1; then
    printf '    CSI subvolume group %s at %s\n' "${LAB_CSI_SUBVOLUME_GROUP:-csi}" \
      "$(ceph fs subvolumegroup getpath "$LAB_FS_NAME" "${LAB_CSI_SUBVOLUME_GROUP:-csi}")"
    ceph fs subvolume ls "$LAB_FS_NAME" --group_name "${LAB_CSI_SUBVOLUME_GROUP:-csi}" 2>/dev/null |
      sed 's/^/    /'
  else
    printf '    CSI subvolume group %s has not been created (./lab ceph)\n' "${LAB_CSI_SUBVOLUME_GROUP:-csi}"
  fi
  printf '    CephX users matching csi:\n'
  ceph auth ls 2>/dev/null | grep -i csi | sed 's/^/      /' || true
  section "OSDs and capacity"
  ceph osd tree | sed 's/^/    /'
  printf '\n'
  ceph df | sed 's/^/    /'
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

section "CephFS mounts on this node (created by the CSI node plugin)"
mounts=$(mount 2>/dev/null | grep -i ceph || true)
if [ -n "$mounts" ]; then
  printf '%s\n' "$mounts" | sed -E 's/ on .* type /  on <kubelet path> type /' | sed 's/^/    /'
else
  printf '    no CephFS mount: no pod using the claim is running here\n'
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

section "CephFS CSI driver"
kubectl get csidriver cephfs.csi.ceph.com 2>/dev/null | sed 's/^/    /'
kubectl get storageclass "${LAB_SC:-cephfs-sc}" 2>/dev/null | sed 's/^/    /'
kubectl -n "${LAB_CSI_NAMESPACE:-ceph-csi}" get pods -o wide 2>/dev/null | sed 's/^/    /'

section "Storage"
kubectl get pv 2>/dev/null | sed 's/^/    /'
for ns in "$LAB_NAMESPACE" "${LAB_APP_NAMESPACE:-cephfs-app}"; do
  printf '\n    namespace %s\n' "$ns"
  kubectl -n "$ns" get pvc 2>/dev/null | sed 's/^/    /'
done

for spec in "$LAB_NAMESPACE:${LAB_DEPLOYMENT:-web}" \
  "${LAB_APP_NAMESPACE:-cephfs-app}:${LAB_APP_DEPLOYMENT:-web}"; do
  ns=${spec%%:*}
  deployment=${spec#*:}
  section "Deployment $deployment in $ns"
  kubectl -n "$ns" get deployment "$deployment" -o wide 2>/dev/null | sed 's/^/    /'
  kubectl -n "$ns" get pods -l app="$deployment" -o wide 2>/dev/null | sed 's/^/    /'
done
