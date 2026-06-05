#!/bin/bash
# =============================================================================
# G_2_reset_cluster.sh — Full Kubernetes cluster reset + rejoin (no reinstall)
# Group 2 | Utility
#
# What this does:
#   1. Runs kubeadm reset on all nodes (master + workers via SSH, in parallel)
#   2. Flushes iptables + removes stale CNI/etcd/kubelet state on all nodes
#   3. Re-initialises the control plane (kubeadm init) on master
#   4. Copies kubeconfig + re-joins workers
#   5. Verifies all 3 nodes appear in kubectl get nodes
#
# What this does NOT do:
#   - Does NOT reinstall containerd, kubelet, kubeadm (already present)
#   - Does NOT install any CNI (run G_2_orchestrator.sh <cni> after this)
#
# Usage:
#   bash G_2_reset_cluster.sh            # interactive confirm
#   bash G_2_reset_cluster.sh --force    # skip confirm
#   bash G_2_reset_cluster.sh --dry-run  # print commands only
#
# Prerequisites:
#   - Passwordless SSH to worker nodes defined in G_2_cluster.conf
#   - Passwordless sudo on all nodes
# =============================================================================

set -euo pipefail

# ── Load G_2_cluster.conf (single source of truth for IPs and usernames) ──────────
_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "$_SCRIPT_DIR/G_2_cluster.conf" ]] && source "$_SCRIPT_DIR/G_2_cluster.conf"

# ── Config ────────────────────────────────────────────────────────────────────

DEFAULT_WORKERS="${WORKER1_HOST:-} ${WORKER2_HOST:-}"
DEFAULT_WORKERS="$(echo "$DEFAULT_WORKERS" | xargs)"

readonly K8S_MASTER="${K8S_MASTER:-${MASTER_HOST:-k8s-master}}"
readonly K8S_WORKERS="${K8S_WORKERS:-${DEFAULT_WORKERS:-k8s-worker1 k8s-worker2}}"
readonly ALL_NODES="$K8S_MASTER $K8S_WORKERS"
readonly POD_CIDR="${POD_CIDR:-10.244.0.0/16}"
readonly SERVICE_CIDR="${SERVICE_CIDR:-10.96.0.0/12}"
readonly K8S_VERSION="${K8S_VERSION:-1.29.0}"
readonly K8S_API_ADVERTISE_ADDRESS="${K8S_API_ADVERTISE_ADDRESS:-${MASTER_IP:-}}"
readonly IGNORE_PRE="NumCPU,FileContent--proc-sys-net-bridge-bridge-nf-call-iptables,FileContent--proc-sys-net-bridge-bridge-nf-call-ip6tables"

FORCE=false
DRY_RUN=false
for arg in "$@"; do
    case "$arg" in
        --force)   FORCE=true ;;
        --dry-run) DRY_RUN=true ;;
        *) echo "Unknown flag: $arg (valid: --force, --dry-run)"; exit 1 ;;
    esac
done

# ── Colours ───────────────────────────────────────────────────────────────────
_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); C=$(_c "1;34"); G=$(_c "0;32"); R=$(_c "0;31"); Y=$(_c "0;33"); X=$(_c "0")
ts()   { date '+%H:%M:%S'; }
log()  { echo -e "${C}${B}[$(ts)] ==> $*${X}"; }
ok()   { echo -e "${G}  ✔ $*${X}"; }
warn() { echo -e "${Y}  ! $*${X}"; }
err()  { echo -e "${R}  ✘ $*${X}"; exit 1; }
cmd()  { $DRY_RUN && { echo -e "${Y}  [DRY-RUN] $*${X}"; return 0; }; eval "$@"; }

SSH_KEY="${SSH_KEY:-${SSH_KEY_PATH:-$HOME/.ssh/id_ed25519}}"
SSH_OPTS=(-o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=10)
[[ -f "$SSH_KEY" ]] && SSH_OPTS+=(-i "$SSH_KEY")

LOCAL_HOST="$(hostname)"
LOCAL_SHORT="$(hostname -s 2>/dev/null || true)"
LOCAL_FQDN="$(hostname -f 2>/dev/null || true)"
LOCAL_IPS=" $(hostname -I 2>/dev/null || true) "

is_local_node() {
    local node="$1"

    [[ "$node" == "localhost" || "$node" == "127.0.0.1" ]] && return 0
    [[ "$node" == "$LOCAL_HOST" ]] && return 0
    [[ -n "$LOCAL_SHORT" && "$node" == "$LOCAL_SHORT" ]] && return 0
    [[ -n "$LOCAL_FQDN" && "$node" == "$LOCAL_FQDN" ]] && return 0
    [[ "$LOCAL_IPS" == *" $node "* ]] && return 0
    return 1
}

