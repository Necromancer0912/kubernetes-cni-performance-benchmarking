#!/bin/bash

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
    err "kubectl cannot reach a cluster. Check KUBECONFIG/context before reset."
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


wait_namespace_gone() {
    local ns="$1"
    local timeout="${2:-120}"
    local deadline=$(( $(date +%s) + timeout ))
    while kubectl get namespace "$ns" &>/dev/null; do
        (( $(date +%s) > deadline )) && { warn "Timed out waiting for namespace $ns to terminate"; return 1; }
        echo -n "."; sleep 3
    done
    echo ""; ok "Namespace $ns gone"
}


drain_namespace_pods() {
    local ns="$1"
    log "  Waiting for pods in $ns to terminate..."
    local deadline=$(( $(date +%s) + 90 ))
    while true; do
        local count
        count=$(kubectl get pods -n "$ns" --no-headers 2>/dev/null | wc -l || echo 0)
        [[ "$count" -eq 0 ]] && break
        (( $(date +%s) > deadline )) && { warn "Pods in $ns still present after 90s — force-deleting"; break; }
        echo -n "."; sleep 3
    done
    echo ""
    kubectl get pods -n "$ns" --no-headers 2>/dev/null \
        | awk '{print $1}' \
        | xargs -r kubectl delete pod -n "$ns" --grace-period=0 --force 2>/dev/null || true
}

case "$CNI" in

    flannel)
        log "Removing Flannel Kubernetes resources..."
        # Delete by resource name directly — no internet fetch needed
        kubectl delete daemonset   kube-flannel-ds  -n kube-flannel --ignore-not-found=true --timeout=30s 2>/dev/null || true
        kubectl delete configmap   kube-flannel-cfg -n kube-flannel --ignore-not-found=true 2>/dev/null || true
        kubectl delete serviceaccount flannel        -n kube-flannel --ignore-not-found=true 2>/dev/null || true
        kubectl delete clusterrolebinding flannel    --ignore-not-found=true 2>/dev/null || true
        kubectl delete clusterrole        flannel    --ignore-not-found=true 2>/dev/null || true

        drain_namespace_pods kube-flannel 2>/dev/null || true
        # Force-clear namespace finalizer if stuck Terminating
        phase=$(kubectl get ns kube-flannel -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        if [[ "$phase" == "Terminating" ]]; then
            warn "kube-flannel namespace stuck Terminating — clearing finalizers"
            kubectl get ns kube-flannel -o json 2>/dev/null \
                | python3 -c "import sys,json; d=json.load(sys.stdin); d['spec']['finalizers']=[]; print(json.dumps(d))" \
                | kubectl replace --raw "/api/v1/namespaces/kube-flannel/finalize" -f - >/dev/null 2>&1 || true
        fi
        kubectl delete namespace kube-flannel --ignore-not-found=true --wait=false 2>/dev/null || true
        wait_namespace_gone kube-flannel 60 || true
        ;;

    calico)
        log "Removing Calico via tigera-operator..."

        log "  Deleting Calico Installation CR..."
        # Force-clear finalizers BEFORE deleting — otherwise the CR gets stuck
        # in Terminating when the CRD is deleted (operator can't process finalizer
        # after its pods are gone), leaving a ghost CR that blocks the next install.
        for cr in installation apiserver; do
            kubectl patch "$cr" default \
                --type merge -p '{"metadata":{"finalizers":[]}}' 2>/dev/null || true
            kubectl delete "$cr" default \
                --ignore-not-found=true --timeout=30s 2>/dev/null || true
        done

        # Verify Installation CR is truly gone (not just Terminating)
        deadline_cr=$(( $(date +%s) + 30 ))
        while kubectl get installation default 2>/dev/null | grep -q Terminating; do
            (( $(date +%s) > deadline_cr )) && break
            kubectl patch installation default \
                --type merge -p '{"metadata":{"finalizers":[]}}' 2>/dev/null || true
            sleep 2
        done
        sleep 3

        # Force-drain all calico pods immediately (don't wait for operator graceful teardown)
        for ns in calico-system calico-apiserver; do
            kubectl delete pods -n "$ns" --all --grace-period=0 --force 2>/dev/null || true
            drain_namespace_pods "$ns" 2>/dev/null || true
        done

        # Delete tigera-operator resources by name — no internet fetch
        kubectl delete deployment tigera-operator -n tigera-operator --ignore-not-found=true --timeout=60s 2>/dev/null || true
        kubectl delete serviceaccount tigera-operator -n tigera-operator --ignore-not-found=true 2>/dev/null || true
        kubectl get clusterrolebinding -o name 2>/dev/null | grep -E 'calico|tigera' \
            | xargs -r kubectl delete 2>/dev/null || true
        kubectl get clusterrole -o name 2>/dev/null | grep -E 'calico|tigera' \
            | xargs -r kubectl delete 2>/dev/null || true

        for ns in calico-system calico-apiserver tigera-operator; do
            kubectl delete namespace "$ns" --ignore-not-found=true --wait=false 2>/dev/null || true
        done

        for ns in calico-system calico-apiserver tigera-operator; do
            wait_namespace_gone "$ns" 60 || true
            phase=$(kubectl get ns "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
            if [[ "$phase" == "Terminating" ]]; then
                warn "Namespace $ns stuck Terminating — clearing finalizers"
                kubectl get ns "$ns" -o json 2>/dev/null \
                    | python3 -c "import sys,json; d=json.load(sys.stdin); d['spec']['finalizers']=[]; print(json.dumps(d))" \
                    | kubectl replace --raw "/api/v1/namespaces/$ns/finalize" -f - >/dev/null 2>&1 || true
            fi
        done

        log "  Removing Calico CRDs..."
        # Force-clear CRD finalizers first — CRDs can also get stuck if the operator
        # is killed before it can process its own cleanup finalizers.
        kubectl get crd -o name 2>/dev/null | { grep -E 'projectcalico|tigera' || true; } | while read -r crd; do
            [[ -z "$crd" ]] && continue
            kubectl patch "$crd" \
                --type merge -p '{"metadata":{"finalizers":[]}}' 2>/dev/null || true
        done
        kubectl get crd -o name 2>/dev/null \
            | { grep -E 'projectcalico|tigera' || true; } \
            | xargs -r kubectl delete --timeout=30s 2>/dev/null || true
        ;;

    cilium)
        log "Uninstalling Cilium via Helm..."
        if helm list -n kube-system 2>/dev/null | grep -q cilium; then
            helm uninstall cilium -n kube-system --wait --timeout 90s 2>&1 \
                || warn "Helm uninstall timed out — continuing"
        else
            warn "Cilium not found in helm list — attempting kubectl cleanup"
            kubectl delete -n kube-system daemonset/cilium \
                deployment/cilium-operator --ignore-not-found=true 2>/dev/null || true
        fi

        kubectl get crd -o name 2>/dev/null \
            | grep 'cilium' \
            | xargs -r kubectl delete --timeout=30s 2>/dev/null || true

        kubectl get clusterrolebinding -o name 2>/dev/null \
            | grep 'cilium' \
            | xargs -r kubectl delete 2>/dev/null || true
        kubectl get clusterrole -o name 2>/dev/null \
            | grep 'cilium' \
            | xargs -r kubectl delete 2>/dev/null || true

        kubectl delete configmap -n kube-system cilium-config \
            --ignore-not-found=true 2>/dev/null || true
        ;;
