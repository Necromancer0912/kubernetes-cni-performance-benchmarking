#!/bin/bash
# =============================================================================
# G_2_reset_cni.sh — Complete CNI reset (flannel | calico | cilium)
# Usage: bash G_2_reset_cni.sh <flannel|calico|cilium> [--force] [--no-iptables]
# =============================================================================

set -euo pipefail

CNI="${1:-}"
FORCE=false
SKIP_IPTABLES=false
for arg in "${@:2}"; do
    case "$arg" in
        --force)       FORCE=true ;;
        --no-iptables) SKIP_IPTABLES=true ;;
    esac
done

readonly IFACE_WAIT_TIMEOUT=60
readonly K8S_MASTER="${K8S_MASTER:-k8s-master}"
readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
readonly WORKERS="$K8S_WORKERS"
readonly ALL_NODES="$K8S_MASTER $WORKERS"

_c()  { printf '\033[%sm' "$1"; }
BOLD=$(_c "1"); BLUE=$(_c "1;34"); GREEN=$(_c "0;32")
RED=$(_c "0;31"); YELLOW=$(_c "0;33"); CYAN=$(_c "0;36"); RESET=$(_c "0")

log()  { echo -e "${BLUE}${BOLD}[$(date '+%H:%M:%S')] ==> $*${RESET}"; }
ok()   { echo -e "${GREEN}  ✔ $*${RESET}"; }
warn() { echo -e "${YELLOW}  ! $*${RESET}"; }
err()  { echo -e "${RED}  ✘ $*${RESET}"; exit 1; }

if [[ -z "$CNI" ]]; then
    echo "Usage: bash G_2_reset_cni.sh <flannel|calico|cilium> [--force] [--no-iptables]"
    exit 1
fi
if [[ ! "$CNI" =~ ^(flannel|calico|cilium)$ ]]; then
    err "Unknown CNI: $CNI — must be flannel, calico, or cilium"
fi
if ! command -v kubectl >/dev/null 2>&1; then
    err "kubectl is not installed or not in PATH"
fi
if ! kubectl cluster-info >/dev/null 2>&1; then
    err "kubectl cannot reach cluster. Check KUBECONFIG before reset."
fi
if [[ "$CNI" == "cilium" ]] && ! command -v helm >/dev/null 2>&1; then
    warn "helm not found; cilium uninstall will fall back to kubectl cleanup"
fi

if ! $FORCE; then
    echo -e "${YELLOW}This will remove ALL $CNI resources and network interfaces.${RESET}"
    read -r -p "Continue? [y/N] " ans
    [[ "${ans,,}" == "y" ]] || { echo "Aborted."; exit 0; }
fi

log "Starting CNI reset: $CNI"

# ── Helper: force-clear namespace finalizer ───────────────────────────────────
clear_ns_finalizer() {
    local ns="$1"
    kubectl get ns "$ns" -o json 2>/dev/null \
        | python3 -c "import sys,json; d=json.load(sys.stdin); d['spec']['finalizers']=[]; print(json.dumps(d))" 2>/dev/null \
        | kubectl replace --raw "/api/v1/namespaces/$ns/finalize" -f - >/dev/null 2>&1 || true
}

