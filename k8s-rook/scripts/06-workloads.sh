#!/usr/bin/env bash
# 06-workloads.sh - runs on k8s1 and consumes both Rook StorageClasses from the
# rook-demo namespace: an RBD claim (ReadWriteOnce, one replica) and a CephFS
# claim (ReadWriteMany, three replicas with one pod per node).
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
: "${LAB_NAMESPACE:?LAB_NAMESPACE is not set}"
: "${LAB_RBD_PVC:?LAB_RBD_PVC is not set}"
: "${LAB_RBD_DEPLOYMENT:?LAB_RBD_DEPLOYMENT is not set}"
: "${LAB_CEPHFS_PVC:?LAB_CEPHFS_PVC is not set}"
: "${LAB_CEPHFS_DEPLOYMENT:?LAB_CEPHFS_DEPLOYMENT is not set}"
: "${LAB_RBD_STORAGECLASS:?LAB_RBD_STORAGECLASS is not set}"
: "${LAB_CEPHFS_STORAGECLASS:?LAB_CEPHFS_STORAGECLASS is not set}"

[ "$LAB_NODE" = "$LAB_CONTROL_PLANE" ] \
  || die "run the workloads step on $LAB_CONTROL_PLANE (./lab workloads)"
kubectl_ready || die "the cluster is not up; run ./lab cluster first"
for sc in "$LAB_RBD_STORAGECLASS" "$LAB_CEPHFS_STORAGECLASS"; do
  kubectl get storageclass "$sc" >/dev/null 2>&1 \
    || die "the StorageClass $sc does not exist; run ./lab storage first"
done

pvc_bound() {
  [ "$(kubectl -n "$LAB_NAMESPACE" get pvc "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = Bound ]
}
wait_pvc_bound() {
  wait_until 300 "the claim $LAB_NAMESPACE/$1 to be bound" pvc_bound "$1" \
    || die "$1 did not bind; kubectl -n $LAB_NAMESPACE describe pvc $1, and check the ceph-csi controller in namespace $ROOK_NAMESPACE"
}

log "Creating namespace $LAB_NAMESPACE"
kubectl create namespace "$LAB_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

log "Creating the RBD claim $LAB_RBD_PVC (StorageClass $LAB_RBD_STORAGECLASS, ReadWriteOnce)"
kubectl apply -f "$LAB_STAGING/manifests/pvc-rbd.yaml" >/dev/null
wait_pvc_bound "$LAB_RBD_PVC"
rbd_pv=$(kubectl -n "$LAB_NAMESPACE" get pvc "$LAB_RBD_PVC" -o jsonpath='{.spec.volumeName}')
info "claim $LAB_RBD_PVC is Bound to PersistentVolume $rbd_pv"
kubectl get pv "$rbd_pv" -o jsonpath='    driver: {.spec.csi.driver}, volumeHandle: {.spec.csi.volumeHandle}{"\n"}' 2>/dev/null || true

log "Creating the RBD Deployment $LAB_RBD_DEPLOYMENT"
kubectl apply -f "$LAB_STAGING/manifests/deployment-rbd.yaml" >/dev/null
kubectl -n "$LAB_NAMESPACE" rollout status "deployment/$LAB_RBD_DEPLOYMENT" --timeout=600s \
  || die "the RBD pod did not become ready; kubectl -n $LAB_NAMESPACE describe pod -l app=$LAB_RBD_DEPLOYMENT"

log "Creating the CephFS claim $LAB_CEPHFS_PVC (StorageClass $LAB_CEPHFS_STORAGECLASS, ReadWriteMany)"
kubectl apply -f "$LAB_STAGING/manifests/pvc-cephfs.yaml" >/dev/null
wait_pvc_bound "$LAB_CEPHFS_PVC"
cephfs_pv=$(kubectl -n "$LAB_NAMESPACE" get pvc "$LAB_CEPHFS_PVC" -o jsonpath='{.spec.volumeName}')
info "claim $LAB_CEPHFS_PVC is Bound to PersistentVolume $cephfs_pv"
kubectl get pv "$cephfs_pv" -o jsonpath='    driver: {.spec.csi.driver}, volumeHandle: {.spec.csi.volumeHandle}{"\n"}' 2>/dev/null || true

log "Creating the CephFS Deployment $LAB_CEPHFS_DEPLOYMENT (three replicas, one per node)"
kubectl apply -f "$LAB_STAGING/manifests/deployment-cephfs.yaml" >/dev/null
kubectl -n "$LAB_NAMESPACE" rollout status "deployment/$LAB_CEPHFS_DEPLOYMENT" --timeout=600s \
  || die "the CephFS pods did not become ready; kubectl -n $LAB_NAMESPACE describe pod -l app=$LAB_CEPHFS_DEPLOYMENT"

log "Storage chain"
kubectl get storageclass "$LAB_RBD_STORAGECLASS" "$LAB_CEPHFS_STORAGECLASS" 2>/dev/null | sed 's/^/    /'
kubectl get pv | sed 's/^/    /'
kubectl -n "$LAB_NAMESPACE" get pvc | sed 's/^/    /'
kubectl -n "$LAB_NAMESPACE" get pods -o wide | sed 's/^/    /'

save_lab_env
mark_done workloads
log "Both claims are bound and both Deployments are serving; run ./lab demo"
