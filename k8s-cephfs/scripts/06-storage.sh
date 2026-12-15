#!/usr/bin/env bash
# 06-storage.sh - runs on k8s1 and creates the workloads: cephfs-demo gets a
# dynamically provisioned CephFS claim, and cephfs-app gets a static claim whose
# PersistentVolume points at that same CephFS subvolume, so both namespaces
# share the same files.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/k8s-cephfs-lab/scripts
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
: "${LAB_DEPLOYMENT:?LAB_DEPLOYMENT is not set}"
: "${LAB_PVC:?LAB_PVC is not set}"
: "${LAB_APP_NAMESPACE:?LAB_APP_NAMESPACE is not set}"
: "${LAB_APP_DEPLOYMENT:?LAB_APP_DEPLOYMENT is not set}"
: "${LAB_APP_PVC:?LAB_APP_PVC is not set}"
: "${LAB_APP_PV:?LAB_APP_PV is not set}"
: "${LAB_FS_NAME:?LAB_FS_NAME is not set}"
: "${LAB_CSI_SUBVOLUME_GROUP:?LAB_CSI_SUBVOLUME_GROUP is not set}"
: "${LAB_BOOTSTRAP_HOST:?LAB_BOOTSTRAP_HOST is not set}"

[ "$LAB_NODE" = "$LAB_CONTROL_PLANE" ] \
  || die "run the storage step on $LAB_CONTROL_PLANE (./lab storage)"
kubectl_ready || die "the cluster is not up; run ./lab cluster first"
kubectl get storageclass "$LAB_SC" >/dev/null 2>&1 \
  || die "the StorageClass $LAB_SC does not exist; run ./lab csi first"

pvc_bound_ns() {
  local ns=$1 pvc=$2
  [ "$(kubectl -n "$ns" get pvc "$pvc" -o jsonpath='{.status.phase}' 2>/dev/null)" = Bound ]
}

create_namespace() {
  local ns=$1
  log "Creating namespace $ns"
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl get namespace "$ns" -o jsonpath='{.status.phase}{"\n"}' | sed 's/^/    /'
}

wait_pvc_bound() {
  local ns=$1 pvc=$2
  wait_until 300 "the claim $ns/$pvc to be bound" pvc_bound_ns "$ns" "$pvc" \
    || die "$pvc did not bind in $ns; kubectl -n $ns describe pvc $pvc, and check the CSI provisioner logs in namespace $LAB_CSI_NAMESPACE"
}

rollout_deployment() {
  local ns=$1 deployment=$2
  info "waiting for the pods (each node mounts the CephFS subvolume through ceph-fuse)"
  kubectl -n "$ns" rollout status "deployment/$deployment" --timeout=600s \
    || die "the pods in $ns did not become ready; kubectl -n $ns describe pod -l app=$deployment"
}

render_pv_app() {
  local cluster_id=$1 root_path=$2
  sed -e "s|__CLUSTER_ID__|$cluster_id|g" \
      -e "s|__FS_NAME__|$LAB_FS_NAME|g" \
      -e "s|__ROOT_PATH__|$root_path|g" \
      "$LAB_STAGING/manifests/pv-app.yaml.tmpl"
}

create_namespace "$LAB_NAMESPACE"

log "Creating the PersistentVolumeClaim $LAB_PVC in $LAB_NAMESPACE (StorageClass $LAB_SC)"
kubectl apply -f "$LAB_STAGING/manifests/pvc.yaml"
# The claim binds only once the ceph-csi controller has created and published a
# CephFS subvolume for it; a rejection or missing capability leaves it Pending.
wait_pvc_bound "$LAB_NAMESPACE" "$LAB_PVC"
demo_pv=$(kubectl -n "$LAB_NAMESPACE" get pvc "$LAB_PVC" -o jsonpath='{.spec.volumeName}')
demo_handle=$(kubectl get pv "$demo_pv" -o jsonpath='{.spec.csi.volumeHandle}')
info "claim $LAB_PVC is Bound to PersistentVolume $demo_pv"
kubectl get pv "$demo_pv" -o jsonpath='    driver: {.spec.csi.driver}, volumeHandle: {.spec.csi.volumeHandle}{"\n"}' 2>/dev/null || true