# ── Helper: wait for namespace to fully disappear ─────────────────────────────
wait_namespace_gone() {
    local ns="$1"
    local timeout="${2:-90}"
    local deadline=$(( $(date +%s) + timeout ))
    local phase
    while kubectl get namespace "$ns" &>/dev/null; do
        phase=$(kubectl get ns "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        if [[ "$phase" == "Terminating" ]]; then
            # Retry finalizer clear every 5s while stuck
            clear_ns_finalizer "$ns"
        fi
        (( $(date +%s) > deadline )) && { warn "Timed out waiting for namespace $ns to disappear"; return 1; }
        echo -n "."; sleep 3
    done
    echo ""; ok "Namespace $ns gone"
}

# ── Helper: force-delete all pods in a namespace ──────────────────────────────
drain_namespace_pods() {
    local ns="$1"
    log "  Force-draining pods in $ns..."
    # Immediately force-delete all pods — no graceful waiting.
    # On resource-constrained clusters, graceful shutdown regularly hangs
    # because kubelets on stressed nodes can't confirm termination in time.
    kubectl delete pods -n "$ns" --all --grace-period=0 --force 2>/dev/null || true
    # Brief wait then mop up anything the bulk delete missed
    sleep 3
    local remaining
    remaining=$(kubectl get pods -n "$ns" --no-headers 2>/dev/null | wc -l || echo 0)
    if [[ "$remaining" -gt 0 ]]; then
        kubectl get pods -n "$ns" --no-headers 2>/dev/null \
            | awk '{print $1}' \
            | xargs -r kubectl delete pod -n "$ns" --grace-period=0 --force 2>/dev/null || true
    fi
}

# ── Helper: delete namespace and wait completely ──────────────────────────────
delete_namespace_fully() {
    local ns="$1"
    local timeout="${2:-120}"
    kubectl delete namespace "$ns" --ignore-not-found=true --wait=false 2>/dev/null || true
    # Immediate finalizer clear attempt then wait
    sleep 2
    clear_ns_finalizer "$ns" || true
    wait_namespace_gone "$ns" "$timeout" || true
}

# ── Helper: force-delete lingering pods even when namespace is stuck/gone ────
force_delete_lingering_pods() {
    local ns="$1"
    local timeout="${2:-45}"
    local deadline=$(( $(date +%s) + timeout ))
    local pods remaining

    while true; do
        pods=$(kubectl get pods -n "$ns" --no-headers 2>/dev/null || true)
        [[ -z "$pods" ]] && return 0

        warn "  $ns: force-deleting lingering pod objects..."
        kubectl delete pods -n "$ns" --all --grace-period=0 --force --wait=false 2>/dev/null || true
        printf '%s\n' "$pods" | awk '{print $1}' \
            | xargs -r kubectl delete pod -n "$ns" --grace-period=0 --force --wait=false 2>/dev/null || true

        (( $(date +%s) > deadline )) && break
        sleep 2
    done

    remaining=$(kubectl get pods -n "$ns" --no-headers 2>/dev/null | wc -l || echo 0)
    remaining="${remaining//[[:space:]]/}"
    if [[ "${remaining:-0}" -gt 0 ]]; then
        warn "  $ns: $remaining lingering pod(s) remain after forced cleanup"
        return 1
    fi
    return 0
}

# ═════════════════════════════════════════════════════════════════════════════
# CNI-specific Kubernetes resource removal
# ═════════════════════════════════════════════════════════════════════════════
case "$CNI" in

    flannel)
        log "Removing Flannel Kubernetes resources..."

        # FIX: drain pods BEFORE deleting namespace to prevent stuck-Terminating
        if kubectl get namespace kube-flannel &>/dev/null; then
            log "  Draining Flannel pods before namespace deletion..."
            kubectl delete daemonset kube-flannel-ds -n kube-flannel \
                --ignore-not-found=true --grace-period=5 2>/dev/null || true
            drain_namespace_pods kube-flannel
        fi

        kubectl delete configmap   kube-flannel-cfg -n kube-flannel --ignore-not-found=true 2>/dev/null || true
        kubectl delete serviceaccount flannel        -n kube-flannel --ignore-not-found=true 2>/dev/null || true
        kubectl delete clusterrolebinding flannel    --ignore-not-found=true 2>/dev/null || true
        kubectl delete clusterrole        flannel    --ignore-not-found=true 2>/dev/null || true

        delete_namespace_fully kube-flannel 90
        ;;

    calico)
        log "Removing Calico via tigera-operator..."

        # FIX: clear finalizers on CRs BEFORE deleting pods (operator must be alive
        # to process finalizers; kill it first then the CRs can never finalize)
        log "  Clearing Installation CR finalizers..."
        for cr in installation apiserver; do
            kubectl patch "$cr" default \
                --type merge -p '{"metadata":{"finalizers":[]}}' 2>/dev/null || true
            kubectl delete "$cr" default \
                --ignore-not-found=true --grace-period=0 --timeout=15s 2>/dev/null || true
        done

        # FIX: drain all calico pods first, THEN delete namespaces
        for ns in calico-system calico-apiserver tigera-operator; do
            if kubectl get namespace "$ns" &>/dev/null; then
                drain_namespace_pods "$ns"
            fi
        done

        # Delete cluster-scoped resources
        kubectl delete deployment tigera-operator -n tigera-operator \
            --ignore-not-found=true --grace-period=0 2>/dev/null || true
        kubectl delete serviceaccount tigera-operator -n tigera-operator \
            --ignore-not-found=true 2>/dev/null || true
        # FIX: clear tigera.io/cni-protector finalizers from CRBs BEFORE deleting
        # (without this, the CRB may survive with deletionTimestamp set but never fully
        # deleted, causing 'Unauthorized' on the next install because the SA token
        # request fails against a zombie CRB)
        kubectl get clusterrolebinding -o name 2>/dev/null \
            | { grep -E 'calico|tigera' || true; } \
            | while read -r crb; do
                kubectl patch "$crb" --type=json \
                    -p='[{"op":"remove","path":"/metadata/finalizers"}]' 2>/dev/null || true
                kubectl delete "$crb" --grace-period=0 --force 2>/dev/null || true
              done
        kubectl get clusterrole -o name 2>/dev/null \
            | { grep -E 'calico|tigera' || true; } \
            | while read -r cr; do
                kubectl patch "$cr" --type=json \
                    -p='[{"op":"remove","path":"/metadata/finalizers"}]' 2>/dev/null || true
                kubectl delete "$cr" --grace-period=0 --force 2>/dev/null || true
              done

        # FIX: clear tigera.io/cni-protector finalizers from SAs BEFORE deleting namespaces
        # (SAs can survive namespace deletion when they have custom finalizers, then reappear
        # in the recreated namespace as zombie objects with wrong UIDs — causing Unauthorized)
        for ns in calico-system calico-apiserver; do
            if kubectl get namespace "$ns" &>/dev/null; then
                kubectl get serviceaccounts -n "$ns" -o name 2>/dev/null \
                    | while read -r sa; do
                        kubectl patch "$sa" -n "$ns" --type=json \
                            -p='[{"op":"remove","path":"/metadata/finalizers"}]' 2>/dev/null || true
                      done
            fi
        done

        # FIX: delete namespaces one at a time and wait for each
        for ns in calico-system calico-apiserver tigera-operator; do
            delete_namespace_fully "$ns" 90
        done

        # Some clusters can leave Terminating calico pods briefly after namespace finalization.
        # Force-delete any lingering pod objects so the next CNI install starts clean.
        for ns in calico-system calico-apiserver tigera-operator; do
            force_delete_lingering_pods "$ns" 45 || true
            clear_ns_finalizer "$ns" || true
        done

        # FIX: CRD cleanup AFTER namespaces gone to avoid orphan finalizer blocks
        log "  Removing Calico CRDs..."
        kubectl get crd -o name 2>/dev/null \
            | { grep -E 'projectcalico|tigera' || true; } \
            | while read -r crd; do
                [[ -z "$crd" ]] && continue
                kubectl patch "$crd" \
                    --type merge -p '{"metadata":{"finalizers":[]}}' 2>/dev/null || true
                kubectl delete "$crd" --timeout=20s 2>/dev/null || true
            done
        ;;

    cilium)
        log "Uninstalling Cilium..."
        if helm list -n kube-system 2>/dev/null | grep -q cilium; then
            # FIX: longer timeout + no --wait (avoid hanging); manually verify after
            helm uninstall cilium -n kube-system --timeout 120s 2>&1 \
                || warn "Helm uninstall had issues — continuing with kubectl cleanup"
        else
            warn "Cilium not found in helm list — attempting kubectl cleanup"
        fi

        # FIX: always run explicit kubectl cleanup regardless of helm exit code
        kubectl delete daemonset  cilium          -n kube-system --ignore-not-found=true --grace-period=5 2>/dev/null || true
        kubectl delete deployment cilium-operator -n kube-system --ignore-not-found=true --grace-period=5 2>/dev/null || true
        kubectl delete deployment hubble-relay    -n kube-system --ignore-not-found=true --grace-period=5 2>/dev/null || true

        # Wait for cilium pods to terminate (avoids stale interfaces on next CNI)
        log "  Waiting for Cilium pods to terminate..."
        local_deadline=$(( $(date +%s) + 60 ))
        while true; do
            count=$(kubectl get pods -n kube-system -l k8s-app=cilium \
                --no-headers 2>/dev/null | wc -l || echo 0)
            count="${count//[[:space:]]/}"
            [[ "${count:-0}" -eq 0 ]] && break
            (( $(date +%s) > local_deadline )) && {
                kubectl get pods -n kube-system -l k8s-app=cilium \
                    --no-headers 2>/dev/null | awk '{print $1}' \
                    | xargs -r kubectl delete pod -n kube-system --grace-period=0 --force 2>/dev/null || true
                break
            }
            echo -n "."; sleep 3
        done
        echo ""

        # Hubble relay and some Cilium auxiliaries can linger in Terminating even
        # after the owning deployment/daemonset is deleted. Force-delete by name.
        log "  Ensuring lingering Cilium/Hubble pods are removed..."
        local_deadline=$(( $(date +%s) + 45 ))
        while true; do
            lingering=$(kubectl get pods -n kube-system --no-headers 2>/dev/null \
                | awk '$1 ~ /(cilium|hubble)/ {print $1}' || true)
            [[ -z "$lingering" ]] && break

            (( $(date +%s) > local_deadline )) && {
                printf '%s\n' "$lingering" \
                    | xargs -r kubectl delete pod -n kube-system --grace-period=0 --force --wait=false 2>/dev/null || true
                break
            }
            sleep 2
        done

        # Cleanup Cilium cluster-scoped resources
        kubectl get crd -o name 2>/dev/null \
            | { grep 'cilium' || true; } \
            | xargs -r kubectl delete --timeout=20s 2>/dev/null || true
        kubectl get clusterrolebinding -o name 2>/dev/null \
            | { grep 'cilium' || true; } \
            | xargs -r kubectl delete 2>/dev/null || true
        kubectl get clusterrole -o name 2>/dev/null \
            | { grep 'cilium' || true; } \
            | xargs -r kubectl delete 2>/dev/null || true
        kubectl delete configmap -n kube-system cilium-config \
            --ignore-not-found=true 2>/dev/null || true
        ;;
