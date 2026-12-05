#!/usr/bin/env bash
# 07-status.sh - prints the state of one lab node. Safe to run at any time,
# including before KubeVirt or the virtual machines exist.
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ ! -r "$SCRIPT_DIR/lib.sh" ]; then
  SCRIPT_DIR=/home/vagrant/kubevirt-lab/scripts
fi
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/lib.sh"

load_lab_env
kubeconfig

section() { printf '\n== %s\n' "$*"; }

# shellcheck disable=SC2153  # LAB_ROLE is set by the Vagrantfile and lab.env
section "$LAB_NODE ($LAB_ROLE) - ${LAB_CLUSTER_NAME:-kubevirt-bmc-lab}"
printf '    address %s, lab network %s/24\n' "${LAB_IP:-?}" "${LAB_PUBLIC_NETWORK:-?}"
# getent -s files: the lab names live in /etc/hosts, and a plain "getent hosts"
# also asks DNS, which costs ten seconds per name when the lab interface has no
# route to the resolver.
for name in $(lab_all_nodes); do
  if getent -s files hosts "$name" >/dev/null 2>&1; then
    printf '    %-6s %s\n' "$name" "$(getent -s files hosts "$name" | awk 'NR == 1 { print $1 }')"
  else
    printf '    %-6s does not resolve (run the base step)\n' "$name"
  fi
done

section "Virtualisation on this node"
if [ -c /dev/kvm ]; then
  printf '    /dev/kvm %s, cpu flag %s, modules %s\n' \
    "$(stat -c '%A' /dev/kvm)" \
    "$(grep -m1 -oE 'vmx|svm' /proc/cpuinfo || echo none)" \
    "$(lsmod | awk '/^kvm_(amd|intel)/ { print $1 }' | paste -sd, -)"
else
  printf '    no /dev/kvm: KubeVirt can only emulate (nested virtualisation off?)\n'
fi
if command -v crictl >/dev/null 2>&1; then
  printf '    virt-handler containers: %s, virt-launcher containers: %s\n' \
    "$(crictl ps 2>/dev/null | grep -c virt-handler)" \
    "$(crictl ps 2>/dev/null | grep -c virt-launcher)"
  printf '    kubelet: %s, containerd: %s\n' \
    "$(systemctl is-active kubelet 2>/dev/null || echo unknown)" \
    "$(systemctl is-active containerd 2>/dev/null || echo unknown)"
else
  printf '    crictl is not installed (./lab provision %s k8s)\n' "$LAB_NODE"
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

section "KubeVirt"
if kubectl get crd kubevirts.kubevirt.io >/dev/null 2>&1; then
  kubectl -n kubevirt get kubevirt kubevirt | sed 's/^/    /'
  emulation=$(kubectl get kubevirt kubevirt -n kubevirt \
    -o jsonpath='{.spec.configuration.developerConfiguration.useEmulation}' 2>/dev/null)
  printf '    useEmulation: %s, feature gates: %s\n' \
    "${emulation:-false (default)}" \
    "$(kubectl get kubevirt kubevirt -n kubevirt -o jsonpath='{.spec.configuration.developerConfiguration.featureGates[*]}' 2>/dev/null || echo none)"
  kubectl -n kubevirt get pods -o wide | sed 's/^/    /'
else
  printf '    KubeVirt is not installed (./lab kubevirt)\n'
fi

section "Certificates and CDI"
printf '    cert-manager: %s\n' \
  "$(kubectl -n cert-manager get deployment cert-manager-webhook -o jsonpath='{.status.availableReplicas}' 2>/dev/null | sed 's/^$/not installed/')/1 webhook replicas"
printf '    CDI: %s\n' \
  "$(kubectl get cdi cdi -o jsonpath='{.status.phase}' 2>/dev/null || echo 'not installed')"
printf '    default StorageClass: %s\n' \
  "$(kubectl get storageclass -o jsonpath='{.items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")].metadata.name}' 2>/dev/null | sed 's/^$/none/')"

section "Virtual machines"
kubectl -n "$LAB_NAMESPACE" get vm -o wide 2>/dev/null | sed 's/^/    /'
kubectl -n "$LAB_NAMESPACE" get vmi -o wide 2>/dev/null | sed 's/^/    /'
printf '    (a VirtualMachine with no VMI next to it is powered off)\n'

section "Virtual BMCs"
if kubectl get crd virtualmachinebmcs.bmc.kubevirt.io >/dev/null 2>&1; then
  kubectl -n "$LAB_NAMESPACE" get virtualmachinebmc 2>/dev/null | sed 's/^/    /'
  kubectl -n "$LAB_NAMESPACE" get pods -l kubevirt.io/virtualmachinebmc-name \
    -o wide 2>/dev/null | sed 's/^/    /'
else
  printf '    KubeVirtBMC is not installed (./lab bmc)\n'
  exit 0
fi

section "Out-of-band endpoints"
printf '    BMC credentials: %s / %s (from Secret bmc-credentials)\n' \
  "${LAB_BMC_USER:-admin}" "${LAB_BMC_PASSWORD:-admin123}"
for vm in $(lab_vms); do
  ipmi_port=$(kubectl -n "$LAB_NAMESPACE" get service "$vm-virtbmc" \
    -o jsonpath='{.spec.ports[?(@.name=="ipmi")].nodePort}' 2>/dev/null || true)
  redfish_port=$(kubectl -n "$LAB_NAMESPACE" get service "$vm-virtbmc" \
    -o jsonpath='{.spec.ports[?(@.name=="redfish")].nodePort}' 2>/dev/null || true)
  printf '    %-6s IPMI %s:%s/udp   Redfish http://%s:%s/redfish/v1\n' \
    "$vm" "${LAB_CONTROL_PLANE_IP:-?}" "${ipmi_port:-?}" \
    "${LAB_CONTROL_PLANE_IP:-?}" "${redfish_port:-?}"
  boot_override=$(kubectl -n "$LAB_NAMESPACE" get virtualmachinebmc "$vm" \
    -o jsonpath='{.status.bootOverride.mode}' 2>/dev/null || true)
  printf '           boot override: %s\n' "${boot_override:-none}"
done

section "Virtual media"
kubectl -n "$LAB_NAMESPACE" get datavolume 2>/dev/null | sed 's/^/    /' || true
kubectl -n "$LAB_NAMESPACE" get pvc 2>/dev/null | sed 's/^/    /' || true
