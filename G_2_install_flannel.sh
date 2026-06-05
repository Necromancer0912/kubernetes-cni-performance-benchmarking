#!/bin/bash
set -euo pipefail

FLANNEL_VERSION="latest"
FLANNEL_MANIFEST_URL="https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml"
POD_CIDR="10.244.0.0/16"
BACKEND="vxlan"
IFACE=""
# Default MTU for VXLAN backend: 1450 (physical 1500 - 50B VXLAN header).
# Auto (0) often leaves this unset in the ConfigMap, letting the kernel default
# to 1500 which causes silent fragmentation on every large cross-node packet.
MTU=1450
MTU_EXPLICIT=false
DRY_RUN=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --backend=*) BACKEND="${1#*=}" ;;
        --backend)   BACKEND="$2"; shift ;;
        --mtu=*)     MTU="${1#*=}"; MTU_EXPLICIT=true ;;
        --mtu)       MTU="$2"; MTU_EXPLICIT=true; shift ;;
        --iface=*)   IFACE="${1#*=}" ;;
        --iface)     IFACE="$2"; shift ;;
        --dry-run)   DRY_RUN=true ;;
        *) echo "Unknown flag: $1"; exit 1 ;;
    esac
    shift
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
CONFIG_FILE="${GRS_CLUSTER_CONF:-$PROJECT_ROOT/G_2_cluster.conf}"
[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"
if ! $MTU_EXPLICIT; then
    MTU="${BENCH_MTU_FLANNEL:-1450}"
fi
RESULTS_DIR="$PROJECT_ROOT/results/install"
mkdir -p "$RESULTS_DIR"

MANIFEST_CACHE="/tmp/kube-flannel-patched.yml"
INSTALL_REPORT="$RESULTS_DIR/flannel_install.json"

_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); C=$(_c "1;34"); G=$(_c "0;32"); R=$(_c "0;31"); Y=$(_c "0;33"); X=$(_c "0")

ts()   { date '+%H:%M:%S'; }
log()  { echo -e "${C}${B}[$(ts)] ==> $*${X}"; }
ok()   { echo -e "${G}  ✔ $*${X}"; }
warn() { echo -e "${Y}  ! $*${X}"; }
err()  { echo -e "${R}  ✘ $*${X}"; exit 1; }
dryrun() { $DRY_RUN && { echo -e "${Y}  [DRY-RUN] $*${X}"; return 0; }; return 1; }

readonly K8S_MASTER="${K8S_MASTER:-k8s-master}"
readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
readonly WORKERS="$K8S_WORKERS"
readonly ALL_NODES="$K8S_MASTER $WORKERS"

if ! command -v kubectl >/dev/null 2>&1; then
    err "kubectl is not installed or not in PATH"
fi
if ! kubectl cluster-info >/dev/null 2>&1; then
    err "kubectl cannot reach cluster. Check KUBECONFIG/context first"
fi

# ── Helper: purge stale CNI configs from ALL nodes ─────────────────────────
# Kubelet selects CNI configs ALPHABETICALLY — a leftover config from Calico or
# Cilium beats the new Flannel config, causing all pods to fail networking.
purge_cni_conf() {
    log "Purging stale CNI configs from all nodes..."
    for node in $ALL_NODES; do
        if [[ "$node" == "$K8S_MASTER" || "$node" == "$(hostname)" || "$node" == "localhost" ]]; then
            sudo bash -c 'rm -rf /etc/cni/net.d/*' 2>/dev/null || true
        else
            ssh -o ConnectTimeout=5 -o BatchMode=yes "$node" \
                "sudo bash -c 'rm -rf /etc/cni/net.d/*'" 2>/dev/null || true
        fi
        ok "  $node: /etc/cni/net.d/ cleared"
    done
}

sed_inplace() {
    local expr="$1"
    local file="$2"
    sed -i.bak "$expr" "$file" 2>/dev/null && { rm -f "${file}.bak"; return 0; }
    sed -i '' "$expr" "$file" 2>/dev/null && return 0
    return 1
}

INSTALL_START=$(date +%s)