esac

ok "Kubernetes-level resources removed"


log "Cleaning up network interfaces and files on all nodes (parallel)..."

node_cleanup() {
    local node=$1
    local cni=$2
    local skip_ipt=$3
    # For master node run locally; for workers SSH in.
    # The heredoc on `fi` feeds stdin to whichever branch runs.
    if [[ "$node" == "$K8S_MASTER" || "$node" == "$(hostname)" || "$node" == "localhost" ]]; then
        bash
    else
        ssh "$node" bash
    fi <<ENDSSH
        set -uo pipefail

        cleanup_iface() {
            local iface="\$1"
            if sudo ip link show "\$iface" &>/dev/null; then
                sudo ip link set "\$iface" down 2>/dev/null || true
                sudo ip link delete "\$iface" 2>/dev/null \
                    && echo "  deleted: \$iface" \
                    || echo "  warn: could not delete \$iface"
            fi
        }


        case "$cni" in
            flannel)
                cleanup_iface flannel.1
                cleanup_iface flannel.4096
                cleanup_iface cni0
                ;;
            calico)
                cleanup_iface tunl0
                cleanup_iface vxlan.calico
                for iface in \$(sudo ip -o link show 2>/dev/null | awk -F': ' '/: cali/{print $2}' | sed 's/@.*//' ); do
                    cleanup_iface "\$iface"
                done
                ;;
            cilium)
                cleanup_iface cilium_vxlan
                cleanup_iface cilium_host
                cleanup_iface cilium_net
                for iface in \$(sudo ip -o link show 2>/dev/null | awk -F': ' '/: lxc/{print $2}' | sed 's/@.*//' ); do
                    cleanup_iface "\$iface"
                done
                ;;
        esac

        cleanup_iface cni0
        cleanup_iface dummy0

        sudo rm -rf /etc/cni/net.d/*
        sudo rm -rf /var/lib/cni/
        sudo rm -rf /var/lib/calico/     2>/dev/null || true
        sudo rm -rf /var/run/calico/     2>/dev/null || true
        sudo rm -rf /var/lib/cilium/     2>/dev/null || true
        sudo rm -f  /run/flannel/subnet.env 2>/dev/null || true


        if [[ "$skip_ipt" == "false" ]]; then
            sudo iptables-save | grep -v cali | grep -v flannel | grep -v cilium | sudo iptables-restore 2>/dev/null || {
                sudo iptables -F
                sudo iptables -t nat    -F
                sudo iptables -t mangle -F
                sudo iptables -t filter -F
                sudo iptables -X
            }
        fi

        sudo conntrack -F 2>/dev/null || true

        sudo systemctl restart kubelet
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
    wait "$pid" || { warn "Node cleanup job $pid failed"; FAILED=1; }
done

[[ $FAILED -eq 0 ]] && ok "All nodes cleaned in parallel" || warn "Some nodes had errors — check output above"


log "Verifying CNI interfaces are gone on all nodes..."

declare -A IFACE_PATTERNS=(
    [flannel]="flannel\|cni0"
    [calico]="cali\|tunl0\|vxlan.calico"
    [cilium]="cilium\|lxc"
)
PATTERN="${IFACE_PATTERNS[$CNI]}"

verify_ifaces_gone() {
    local node=$1
    local pat=$2
    local deadline=$(( $(date +%s) + IFACE_WAIT_TIMEOUT ))

    while true; do
        local remaining
        # Move '|| echo 0' inside the remote shell so grep's exit-1-on-zero-matches
        # doesn't cause '|| echo 0' to fire and produce a two-line "0\n0" value.
        if [[ "$node" == "$K8S_MASTER" || "$node" == "$(hostname)" || "$node" == "localhost" ]]; then
            remaining=$(sudo ip link show 2>/dev/null | grep -c "$pat" || echo 0)
        else
            remaining=$(ssh "$node" "sudo ip link show 2>/dev/null | grep -c '$pat' || echo 0" 2>/dev/null || echo 0)
        fi
        remaining=$(echo "$remaining" | head -1 | tr -d '[:space:]')
        [[ "$remaining" -eq 0 ]] && { ok "  $node: no $CNI interfaces remain"; return 0; }
        (( $(date +%s) > deadline )) && { warn "  $node: $remaining CNI interface(s) still present after ${IFACE_WAIT_TIMEOUT}s"; return 1; }
        echo -n "."; sleep 3
    done
    echo ""
}

declare -a VERIFY_PIDS=()
for node in $ALL_NODES; do
    verify_ifaces_gone "$node" "$PATTERN" &
    VERIFY_PIDS+=($!)
done
for pid in "${VERIFY_PIDS[@]}"; do
    wait "$pid" || true
done


log "Waiting 10s for kubelet to settle..."
sleep 10

log "Final verification:"
echo ""
kubectl get nodes -o wide
echo ""

STRAY_PODS=$(kubectl get pods -A --no-headers 2>/dev/null \
    | { grep -iE "flannel|calico|cilium|tigera" || true; } \
    | { grep -v "Completed\|Terminating" || true; } \
    | wc -l)
STRAY_PODS="${STRAY_PODS//[[:space:]]/}"

if [[ "$STRAY_PODS" -gt 0 ]]; then
    warn "$STRAY_PODS CNI pod(s) still Running:"
    kubectl get pods -A --no-headers | grep -iE "flannel|calico|cilium|tigera" || true
else
    ok "No stray CNI pods found"
fi

echo ""
echo -e "${GREEN}${BOLD}CNI reset complete. Nodes are NotReady (expected — no CNI installed).${RESET}"
echo -e "${CYAN}Next: run a CNI install script from part2/.${RESET}"

# ── Auto-clean state files for this CNI ──────────────────────────────────────
# Deleting state files here prevents the orchestrator from resuming from a
# stale step on the next fresh run, which has been a recurring source of
# 'unknown_cni' / 'step 2 on an empty cluster' failures.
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