ssh_run() {
    local node="$1"; shift
    if $DRY_RUN; then
        echo -e "${Y}  [DRY-RUN] ssh $node: $*${X}"
        return 0
    fi
    ssh "${SSH_OPTS[@]}" "$node" "$@"
}

[[ -n "$K8S_MASTER" ]] || err "K8S_MASTER is empty; set MASTER_HOST/K8S_MASTER in G_2_cluster.conf"
[[ -n "$K8S_WORKERS" ]] || err "K8S_WORKERS is empty; set WORKER1_HOST/WORKER2_HOST or K8S_WORKERS"
if ! is_local_node "$K8S_MASTER"; then
    if [[ -n "${MASTER_IP:-}" ]] && is_local_node "$MASTER_IP"; then
        :
    else
        err "Run this script on the control-plane node ($K8S_MASTER / ${MASTER_IP:-unknown})"
    fi
fi

# ── Confirm ───────────────────────────────────────────────────────────────────
echo ""
echo -e "${R}${B}╔══════════════════════════════════════════════════════════════╗${X}"
echo -e "${R}${B}║  CLUSTER RESET — All data will be wiped                     ║${X}"
echo -e "${R}${B}║  Nodes: $ALL_NODES ${X}"
echo -e "${R}${B}╚══════════════════════════════════════════════════════════════╝${X}"
echo ""