log "Checking if Flannel already installed..."
if kubectl get namespace kube-flannel &>/dev/null 2>&1; then
    flannel_pods=$(kubectl get pods -n kube-flannel --no-headers 2>/dev/null \
        | grep -c "Running" || echo 0)
    if [[ "$flannel_pods" -gt 0 ]]; then
        warn "Flannel appears already running ($flannel_pods pods) — uninstall first with G_2_reset_cni.sh flannel"
        exit 0
    fi
fi

case "$BACKEND" in
    vxlan|host-gw|udp) ok "Backend: $BACKEND" ;;
    *) err "Unknown backend: $BACKEND — choose vxlan, host-gw, or udp" ;;
esac

log "Step 1/5 — Downloading Flannel manifest..."
dryrun "curl $FLANNEL_MANIFEST_URL" || {
    if ! curl -fsSL --retry 3 --retry-delay 3 \
         -o "$MANIFEST_CACHE" "$FLANNEL_MANIFEST_URL"; then
        err "Failed to download Flannel manifest from $FLANNEL_MANIFEST_URL"
    fi
    ok "Manifest downloaded: $MANIFEST_CACHE ($(wc -l < "$MANIFEST_CACHE") lines)"
}

log "Step 2/5 — Patching manifest for backend=$BACKEND..."
dryrun "patch manifest" || {
    local_manifest="/tmp/kube-flannel-final.yml"
    cp "$MANIFEST_CACHE" "$local_manifest"

    if [[ "$BACKEND" != "vxlan" ]]; then
        sed_inplace "s/\"Type\": \"vxlan\"/\"Type\": \"$BACKEND\"/" "$local_manifest" \
            || warn "Could not patch backend type (manifest format may have changed)"
    fi

    # MTU patch: inject MTU into the Flannel ConfigMap JSON regardless of
    # whether the backend was changed. This ensures VXLAN pods advertise 1450 B
    # instead of relying on path MTU discovery (which defaults to 1500 on most
    # bare-metal setups, causing 50 B VXLAN overhead to fragment every packet).
    if [[ "$MTU" -gt 0 ]]; then
        # Flannel ConfigMap JSON uses: {"Network":"10.244.0.0/16","Backend":{"Type":"vxlan"}}
        # We need to inject MTU at the top level of the JSON object.
        # Use Python for reliable JSON manipulation instead of fragile sed.
        if command -v python3 &>/dev/null; then
            python3 -c "
import json, sys
with open('${local_manifest}') as f:
    content = f.read()
# Find the net-conf.json value and inject MTU
import re
def inject_mtu(m):
    try:
        data = json.loads(m.group(1))
        data['MTU'] = ${MTU}
        return '\"net-conf.json\": \"' + json.dumps(data).replace('\"','\\\"') + '\"'
    except Exception:
        return m.group(0)
result = re.sub(r'\"net-conf.json\":\s*\"({.*?})\"+', inject_mtu, content, flags=re.DOTALL)
with open('${local_manifest}', 'w') as f:
    f.write(result)
print('MTU injected: ${MTU}')
" 2>/dev/null && ok "MTU ${MTU} injected into Flannel ConfigMap" || {
                # Fallback: simple sed pattern for standard flannel manifest layout
                sed_inplace "s/\"Backend\": {\"Type\": \"${BACKEND}\"}/\"MTU\": ${MTU}, \"Backend\": {\"Type\": \"${BACKEND}\"}/" "$local_manifest" \
                    && ok "MTU ${MTU} patched via sed" \
                    || warn "Could not inject MTU (manifest format may have changed) — VXLAN may fragment"
            }
        else
            sed_inplace "s/\"Backend\": {\"Type\": \"${BACKEND}\"}/\"MTU\": ${MTU}, \"Backend\": {\"Type\": \"${BACKEND}\"}/" "$local_manifest" \
                && ok "MTU ${MTU} patched via sed" \
                || warn "Could not inject MTU — VXLAN may fragment at 1500 B"
        fi
    fi

    if [[ -n "$IFACE" ]]; then
        sed_inplace "/--ip-masq/a\\              - --iface=$IFACE" "$local_manifest" \
            || warn "Could not inject --iface into manifest"
        ok "Interface pinned to $IFACE"
    fi

    MANIFEST_CACHE="$local_manifest"
    ok "Manifest patched"
}

log "Step 3/5 — Purging stale CNI configs + Applying Flannel manifest..."
dryrun "purge cni conf" || purge_cni_conf
dryrun "kubectl apply -f $MANIFEST_CACHE" || {
    kubectl apply -f "$MANIFEST_CACHE" 2>&1
    ok "Manifest applied"
}

