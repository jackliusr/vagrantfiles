#!/usr/bin/env bash
# 05-csi.sh - runs on k8s1 and deploys the CephFS CSI driver (ceph-csi v3.18.2):
# the csi-config and ceph.conf ConfigMaps, the CephX Secret, the RBAC, the
# controller Deployment, the node-plugin DaemonSet and the StorageClass. The
# cluster ID and monitor list come straight from ceph1 over the lab SSH key.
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
: "${LAB_BOOTSTRAP_HOST:?LAB_BOOTSTRAP_HOST is not set}"
: "${LAB_FS_NAME:?LAB_FS_NAME is not set}"
: "${LAB_CSI_SUBVOLUME_GROUP:?LAB_CSI_SUBVOLUME_GROUP is not set}"
: "${LAB_CSI_NAMESPACE:?LAB_CSI_NAMESPACE is not set}"

[ "$LAB_NODE" = "$LAB_CONTROL_PLANE" ] \
  || die "run the CSI step on $LAB_CONTROL_PLANE (./lab csi)"
kubectl_ready || die "the Kubernetes cluster is not up; run ./lab cluster first"

ceph_cluster_up() { lab_ssh "$LAB_BOOTSTRAP_HOST" ceph -s >/dev/null 2>&1; }
wait_until 60 "the Ceph cluster on $LAB_BOOTSTRAP_HOST" ceph_cluster_up \
  || die "no Ceph cluster to talk to - run ./lab ceph first (on $LAB_BOOTSTRAP_HOST)"

log "Reading the Ceph cluster identity"
cluster_id=$(lab_ssh "$LAB_BOOTSTRAP_HOST" ceph fsid | tr -d '\r')
[ -n "$cluster_id" ] || die "could not read the Ceph fsid from $LAB_BOOTSTRAP_HOST"
[ "${#cluster_id}" -le 36 ] || die "the Ceph fsid is too long for a CSI clusterID"