if ! $FORCE && ! $DRY_RUN; then
    read -rp "This will wipe all cluster state. Continue? [y/N] " reply
    [[ "$reply" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }
fi

START=$(date +%s)

# ── Step 1: Reset all nodes in parallel ──────────────────────────────────────
log "Step 1/5 — Resetting all nodes in parallel..."

reset_node() {
    local node="$1"
    local is_local=false
    is_local_node "$node" && is_local=true

    local script
    script=$(cat <<'ENDRESET'
set -euo pipefail
sudo kubeadm reset -f 2>/dev/null || true
sudo systemctl stop kubelet 2>/dev/null || true
    sudo rm -rf /etc/kubernetes 2>/dev/null || true
    sudo rm -rf /var/lib/etcd 2>/dev/null || true
    sudo rm -rf /var/lib/kubelet/pods 2>/dev/null || true
    sudo rm -rf /etc/cni/net.d 2>/dev/null || true
    sudo rm -rf /var/lib/cni 2>/dev/null || true
    sudo rm -rf /var/lib/calico 2>/dev/null || true
    sudo rm -rf /run/cilium 2>/dev/null || true
    sudo rm -rf /sys/fs/bpf/cilium 2>/dev/null || true

    # cgroup files under /var/run/cilium/cgroupv2 are kernel-managed and cannot be removed.
    # Avoid aborting reset when these protected entries are present.
    if [[ -d /var/run/cilium ]]; then
        sudo find /var/run/cilium -mindepth 1 -maxdepth 1 ! -name cgroupv2 -exec rm -rf {} + 2>/dev/null || true
    fi
sudo iptables  -F 2>/dev/null || true
sudo iptables  -t nat    -F 2>/dev/null || true
sudo iptables  -t mangle -F 2>/dev/null || true
sudo iptables  -X 2>/dev/null || true
sudo ip6tables -F 2>/dev/null || true
sudo ip6tables -t nat    -F 2>/dev/null || true
sudo ip6tables -X 2>/dev/null || true
# Remove stale CNI/VXLAN/Cilium network interfaces
for iface in flannel.1 cni0 tunl0 vxlan.calico cilium_host cilium_net lxc_health; do
    sudo ip link delete "$iface" 2>/dev/null || true
done
sudo swapoff -a 2>/dev/null || true
sudo modprobe overlay br_netfilter nf_conntrack 2>/dev/null || true
sudo sysctl --system >/dev/null 2>&1 || true
sudo systemctl restart containerd 2>/dev/null || true
echo "reset_done"
ENDRESET
)

    if $DRY_RUN; then
        echo -e "${Y}  [DRY-RUN] reset $node${X}"
        return 0
    fi

    if $is_local; then
        echo "$script" | bash 2>&1 | sed "s/^/  [$node] /" && ok "  $node: reset complete"
    else
        echo "$script" | ssh "${SSH_OPTS[@]}" "$node" bash 2>&1 | sed "s/^/  [$node] /" && ok "  $node: reset complete"
    fi
}

# Run resets in parallel
pids=()
for node in $ALL_NODES; do
    reset_node "$node" &
    pids+=($!)
done
for pid in "${pids[@]}"; do
    wait "$pid" || warn "A node reset job failed (PID=$pid)"
done

ok "All nodes reset"

# ── Step 2: Re-initialise control plane ──────────────────────────────────────
log "Step 2/5 — Re-initialising control plane (kubeadm init)..."

API_ADVERTISE_IP="${K8S_API_ADVERTISE_ADDRESS:-$(hostname -I | awk '{print $1}')}"

if ! $DRY_RUN; then
    sudo kubeadm init \
        --pod-network-cidr="$POD_CIDR" \
        --service-cidr="$SERVICE_CIDR" \
        --apiserver-advertise-address="$API_ADVERTISE_IP" \
        --kubernetes-version="v$K8S_VERSION" \
        --ignore-preflight-errors="$IGNORE_PRE" \
        2>&1
fi
ok "Control plane initialised (API: ${API_ADVERTISE_IP}:6443)"

# ── Step 3: Set up kubeconfig ─────────────────────────────────────────────────
log "Step 3/5 — Setting up kubeconfig..."
if ! $DRY_RUN; then
    mkdir -p "$HOME/.kube"
    sudo cp /etc/kubernetes/admin.conf "$HOME/.kube/config"
    sudo chown "$(id -u):$(id -g)" "$HOME/.kube/config"
    export KUBECONFIG="$HOME/.kube/config"

    # Remove control-plane taint so benchmark pods can also schedule on master
    kubectl taint nodes --all node-role.kubernetes.io/control-plane- 2>/dev/null || true
fi
ok "kubeconfig ready: $HOME/.kube/config"

# ── Step 4: Join workers ──────────────────────────────────────────────────────
log "Step 4/5 — Joining workers..."
if ! $DRY_RUN; then
    # Wait for API server to be ready
    log "  Waiting for API server readiness..."
    for i in $(seq 1 24); do
        kubectl get --raw=/readyz >/dev/null 2>&1 && break
        echo -n "."; sleep 5
    done
    echo ""

    JOIN_CMD=$(sudo kubeadm token create --print-join-command 2>/dev/null)
    ok "Join token created"

    for node in $K8S_WORKERS; do
        log "  Joining $node..."
        ssh "${SSH_OPTS[@]}" "$node" \
            "sudo modprobe overlay br_netfilter nf_conntrack 2>/dev/null; \
             sudo sysctl --system >/dev/null 2>&1; \
             sudo ${JOIN_CMD} --ignore-preflight-errors=${IGNORE_PRE}" \
            2>&1 | sed "s/^/  [$node] /"
        ok "  $node joined"
    done
else
    echo -e "${Y}  [DRY-RUN] Would join: $K8S_WORKERS${X}"
fi

# ── Step 5: Verify cluster ────────────────────────────────────────────────────
log "Step 5/5 — Verifying cluster..."
if ! $DRY_RUN; then
    # Wait for nodes to appear (NotReady is expected — no CNI yet)
    log "  Waiting for all nodes to appear (NotReady is expected without CNI)..."
    for i in $(seq 1 24); do
        node_count=$(kubectl get nodes --no-headers 2>/dev/null | wc -l || echo 0)
        [[ "$node_count" -ge 3 ]] && break
        echo -n "."; sleep 5
    done
    echo ""

    kubectl get nodes -o wide
fi

# ── Summary ───────────────────────────────────────────────────────────────────
ELAPSED=$(( $(date +%s) - START ))
echo ""
echo -e "${G}${B}╔══════════════════════════════════════════════════════════════╗${X}"
echo -e "${G}${B}║  Cluster reset + rejoin COMPLETE in ${ELAPSED}s              ${X}"
echo -e "${G}${B}║  Nodes are NotReady — expected without a CNI                ║${X}"
echo -e "${G}${B}╚══════════════════════════════════════════════════════════════╝${X}"
echo ""
echo -e "${C}Next steps:${X}"
echo "  bash G_2_orchestrator.sh calico vxlan   # Calico VXLAN"
echo "  bash G_2_orchestrator.sh calico bgp     # Calico BGP"
echo "  bash G_2_orchestrator.sh cilium ebpf    # Cilium native"
echo "  bash G_2_orchestrator.sh flannel vxlan  # Flannel"
echo ""

# Clear any saved orchestrator state files for all CNIs
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
state_dir="$SCRIPT_DIR/results/state"
if [[ -d "$state_dir" ]]; then
    while IFS= read -r -d '' f; do
        rm -f "$f" && ok "Cleared state: $(basename "$f")"
    done < <(find "$state_dir" -name "*_state.json" -print0 2>/dev/null)
fi
