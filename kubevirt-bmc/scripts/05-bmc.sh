#!/usr/bin/env bash
# 05-bmc.sh - runs on k8s1 and installs the two halves of the out-of-band
# management stack: cert-manager, which signs the webhook and Redfish TLS
# certificates, and KubeVirtBMC, whose controller turns a VirtualMachineBMC
# object into a per-VM BMC Deployment and NodePort Service.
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
: "${LAB_KUBEVIRTBMC_VERSION:?LAB_KUBEVIRTBMC_VERSION is not set}"
: "${LAB_CERTMANAGER_VERSION:?LAB_CERTMANAGER_VERSION is not set}"

[ "$LAB_NODE" = "$LAB_CONTROL_PLANE" ] \
  || die "run the BMC step on $LAB_CONTROL_PLANE (./lab bmc)"
kubectl_ready || die "the cluster is not up; run ./lab cluster first"
kubectl get crd kubevirts.kubevirt.io >/dev/null 2>&1 \
  || die "KubeVirt is not installed; run ./lab kubevirt first"

cert_manager_ready() {
  kubectl -n cert-manager get deployment cert-manager-webhook \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null | grep -qx 1
}

log "Installing cert-manager $LAB_CERTMANAGER_VERSION"
kubectl apply -f "https://github.com/cert-manager/cert-manager/releases/download/$LAB_CERTMANAGER_VERSION/cert-manager.yaml" \
  || die "could not apply the cert-manager manifest - is this VM online?"
# The webhook is the component that has to be serving before any Certificate
# object can be admitted; the other two deployments only need to be up.
kubectl -n cert-manager rollout status deployment/cert-manager --timeout=600s \
  || die "cert-manager did not start"
kubectl -n cert-manager rollout status deployment/cert-manager-cainjector --timeout=600s \
  || die "cert-manager-cainjector did not start"
kubectl -n cert-manager rollout status deployment/cert-manager-webhook --timeout=600s \
  || die "cert-manager-webhook did not start"
wait_until 300 "the cert-manager webhook" cert_manager_ready \
  || warn "the cert-manager webhook does not report an available replica yet"

log "Installing KubeVirtBMC $LAB_KUBEVIRTBMC_VERSION"
# The release manifest is one file with the CRD, RBAC, the controller and the
# Certificate/Issuer objects cert-manager signs.
kubectl apply --server-side \
  -f "https://github.com/kubevirtbmc/kubevirtbmc/releases/download/$LAB_KUBEVIRTBMC_VERSION/kubevirtbmc-install.yaml" \
  || die "could not apply the KubeVirtBMC manifest - is github.com reachable?"

log "Waiting for the KubeVirtBMC controller and its certificates"
kubectl -n kubevirtbmc-system rollout status deployment/kubevirtbmc-controller-manager --timeout=600s \
  || die "the KubeVirtBMC controller did not start"
# The controller mounts webhook-server-cert and the webhook configuration gets
# its CA injected from the Certificate, so a VirtualMachineBMC created before
# both are ready is rejected by the API server.
wait_until 300 "the KubeVirtBMC serving certificate" \
  kubectl -n kubevirtbmc-system wait --for=condition=Ready \
  certificate/kubevirtbmc-serving-cert --timeout=60s \
  || warn "the serving certificate is not Ready yet; the first BMC may need a retry"
kubectl get crd virtualmachinebmcs.bmc.kubevirt.io >/dev/null 2>&1 \
  || die "the VirtualMachineBMC CRD is missing"

kubectl -n kubevirtbmc-system get pods -o wide | sed 's/^/    /'
kubectl get crd virtualmachinebmcs.bmc.kubevirt.io \
  -o jsonpath='    {.metadata.name} ({.spec.group}/{.spec.versions[0].name}){"\n"}'
save_lab_env
mark_done bmc
log "KubeVirtBMC $LAB_KUBEVIRTBMC_VERSION is installed in kubevirtbmc-system"
