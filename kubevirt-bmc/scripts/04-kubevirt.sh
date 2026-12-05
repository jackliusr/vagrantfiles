#!/usr/bin/env bash
# 04-kubevirt.sh - runs on k8s1 and turns the cluster into a hypervisor:
# the local-path provisioner as the default StorageClass, CDI for image
# imports, KubeVirt itself (with the feature gate virtual media needs and the
# emulation switch the guest's /dev/kvm decides), and virtctl.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/kubevirt-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

require_root
load_lab_env
kubeconfig

: "${LAB_NODE:?LAB_NODE is not set}"
: "${LAB_CONTROL_PLANE:?LAB_CONTROL_PLANE is not set}"
: "${LAB_KUBEVIRT_VERSION:?LAB_KUBEVIRT_VERSION is not set}"
: "${LAB_CDI_VERSION:?LAB_CDI_VERSION is not set}"
: "${LAB_LOCALPATH_VERSION:?LAB_LOCALPATH_VERSION is not set}"

[ "$LAB_NODE" = "$LAB_CONTROL_PLANE" ] \
  || die "run the KubeVirt step on $LAB_CONTROL_PLANE (./lab kubevirt)"
kubectl_ready || die "the cluster is not up; run ./lab cluster first"

kubevirt_deployed() {
  [ "$(kubectl get kubevirt kubevirt -n kubevirt -o jsonpath='{.status.phase}' 2>/dev/null)" = Deployed ]
}
cdi_deployed() {
  [ "$(kubectl get cdi cdi -o jsonpath='{.status.phase}' 2>/dev/null)" = Deployed ]
}
virt_handler_ready() {
  local desired ready
  desired=$(kubectl -n kubevirt get daemonset virt-handler -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null || true)
  ready=$(kubectl -n kubevirt get daemonset virt-handler -o jsonpath='{.status.numberReady}' 2>/dev/null || true)
  [ -n "$desired" ] && [ "$ready" = "$desired" ]
}

log "Installing the local-path provisioner $LAB_LOCALPATH_VERSION"
# KubeVirtBMC's virtual media is backed by a CDI DataVolume, and CDI needs a
# StorageClass. local-path is a single Deployment and binds a directory on the
# node the importer pod happens to run on.
kubectl apply -f "https://raw.githubusercontent.com/rancher/local-path-provisioner/$LAB_LOCALPATH_VERSION/deploy/local-path-storage.yaml" \
  || die "could not apply the local-path manifest - is this VM online?"
# The manifest does not mark its class as the default one, and neither CDI nor
# KubeVirtBMC wants to carry a storage class name around.
kubectl annotate --overwrite storageclass local-path \
  storageclass.kubernetes.io/is-default-class=true >/dev/null
kubectl -n local-path-storage rollout status deployment/local-path-provisioner --timeout=300s \
  || die "the local-path provisioner did not start"
info "StorageClass local-path (default), WaitForFirstConsumer"

log "Installing CDI $LAB_CDI_VERSION"
# Containerized Data Importer is what actually downloads an ISO when the BMC
# inserts virtual media, and what KubeVirt expects for DataVolume-backed disks.
# --force-conflicts makes the re-run idempotent: once the operator is running it
# reconciles its own CRDs, so a plain server-side apply would report those
# fields as owned by another manager.
kubectl apply --server-side --force-conflicts \
  -f "https://github.com/kubevirt/containerized-data-importer/releases/download/$LAB_CDI_VERSION/cdi-operator.yaml" \
  || die "could not apply the CDI operator - is this VM online?"
kubectl apply \
  -f "https://github.com/kubevirt/containerized-data-importer/releases/download/$LAB_CDI_VERSION/cdi-cr.yaml" \
  || die "could not apply the CDI CR"
wait_until 900 "CDI to report Deployed" cdi_deployed \
  || die "CDI did not deploy; kubectl -n cdi get pods shows where it stopped"
