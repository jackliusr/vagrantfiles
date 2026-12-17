#!/usr/bin/env bash
# 04-rook.sh - runs on k8s1 and turns the Kubernetes cluster into a Rook/Ceph
# cluster: the Rook operator and its ceph-csi-operator, the CephCluster CR that
# builds three mons, two mgrs and six OSDs from the raw disks, the toolbox pod
# and the dashboard NodePort.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/k8s-rook-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

require_root
load_lab_env
kubeconfig

: "${LAB_NODE:?LAB_NODE is not set}"
: "${LAB_CONTROL_PLANE:?LAB_CONTROL_PLANE is not set}"
: "${LAB_CONTROL_PLANE_IP:?LAB_CONTROL_PLANE_IP is not set}"
: "${LAB_STAGING:?LAB_STAGING is not set}"
: "${LAB_ROOK_VERSION:?LAB_ROOK_VERSION is not set}"
: "${LAB_CEPH_IMAGE:?LAB_CEPH_IMAGE is not set}"
: "${LAB_DASHBOARD_PORT:?LAB_DASHBOARD_PORT is not set}"

[ "$LAB_NODE" = "$LAB_CONTROL_PLANE" ] \
  || die "run the Rook step on $LAB_CONTROL_PLANE (./lab rook)"
kubectl_ready || die "the Kubernetes cluster is not up; run ./lab cluster first"

node_count=$(lab_all_nodes | wc -l)
ready_count() {
  kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" { n++ } END { print n + 0 }'
}
[ "$(ready_count)" -ge "$node_count" ] \
  || die "only $(ready_count)/$node_count nodes are Ready; run ./lab cluster first"

log "Checking the kernel modules the ceph-csi node plugins need on every node"
# RBD volumes are mapped with krbd and CephFS is mounted with the kernel ceph
# client, so every node needs both modules in its running kernel. They come
# from kernel-uek-modules, which 02-k8s-node.sh installs before the Vagrantfile
# reboots each node.
for name in $(lab_all_nodes); do
  if ! lab_ssh "$name" "modinfo rbd >/dev/null 2>&1 && modinfo ceph >/dev/null 2>&1"; then
    die "$name has no rbd/ceph kernel module in $(lab_ssh "$name" uname -r); run ./lab provision $name k8s, ./lab provision $name reboot, then ./lab rook"
  fi
  lab_ssh "$name" "modprobe rbd && modprobe ceph" \
    || die "could not load rbd/ceph modules on $name"
  info "$name: rbd and ceph modules available on $(lab_ssh "$name" uname -r)"
done

log "Fetching the Rook $LAB_ROOK_VERSION manifests"
ROOK_DIR="$ROOK_MANIFEST_DIR/$LAB_ROOK_VERSION"
install -d -m 0755 "$ROOK_DIR"
ROOK_BASE="https://raw.githubusercontent.com/rook/rook/$LAB_ROOK_VERSION/deploy/examples"
for file in crds.yaml common.yaml csi-operator.yaml operator.yaml toolbox.yaml; do
  if [ ! -s "$ROOK_DIR/$file" ]; then
    curl -fsSL --retry 3 "$ROOK_BASE/$file" -o "$ROOK_DIR/$file.tmp" \
      || die "could not download $ROOK_BASE/$file - is this VM online?"
    mv "$ROOK_DIR/$file.tmp" "$ROOK_DIR/$file"
  fi
  info "$file ($(wc -l < "$ROOK_DIR/$file") lines)"
done

log "Installing the Rook CRDs, common resources and ceph-csi-operator"
# Server-side apply is idempotent and does not trip over the annotation size
# limit on the large Rook CRDs.
kubectl apply --server-side --force-conflicts -f "$ROOK_DIR/crds.yaml" >/dev/null \
  || die "could not apply the Rook CRDs"
kubectl apply --server-side --force-conflicts -f "$ROOK_DIR/common.yaml" >/dev/null \
  || die "could not apply the Rook common resources"
kubectl apply --server-side --force-conflicts -f "$ROOK_DIR/csi-operator.yaml" >/dev/null \
  || die "could not apply the ceph-csi-operator"

log "Installing the Rook operator"
kubectl apply --server-side --force-conflicts -f "$ROOK_DIR/operator.yaml" >/dev/null \
  || die "could not apply the Rook operator"
kubectl -n "$ROOK_NAMESPACE" rollout status deployment/rook-ceph-operator --timeout=600s \
  || die "the Rook operator did not start; kubectl -n $ROOK_NAMESPACE get pods"
info "rook-ceph-operator is running"

log "Creating the Ceph cluster (3 mons, 2 mgrs, 6 OSDs)"
# The first run pulls the Ceph image (about 1.5 GB) on every node and prepares
# six OSDs, so this step takes several minutes. The image is substituted from
# LAB_CEPH_IMAGE so the daemons and the toolbox stay on the same tag.
awk -v image="$LAB_CEPH_IMAGE" '
  /^[[:space:]]*image: quay\.io\/ceph\/ceph:/ { sub(/image:.*/, "image: " image) }
  { print }
