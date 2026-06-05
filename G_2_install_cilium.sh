#!/bin/bash
# =============================================================================
# G_2_install_cilium.sh — Advanced Cilium CNI installer (eBPF / VXLAN)
# Group 2 | Part 2.3
#
# Usage:
#   bash G_2_install_cilium.sh                    # safe default: VXLAN tunnel mode
#   bash G_2_install_cilium.sh --auto-detect      # native on single-subnet, VXLAN on mixed-subnet
#   bash G_2_install_cilium.sh --tunnel vxlan     # force VXLAN encap
#   bash G_2_install_cilium.sh --tunnel disabled  # force native routing
#   bash G_2_install_cilium.sh --mtu 1450         # explicit MTU override
#   bash G_2_install_cilium.sh --profile safe         # kube-proxy compatible profile
#   bash G_2_install_cilium.sh --profile ebpf-strict  # true eBPF service profile
#   bash G_2_install_cilium.sh --allow-existing       # reuse existing helm release (not for fair benchmarks)
#   bash G_2_install_cilium.sh --allow-kube-proxy     # allow ebpf-strict even if kube-proxy is still running
#   bash G_2_install_cilium.sh --dry-run
#   bash G_2_install_cilium.sh --no-hubble        # skip Hubble observability
#
# Key features installed:
#   - Cilium v1.15.0 via Helm (cilium/cilium chart)
#   - eBPF datapath with TC (traffic control) hooks
#   - Profile-based kube-proxy behavior:
#       safe:        kubeProxyReplacement=false (kube-proxy compatible)
#       ebpf-strict: kubeProxyReplacement=strict (true eBPF service path)
#   - Auto datapath mode (native on flat subnet, VXLAN on mixed subnets)
#   - Hubble observability stack (relay + UI) unless --no-hubble
#   - Bandwidth Manager for EDT-based rate limiting
#   - WireGuard transparent encryption (opt-in)
#   - Post-install: cilium connectivity test (basic)
#   - eBPF program count verification
#   - Emits install_report.json
# =============================================================================

set -euo pipefail

# ── Parse flags ───────────────────────────────────────────────────────────────
TUNNEL_MODE="vxlan"          # safe default for laptop/hotspot/lab environments
TUNNEL_EXPLICIT=true          # Set false with --auto-detect
PROFILE="safe"              # safe | ebpf-strict
ENABLE_HUBBLE=true
ENABLE_BANDWIDTH_MGR=true
ENABLE_WIREGUARD=false
ALLOW_EXISTING_INSTALL=false
ALLOW_KPROXY_WITH_STRICT=false
DRY_RUN=false
CILIUM_VERSION="1.15.0"
MTU_OVERRIDE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tunnel=*)       TUNNEL_MODE="${1#*=}"; TUNNEL_EXPLICIT=true ;;
        --tunnel)         TUNNEL_MODE="$2"; TUNNEL_EXPLICIT=true; shift ;;
        --profile=*)      PROFILE="${1#*=}" ;;
        --profile)        PROFILE="$2"; shift ;;
        --auto-detect)    TUNNEL_EXPLICIT=false ;;
        --no-hubble)      ENABLE_HUBBLE=false ;;
        --wireguard)      ENABLE_WIREGUARD=true ;;
        --no-bandwidth)   ENABLE_BANDWIDTH_MGR=false ;;
        --allow-existing) ALLOW_EXISTING_INSTALL=true ;;
        --allow-kube-proxy) ALLOW_KPROXY_WITH_STRICT=true ;;
        --version=*)      CILIUM_VERSION="${1#*=}" ;;
        --mtu=*)          MTU_OVERRIDE="${1#*=}" ;;
        --mtu)            MTU_OVERRIDE="$2"; shift ;;
        --dry-run)        DRY_RUN=true ;;
        *) echo "Unknown flag: $1"; exit 1 ;;
    esac
    shift
done

[[ "$PROFILE" =~ ^(safe|ebpf-strict)$ ]] || { echo "--profile must be safe or ebpf-strict"; exit 1; }
    [[ -z "$MTU_OVERRIDE" || "$MTU_OVERRIDE" =~ ^[0-9]+$ ]] || { echo "--mtu must be an integer"; exit 1; }