esac

ok "Kubernetes-level resources removed"

# ═════════════════════════════════════════════════════════════════════════════
# Node-level cleanup: interfaces, CNI configs, iptables, conntrack, kubelet
# FIX: wipe /etc/cni/net.d/ BEFORE kubelet restart so kubelet boots with
#      no stale CNI config (prevents old CNI config taking alphabetical priority
#      over the new CNI). Interfaces are cleaned after kubelet restart.
# ═════════════════════════════════════════════════════════════════════════════
log "Cleaning up network interfaces and CNI configs on all nodes (parallel)..."

node_cleanup() {
    local node=$1
    local cni=$2
    local skip_ipt=$3

    if [[ "$node" == "$K8S_MASTER" || "$node" == "$(hostname)" || "$node" == "localhost" ]]; then
        bash
    else
        ssh -o ConnectTimeout=10 -o BatchMode=yes "$node" bash
    fi <<ENDSSH
        set -uo pipefail

        cleanup_iface() {
            local iface="\$1"
            if sudo ip link show "\$iface" &>/dev/null 2>&1; then
                sudo ip link set "\$iface" down 2>/dev/null || true
                sudo ip link delete "\$iface" 2>/dev/null || true
                echo "  deleted: \$iface"
            fi
        }

        detach_cilium_cgroup_hooks() {
            command -v bpftool >/dev/null 2>&1 || return 0

            local path id atype name
            for path in /sys/fs/cgroup /run/cilium/cgroupv2; do
                [[ -d "\$path" ]] || continue
                while read -r id atype name; do
                    [[ -z "\${id:-}" || -z "\${atype:-}" ]] && continue
                    [[ "\${name:-}" =~ ^cil_ ]] || [[ "\${name:-}" =~ cilium ]] || continue
                    sudo bpftool cgroup detach "\$path" "\$atype" id "\$id" 2>/dev/null || true
                done < <(
                    sudo bpftool cgroup tree "\$path" 2>/dev/null \
                        | awk '
                            \$1 == p {inroot=1; next}
                            inroot && \$1 ~ /^\// {exit}
                            inroot && \$1 ~ /^[0-9]+$/ {print \$1, \$2, \$NF}
                        ' p="\$path"
                )
            done

            # Remove any pinned Cilium BPF objects that survived uninstall.
            sudo rm -rf /sys/fs/bpf/cilium              2>/dev/null || true
            sudo rm -f  /sys/fs/bpf/tc/globals/cilium_* 2>/dev/null || true
        }

        # FIX: wipe CNI conf dir FIRST so kubelet sees no stale CNI on restart
        sudo bash -c 'rm -rf /etc/cni/net.d/*' 2>/dev/null || true
        sudo rm -rf /var/lib/cni/             2>/dev/null || true
        sudo rm -rf /var/lib/calico/          2>/dev/null || true
        sudo rm -rf /var/run/calico/          2>/dev/null || true
        sudo rm -rf /var/lib/cilium/          2>/dev/null || true
        sudo rm -f  /run/flannel/subnet.env   2>/dev/null || true
        detach_cilium_cgroup_hooks

        # Restart kubelet BEFORE interface cleanup so it does not re-create interfaces
        sudo systemctl restart kubelet 2>/dev/null || true
        sleep 3

        # Remove CNI-specific interfaces
        case "$cni" in
            flannel)
                cleanup_iface flannel.1
                cleanup_iface flannel.4096
                cleanup_iface cni0
                ;;
            calico)
                cleanup_iface tunl0
                cleanup_iface vxlan.calico
                for iface in \$(sudo ip -o link show 2>/dev/null | awk -F': ' '/: cali/{print \$2}' | sed 's/@.*//'); do
                    cleanup_iface "\$iface"
                done
                ;;
            cilium)
                cleanup_iface cilium_vxlan
                cleanup_iface cilium_host
                cleanup_iface cilium_net
                for iface in \$(sudo ip -o link show 2>/dev/null | awk -F': ' '/: lxc/{print \$2}' | sed 's/@.*//'); do
                    cleanup_iface "\$iface"
                done
                ;;
        esac

        cleanup_iface cni0
        cleanup_iface dummy0

        # iptables flush
        if [[ "$skip_ipt" == "false" ]]; then
            sudo iptables-save 2>/dev/null \
                | grep -v cali | grep -v flannel | grep -v cilium \
                | sudo iptables-restore 2>/dev/null || {
                sudo iptables -F 2>/dev/null || true
                sudo iptables -t nat    -F 2>/dev/null || true
                sudo iptables -t mangle -F 2>/dev/null || true
                sudo iptables -t filter -F 2>/dev/null || true
                sudo iptables -X        2>/dev/null || true
            }
        fi

        sudo conntrack -F 2>/dev/null || true
        echo "node cleanup done: \$(hostname)"
