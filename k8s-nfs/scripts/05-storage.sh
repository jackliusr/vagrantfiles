#!/usr/bin/env bash
# 05-storage.sh - runs on the control plane and creates the storage chain the
# Deployment needs: the namespace, the static PersistentVolume that describes
# the NFS export, the claim bound to that volume, and the Deployment itself.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/k8s-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

require_root
load_lab_env
kubeconfig

: "${LAB_NODE:?LAB_NODE is not set}"
: "${LAB_CONTROL_PLANE:?LAB_CONTROL_PLANE is not set}"
: "${LAB_STAGING:?LAB_STAGING is not set}"
: "${LAB_NFS_IP:?LAB_NFS_IP is not set}"
: "${LAB_NAMESPACE:?LAB_NAMESPACE is not set}"
: "${LAB_DEPLOYMENT:?LAB_DEPLOYMENT is not set}"

[ "$LAB_NODE" = "$LAB_CONTROL_PLANE" ] \
  || die "run the storage step on $LAB_CONTROL_PLANE (./lab storage)"
kubectl_ready || die "the cluster is not up; run ./lab cluster first"

pvc_bound() {
  [ "$(kubectl -n "$LAB_NAMESPACE" get pvc "$LAB_PVC" -o jsonpath='{.status.phase}' 2>/dev/null)" = Bound ]
}

log "Creating namespace $LAB_NAMESPACE"
kubectl create namespace "$LAB_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl get namespace "$LAB_NAMESPACE" -o jsonpath='{.status.phase}{"\n"}' | sed 's/^/    /'

log "Creating the PersistentVolume $LAB_PV"
kubectl apply -f "$LAB_STAGING/manifests/pv.yaml"
# With Retain, a deleted claim leaves the volume Released but still holding a
# claimRef to the claim that no longer exists. Nothing could bind to it again
# while that reference is there, so it is cleared here.
if [ "$(kubectl get pv "$LAB_PV" -o jsonpath='{.status.phase}' 2>/dev/null)" = Released ]; then
  info "$LAB_PV is Released; clearing the reference to the deleted claim"
  kubectl patch pv "$LAB_PV" --type merge -p '{"spec":{"claimRef":null}}' >/dev/null
fi

pv_server=$(kubectl get pv "$LAB_PV" -o jsonpath='{.spec.nfs.server}' 2>/dev/null || true)
if [ "$pv_server" = "$LAB_NFS_IP" ]; then
  info "$LAB_PV exports from $pv_server:$(kubectl get pv "$LAB_PV" -o jsonpath='{.spec.nfs.path}')"
else
  warn "$LAB_PV points at ${pv_server:-nothing}, but the lab's NFS server is $LAB_NFS_IP"
fi

log "Creating the PersistentVolumeClaim $LAB_PVC"
kubectl apply -f "$LAB_STAGING/manifests/pvc.yaml"
wait_until 120 "the claim to bind to the volume" pvc_bound \
  || die "$LAB_PVC did not bind; kubectl -n $LAB_NAMESPACE describe pvc $LAB_PVC"

log "Creating the Deployment $LAB_DEPLOYMENT"
kubectl apply -f "$LAB_STAGING/manifests/deployment.yaml"
info "waiting for the pods (the kubelet mounts the export on every node)"
kubectl -n "$LAB_NAMESPACE" rollout status "deployment/$LAB_DEPLOYMENT" --timeout=300s \
  || die "the pods did not become ready; kubectl -n $LAB_NAMESPACE describe pod -l app=$LAB_DEPLOYMENT"

log "Storage chain"
kubectl get pv "$LAB_PV" | sed 's/^/    /'
kubectl -n "$LAB_NAMESPACE" get pvc | sed 's/^/    /'
kubectl -n "$LAB_NAMESPACE" get pods -o wide | sed 's/^/    /'

save_lab_env
mark_done storage
log "$LAB_PVC is bound and $LAB_DEPLOYMENT is serving it"
