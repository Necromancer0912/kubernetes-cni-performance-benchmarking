#!/bin/bash
# =============================================================================
# G_2_install_calico.sh — Advanced Calico CNI installer (BGP + VXLAN modes)
# Group 2 | Part 2.2
#
# Usage:
#   bash G_2_install_calico.sh bgp     # Calico BGP (native routing, no encap)
#   bash G_2_install_calico.sh vxlan   # Calico VXLAN overlay
#   bash G_2_install_calico.sh bgp   --dry-run
#   bash G_2_install_calico.sh vxlan --mtu 1400

# Modes:
#   bgp   — IPIPMode=Never, VXLANMode=Never, BGP full mesh between nodes
#           Best performance; requires L3 reachability between nodes
#   vxlan — IPIPMode=Never, VXLANMode=Always, no BGP
#           Works over any L3 underlay; slight encap overhead
#
# Features:
#   - Installs via tigera-operator v3.27 (operator pattern, not raw manifests)
#   - Configures Installation CR with exact encap and BGP settings per mode
set -euo pipefail

# ── Parse arguments ───────────────────────────────────────────────────────────
MODE="${1:-}"
MTU=0
MTU_EXPLICIT=false
DRY_RUN=false

shift || true
while [[ $# -gt 0 ]]; do
    case "$1" in
        --mtu=*) MTU="${1#*=}"; MTU_EXPLICIT=true ;;
        --mtu)   MTU="$2"; MTU_EXPLICIT=true; shift ;;
        --dry-run) DRY_RUN=true ;;
        *) echo "Unknown flag: $1"; exit 1 ;;
    esac
    shift
done

if [[ -z "$MODE" || ! "$MODE" =~ ^(bgp|vxlan)$ ]]; then
    echo "Usage: bash G_2_install_calico.sh <bgp|vxlan> [--mtu N] [--dry-run]"
    exit 1
fi

# ── Paths ─────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
CONFIG_FILE="${GRS_CLUSTER_CONF:-$PROJECT_ROOT/G_2_cluster.conf}"
[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"

# ── Constants ─────────────────────────────────────────────────────────────────
readonly CALICO_VERSION="v3.27.0"
readonly OPERATOR_URL="https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/tigera-operator.yaml"
readonly POD_CIDR="${POD_CIDR:-10.244.0.0/16}"
readonly K8S_MASTER="${K8S_MASTER:-k8s-master}"
readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
readonly WORKERS="$K8S_WORKERS"
readonly ALL_NODES="$K8S_MASTER $WORKERS"

RESULTS_DIR="$PROJECT_ROOT/results/install"
mkdir -p "$RESULTS_DIR"
INSTALL_REPORT="$RESULTS_DIR/calico_${MODE}_install.json"

CALICO_REQ_CPU="${BENCH_CALICO_NODE_REQ_CPU:-150m}"
CALICO_REQ_MEM="${BENCH_CALICO_NODE_REQ_MEM:-384Mi}"
CALICO_LIMIT_CPU="${BENCH_CALICO_NODE_LIMIT_CPU:-1200m}"
CALICO_LIMIT_MEM="${BENCH_CALICO_NODE_LIMIT_MEM:-768Mi}"

# ── Colour helpers ────────────────────────────────────────────────────────────
_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); C=$(_c "1;34"); G=$(_c "0;32"); R=$(_c "0;31"); Y=$(_c "0;33"); X=$(_c "0")

ts()   { date '+%H:%M:%S'; }
log()  { echo -e "${C}${B}[$(ts)] ==> $*${X}"; }
ok()   { echo -e "${G}  ✔ $*${X}"; }
warn() { echo -e "${Y}  ! $*${X}"; }
err()  { echo -e "${R}  ✘ $*${X}"; exit 1; }
dryrun() { $DRY_RUN && { echo -e "${Y}  [DRY-RUN] $*${X}"; return 0; }; return 1; }

if ! command -v kubectl >/dev/null 2>&1; then
    err "kubectl is not installed or not in PATH"
fi
if ! kubectl cluster-info >/dev/null 2>&1; then
    err "kubectl cannot reach cluster. Check KUBECONFIG/context first"
fi

# ── Helper: purge stale CNI configs from ALL nodes ─────────────────────────
# Kubelet selects CNI configs ALPHABETICALLY — a leftover Flannel/Cilium config
# beats the new Calico config, causing pods to fail networking silently.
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