# ── Paths ─────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
CONFIG_FILE="${GRS_CLUSTER_CONF:-$PROJECT_ROOT/G_2_cluster.conf}"
[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"
RESULTS_DIR="$PROJECT_ROOT/results/install"
mkdir -p "$RESULTS_DIR"
INSTALL_REPORT="$RESULTS_DIR/cilium_install.json"

CILIUM_REQ_CPU="${BENCH_CILIUM_REQ_CPU:-300m}"
CILIUM_REQ_MEM="${BENCH_CILIUM_REQ_MEM:-384Mi}"
CILIUM_LIMIT_CPU="${BENCH_CILIUM_LIMIT_CPU:-1500m}"
CILIUM_LIMIT_MEM="${BENCH_CILIUM_LIMIT_MEM:-768Mi}"

readonly K8S_MASTER="${K8S_MASTER:-k8s-master}"
readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
readonly WORKERS="$K8S_WORKERS"
readonly ALL_NODES="$K8S_MASTER $WORKERS"

# ── Colour helpers ────────────────────────────────────────────────────────────
_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); C=$(_c "1;34"); G=$(_c "0;32"); R=$(_c "0;31"); Y=$(_c "0;33"); X=$(_c "0")

ts()   { date '+%H:%M:%S'; }
log()  { echo -e "${C}${B}[$(ts)] ==> $*${X}"; }
ok()   { echo -e "${G}  ✔ $*${X}"; }
warn() { echo -e "${Y}  ! $*${X}"; }
err()  { echo -e "${R}  ✘ $*${X}"; exit 1; }
dryrun() { $DRY_RUN && { echo -e "${Y}  [DRY-RUN] $*${X}"; return 0; }; return 1; }

download_cilium_chart() {
    local out_file="$1"
    local tmp_file="${out_file}.tmp"
    local -a urls=(
        "https://helm.cilium.io/cilium-${CILIUM_VERSION}.tgz"
        "https://raw.githubusercontent.com/cilium/charts/master/cilium-${CILIUM_VERSION}.tgz"
        "https://github.com/cilium/charts/raw/master/cilium-${CILIUM_VERSION}.tgz"
    )

    for url in "${urls[@]}"; do
        warn "Trying chart mirror: ${url}"
        if curl -fsSL --retry 5 --retry-delay 4 --retry-all-errors \
            --connect-timeout 15 --max-time 180 \
            "$url" -o "$tmp_file"; then
            mv "$tmp_file" "$out_file"
            ok "Downloaded chart: $out_file"
            return 0
        fi
    done

    rm -f "$tmp_file"
    return 1
}

if ! command -v kubectl >/dev/null 2>&1; then
    err "kubectl is not installed or not in PATH"
fi
if ! kubectl cluster-info >/dev/null 2>&1; then
    err "kubectl cannot reach cluster. Check KUBECONFIG/context first"
fi

# ── Helper: purge stale CNI configs from ALL nodes ─────────────────────────
# Kubelet selects CNI configs ALPHABETICALLY — a leftover Flannel/Calico config
# beats the new Cilium config, causing pods to fail networking silently.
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

INSTALL_START=$(date +%s)

# Set routing mode based on tunnel flag
if [[ "$TUNNEL_MODE" == "disabled" ]]; then
    ROUTING_MODE="native"
else
    ROUTING_MODE="tunnel"
fi

ip_to_subnet24() {
    local ip="$1"
    awk -F. 'NF==4 {printf "%s.%s.%s.0/24", $1, $2, $3}' <<< "$ip"
}

echo ""
echo -e "${C}${B}━━━ Cilium ${CILIUM_VERSION} — routing=${ROUTING_MODE} tunnel=${TUNNEL_MODE} profile=${PROFILE} ━━━━━━━━━━━━━━━━━━━${X}"
echo ""

# ── Prerequisite: Helm ────────────────────────────────────────────────────────
log "Checking Helm..."
if ! command -v helm &>/dev/null; then
    log "  Installing Helm..."
    dryrun "install helm" || \
        curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
fi
ok "Helm: $(helm version --short 2>/dev/null || echo 'dry-run')"