info "$(kubectl get cdi cdi -o jsonpath='{.status.observedVersion}' 2>/dev/null) deployed in namespace cdi"

log "Installing the KubeVirt operator $LAB_KUBEVIRT_VERSION"
# v1.10's CRD is larger than the 256 KiB annotation limit, so a client-side
# apply is rejected; this is the server-side apply the release notes ask for.
kubectl apply --server-side --force-conflicts \
  -f "https://github.com/kubevirt/kubevirt/releases/download/$LAB_KUBEVIRT_VERSION/kubevirt-operator.yaml" \
  || die "could not apply the KubeVirt operator - is this VM online?"

# The only virtualisation switch that depends on the host. 02-k8s-node.sh
# writes LAB_KVM into the node's lab.env after looking at /dev/kvm.
if [ "${LAB_KVM:-0}" = 1 ]; then
  use_emulation=false
  info "hardware virtualisation: /dev/kvm is available on $LAB_NODE"
else
  use_emulation=true
  warn "no /dev/kvm: KubeVirt will emulate the guest CPU, which is slow"
fi

log "Creating the KubeVirt configuration"
# DeclarativeHotplugVolumes is what lets the BMC add a CD-ROM volume to a
# VirtualMachine after it was created, which is how virtual media works.
kubectl apply -f - <<EOF
apiVersion: kubevirt.io/v1
kind: KubeVirt
metadata:
  name: kubevirt
  namespace: kubevirt
spec:
  certificateRotateStrategy: {}
  configuration:
    developerConfiguration:
      featureGates:
        - DeclarativeHotplugVolumes
      useEmulation: $use_emulation
    imagePullPolicy: IfNotPresent
  customizeComponents: {}
  imagePullPolicy: IfNotPresent
  workloadUpdateStrategy: {}
EOF

log "Waiting for KubeVirt to deploy (this pulls the virt-* images)"
wait_until 1200 "KubeVirt to report Deployed" kubevirt_deployed \
  || die "KubeVirt did not deploy; kubectl -n kubevirt get pods shows where it stopped"
kubectl -n kubevirt rollout status daemonset/virt-handler --timeout=900s \
  || die "virt-handler did not become ready on every node"
wait_until 300 "virt-handler to be ready on every node" virt_handler_ready \
  || warn "not every node runs a ready virt-handler; ./lab status shows which"

log "Checking that KubeVirt sees the nodes as schedulable"
for name in $(lab_all_nodes); do
  schedulable=$(kubectl get node "$name" -o jsonpath='{.metadata.labels.kubevirt\.io/schedulable}' 2>/dev/null || true)
  if [ "$schedulable" = true ]; then
    info "$name: kubevirt.io/schedulable=true"
  else
    warn "$name: kubevirt.io/schedulable=${schedulable:-unset}"
  fi
done

log "Installing virtctl"
# /usr/bin, not /usr/local/bin: sudo's secure_path on Oracle Linux does not
# include /usr/local/bin, and ./lab runs virtctl through sudo.
curl -fsSLo /usr/bin/virtctl \
  "https://github.com/kubevirt/kubevirt/releases/download/$LAB_KUBEVIRT_VERSION/virtctl-$LAB_KUBEVIRT_VERSION-linux-amd64" \
  || die "could not download virtctl - is github.com reachable?"
chmod 0755 /usr/bin/virtctl
info "virtctl $(virtctl version --client 2>/dev/null | sed -n 's/.*GitVersion:"\([^"]*\)".*/\1/p' | head -n1)"

kubectl -n kubevirt get kubevirt kubevirt 2>/dev/null | sed 's/^/    /'
kubectl -n kubevirt get pods -o wide | sed 's/^/    /'
save_lab_env
mark_done kubevirt
log "KubeVirt $LAB_KUBEVIRT_VERSION is deployed (useEmulation=$use_emulation)"