mon_json=$(lab_ssh "$LAB_BOOTSTRAP_HOST" ceph mon dump --format json)
# Print two lines: the comma separated monitor list for ceph-fuse/ceph CLI, and
# the same list as JSON for the ceph-csi-config ConfigMap. Prefer msgr2 (3300)
# addresses; fall back to whatever the monitor advertises.
mapfile -t mon_values < <(printf '%s' "$mon_json" | python3 -c '
import json, sys

d = json.load(sys.stdin)
addrs = []
for mon in d.get("mons", []):
    candidates = []
    for entry in (mon.get("public_addrs") or {}).get("addrvec", []):
        kind = str(entry.get("type", ""))
        addr = entry.get("addr", "")
        if addr.startswith(("v1:", "v2:")):
            kind, addr = addr.split(":", 1)
        addr = addr.split("/", 1)[0]
        candidates.append((kind, addr))
    if not candidates and mon.get("public_addr"):
        addr = mon["public_addr"].split("/", 1)[0]
        if addr.startswith(("v1:", "v2:")):
            kind, addr = addr.split(":", 1)
        else:
            kind = "v2" if addr.endswith(":3300") else "v1"
        candidates.append((kind, addr))
    chosen = next((a for k, a in candidates if k in ("v2", "2")), None)
    if chosen is None and candidates:
        chosen = candidates[0][1]
    if chosen:
        addrs.append(chosen)
if not addrs:
    sys.exit("no monitor addresses found in ceph mon dump")
print(",".join(addrs))
print(json.dumps(addrs))
')
monitors=${mon_values[0]:-}
monitors_json=${mon_values[1]:-}
[ -n "$monitors" ] && [ -n "$monitors_json" ] \
  || die "could not extract the monitor list from ceph mon dump"
info "cluster ID: $cluster_id (the Ceph fsid)"
info "monitors:   $monitors"

log "Reading the CephX key of client.csi-cephfs"
user_key=$(lab_ssh "$LAB_BOOTSTRAP_HOST" ceph auth get-key client.csi-cephfs 2>/dev/null | tr -d '\r' || true)
[ -n "$user_key" ] \
  || die "client.csi-cephfs does not exist on $LAB_BOOTSTRAP_HOST - re-run ./lab ceph"
if ! lab_ssh "$LAB_BOOTSTRAP_HOST" "ceph fs subvolumegroup getpath '$LAB_FS_NAME' '$LAB_CSI_SUBVOLUME_GROUP'" >/dev/null 2>&1; then
  die "the CephFS subvolume group $LAB_CSI_SUBVOLUME_GROUP is missing - re-run ./lab ceph"
fi

render() {
  sed -e "s|__CLUSTER_ID__|$cluster_id|g" \
      -e "s|__MONITORS_JSON__|$monitors_json|g" \
      -e "s|__FS_NAME__|$LAB_FS_NAME|g" \
      -e "s|__SUBVOLUME_GROUP__|$LAB_CSI_SUBVOLUME_GROUP|g" \
      -e "s|__USER_KEY__|$user_key|g" \
      "$1"
}

log "Creating namespace $LAB_CSI_NAMESPACE"
kubectl create namespace "$LAB_CSI_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

log "Writing the CSI configuration, ceph.conf, KMS placeholder and CephX Secret"
render "$LAB_STAGING/manifests/csi-config.yaml.tmpl" | kubectl apply -f -
kubectl apply -f "$LAB_STAGING/manifests/ceph-conf.yaml" >/dev/null
kubectl apply -f "$LAB_STAGING/manifests/kms-config.yaml" >/dev/null
render "$LAB_STAGING/manifests/secret.yaml.tmpl" | kubectl apply -f - >/dev/null
info "ceph-csi-config: clusterID $cluster_id, subvolumeGroup $LAB_CSI_SUBVOLUME_GROUP"
info "secret csi-cephfs-secret: userID csi-cephfs (key not printed)"

log "Deploying the ceph-csi CephFS driver (v3.18.2)"
kubectl apply -f "$LAB_STAGING/manifests/csi/csidriver.yaml" >/dev/null
kubectl apply -f "$LAB_STAGING/manifests/csi/csi-provisioner-rbac.yaml" >/dev/null
kubectl apply -f "$LAB_STAGING/manifests/csi/csi-nodeplugin-rbac.yaml" >/dev/null
kubectl apply -f "$LAB_STAGING/manifests/csi/csi-cephfsplugin-provisioner.yaml" >/dev/null
kubectl apply -f "$LAB_STAGING/manifests/csi/csi-cephfsplugin.yaml" >/dev/null

log "Waiting for the CSI node plugin on all three nodes"
kubectl -n "$LAB_CSI_NAMESPACE" rollout status daemonset/csi-cephfsplugin --timeout=600s \
  || die "the CSI node plugin did not roll out; kubectl -n $LAB_CSI_NAMESPACE get pods -o wide"

log "Waiting for the CSI provisioner (controller plugin and sidecars)"
kubectl -n "$LAB_CSI_NAMESPACE" rollout status deployment/csi-cephfsplugin-provisioner --timeout=600s \
  || die "the CSI provisioner did not roll out; kubectl -n $LAB_CSI_NAMESPACE get pods -o wide"

log "Creating the StorageClass $LAB_SC"
render "$LAB_STAGING/manifests/storageclass.yaml.tmpl" | kubectl apply -f -

log "CSI driver state"
kubectl get csidriver cephfs.csi.ceph.com | sed 's/^/    /'
kubectl -n "$LAB_CSI_NAMESPACE" get pods -o wide | sed 's/^/    /'
kubectl get storageclass "$LAB_SC" | sed 's/^/    /'

save_lab_env
mark_done csi
log "CephFS CSI driver and StorageClass $LAB_SC are ready; next: ./lab storage"