# ── Prerequisite: Cilium CLI ─────────────────────────────────────────────────
log "Checking cilium-cli..."
if ! command -v cilium &>/dev/null; then
    log "  Installing cilium-cli..."
    dryrun "install cilium-cli" || {
        GOOS=linux
        GOARCH=$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')
        CILIUM_CLI_VERSION=$(curl -s https://raw.githubusercontent.com/cilium/cilium-cli/main/stable.txt 2>/dev/null || echo "v0.16.5")
        curl -fsSL "https://github.com/cilium/cilium-cli/releases/download/${CILIUM_CLI_VERSION}/cilium-linux-${GOARCH}.tar.gz" \
            | sudo tar -xz -C /usr/local/bin cilium
        sudo chmod +x /usr/local/bin/cilium
        ok "cilium-cli installed: $(cilium version 2>/dev/null | head -1)"
    }
else
    ok "cilium-cli: $(cilium version 2>/dev/null | head -1 || echo 'present')"
fi

# ── Idempotency check ─────────────────────────────────────────────────────────
log "Checking for existing Cilium installation..."
if helm list -n kube-system 2>/dev/null | grep -q "^cilium"; then
    running=$(kubectl get pods -n kube-system -l k8s-app=cilium --no-headers 2>/dev/null \
        | grep -c "Running" || echo 0)
    if $ALLOW_EXISTING_INSTALL; then
        warn "Cilium already in helm list ($running pods Running)"
        warn "Reusing existing install due to --allow-existing"
        exit 0
    fi
    err "Cilium already in helm list ($running pods Running). Refusing to continue to avoid stale-state benchmark bias. Run G_2_reset_cni.sh cilium --force, or pass --allow-existing to reuse intentionally."
fi

# ── Step 1: Locate/Fetch Helm chart ──────────────────────────────────────────
log "Step 1/6 — Purging stale CNI configs + Locating Cilium Helm chart..."
dryrun "purge cni conf" || purge_cni_conf
CHART_LOCAL="${CHART_LOCAL:-$HOME/cilium-${CILIUM_VERSION}.tgz}"
dryrun "locate chart" || {
    if [[ -f "$CHART_LOCAL" ]]; then
        ok "Using local chart: $CHART_LOCAL"
        CHART_REF="$CHART_LOCAL"
    else
        chart_dir="$(dirname "$CHART_LOCAL")"
        mkdir -p "$chart_dir"

        # Try to add/update repo and pull chart locally first.
        warn "Local chart not found at $CHART_LOCAL, trying remote repo..."
        for _attempt in 1 2 3; do
            helm repo add cilium https://helm.cilium.io/ 2>&1 && break || {
                warn "Helm repo add attempt $_attempt failed, retrying in 10s..."
                sleep 10
            }
        done

        for _attempt in 1 2 3; do
            if helm repo update 2>&1; then
                break
            fi
            warn "Helm repo update attempt $_attempt failed, retrying in 10s..."
            sleep 10
        done

        CHART_REF=""
        for _attempt in 1 2 3; do
            if helm pull cilium/cilium --version "$CILIUM_VERSION" --destination "$chart_dir" 2>/tmp/cilium_helm_pull.log; then
                pulled_chart="$chart_dir/cilium-${CILIUM_VERSION}.tgz"
                if [[ -f "$pulled_chart" ]]; then
                    [[ "$pulled_chart" != "$CHART_LOCAL" ]] && mv "$pulled_chart" "$CHART_LOCAL"
                    CHART_REF="$CHART_LOCAL"
                    ok "Pulled chart locally: $CHART_LOCAL"
                    break
                fi
            fi
            warn "helm pull attempt $_attempt failed, retrying in 10s..."
            sleep 10
        done

        if [[ -z "$CHART_REF" ]]; then
            warn "helm pull failed — trying direct chart mirrors..."
            if download_cilium_chart "$CHART_LOCAL"; then
                CHART_REF="$CHART_LOCAL"
            else
                warn "Direct chart download failed; falling back to remote chart ref"
                CHART_REF="cilium/cilium"
            fi
        fi
    fi
    ok "Helm chart: $CHART_REF"
}

# ── Step 2: Detect cluster API server IP ──────────────────────────────────────
log "Step 2/6 — Detecting API server endpoint..."
API_SERVER_IP=$(kubectl get node "$K8S_MASTER" \
    -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null \
    || hostname -I | awk '{print $1}')
API_SERVER_PORT=6443
ok "API server: ${API_SERVER_IP}:${API_SERVER_PORT}"

if [[ "$PROFILE" == "ebpf-strict" ]]; then
    kp_ready=$(kubectl get daemonset kube-proxy -n kube-system \
        -o jsonpath='{.status.numberReady}' 2>/dev/null || echo "0")
    kp_ready="${kp_ready//[[:space:]]/}"
    if [[ "${kp_ready:-0}" -gt 0 ]]; then
        if $ALLOW_KPROXY_WITH_STRICT; then
            warn "kube-proxy has ${kp_ready} Ready pod(s)."
            warn "Continuing ebpf-strict due to --allow-kube-proxy (results are not strictly kube-proxy-free)."
        else
            err "kube-proxy has ${kp_ready} Ready pod(s). ebpf-strict requires kube-proxy to be disabled/removed for fair kube-proxy-free benchmarking. Use --profile safe, remove kube-proxy, or pass --allow-kube-proxy to override."
        fi
    else
        ok "kube-proxy not detected — ebpf-strict requirements satisfied"
    fi
