#!/usr/bin/env bash
# 06-vms.sh - runs on k8s1 and creates the lab's servers: a namespace, the BMC
# credentials Secret, two KubeVirt VirtualMachines and one VirtualMachineBMC per
# VM. The VMs are created halted, exactly like servers that are plugged in but
# powered off; ./lab demo switches them on through their BMCs.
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
: "${LAB_STAGING:?LAB_STAGING is not set}"
: "${LAB_NAMESPACE:?LAB_NAMESPACE is not set}"
: "${LAB_VMS:?LAB_VMS is not set}"
: "${LAB_BMC_USER:?LAB_BMC_USER is not set}"
: "${LAB_BMC_PASSWORD:?LAB_BMC_PASSWORD is not set}"

[ "$LAB_NODE" = "$LAB_CONTROL_PLANE" ] \
  || die "run the VMs step on $LAB_CONTROL_PLANE (./lab vms)"
kubectl get crd virtualmachinebmcs.bmc.kubevirt.io >/dev/null 2>&1 \
  || die "KubeVirtBMC is not installed; run ./lab bmc first"

log "Creating namespace $LAB_NAMESPACE"
kubectl create namespace "$LAB_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl get namespace "$LAB_NAMESPACE" -o jsonpath='{.status.phase}{"\n"}' | sed 's/^/    /'

log "Creating the BMC credentials Secret"
# The same username and password are in ./lab; both BMC protocols authenticate
# against this Secret, and neither needs anything else from the cluster.
kubectl -n "$LAB_NAMESPACE" create secret generic bmc-credentials \
  --from-literal=username="$LAB_BMC_USER" \
  --from-literal=password="$LAB_BMC_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
info "bmc-credentials: username $LAB_BMC_USER"

for vm in $(lab_vms); do
  log "Creating $vm and its virtual BMC"

  kubectl apply -f "$LAB_STAGING/manifests/$vm.yaml" \
    || die "could not apply manifests/$vm.yaml"

  # The controller creates the Deployment and Service asynchronously, and the
  # VirtualMachineBMC status only reports ServiceReady once both exist.
  wait_until 300 "$vm's BMC Service" \
    kubectl -n "$LAB_NAMESPACE" get service "$vm-virtbmc" \
    || die "$vm's BMC did not create its Service; kubectl -n $LAB_NAMESPACE get vmbmc $vm -o yaml"
  kubectl -n "$LAB_NAMESPACE" rollout status deployment/"$vm-virtbmc" --timeout=600s \
    || die "$vm's virtbmc pod did not start; kubectl -n $LAB_NAMESPACE logs deploy/$vm-virtbmc"

  ipmi_port=$(kubectl -n "$LAB_NAMESPACE" get service "$vm-virtbmc" \
    -o jsonpath='{.spec.ports[?(@.name=="ipmi")].nodePort}' 2>/dev/null || true)
  redfish_port=$(kubectl -n "$LAB_NAMESPACE" get service "$vm-virtbmc" \
    -o jsonpath='{.spec.ports[?(@.name=="redfish")].nodePort}' 2>/dev/null || true)
  info "$vm: IPMI $LAB_CONTROL_PLANE_IP:$ipmi_port/udp, Redfish $LAB_CONTROL_PLANE_IP:$redfish_port/tcp"
done

log "The servers are defined but powered off"
kubectl -n "$LAB_NAMESPACE" get vm -o wide | sed 's/^/    /'
kubectl -n "$LAB_NAMESPACE" get virtualmachinebmc | sed 's/^/    /'

save_lab_env
mark_done vms
log "Run ./lab demo to power one on through its BMC"