' "$LAB_STAGING/manifests/cluster.yaml" |
  kubectl apply -f - >/dev/null || die "could not apply the CephCluster manifest"

log "Creating the toolbox pod and the dashboard service"
# The toolbox runs the ceph CLI inside the cluster; it is the lab's ceph client.
sed "s|image: quay.io/ceph/ceph:v20\$|image: $LAB_CEPH_IMAGE|" "$ROOK_DIR/toolbox.yaml" |
  kubectl apply -f - >/dev/null || die "could not apply the Rook toolbox"
kubectl apply -f "$LAB_STAGING/manifests/dashboard-service.yaml" >/dev/null \
  || die "could not create the dashboard NodePort service"

wait_until 600 "the toolbox pod to be available" toolbox_ready \
  || die "the toolbox pod did not start; kubectl -n $ROOK_NAMESPACE get pods"

# One pass over the full Ceph status JSON: HEALTH_OK, every OSD up and in, and
# all three mons in quorum.
ceph_healthy() {
  local json
  json=$(kubectl -n "$ROOK_NAMESPACE" exec "deployment/$TOOLBOX_DEPLOYMENT" -- \
    ceph -s --format json 2>/dev/null) || return 1
  python3 -c '
import json, sys
d = json.load(sys.stdin)
health = d.get("health", {}).get("status", "")
monmap = d.get("monmap", {})
osdmap = d.get("osdmap", {}).get("osdmap", {}) or d.get("osdmap", {})
num = int(osdmap.get("num_osds", 0))
up = int(osdmap.get("num_up_osds", 0))
inn = int(osdmap.get("num_in_osds", 0))
mons = int(monmap.get("num_mons", 0))
quorum = len(d.get("quorum_names", []) or [])
ok = health == "HEALTH_OK" and num >= 6 and up == num and inn == num and mons >= 3 and quorum >= 3
sys.exit(0 if ok else 1)
' <<<"$json"
}

log "Waiting for Ceph to become healthy"
info "pulling the Ceph image and preparing six OSDs; this takes several minutes on first run"
wait_until 1800 "Ceph to report HEALTH_OK with 3 mons and 6 OSDs up and in" ceph_healthy \
  || die "Ceph did not become healthy; kubectl -n $ROOK_NAMESPACE get pods and ./lab status show where it stopped"

# The rook mgr module provides the orchestrator backend. Rook enables the
# module and sets the backend asynchronously once the mgr is up.
orchestrator_ready() {
  local json
  json=$(kubectl -n "$ROOK_NAMESPACE" exec "deployment/$TOOLBOX_DEPLOYMENT" -- \
    ceph orch status --format json 2>/dev/null) || return 1
  python3 -c '
import json, sys
d = json.load(sys.stdin)
sys.exit(0 if d.get("available") is True and d.get("backend") == "rook" else 1)
' <<<"$json"
}

log "Waiting for the Rook orchestrator backend"
wait_until 300 "the Rook orchestrator backend to be available" orchestrator_ready \
  || die "the orchestrator is not available; check ./lab ceph-cli mgr module ls and kubectl -n $ROOK_NAMESPACE logs deployment/rook-ceph-operator"
info "ceph orch status: backend rook"

log "Waiting for the ceph-csi drivers"
for component in deployment/ceph-csi-controller-manager \
                 deployment/rook-ceph.rbd.csi.ceph.com-ctrlplugin \
                 deployment/rook-ceph.cephfs.csi.ceph.com-ctrlplugin; do
  kubectl -n "$ROOK_NAMESPACE" rollout status "$component" --timeout=600s \
    || die "$component did not become ready; kubectl -n $ROOK_NAMESPACE get pods"
done
for component in daemonset/rook-ceph.rbd.csi.ceph.com-nodeplugin \
                 daemonset/rook-ceph.cephfs.csi.ceph.com-nodeplugin; do
  kubectl -n "$ROOK_NAMESPACE" rollout status "$component" --timeout=600s \
    || die "$component did not become ready on every node"
done
info "ceph-csi RBD and CephFS controller and node plugins are running"

log "Rook cluster state"
kubectl -n "$ROOK_NAMESPACE" get cephcluster rook-ceph | sed 's/^/    /'
kubectl -n "$ROOK_NAMESPACE" get pods -o wide | sed 's/^/    /'
ceph_toolbox status 2>/dev/null | sed 's/^/    /' || true
ceph_toolbox orch status 2>/dev/null | sed 's/^/    /' || true
info "dashboard: https://$LAB_CONTROL_PLANE_IP:$LAB_DASHBOARD_PORT (user admin, password: ./lab dashboard)"

save_lab_env
mark_done rook
log "Rook Ceph cluster is ready; next: ./lab storage"