log "Creating the Deployment $LAB_DEPLOYMENT in $LAB_NAMESPACE"
kubectl apply -f "$LAB_STAGING/manifests/deployment.yaml"
rollout_deployment "$LAB_NAMESPACE" "$LAB_DEPLOYMENT"

# The last 36 characters of a ceph-csi CephFS volumeHandle are the subvolume
# UUID; ceph-csi creates the subvolume as csi-vol-<uuid> in the group.
subvol_uuid=${demo_handle: -36}
shared_subvol="csi-vol-$subvol_uuid"
root_path=$(lab_ssh "$LAB_BOOTSTRAP_HOST" \
  "ceph fs subvolume getpath '$LAB_FS_NAME' '$shared_subvol' --group_name '$LAB_CSI_SUBVOLUME_GROUP'" 2>/dev/null |
  tr -d '\r' || true)
[ -n "$root_path" ] \
  || die "could not resolve the CephFS path of $shared_subvol - has $LAB_FS_NAME changed?"
cluster_id=$(lab_ssh "$LAB_BOOTSTRAP_HOST" ceph fsid 2>/dev/null | tr -d '\r' || true)
[ -n "$cluster_id" ] || die "could not read the Ceph fsid from $LAB_BOOTSTRAP_HOST"
info "shared subvolume $shared_subvol at $root_path"

create_namespace "$LAB_APP_NAMESPACE"

# The static PV points at the dynamic claim's subvolume. If the dynamic claim
# was recreated, its subvolume path changed; replace the static PV so it does
# not keep pointing at the old subvolume.
existing_root=$(kubectl get pv "$LAB_APP_PV" -o jsonpath='{.spec.csi.volumeAttributes.rootPath}' 2>/dev/null || true)
if [ -n "$existing_root" ] && [ "$existing_root" != "$root_path" ]; then
  info "$LAB_APP_PV points at $existing_root; replacing it for $root_path"
  kubectl -n "$LAB_APP_NAMESPACE" delete deployment "$LAB_APP_DEPLOYMENT" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$LAB_APP_NAMESPACE" delete pvc "$LAB_APP_PVC" --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete pv "$LAB_APP_PV" --ignore-not-found >/dev/null 2>&1 || true
fi

log "Creating the static PersistentVolume $LAB_APP_PV for the shared subvolume"
render_pv_app "$cluster_id" "$root_path" | kubectl apply -f -
info "rootPath: $root_path, staticVolume: true, mounter: fuse"

log "Creating the static PersistentVolumeClaim $LAB_APP_PVC in $LAB_APP_NAMESPACE"
kubectl apply -f "$LAB_STAGING/manifests/pvc-app.yaml"
wait_pvc_bound "$LAB_APP_NAMESPACE" "$LAB_APP_PVC"
info "claim $LAB_APP_PVC is Bound to PersistentVolume $LAB_APP_PV"
kubectl get pv "$LAB_APP_PV" -o jsonpath='    claim: {.spec.claimRef.namespace}/{.spec.claimRef.name}, rootPath: {.spec.csi.volumeAttributes.rootPath}{"\n"}' 2>/dev/null || true

log "Creating the Deployment $LAB_APP_DEPLOYMENT in $LAB_APP_NAMESPACE"
kubectl apply -f "$LAB_STAGING/manifests/deployment-app.yaml"
rollout_deployment "$LAB_APP_NAMESPACE" "$LAB_APP_DEPLOYMENT"

log "Storage chain"
kubectl get storageclass "$LAB_SC" | sed 's/^/    /'
kubectl get pv | sed 's/^/    /'
for ns in "$LAB_NAMESPACE" "$LAB_APP_NAMESPACE"; do
  printf '\n    namespace %s\n' "$ns"
  kubectl -n "$ns" get pvc | sed 's/^/    /'
  kubectl -n "$ns" get pods -o wide | sed 's/^/    /'
done

log "CephFS subvolume shared by both claims"
lab_ssh "$LAB_BOOTSTRAP_HOST" \
  "ceph fs subvolume getpath '$LAB_FS_NAME' '$shared_subvol' --group_name '$LAB_CSI_SUBVOLUME_GROUP'" 2>/dev/null |
  tr -d '\r' | sed 's/^/    path: /' || true

save_lab_env
mark_done storage
log "Both claims are bound to the same CephFS subvolume and both Deployments are serving it; run ./lab demo"