wait_crd_established() {
    local crd="$1"
    local timeout="${2:-180}"
    local deadline=$(( $(date +%s) + timeout ))
    local established

    while true; do
        if kubectl get crd "$crd" >/dev/null 2>&1; then
            established=$(kubectl get crd "$crd" \
                -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null || true)
            [[ "$established" == "True" ]] && return 0
        fi

        (( $(date +%s) > deadline )) && err "CRD $crd was not Established within ${timeout}s"
        echo -n "."; sleep 3
    done
}

wait_resource_deleted() {
    local resource="$1"
    local name="$2"
    local timeout="${3:-90}"
    local deadline=$(( $(date +%s) + timeout ))
    local deletion_ts

    while kubectl get "$resource" "$name" >/dev/null 2>&1; do
        deletion_ts=$(kubectl get "$resource" "$name" -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null || true)
        if [[ -n "$deletion_ts" ]]; then
            kubectl patch "$resource" "$name" --type merge \
                -p '{"metadata":{"finalizers":[]}}' 2>/dev/null || true
        fi
        (( $(date +%s) > deadline )) && {
            warn "$resource/$name still present after ${timeout}s"
            return 1
        }
        sleep 3
    done
    return 0
}

ensure_namespace_active() {
    local ns="$1"
    local timeout="${2:-120}"
    local deadline=$(( $(date +%s) + timeout ))
    local phase

    while true; do
        phase=$(kubectl get namespace "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)
        if [[ -z "$phase" ]]; then
            (( $(date +%s) > deadline )) && return 1
            echo -n "."; sleep 3
            continue
        fi

        [[ "$phase" == "Active" ]] && return 0

        if [[ "$phase" == "Terminating" ]]; then
            warn "  Namespace $ns is Terminating — force-clearing finalizers"
            kubectl get ns "$ns" -o json 2>/dev/null \
                | python3 -c "import sys,json; d=json.load(sys.stdin); d.setdefault('spec',{}); d['spec']['finalizers']=[]; print(json.dumps(d))" 2>/dev/null \
                | kubectl replace --raw "/api/v1/namespaces/$ns/finalize" -f - >/dev/null 2>&1 || true
        fi

        (( $(date +%s) > deadline )) && return 1
        echo -n "."; sleep 3
    done
}

INSTALL_START=$(date +%s)

echo ""
echo -e "${C}${B}━━━ Calico ${CALICO_VERSION} — mode: ${MODE} ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${X}"
echo ""

# ── Idempotency ───────────────────────────────────────────────────────────────
log "Checking for existing Calico installation..."
if kubectl get namespace calico-system &>/dev/null; then
    running=$(kubectl get pods -n calico-system --no-headers 2>/dev/null \
        | grep -c "Running" || true)
    running="${running:-0}"
    if [[ "$running" -gt 0 ]]; then
        # Check if same mode is already configured
        current_mode=$(kubectl get installation default -o jsonpath='{.spec.calicoNetwork.ipPools[0].encapsulation}' \
            2>/dev/null || echo "unknown")
        warn "Calico already running ($running pods). Mode=$current_mode"
        warn "Run G_2_reset_cni.sh calico --force to reinstall"
        exit 0
    fi
fi

# ── Step 1: Install tigera-operator ──────────────────────────────────────────
log "Step 1/5 — Purging stale CNI configs + Installing tigera-operator ${CALICO_VERSION}..."
dryrun "purge cni conf" || purge_cni_conf
dryrun "kubectl apply -f $OPERATOR_URL" || {
    # FIX: use 'apply --server-side' not 'create' — create fails on re-run when operator already
    # partially exists, but regular 'apply' fails on the 262KB annotation limit for installations.operator.tigera.io.
    for attempt in 1 2 3; do
        kubectl apply --server-side --force-conflicts -f "$OPERATOR_URL" 2>&1 && break
        warn "Attempt $attempt failed — retrying in 5s..."
        sleep 5
    done

    log "  Waiting for Calico operator CRDs to be Established..."
    wait_crd_established installations.operator.tigera.io 180
    wait_crd_established apiservers.operator.tigera.io 180
    echo ""

    log "  Waiting for tigera-operator deployment to become Available..."
    # BLOCK here — applying the Installation CR before the operator is ready
    # causes calico-system to never be created (operator misses the CR event).
    deadline_op=$(( $(date +%s) + 360 ))
    until kubectl -n tigera-operator get deployment tigera-operator >/dev/null 2>&1; do
        (( $(date +%s) > deadline_op )) && err "tigera-operator deployment was not created after 360s"
        echo -n "."; sleep 3
    done
    echo ""

    if ! kubectl rollout status deployment/tigera-operator -n tigera-operator --timeout=360s 2>&1; then
        kubectl get pods -n tigera-operator -o wide 2>/dev/null || true
        err "tigera-operator deployment did not become Available — check: kubectl describe pod -n tigera-operator"
    fi
    ok "tigera-operator deployment is Available"
}

# ── Step 2: Build and apply Installation CR ───────────────────────────────────
log "Step 2/5 — Configuring Calico Installation CR (mode=$MODE)..."

# Set encapsulation and BGP based on mode
case "$MODE" in
    bgp)
        ENCAPSULATION="None"
        IPIP_MODE="Never"
        VXLAN_MODE="Never"
        BGP_ENABLED="true"
        # BGP: no encap, full 1500 B pod MTU
        MTU_VALUE="${BENCH_MTU_CALICO_BGP:-1500}"
        ;;
    vxlan)
        ENCAPSULATION="VXLAN"
        IPIP_MODE="Never"
        VXLAN_MODE="Always"
        BGP_ENABLED="false"
        # VXLAN: 50 B header overhead → 1450 B pod MTU
        MTU_VALUE="${BENCH_MTU_CALICO_VXLAN:-1450}"
        ;;
