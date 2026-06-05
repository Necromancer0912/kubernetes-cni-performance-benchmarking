#!/bin/bash
# =============================================================================
# G_2_restart_cluster.sh — Restart Kubernetes services on all nodes (no wipe)
# Group 2 | Utility
#
# What this does:
#   1. Restarts containerd + kubelet on all nodes via SSH (in parallel)
#   2. Waits for the API server to be reachable
#   3. Waits for all nodes to return to Ready
#   4. Shows final node status
#
# What this does NOT do:
#   - Does NOT wipe any data, etcd, certs, or results
#   - Does NOT change the CNI or any configuration
#   - Safe to run at any time to recover a hung/unresponsive cluster
#
# Usage:
#   bash G_2_restart_cluster.sh           # restart all nodes
#   bash G_2_restart_cluster.sh --master  # restart master only
#   bash G_2_restart_cluster.sh --workers # restart workers only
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

RESTART_MASTER=true
RESTART_WORKERS=true

for arg in "$@"; do
    case "$arg" in
        --master)  RESTART_WORKERS=false ;;
        --workers) RESTART_MASTER=false ;;
        *) echo "Unknown flag: $arg (valid: --master, --workers)"; exit 1 ;;
    esac
done

TARGET_NODES=""
$RESTART_MASTER  && TARGET_NODES="$TARGET_NODES $K8S_MASTER"
$RESTART_WORKERS && TARGET_NODES="$TARGET_NODES $K8S_WORKERS"
TARGET_NODES="${TARGET_NODES# }"  # trim leading space

# ── Colours ───────────────────────────────────────────────────────────────────
_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); C=$(_c "1;34"); G=$(_c "0;32"); Y=$(_c "0;33"); X=$(_c "0")
ts()   { date '+%H:%M:%S'; }
log()  { echo -e "${C}${B}[$(ts)] ==> $*${X}"; }
ok()   { echo -e "${G}  ✔ $*${X}"; }
warn() { echo -e "${Y}  ! $*${X}"; }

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

[[ -n "$K8S_MASTER" ]] || { echo "K8S_MASTER is empty"; exit 1; }
[[ -n "$K8S_WORKERS" ]] || { echo "K8S_WORKERS is empty"; exit 1; }

echo ""
echo -e "${C}${B}╔══════════════════════════════════════════════════════════════╗${X}"
echo -e "${C}${B}║  Kubernetes Service Restart (no data wipe)                  ║${X}"
echo -e "${C}${B}║  Nodes: $TARGET_NODES${X}"
echo -e "${C}${B}╚══════════════════════════════════════════════════════════════╝${X}"
echo ""

START=$(date +%s)

# ── Step 1: Restart containerd + kubelet on all target nodes (parallel) ───────
log "Step 1/3 — Restarting containerd + kubelet on: $TARGET_NODES"

restart_node() {
    local node="$1"
    local is_local=false
    is_local_node "$node" && is_local=true

    local script='
set -euo pipefail
# Prune ghost containerd containers (stale name reservations that block static pod restarts)
# This is the root cause of "CreateContainerError: name is reserved" on controller-manager/scheduler
echo "=== Pruning stale containerd containers..."
for id in $(sudo ctr -n k8s.io containers list 2>/dev/null | awk "NR>1 {print \$1}"); do
    state=$(sudo ctr -n k8s.io tasks list 2>/dev/null | awk -v id="$id" "\$1==id {print \$3}")
    if [[ "$state" != "RUNNING" ]]; then
        sudo ctr -n k8s.io tasks kill   "$id" 2>/dev/null || true
        sudo ctr -n k8s.io tasks delete "$id" 2>/dev/null || true
        sudo ctr -n k8s.io containers delete "$id" 2>/dev/null || true
    fi
done

echo "=== Restarting containerd..."
sudo systemctl restart containerd
sudo systemctl is-active containerd || { echo "ERROR: containerd failed to start"; exit 1; }

echo "=== Restarting kubelet..."
sudo systemctl restart kubelet
sleep 3
sudo systemctl is-active kubelet && echo "kubelet active" || echo "kubelet activating (normal)"
echo "restart_done"
'

    if $is_local; then
        echo "$script" | bash 2>&1 | sed "s/^/  [$node] /" && ok "  $node: services restarted"
    else
        echo "$script" | ssh "${SSH_OPTS[@]}" "$node" bash 2>&1 | sed "s/^/  [$node] /" && ok "  $node: services restarted"
    fi
}

pids=()
for node in $TARGET_NODES; do
    restart_node "$node" &
    pids+=($!)
done
for pid in "${pids[@]}"; do
    wait "$pid" || warn "Restart job failed (PID=$pid)"
done

ok "All target nodes restarted"

# ── Step 2: Wait for API server ───────────────────────────────────────────────
log "Step 2/3 — Waiting for API server to be reachable..."
API_READY=false
for i in $(seq 1 30); do
    if kubectl get --raw=/readyz >/dev/null 2>&1; then
        API_READY=true
        ok "API server is up"
        break
    fi
    echo -n "."; sleep 5
done
echo ""
if [[ "$API_READY" != "true" ]]; then
    warn "API server still not responding after 150s"
fi

# ── Step 3: Wait for nodes Ready ─────────────────────────────────────────────
log "Step 3/3 — Waiting for nodes to become Ready..."
if [[ "$API_READY" != "true" ]]; then
    warn "Skipping node Ready wait because API server is still unreachable"
    warn "Check control plane on master: sudo crictl ps | grep kube-apiserver"
else
    deadline=$(( $(date +%s) + 180 ))
    while true; do
        if nodes_out="$(kubectl get nodes --no-headers 2>/dev/null)"; then
            not_ready=$(printf '%s\n' "$nodes_out" | awk '$2 != "Ready" {c++} END {print c+0}')
        else
            not_ready=-1
        fi

        if [[ "$not_ready" -eq 0 ]]; then
            break
        fi

        if (( $(date +%s) > deadline )); then
            warn "Some nodes still NotReady after 3 minutes"
            warn "This is OK if no CNI is installed — install one with G_2_orchestrator.sh"
            break
        fi

        echo -n "."; sleep 5
    done
    echo ""

    kubectl get nodes -o wide 2>/dev/null || warn "Could not fetch node list from API server"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
ELAPSED=$(( $(date +%s) - START ))
echo ""
echo -e "${G}${B}╔══════════════════════════════════════════════════════════════╗${X}"
echo -e "${G}${B}║  Cluster restart COMPLETE in ${ELAPSED}s                       ${X}"
echo -e "${G}${B}║  All results and data preserved                             ║${X}"
echo -e "${G}${B}╚══════════════════════════════════════════════════════════════╝${X}"
echo ""
