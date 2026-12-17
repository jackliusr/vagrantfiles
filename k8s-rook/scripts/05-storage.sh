#!/usr/bin/env bash
# 05-storage.sh - runs on k8s1 and creates the two Rook storage classes the
# workloads will consume: a replicated RBD block pool with StorageClass
# rook-ceph-block, and a CephFS filesystem (active/standby MDS pair, size-3
# pools, the csi subvolume group) with StorageClass rook-cephfs.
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
: "${LAB_STAGING:?LAB_STAGING is not set}"
: "${LAB_RBD_STORAGECLASS:?LAB_RBD_STORAGECLASS is not set}"
: "${LAB_CEPHFS_STORAGECLASS:?LAB_CEPHFS_STORAGECLASS is not set}"
: "${LAB_FS_NAME:?LAB_FS_NAME is not set}"
: "${LAB_CSI_SUBVOLUME_GROUP:?LAB_CSI_SUBVOLUME_GROUP is not set}"

[ "$LAB_NODE" = "$LAB_CONTROL_PLANE" ] \
  || die "run the storage step on $LAB_CONTROL_PLANE (./lab storage)"
kubectl_ready || die "the cluster is not up; run ./lab cluster first"
kubectl -n "$ROOK_NAMESPACE" get cephcluster rook-ceph >/dev/null 2>&1 \
  || die "Rook is not installed; run ./lab rook first"

toolbox_ready || die "the toolbox pod is not running; run ./lab rook first"

log "Creating the RBD block pool and StorageClass $LAB_RBD_STORAGECLASS"
kubectl apply -f "$LAB_STAGING/manifests/rbd-storage.yaml" >/dev/null \
  || die "could not apply the RBD pool and StorageClass"

pool_ready() {
  [ "$(kubectl -n "$ROOK_NAMESPACE" get cephblockpool replicapool \
    -o jsonpath='{.status.phase}' 2>/dev/null || true)" = Ready ]
}
wait_until 300 "CephBlockPool replicapool to be Ready" pool_ready \
  || die "the RBD pool did not become ready; ./lab ceph-cli status shows why"
info "CephBlockPool replicapool: size 3 across hosts, StorageClass $LAB_RBD_STORAGECLASS"

log "Creating CephFS $LAB_FS_NAME, its csi subvolume group and StorageClass $LAB_CEPHFS_STORAGECLASS"
kubectl apply -f "$LAB_STAGING/manifests/cephfs.yaml" >/dev/null \
  || die "could not apply the CephFS manifest"

fs_phase() {
  kubectl -n "$ROOK_NAMESPACE" get cephfilesystem "$LAB_FS_NAME" \
    -o jsonpath='{.status.phase}' 2>/dev/null || true
}
subvolgroup_ready() {
  [ "$(kubectl -n "$ROOK_NAMESPACE" get cephfilesystemsubvolumegroups \
    -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)" = Ready ]
}
mds_active() {
  ceph_toolbox fs status "$LAB_FS_NAME" --format json 2>/dev/null |
    python3 -c '
import json, sys
d = json.load(sys.stdin)
sys.exit(0 if any(m.get("state") == "active" for m in d.get("mdsmap", [])) else 1)'
}

# Ceph Tentacle's "fs new" refuses pools that already carry the cephfs
# application tag unless --force is passed, and Rook tags the pools before it
# calls "fs new". Rook v1.21.4 does not pass --force, so its file controller
# fails with EINVAL ("failed enabling ceph fs"). Once the operator has created
# the two pools, create the filesystem once with --force here; the operator
# then finds it, starts the MDS pair and manages the filesystem normally.
cephfs_exists() {
  ceph_toolbox fs ls 2>/dev/null | grep -q "^name: $LAB_FS_NAME,"
}
create_cephfs_if_needed() {
  if cephfs_exists; then
    return 0
  fi
  if ! ceph_toolbox osd pool get "$LAB_FS_NAME-metadata" size >/dev/null 2>&1 ||
     ! ceph_toolbox osd pool get "$LAB_FS_NAME-replicated" size >/dev/null 2>&1; then
    return 1
  fi
  info "Ceph 20 rejected Rook's fs new on the tagged pools; creating $LAB_FS_NAME with --force"
  ceph_toolbox fs new "$LAB_FS_NAME" "$LAB_FS_NAME-metadata" "$LAB_FS_NAME-replicated" --force \
    >/dev/null 2>&1 || true
  # Rook's file controller backs off after a failure; an annotation makes it
  # reconcile the filesystem that now exists.
  kubectl -n "$ROOK_NAMESPACE" annotate --overwrite cephfilesystem "$LAB_FS_NAME" \
    "rook.io/reconcile-trigger=$(date +%s)" >/dev/null 2>&1 || true
}

deadline=$((SECONDS + 600))
while [ "$SECONDS" -lt "$deadline" ]; do
  ceph_ready_now=false
  if [ "$(fs_phase)" = Ready ] && cephfs_exists; then
    ceph_ready_now=true
  fi
  if [ "$ceph_ready_now" = false ]; then
    create_cephfs_if_needed || true
  fi
  if [ "$ceph_ready_now" = true ] && subvolgroup_ready && mds_active; then
    break
  fi
  sleep 5
done
[ "$(fs_phase)" = Ready ] \
  || die "CephFS did not become ready; kubectl -n $ROOK_NAMESPACE get cephfilesystem $LAB_FS_NAME -o yaml and the operator log show why"
wait_until 300 "the csi subvolume group to be Ready" subvolgroup_ready \
  || warn "the subvolume group status is not Ready yet; ./lab status shows it"
wait_until 300 "$LAB_FS_NAME to have an active MDS" mds_active \
  || die "no active MDS for $LAB_FS_NAME; kubectl -n $ROOK_NAMESPACE get pods -l app=rook-ceph-mds"

# Rook creates the StorageClass as part of the manifests; wait until the API
# server has it and the CSI driver that backs it has registered.
for sc in "$LAB_RBD_STORAGECLASS" "$LAB_CEPHFS_STORAGECLASS"; do
  [ -n "$(kubectl get storageclass "$sc" -o name 2>/dev/null || true)" ] \
    || die "StorageClass $sc is missing"
done
for driver in rbd.csi.ceph.com cephfs.csi.ceph.com; do
  kubectl get csidriver "rook-ceph.$driver" >/dev/null 2>&1 \
    || warn "CSIDriver rook-ceph.$driver is not registered yet"
done

log "Storage classes"
kubectl get storageclass | sed 's/^/    /'
log "Ceph pools and filesystem"
ceph_toolbox osd pool ls detail 2>/dev/null | grep -E '^pool ' | sed 's/^/    /' || true
ceph_toolbox fs ls 2>/dev/null | sed 's/^/    /' || true
ceph_toolbox fs subvolumegroup ls "$LAB_FS_NAME" 2>/dev/null | sed 's/^/    /' || true

save_lab_env
mark_done storage
log "Block and CephFS StorageClasses are ready; next: ./lab workloads"