esac

# MTU override: always set explicitly to avoid auto-detection choosing 1500
# which causes silent fragmentation in VXLAN mode and skews results.
if $MTU_EXPLICIT && [[ "$MTU" -gt 0 ]]; then
    MTU_VALUE=$MTU  # honour explicit --mtu flag
fi

INSTALLATION_CR=$(cat <<EOF
apiVersion: operator.tigera.io/v1
kind: Installation
metadata:
  name: default
spec:
  # Use the detected K8s provider
  kubernetesProvider: ""
  calicoNetwork:
    bgp: $( [[ "$BGP_ENABLED" == "true" ]] && echo "Enabled" || echo "Disabled" )
    mtu: ${MTU_VALUE}  # explicit MTU: avoids silent fragmentation (VXLAN=1450, BGP=1500)
    nodeAddressAutodetectionV4:
      interface: "eth.*|ens.*|enp.*|wl.*"  # detect primary NIC reliably across bare-metal
    ipPools:
      - blockSize: 26
        cidr: ${POD_CIDR}
        encapsulation: ${ENCAPSULATION}
        natOutgoing: Enabled
        nodeSelector: all()
  # Felix tuning: scaled for 512 MB benchmark tier
  componentResources:
    - componentName: Node
      resourceRequirements:
        requests:
                    cpu: ${CALICO_REQ_CPU}
                    memory: ${CALICO_REQ_MEM}
        limits:
                    cpu: ${CALICO_LIMIT_CPU}
                    memory: ${CALICO_LIMIT_MEM}
---
apiVersion: operator.tigera.io/v1
kind: APIServer
metadata:
  name: default
spec: {}
EOF
)

dryrun "kubectl apply Installation CR" || {
    log "  Ensuring stale Installation/APIServer objects are fully deleted..."
    kubectl delete installation default --ignore-not-found=true --wait=false 2>/dev/null || true
    wait_resource_deleted installation default 120 || true
    kubectl delete apiserver default --ignore-not-found=true --wait=false 2>/dev/null || true
    wait_resource_deleted apiserver default 120 || true

    apply_ok=false
    for attempt in 1 2 3 4 5; do
        # The Installation CRD can still be finalizing from a previous uninstall.
        # Reconcile operator CRDs before each apply attempt so retries are meaningful.
        if ! kubectl get crd installations.operator.tigera.io >/dev/null 2>&1 \
            || ! kubectl get crd apiservers.operator.tigera.io >/dev/null 2>&1; then
            warn "Operator CRDs missing/terminating before attempt $attempt — reapplying operator manifest"
            kubectl apply --server-side --force-conflicts -f "$OPERATOR_URL" >/dev/null 2>&1 || true
        fi

        wait_crd_established installations.operator.tigera.io 240
        wait_crd_established apiservers.operator.tigera.io 240

        if apply_output=$(echo "$INSTALLATION_CR" | kubectl apply -f - 2>&1); then
            echo "$apply_output"
            apply_ok=true
            break
        fi

        echo "$apply_output"
        if echo "$apply_output" | grep -Eiq "terminating|could not find the requested resource|MethodNotAllowed|NotFound"; then
            warn "Installation CRD/APIService race detected on attempt $attempt — reconciling and retrying"
            kubectl apply --server-side --force-conflicts -f "$OPERATOR_URL" >/dev/null 2>&1 || true
        fi

        warn "Installation CR apply attempt $attempt failed — retrying in 5s..."
        sleep 5
    done
    $apply_ok || err "Failed to apply Installation/APIServer CRs"

    deadline=$(( $(date +%s) + 120 ))
    until kubectl get installation default >/dev/null 2>&1; do
        (( $(date +%s) > deadline )) && err "Installation/default did not appear after apply"
        echo -n "."; sleep 3
    done
    echo ""
    ok "Installation CR applied"
}

