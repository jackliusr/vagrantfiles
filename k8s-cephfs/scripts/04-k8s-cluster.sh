#!/usr/bin/env bash
# 04-k8s-cluster.sh - runs on k8s1 and grows the three prepared Kubernetes nodes
# into a cluster: kubeadm control plane, Flannel as the CNI, and the two workers
# joined over the root SSH that 01-base.sh set up.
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
: "${LAB_ROLE:?LAB_ROLE is not set}"
: "${LAB_IP:?LAB_IP is not set}"
: "${LAB_CLUSTER_NAME:?LAB_CLUSTER_NAME is not set}"
: "${LAB_CONTROL_PLANE:?LAB_CONTROL_PLANE is not set}"
: "${LAB_POD_CIDR:?LAB_POD_CIDR is not set}"
: "${LAB_FLANNEL_MANIFEST:?LAB_FLANNEL_MANIFEST is not set}"

[ "$LAB_NODE" = "$LAB_CONTROL_PLANE" ] \
  || die "run the cluster step on $LAB_CONTROL_PLANE (./lab cluster)"

node_count=$(k8s_node_names | wc -l)

ready_count() {
  kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" { n++ } END { print n + 0 }'
}
all_nodes_ready() { [ "$(ready_count)" -ge "$node_count" ]; }
node_joined()     { kubectl get node "$1" >/dev/null 2>&1; }

if [ -f /etc/kubernetes/admin.conf ] && kubectl_ready; then
  info "the control plane is already initialised on $LAB_NODE"
else
  log "Initialising the control plane on $LAB_NODE"
  info "the first run pulls the control plane images (a few minutes)"
  # --apiserver-advertise-address keeps the API on the lab network; the SAN adds
  # the host name, so a kubeconfig that says k8s1:6443 also validates.
  kubeadm init \
    --apiserver-advertise-address "$LAB_IP" \
    --apiserver-cert-extra-sans "$LAB_NODE" \
    --pod-network-cidr "$LAB_POD_CIDR" \
    --node-name "$LAB_NODE" \
    --cri-socket unix:///run/containerd/containerd.sock \
    | tee /var/log/kubeadm-init.log
fi

log "Installing the kubeconfig for root and vagrant"
install -d -m 0700 /root/.kube
install -m 0600 /etc/kubernetes/admin.conf /root/.kube/config
install -d -m 0700 -o vagrant -g vagrant /home/vagrant/.kube
install -o vagrant -g vagrant -m 0600 /etc/kubernetes/admin.conf /home/vagrant/.kube/config
# On the first run KUBECONFIG was unset when this script started, so kubectl
# only starts working now.
kubeconfig

wait_until 300 "the API server to answer on $LAB_NODE" kubectl_ready \
  || die "kubectl cannot reach the API server; see /var/log/kubeadm-init.log"

log "Scheduling pods on every node"
# A single control plane cannot lose quorum and this lab wants one replica per
# node, so the control-plane taint kubeadm adds is undone here.
kubectl taint nodes --all node-role.kubernetes.io/control-plane- >/dev/null 2>&1 || true

log "Installing the network (Flannel, pod CIDR $LAB_POD_CIDR)"
if kubectl -n kube-flannel get daemonset kube-flannel-ds >/dev/null 2>&1; then
  info "Flannel is already installed"
else
  kubectl apply -f "$LAB_FLANNEL_MANIFEST" \
    || die "could not apply $LAB_FLANNEL_MANIFEST - is this VM online?"
fi

log "Waiting for $LAB_NODE to become Ready"
wait_until 600 "$LAB_NODE to report Ready" node_ready "$LAB_NODE" \
  || die "the kubelet on $LAB_NODE did not report Ready; check journalctl -u kubelet"

log "Joining the workers"
join_command=$(kubeadm token create --print-join-command)
for name in $(worker_names); do
  if node_joined "$name"; then
    info "$name is already a member"
    continue
  fi
  info "joining $name ($(node_ip "$name"))"
  # The join command already carries the token and the CA hash; root SSH is what
  # makes the control plane able to run it on the worker.
  lab_ssh "$name" "$join_command" >/dev/null \
    || die "kubeadm join failed on $name; check journalctl -u kubelet there"
done

log "Waiting for every node to become Ready"
wait_until 600 "all $node_count nodes to report Ready" all_nodes_ready \
  || warn "not every node is Ready yet; ./lab status shows where it stands"

log "Checking that every node registered its lab address"
for name in $(k8s_node_names); do
  address=$(kubectl get node "$name" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
  if [ "$address" = "$(node_ip "$name")" ]; then
    info "$name: InternalIP $address"
  else
    warn "$name: InternalIP ${address:-unknown}, expected $(node_ip "$name")"
  fi
done

kubectl get nodes -o wide | sed 's/^/    /'
save_lab_env
mark_done k8s-cluster
log "$LAB_CLUSTER_NAME is up: $(ready_count)/$node_count nodes Ready"