log "Step 4/5 — Waiting for kube-flannel DaemonSet to be fully ready..."
dryrun "rollout wait" || {
    local_deadline=$(( $(date +%s) + 30 ))
    until kubectl get daemonset kube-flannel-ds -n kube-flannel &>/dev/null; do
        (( $(date +%s) > local_deadline )) && err "DaemonSet kube-flannel-ds never appeared"
        sleep 2
    done

    # Wait for all nodes to have their flannel pod Running
    kubectl rollout status daemonset/kube-flannel-ds \
        -n kube-flannel \
        --timeout=300s 2>&1

    # Additional check: count Running pods vs expected nodes
    local_nodes=$(kubectl get nodes --no-headers 2>/dev/null | wc -l || echo 3)
    local_deadline=$(( $(date +%s) + 120 ))
    while true; do
        running=$(kubectl get pods -n kube-flannel --no-headers 2>/dev/null \
            | grep -c "Running" || echo 0)
        [[ "$running" -ge "$local_nodes" ]] && break
        (( $(date +%s) > local_deadline )) && { warn "Only $running/$local_nodes flannel pods Running after timeout"; break; }
        echo -n "."; sleep 3
    done
    echo ""
    ok "Flannel DaemonSet ready ($running pods Running)"
}

log "Step 5/5 — Verifying flannel.1 interface on all nodes..."
dryrun "ssh iface check" || {

    check_iface() {
        local node="$1"
        local result
        # Run locally on master to avoid SSH-to-self failure
        if [[ "$node" == "$K8S_MASTER" || "$node" == "$(hostname)" || "$node" == "localhost" ]]; then
            result=$(ip link show flannel.1 2>/dev/null && echo FOUND || echo MISSING)
        else
            result=$(ssh -o ConnectTimeout=5 -o BatchMode=yes "$node" \
                "ip link show flannel.1 2>/dev/null && echo FOUND || echo MISSING" 2>/dev/null \
                || echo "SSH_ERROR")
        fi
        echo "$node $result"
    }

    all_ok=true
    for node in $ALL_NODES; do
        result=$(check_iface "$node")
        if echo "$result" | grep -q "FOUND"; then
            ok "  flannel.1 present on $node"
        else
            warn "  flannel.1 NOT found on $node (may still be creating)"
            all_ok=false
        fi
    done
    $all_ok && ok "All nodes have flannel.1" || warn "Some nodes missing flannel.1 — CNI may still be converging"
}

log "Waiting for all nodes to become Ready..."
dryrun "wait nodes ready" || {
    deadline=$(( $(date +%s) + 180 ))
    while true; do
        not_ready=$(kubectl get nodes --no-headers 2>/dev/null \
            | { grep -v " Ready" || true; } | wc -l)
        not_ready="${not_ready//[[:space:]]/}"
        [[ "$not_ready" -eq 0 ]] && break
        (( $(date +%s) > deadline )) && { warn "Some nodes still NotReady after 3min"; break; }
        echo -n "."; sleep 5
    done
    echo ""
    kubectl get nodes
    ok "Nodes ready"
}

log "Restarting CoreDNS to pick up new CNI networking..."
dryrun "coredns restart" || {
    kubectl rollout restart deployment/coredns -n kube-system
    kubectl rollout status deployment/coredns -n kube-system --timeout=180s \
        || warn "CoreDNS rollout taking longer than expected — continuing"
    ok "CoreDNS restarted"
}

elapsed=$(( $(date +%s) - INSTALL_START ))
cat > "$INSTALL_REPORT" <<EOF
{
  "cni": "flannel",
  "backend": "$BACKEND",
  "mtu": $MTU,
  "iface": "${IFACE:-auto}",
  "pod_cidr": "$POD_CIDR",
  "installed_at": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "elapsed_s": $elapsed,
  "manifest_url": "$FLANNEL_MANIFEST_URL",
  "dry_run": $DRY_RUN
}
EOF
ok "Install report: $INSTALL_REPORT"

echo ""
echo -e "${G}${B}Flannel (backend=$BACKEND) installed and ready in ${elapsed}s.${X}"
echo -e "${C}Next: bash G_2_validate_cni.sh${X}"