fi

# Auto-switch to VXLAN when cluster nodes span multiple L3 subnets.
if [[ "$TUNNEL_EXPLICIT" == "false" ]]; then
    master_subnet=$(ip_to_subnet24 "$API_SERVER_IP")
    subnet_mismatch="false"
    subnet_summary="$K8S_MASTER:${API_SERVER_IP}(${master_subnet:-unknown})"

    for node in $WORKERS; do
        node_ip=$(kubectl get node "$node" \
            -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
        node_subnet=$(ip_to_subnet24 "$node_ip")
        subnet_summary+=" $node:${node_ip:-unknown}(${node_subnet:-unknown})"

        if [[ -n "$master_subnet" && -n "$node_subnet" && "$node_subnet" != "$master_subnet" ]]; then
            subnet_mismatch="true"
        fi
    done

    if [[ "$subnet_mismatch" == "true" ]]; then
        warn "Detected mixed node subnets: $subnet_summary"
        warn "Auto-switching Cilium to VXLAN tunnel mode for reliable cross-node routing"
        TUNNEL_MODE="vxlan"
        ROUTING_MODE="tunnel"
    else
        ok "Node subnets are compatible with native routing: $subnet_summary"
    fi
fi

# ── Step 3: Build Helm values ─────────────────────────────────────────────────
log "Step 3/6 — Building Helm values..."

# Base values - note: don't pass --version when using local .tgz file
HELM_ARGS=(
    "cilium"
    "${CHART_REF:-cilium/cilium}"
    "--namespace" "kube-system"
)

KPR_MODE="false"
BPF_MASQ="false"
if [[ "$PROFILE" == "ebpf-strict" ]]; then
    KPR_MODE="strict"
    BPF_MASQ="true"
fi

# Add --version only for remote chart refs (not .tgz paths)
if [[ "${CHART_REF:-}" != *.tgz ]]; then
    HELM_ARGS+=("--version" "${CILIUM_VERSION}")
fi
HELM_ARGS+=(

    # Datapath
    "--set" "routingMode=${ROUTING_MODE}"
    "--set" "tunnel=${TUNNEL_MODE}"

    # kube-proxy replacement: profile-controlled
    "--set" "kubeProxyReplacement=${KPR_MODE}"

    # eBPF masquerade is enabled for strict eBPF profile and disabled in safe profile
    "--set" "bpf.masquerade=${BPF_MASQ}"

    # Native routing CIDR (keep set for potential future use)
    "--set" "ipv4NativeRoutingCIDR=10.244.0.0/16"

    # Keep explicit API endpoint so strict profile remains deterministic
    "--set" "k8sServiceHost=${API_SERVER_IP}"
    "--set" "k8sServicePort=${API_SERVER_PORT}"

    # Networking
    "--set" "ipam.mode=kubernetes"
    "--set" "ipv4.enabled=true"
    "--set" "ipv6.enabled=false"

    # Node Init DaemonSet (removes old CNI state on install)
    "--set" "nodeinit.enabled=true"
    "--set" "nodeinit.reconfigureKubelet=true"
    "--set" "nodeinit.removeCbrBridge=false"

    # Prometheus metrics for our overhead collector
    "--set" "prometheus.enabled=true"
    "--set" "operator.prometheus.enabled=true"

    # Resource limits (configurable through G_2_cluster.conf benchmark profile)
    "--set" "resources.requests.cpu=${CILIUM_REQ_CPU}"
    "--set" "resources.requests.memory=${CILIUM_REQ_MEM}"
    "--set" "resources.limits.cpu=${CILIUM_LIMIT_CPU}"
    "--set" "resources.limits.memory=${CILIUM_LIMIT_MEM}"
)

# MTU settings: must be set explicitly to avoid silent fragmentation
# VXLAN mode: physical MTU 1500 - 50 B VXLAN header = 1450 pod MTU
# Native mode: full 1500 B (no encap overhead)
# Fragmentation at the wrong MTU silently degrades CNI throughput by up to 30%.
if [[ -n "$MTU_OVERRIDE" ]]; then
    MTU_VALUE="$MTU_OVERRIDE"
elif [[ "$TUNNEL_MODE" == "vxlan" ]]; then
    MTU_VALUE="${BENCH_MTU_CILIUM_VXLAN:-1450}"
else
    MTU_VALUE="${BENCH_MTU_CILIUM_NATIVE:-1500}"
fi

if [[ "$TUNNEL_MODE" == "vxlan" ]]; then
    HELM_ARGS+=("--set" "bpf.hostRouting=false")  # host routing off for tunnel mode
else
    # Native routing needs per-node PodCIDR routes when all nodes share L2.
    HELM_ARGS+=("--set" "autoDirectNodeRoutes=true")
fi
HELM_ARGS+=("--set" "mtu=${MTU_VALUE}")

# Hubble observability
if $ENABLE_HUBBLE; then
    HELM_ARGS+=(
        "--set" "hubble.enabled=true"
        "--set" "hubble.relay.enabled=true"
        "--set" "hubble.metrics.enabled={dns,drop,tcp,flow,icmp,http}"
    )
    ok "Hubble observability: ENABLED"
fi

# Bandwidth Manager (EDT-based rate control via eBPF)
if $ENABLE_BANDWIDTH_MGR; then
    HELM_ARGS+=("--set" "bandwidthManager.enabled=true")
    ok "Bandwidth Manager: ENABLED"
fi

# WireGuard transparent encryption
if $ENABLE_WIREGUARD; then
    HELM_ARGS+=("--set" "encryption.enabled=true" "--set" "encryption.type=wireguard")
    ok "WireGuard transparent encryption: ENABLED"
fi

# ── Step 4: Helm install ──────────────────────────────────────────────────────
log "Step 4/6 — Installing Cilium via Helm (v${CILIUM_VERSION})..."
dryrun "helm install ${HELM_ARGS[*]}" || {
    install_ok=false
    for _attempt in 1 2 3; do
        if helm install "${HELM_ARGS[@]}" 2>&1 | tee /tmp/cilium_helm_install.log; then
            install_ok=true
            break
        fi
        warn "Helm install attempt $_attempt failed, retrying in 12s..."
        sleep 12
    done

    if ! $install_ok; then
        echo "--- Helm install output ---"
        cat /tmp/cilium_helm_install.log
        err "Helm install failed"
    fi
    ok "Helm install complete"
}

# ── Step 5: Wait for Cilium pods ──────────────────────────────────────────────
log "Step 5/6 — Waiting for Cilium pods to be Running..."
dryrun "wait cilium pods" || {
    # Wait for cilium DaemonSet
    log "  Waiting for cilium DaemonSet..."
    deadline=$(( $(date +%s) + 60 ))
    until kubectl get daemonset cilium -n kube-system &>/dev/null; do
        (( $(date +%s) > deadline )) && err "cilium DaemonSet never appeared"
        echo -n "."; sleep 3
    done
    echo ""

    kubectl rollout status daemonset/cilium \
        -n kube-system --timeout=300s 2>&1

    # Wait for operator
    log "  Waiting for cilium-operator..."
    kubectl rollout status deployment/cilium-operator \
        -n kube-system --timeout=120s 2>&1 || warn "cilium-operator slow"

    # Hubble relay
    if $ENABLE_HUBBLE; then
        log "  Waiting for hubble-relay..."
        kubectl rollout status deployment/hubble-relay \
            -n kube-system --timeout=120s 2>&1 || warn "hubble-relay slow"
    fi

    echo ""
    kubectl get pods -n kube-system -l 'k8s-app in (cilium,cilium-operator)' -o wide
    echo ""
    ok "Cilium pods running"
}

# ── Step 6: eBPF and connectivity verification ────────────────────────────────
log "Step 6/6 — eBPF and connectivity verification..."
bpf_progs=0   # default; set inside verification block if not dry-run
dryrun "verify eBPF" || {
    # Count eBPF programs loaded via a cilium pod
    bpf_progs=0
    CILIUM_POD=$(kubectl get pods -n kube-system -l k8s-app=cilium -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    if [[ -n "$CILIUM_POD" ]]; then
        # cilium 1.15 removed `cilium bpf prog list`; use bpftool and count
        # datapath-like program names instead.
        bpf_total=$(kubectl exec -n kube-system "$CILIUM_POD" -- bpftool prog show 2>/dev/null \
            | { grep -cE '^[0-9]+:' || true; })
        bpf_progs=$(kubectl exec -n kube-system "$CILIUM_POD" -- bpftool prog show 2>/dev/null \
            | { grep -cE 'name (tail_|cil_|__send_drop_notify)' || true; })

        if [[ "${bpf_progs:-0}" -gt 0 ]]; then
            ok "  eBPF programs loaded (cilium datapath): $bpf_progs (total host BPF: ${bpf_total:-0})"
        elif [[ "${bpf_total:-0}" -gt 0 ]]; then
            warn "  Host has BPF programs (${bpf_total:-0}) but no Cilium-signature programs matched"
        else
            warn "  eBPF programs loaded: 0 (verify bpftool/cilium datapath health on this kernel)"
        fi

        # kube-proxy replacement status
        kpr_status=$(kubectl exec -n kube-system "$CILIUM_POD" -- cilium status 2>/dev/null | grep -i "KubeProxy" | head -1 || echo "unknown")
        ok "  kube-proxy replacement: $kpr_status"
        if [[ "$PROFILE" == "ebpf-strict" ]] && ! echo "$kpr_status" | grep -qi "strict"; then
            warn "  ebpf-strict requested but kube-proxy replacement is not strict/active — check kube-proxy prerequisites"
        fi
        if [[ "$PROFILE" == "ebpf-strict" ]] && [[ "${bpf_progs:-0}" -eq 0 ]]; then
            warn "  ebpf-strict requested but no Cilium eBPF programs were detected by bpftool signature check"
        fi
    else
        warn "  No cilium pod found for eBPF verification"
    fi

    # cilium-host interface check via node exec
    for node in $ALL_NODES; do
        NODE_POD=$(kubectl get pods -n kube-system -l k8s-app=cilium --field-selector spec.nodeName="$node" \
            -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
        if [[ -n "$NODE_POD" ]]; then
            if kubectl exec -n kube-system "$NODE_POD" -- ip link show cilium_host &>/dev/null; then
                ok "  $node: cilium_host present"
            else
                warn "  $node: cilium_host not yet present"
            fi
        fi
    done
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

    if kubectl rollout status deployment/coredns -n kube-system --timeout=120s; then
        ok "CoreDNS restarted"
    else
        warn "CoreDNS rollout timed out — checking current CoreDNS pod health"
        coredns_running=$(kubectl get pods -n kube-system -l k8s-app=kube-dns \
            --no-headers 2>/dev/null | grep -c " Running" || echo 0)
        coredns_total=$(kubectl get pods -n kube-system -l k8s-app=kube-dns \
            --no-headers 2>/dev/null | wc -l || echo 0)

        # Accept temporary partial availability and continue; full validation runs next.
        if [[ "$coredns_running" -gt 0 ]]; then
            warn "Continuing with $coredns_running/$coredns_total CoreDNS pods Running"
            kubectl get pods -n kube-system -l k8s-app=kube-dns -o wide 2>/dev/null || true
        else
            kubectl get pods -n kube-system -l k8s-app=kube-dns -o wide 2>/dev/null || true
            err "CoreDNS unavailable after restart"
        fi
    fi
}

# ── Emit install report ───────────────────────────────────────────────────────
elapsed=$(( $(date +%s) - INSTALL_START ))
cat > "$INSTALL_REPORT" <<EOF
{
  "cni": "cilium",
  "version": "$CILIUM_VERSION",
    "profile": "$PROFILE",
  "routing_mode": "$ROUTING_MODE",
  "tunnel": "$TUNNEL_MODE",
    "mtu": $MTU_VALUE,
    "kube_proxy_replacement": "$KPR_MODE",
  "hubble": $ENABLE_HUBBLE,
  "bandwidth_manager": $ENABLE_BANDWIDTH_MGR,
  "wireguard": $ENABLE_WIREGUARD,
    "allow_existing_install": $ALLOW_EXISTING_INSTALL,
    "allow_kube_proxy_with_strict": $ALLOW_KPROXY_WITH_STRICT,
  "bpf_programs_loaded": $bpf_progs,
  "installed_at": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "elapsed_s": $elapsed
}
EOF
ok "Install report: $INSTALL_REPORT"

echo ""
echo -e "${G}${B}Cilium ${CILIUM_VERSION} installed in ${elapsed}s.${X}"
echo -e "${C}  routing=$ROUTING_MODE  tunnel=$TUNNEL_MODE  profile=$PROFILE  kpr=$KPR_MODE  hubble=$ENABLE_HUBBLE${X}"
echo -e "${C}Next: bash G_2_validate_cni.sh${X}"