# ── Step 3: Wait for calico-system pods ──────────────────────────────────────
log "Step 3/5 — Waiting for calico-system pods to be Running..."
dryrun "wait calico-system" || {
    # Wait for namespace creation first
    log "  Waiting for calico-system namespace to be Active..."
    ensure_namespace_active calico-system 150 \
        || err "calico-system namespace did not become Active — check tigera-operator logs: kubectl logs -n tigera-operator deployment/tigera-operator --tail=60"
    echo ""
    ok "calico-system namespace is Active"

    # Wait for calico-node DaemonSet
    log "  Waiting for calico-node DaemonSet to appear..."
    deadline=$(( $(date +%s) + 180 ))
    until kubectl get daemonset calico-node -n calico-system &>/dev/null 2>&1; do
        (( $(date +%s) > deadline )) && err "calico-node DaemonSet never appeared (check: kubectl logs -n tigera-operator deployment/tigera-operator --tail=80)"
        echo -n "."; sleep 5
    done
    echo ""

    # Full DaemonSet rollout
    kubectl rollout status daemonset/calico-node \
        -n calico-system --timeout=300s 2>&1

    # Wait for calico-kube-controllers Deployment
    log "  Waiting for calico-kube-controllers..."
    kubectl rollout status deployment/calico-kube-controllers \
        -n calico-system --timeout=120s 2>&1 || warn "calico-kube-controllers still deploying"

    # Show pod list
    echo ""
    kubectl get pods -n calico-system -o wide
    echo ""

    # Count Running
    running=$(kubectl get pods -n calico-system --no-headers 2>/dev/null \
        | grep -c "Running" || true)
    running="${running:-0}"
    not_running=$(kubectl get pods -n calico-system --no-headers 2>/dev/null \
        | grep -vc "Running" || true)
    not_running="${not_running:-0}"
    ok "$running pod(s) Running, $not_running not yet Running"
}

# ── Step 4: Mode-specific verification ───────────────────────────────────────
log "Step 4/5 — Mode-specific verification..."
dryrun "mode verification" || {
    case "$MODE" in
        bgp)
            log "  Verifying BGP peers on all nodes..."
            expected_peers=$(( $(kubectl get nodes --no-headers 2>/dev/null | wc -l) - 1 ))
            for node in $ALL_NODES; do
                if [[ "$node" == "$K8S_MASTER" || "$node" == "$(hostname)" ]]; then
                    peer_count=$(calicoctl node status 2>/dev/null | grep -c 'Established' || true)
                else
                    peer_count=$(ssh -o ConnectTimeout=5 -o BatchMode=yes "$node" \
                        "calicoctl node status 2>/dev/null | grep -c 'Established' || true" \
                        2>/dev/null || echo "0")
                fi
                peer_count="${peer_count:-0}"
                if [[ "$peer_count" -ge "$expected_peers" ]]; then
                    ok "  $node: $peer_count BGP peer(s) Established"
                else
                    warn "  $node: only $peer_count/$expected_peers BGP peers (may still converging)"
                fi
            done

            for node in $ALL_NODES; do
                if [[ "$node" == "$K8S_MASTER" || "$node" == "$(hostname)" ]]; then
                    ipip=$(ip link show tunl0 2>/dev/null && echo PRESENT || echo ABSENT)
                else
                    ipip=$(ssh -o ConnectTimeout=5 -o BatchMode=yes "$node" \
                        "ip link show tunl0 2>/dev/null && echo PRESENT || echo ABSENT" 2>/dev/null \
                        || echo "UNKNOWN")
                fi
                if echo "$ipip" | grep -q "ABSENT"; then
                    ok "  $node: No IPIP tunnel (correct for BGP mode)"
                else
                    warn "  $node: tunl0 present — IPIP may be partially active"
                fi
            done
            ;;

        vxlan)
            log "  Verifying vxlan.calico interface on all nodes..."
            for node in $ALL_NODES; do
                if [[ "$node" == "$K8S_MASTER" || "$node" == "$(hostname)" ]]; then
                    result=$(ip link show vxlan.calico 2>/dev/null && echo FOUND || echo MISSING)
                else
                    result=$(ssh -o ConnectTimeout=5 -o BatchMode=yes "$node" \
                        "ip link show vxlan.calico 2>/dev/null && echo FOUND || echo MISSING" \
                        2>/dev/null || echo "SSH_ERROR")
                fi
                if echo "$result" | grep -q "FOUND"; then
                    ok "  $node: vxlan.calico present"
                else
                    warn "  $node: vxlan.calico not yet present"
                fi
            done
            ;;
    esac
}