ENDSSH
}

declare -a CLEANUP_PIDS=()
for node in $ALL_NODES; do
    node_cleanup "$node" "$CNI" "$SKIP_IPTABLES" &
    CLEANUP_PIDS+=($!)
done

FAILED=0
for pid in "${CLEANUP_PIDS[@]}"; do
    wait "$pid" || { warn "Node cleanup job $pid had errors"; FAILED=1; }
done
[[ $FAILED -eq 0 ]] && ok "All nodes cleaned in parallel" || warn "Some nodes had errors — check output above"

# FIX: give kubelet 15s to fully restart and settle before verification
log "Waiting 15s for kubelet to settle on all nodes..."
sleep 15

# ── CNI interface verification ────────────────────────────────────────────────
log "Verifying CNI interfaces are gone..."
declare -A IFACE_PATTERNS=(
    [flannel]="flannel\|cni0"
    [calico]="cali\|tunl0\|vxlan.calico"
    [cilium]="cilium\|lxc"
)
PATTERN="${IFACE_PATTERNS[$CNI]}"

for node in $ALL_NODES; do
    if [[ "$node" == "$K8S_MASTER" || "$node" == "$(hostname)" || "$node" == "localhost" ]]; then
        remaining=$(sudo ip link show 2>/dev/null | { grep -c "$PATTERN" || true; })
    else
        remaining=$(ssh "$node" "sudo ip link show 2>/dev/null | { grep -c '$PATTERN' || true; }" 2>/dev/null || echo 0)
    fi
    remaining=$(echo "$remaining" | head -1 | tr -d '[:space:]')
    if [[ "${remaining:-0}" -eq 0 ]]; then
        ok "  $node: no $CNI interfaces remain"
    else
        warn "  $node: $remaining $CNI interface(s) still present (may be OK if already cleaned)"
    fi