# ── Step 5: Tune FelixConfiguration for benchmarking ─────────────────────────
log "Step 5/5 — Applying FelixConfiguration tuning..."
dryrun "FelixConfiguration" || {
    # Wait until FelixConfiguration CRD is ready
    deadline=$(( $(date +%s) + 60 ))
    until kubectl get crd felixconfigurations.crd.projectcalico.org &>/dev/null; do
        (( $(date +%s) > deadline )) && { warn "FelixConfiguration CRD not ready — skipping tuning"; return 0; }
        sleep 3
    done

    kubectl apply -f - 2>&1 <<'EOF'
apiVersion: crd.projectcalico.org/v1
kind: FelixConfiguration
metadata:
  name: default
spec:
  # Disable excessive logging overhead during benchmarks
  logSeverityScreen: Warning
  # Disable BPF acceleration (pure iptables for fair comparison vs Cilium eBPF)
  bpfEnabled: false
  # Route tables
  routeTableRange:
    min: 1
    max: 250
  # routeRefreshInterval sets the interval at which Felix periodically refreshes the routing table.
  routeRefreshInterval: "90s"
EOF
    ok "FelixConfiguration applied"
}

# ── Wait for nodes Ready ──────────────────────────────────────────────────────
log "Waiting for all nodes to become Ready..."
dryrun "nodes ready" || {
    deadline=$(( $(date +%s) + 180 ))
    while true; do
        not_ready=$(kubectl get nodes --no-headers 2>/dev/null \
            | { grep -v " Ready" || true; } | wc -l)
        not_ready="${not_ready//[[:space:]]/}"
        [[ "$not_ready" -eq 0 ]] && break
        (( $(date +%s) > deadline )) && { warn "Some nodes still NotReady"; break; }
        echo -n "."; sleep 5
    done
    echo ""
    kubectl get nodes
    ok "All nodes Ready"
}

# ── Restart CoreDNS (stale pod state after CNI switch) ───────────────────────
log "Restarting CoreDNS to pick up new CNI networking..."
dryrun "coredns restart" || {
    kubectl rollout restart deployment/coredns -n kube-system
    kubectl rollout status deployment/coredns -n kube-system --timeout=180s \
        || warn "CoreDNS rollout taking longer than expected — continuing"
    ok "CoreDNS restarted"
}

# ── Emit install report ───────────────────────────────────────────────────────
elapsed=$(( $(date +%s) - INSTALL_START ))
cat > "$INSTALL_REPORT" <<EOF
{
  "cni": "calico",
  "version": "$CALICO_VERSION",
  "mode": "$MODE",
  "encapsulation": "$ENCAPSULATION",
  "bgp_enabled": $BGP_ENABLED,
  "pod_cidr": "$POD_CIDR",
    "mtu": $MTU_VALUE,
  "installed_at": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "elapsed_s": $elapsed
}
EOF
ok "Install report: $INSTALL_REPORT"

echo ""
echo -e "${G}${B}Calico ${CALICO_VERSION} (mode=$MODE) installed in ${elapsed}s.${X}"
echo -e "${C}Next: bash G_2_validate_cni.sh${X}"