done

# ── Final state check ─────────────────────────────────────────────────────────
log "Final verification:"
echo ""
kubectl get nodes -o wide 2>/dev/null || true
echo ""

STRAY_PODS=$(kubectl get pods -A --no-headers 2>/dev/null \
    | { grep -iE "flannel|calico|cilium|hubble|tigera" || true; } \
    | { grep -v "Completed" || true; } \
    | wc -l)
STRAY_PODS="${STRAY_PODS//[[:space:]]/}"

if [[ "${STRAY_PODS:-0}" -gt 0 ]]; then
    warn "$STRAY_PODS CNI pod object(s) still present (Running/Terminating):"
    kubectl get pods -A --no-headers 2>/dev/null \
        | { grep -iE "flannel|calico|cilium|hubble|tigera" || true; }
else
    ok "No stray CNI pods found"
fi

echo ""
echo -e "${GREEN}${BOLD}CNI reset complete. Nodes are NotReady (expected — no CNI installed).${RESET}"
echo -e "${CYAN}Next: bash G_2_install_<cni>.sh${RESET}"

# ── Auto-clean state files for this CNI ──────────────────────────────────────
SCRIPT_DIR_RESET="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR_RESET="$SCRIPT_DIR_RESET/results/state"
if [[ -d "$STATE_DIR_RESET" ]]; then
    case "$CNI" in
        calico)
            rm -f "$STATE_DIR_RESET/calico_bgp_state.json" \
                  "$STATE_DIR_RESET/calico_vxlan_state.json"
            ok "State files cleared: calico_bgp, calico_vxlan"
            ;;
        flannel)
            rm -f "$STATE_DIR_RESET/flannel_state.json"
            ok "State file cleared: flannel"
            ;;
        cilium)
            rm -f "$STATE_DIR_RESET/cilium_state.json"
            ok "State file cleared: cilium"
            ;;
    esac
fi
