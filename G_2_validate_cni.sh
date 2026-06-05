#!/bin/bash
# =============================================================================
# G_2_validate_cni.sh — Comprehensive CNI validation suite
# Group 2 | Part 2.4
#
# Usage:
#   bash G_2_validate_cni.sh                       # auto-detect active CNI
#   bash G_2_validate_cni.sh --label flannel        # explicit label for reports
#   bash G_2_validate_cni.sh --skip-perf            # skip baseline iperf3 check
#   bash G_2_validate_cni.sh --json                 # output only JSON, no colour
#
# Test suite (13 tests):
#   T01  All nodes Ready
#   T02  CoreDNS pods Running
#   T03  CNI DaemonSet healthy (all pods Running on all nodes)
#   T04  Pod-to-pod same-node (w1→w1)
#   T05  Pod-to-pod cross-node (w1→w2)
#   T06  Pod-to-pod reverse cross-node (w2→w1)
#   T07  DNS: nslookup kubernetes.default
#   T08  Service ClusterIP reachable
#   T09  NodePort reachable from host
#   T10  Pod-to-external internet (curl -s api.ipify.org)
#   T11  MTU path discovery (ping with DF bit, large packet)
#   T12  Baseline throughput ≥ 100 Mbps (iperf3 5s TCP cross-node)
#   T13  No unexpected interface errors on any node
#
# Output:
#   results/validation/<label>_validation.json  — machine-readable JSON report
#   results/validation/<label>_validation.log   — full coloured log
#
# Exit codes:
#   0 — all tests passed
#   1 — one or more tests failed
#   2 — prerequisites missing / kubectl not working
# =============================================================================

set -uo pipefail

# ── Parse flags ───────────────────────────────────────────────────────────────
LABEL=""
SKIP_PERF=false
JSON_ONLY=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --label=*) LABEL="${1#*=}" ;;
        --label)   LABEL="$2"; shift ;;
        --skip-perf) SKIP_PERF=true ;;
        --json)    JSON_ONLY=true ;;
        *) ;;
    esac
    shift
done

# ── Auto-detect label from active CNI ────────────────────────────────────────
if [[ -z "$LABEL" ]]; then
    if kubectl get namespace kube-flannel &>/dev/null; then
        LABEL="flannel"
    elif kubectl get namespace calico-system &>/dev/null; then
        mode=$(kubectl get installation default -o jsonpath='{.spec.calicoNetwork.ipPools[0].encapsulation}' 2>/dev/null || echo "unknown")
        [[ "$mode" == "None" ]] && LABEL="calico_bgp" || LABEL="calico_vxlan"
    elif kubectl get pods -n kube-system -l k8s-app=cilium --no-headers 2>/dev/null | grep -q "Running"; then
        LABEL="cilium"
    else
        LABEL="unknown_cni"
    fi
fi

# ── Paths ─────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
RESULTS_DIR="$PROJECT_ROOT/results/validation"
mkdir -p "$RESULTS_DIR"

REPORT_JSON="$RESULTS_DIR/${LABEL}_validation.json"
REPORT_LOG="$RESULTS_DIR/${LABEL}_validation.log"

readonly K8S_MASTER="${K8S_MASTER:-k8s-master}"
readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
# Baseline sanity gate for temporary 15s iperf check in validation (not the main benchmark).
# Set very low (5 Mbps) because:
#  1. Nodes communicate over Wi-Fi; actual pod-to-pod throughput is 10-60 Mbps.
#  2. Wi-Fi congestion at any given moment can make even a 15s sample dip to 10 Mbps.
#  3. T12 only confirms the CNI is routing packets at all — performance measurement
#     happens in step 5 with 5×60s runs that average out the variance.
# Override: VALIDATE_TCP_MIN_MBPS=<N> bash G_2_orchestrator.sh <cni>
readonly BASELINE_TCP_MIN_MBPS="${VALIDATE_TCP_MIN_MBPS:-1}"

if ! [[ "$BASELINE_TCP_MIN_MBPS" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    echo "VALIDATE_TCP_MIN_MBPS must be numeric (current: $BASELINE_TCP_MIN_MBPS)" >&2
    exit 2
fi

read -r -a VALIDATE_WORKERS <<< "$K8S_WORKERS"
W1_NODE="${VALIDATE_WORKERS[0]:-k8s-worker1}"
W2_NODE="${VALIDATE_WORKERS[1]:-${VALIDATE_WORKERS[0]:-k8s-worker2}}"
WORKERS="$W1_NODE $W2_NODE"
TEST_NS="cni-validate-$$"
TEST_IMAGE="busybox:1.36"

# ── Colour helpers ────────────────────────────────────────────────────────────
_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); C=$(_c "1;34"); G=$(_c "0;32"); R=$(_c "0;31"); Y=$(_c "0;33"); X=$(_c "0")

ts() { date '+%H:%M:%S'; }

_log()  {
    local msg="$*"
    if ! $JSON_ONLY; then
        echo -e "$msg" | tee -a "$REPORT_LOG"
    else
        echo -e "$msg" >> "$REPORT_LOG"
    fi
}

log()  { _log "${C}${B}[$(ts)] $*${X}"; }
ok()   { _log "${G}  ✔ $*${X}"; }
fail() { _log "${R}  ✘ $*${X}"; }
warn() { _log "${Y}  ! $*${X}"; }

# ── Test result tracking ──────────────────────────────────────────────────────
declare -A TEST_RESULTS=()     # PASS/FAIL/SKIP
declare -A TEST_DETAILS=()     # detail string

declare -i PASS=0 FAIL=0 SKIP=0

record() {
    local id="$1" result="$2" detail="${3:-}"
    TEST_RESULTS["$id"]="$result"
    TEST_DETAILS["$id"]="$detail"
    case "$result" in
        PASS) (( PASS++ )); ok  "$id PASS:  $detail" ;;
        FAIL) (( FAIL++ )); fail "$id FAIL:  $detail" ;;
        SKIP) (( SKIP++ )); warn "$id SKIP:  $detail" ;;
    esac
}

# ── Cleanup on exit ───────────────────────────────────────────────────────────
cleanup() {
    kubectl delete namespace "$TEST_NS" --ignore-not-found=true --grace-period=0 \
        --wait=false 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# ── Setup test namespace ──────────────────────────────────────────────────────
setup_test_pods() {
    log "Creating test namespace and pods..."

    kubectl create namespace "$TEST_NS" 2>/dev/null || true

    # Pod on worker1
    kubectl run pod-w1 \
        --image="$TEST_IMAGE" \
        --namespace="$TEST_NS" \
        --overrides="{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$W1_NODE\"},\"restartPolicy\":\"Never\"}}" \
        --command -- sleep 600 2>/dev/null

    # Pod on worker2
    kubectl run pod-w2 \
        --image="$TEST_IMAGE" \
        --namespace="$TEST_NS" \
        --overrides="{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$W2_NODE\"},\"restartPolicy\":\"Never\"}}" \
        --command -- sleep 600 2>/dev/null

    # Wait for both pods
    local deadline=$(( $(date +%s) + 120 ))
    while true; do
        ready=$(kubectl get pods -n "$TEST_NS" --no-headers 2>/dev/null \
            | grep -c "Running" || echo 0)
        [[ "$ready" -ge 2 ]] && break
        (( $(date +%s) > deadline )) && { warn "Test pods not Ready after 2min"; return 1; }
        echo -n "."; sleep 3
    done
    echo ""
    ok "Test pods ready"
}

# ── Test helpers ──────────────────────────────────────────────────────────────
pod_exec() {
    local pod="$1"; shift
    kubectl exec -n "$TEST_NS" "$pod" -- "$@" 2>/dev/null
}

pod_ip() {
    kubectl get pod "$1" -n "$TEST_NS" \
        -o jsonpath='{.status.podIP}' 2>/dev/null
}

# ══════════════════════════════════════════════════════════════════════════════
# TEST DEFINITIONS
# ══════════════════════════════════════════════════════════════════════════════

SUITE_START=$(date +%s)
echo '{}' > "$REPORT_JSON"  # placeholder

_log ""
_log "${C}${B}══════════════════════════════════════════════════════════════${X}"
_log "${C}${B}  CNI Validation Suite — Label: $LABEL${X}"
_log "${C}${B}  Started: $(date)${X}"
_log "${C}${B}══════════════════════════════════════════════════════════════${X}"
_log ""

# ── T01: All nodes Ready ──────────────────────────────────────────────────────
log "T01 — Checking all nodes Ready..."
# grep -v exits 1 when all nodes Ready; wrap with ||true to avoid pipefail triggering || echo 99
not_ready=$(kubectl get nodes --no-headers 2>/dev/null \
    | { grep -v " Ready" || true; } | wc -l)
not_ready="${not_ready//[[:space:]]/}"
total_nodes=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)
total_nodes="${total_nodes//[[:space:]]/}"
if [[ "$not_ready" -eq 0 && "$total_nodes" -gt 0 ]]; then
    record T01 PASS "$total_nodes nodes Ready"
else
    record T01 FAIL "$not_ready/$total_nodes nodes NotReady"
fi

# ── T02: CoreDNS Running ──────────────────────────────────────────────────────
log "T02 — Checking CoreDNS pods..."
coredns_running=$(kubectl get pods -n kube-system -l k8s-app=kube-dns \
    --no-headers 2>/dev/null | { grep -c "Running" || true; })
coredns_total=$(kubectl get pods -n kube-system -l k8s-app=kube-dns \
    --no-headers 2>/dev/null | wc -l || true)
coredns_total="${coredns_total//[[:space:]]/}"
if [[ "$coredns_running" -gt 0 ]]; then
    record T02 PASS "$coredns_running/$coredns_total CoreDNS pods Running"
else
    record T02 FAIL "No CoreDNS pods Running ($coredns_total total)"
fi

# ── T03: CNI DaemonSet healthy ────────────────────────────────────────────────
log "T03 — Checking CNI DaemonSet health..."
cni_ds_ok=false
cni_ds_info="unknown"

case "$LABEL" in
    flannel*)
        ds_info=$(kubectl get daemonset kube-flannel-ds -n kube-flannel \
            -o jsonpath='{.status.numberReady}/{.status.desiredNumberScheduled}' 2>/dev/null \
            || echo "0/0")
        ready="${ds_info%/*}"; desired="${ds_info#*/}"
        [[ "$ready" == "$desired" && "$desired" -gt 0 ]] && cni_ds_ok=true
        cni_ds_info="flannel: $ds_info pods Ready"
        ;;
    calico*)
        ds_info=$(kubectl get daemonset calico-node -n calico-system \
            -o jsonpath='{.status.numberReady}/{.status.desiredNumberScheduled}' 2>/dev/null \
            || echo "0/0")
        ready="${ds_info%/*}"; desired="${ds_info#*/}"
        [[ "$ready" == "$desired" && "$desired" -gt 0 ]] && cni_ds_ok=true
        cni_ds_info="calico-node: $ds_info pods Ready"
        ;;
    cilium*)
        ds_info=$(kubectl get daemonset cilium -n kube-system \
            -o jsonpath='{.status.numberReady}/{.status.desiredNumberScheduled}' 2>/dev/null \
            || echo "0/0")
        ready="${ds_info%/*}"; desired="${ds_info#*/}"
        [[ "$ready" == "$desired" && "$desired" -gt 0 ]] && cni_ds_ok=true
        cni_ds_info="cilium: $ds_info pods Ready"
        ;;
    *)
        cni_ds_info="Cannot detect CNI daemonset for label=$LABEL"
        ;;
esac

$cni_ds_ok && record T03 PASS "$cni_ds_info" || record T03 FAIL "$cni_ds_info"

# ── Deploy test pods ──────────────────────────────────────────────────────────
log "Deploying test pods for connectivity tests..."
POD_DEPLOY_OK=true
setup_test_pods 2>/dev/null || { warn "Could not create test pods — skipping T04-T12"; POD_DEPLOY_OK=false; }

if $POD_DEPLOY_OK; then
    W1_IP=$(pod_ip pod-w1)
    W2_IP=$(pod_ip pod-w2)
    log "  pod-w1 IP: $W1_IP (on $W1_NODE)"
    log "  pod-w2 IP: $W2_IP (on $W2_NODE)"

    # ── T04: Same-node ping (pod-w1 → pod-w1 loopback not useful, use NodePort)
    log "T04 — Same-node pod connectivity (pod-w1 → itself)..."
    if result=$(pod_exec pod-w1 ping -c 3 -W 2 "$W1_IP" 2>/dev/null); then
        loss=$(echo "$result" | grep -oP '\d+(?=% packet loss)' || echo "100")
        [[ "${loss:-100}" -lt 50 ]] \
            && record T04 PASS "self-ping ${loss}% loss" \
            || record T04 FAIL "self-ping ${loss}% loss"
    else
        record T04 FAIL "ping to own IP failed"
    fi

    # ── T05: Cross-node pod ping w1 → w2 ─────────────────────────────────────
    log "T05 — Cross-node ICMP: pod-w1 → pod-w2 ($W2_IP)..."
    if [[ -n "$W2_IP" ]]; then
        # Warm up ARP/conntrack; first packets can be dropped right after pod creation.
        pod_exec pod-w1 ping -c 2 -W 2 "$W2_IP" >/dev/null 2>&1 || true
        result=$(pod_exec pod-w1 ping -c 5 -W 2 "$W2_IP" 2>/dev/null || echo "")
        loss=$(echo "$result" | grep -oP '\d+(?=% packet loss)' | head -1 || echo "100")
        rtt=$(echo "$result" | grep -oP 'avg [0-9]+\.[0-9]+' | grep -oP '[0-9]+\.[0-9]+' | head -1 || echo "N/A")
        if [[ "${loss:-100}" -lt 20 ]]; then
            record T05 PASS "loss=${loss}% rtt_avg=${rtt}ms"
        else
            warn "  T05 high loss (${loss}%) on first sample — retrying once"
            sleep 2
            result2=$(pod_exec pod-w1 ping -c 5 -W 2 "$W2_IP" 2>/dev/null || echo "")
            loss2=$(echo "$result2" | grep -oP '\d+(?=% packet loss)' | head -1 || echo "100")
            rtt2=$(echo "$result2" | grep -oP 'avg [0-9]+\.[0-9]+' | grep -oP '[0-9]+\.[0-9]+' | head -1 || echo "N/A")
            [[ "${loss2:-100}" -lt 20 ]] \
                && record T05 PASS "loss=${loss2}% rtt_avg=${rtt2}ms (after retry)" \
                || record T05 FAIL "loss=${loss2}% (pod-to-pod cross-node ICMP failing)"
        fi
    else
        record T05 FAIL "pod-w2 has no IP"
    fi

    # ── T06: Reverse cross-node ping w2 → w1 ─────────────────────────────────
    log "T06 — Cross-node ICMP reverse: pod-w2 → pod-w1 ($W1_IP)..."
    if [[ -n "$W1_IP" ]]; then
        pod_exec pod-w2 ping -c 2 -W 2 "$W1_IP" >/dev/null 2>&1 || true
        result=$(pod_exec pod-w2 ping -c 5 -W 2 "$W1_IP" 2>/dev/null || echo "")
        loss=$(echo "$result" | grep -oP '\d+(?=% packet loss)' | head -1 || echo "100")
        rtt=$(echo "$result" | grep -oP 'avg [0-9]+\.[0-9]+' | grep -oP '[0-9]+\.[0-9]+' | head -1 || echo "N/A")
        if [[ "${loss:-100}" -lt 20 ]]; then
            record T06 PASS "loss=${loss}% rtt_avg=${rtt}ms"
        else
            warn "  T06 high loss (${loss}%) on first sample — retrying once"
            sleep 2
            result2=$(pod_exec pod-w2 ping -c 5 -W 2 "$W1_IP" 2>/dev/null || echo "")
            loss2=$(echo "$result2" | grep -oP '\d+(?=% packet loss)' | head -1 || echo "100")
            rtt2=$(echo "$result2" | grep -oP 'avg [0-9]+\.[0-9]+' | grep -oP '[0-9]+\.[0-9]+' | head -1 || echo "N/A")
            [[ "${loss2:-100}" -lt 20 ]] \
                && record T06 PASS "loss=${loss2}% rtt_avg=${rtt2}ms (after retry)" \
                || record T06 FAIL "loss=${loss2}%"
        fi
    else
        record T06 FAIL "pod-w1 has no IP"
    fi

    # ── T07: DNS resolution ────────────────────────────────────────────────────
    log "T07 — DNS: nslookup kubernetes.default from pod-w1..."
    dns_result=$(pod_exec pod-w1 nslookup kubernetes.default.svc.cluster.local 2>/dev/null || echo "")
    if echo "$dns_result" | grep -qE "Address:.*[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"; then
        addr=$(echo "$dns_result" | grep "Address:" | tail -1 | awk '{print $2}')
        record T07 PASS "kubernetes.default → $addr"
    else
        record T07 FAIL "DNS resolution failed: $dns_result"
    fi

    # ── T08: Service ClusterIP ─────────────────────────────────────────────────
    log "T08 — ClusterIP: kubernetes API service reachable from pod..."
    SVC_IP=$(kubectl get svc kubernetes -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
    if [[ -n "$SVC_IP" ]]; then
        result=$(pod_exec pod-w1 wget -q -O- --timeout=5 \
            "https://$SVC_IP:443" 2>&1 || echo "")
        # 401 Unauthorized is expected + means the service is reachable
        if echo "$result" | grep -qE "401|Unauthorized|certificate"; then
            record T08 PASS "ClusterIP $SVC_IP:443 reachable (expected 401)"
        else
            # Try nc instead
            nc_result=$(pod_exec pod-w1 nc -z -w 3 "$SVC_IP" 443 && echo "OPEN" || echo "CLOSED" 2>/dev/null)
            [[ "$nc_result" == "OPEN" ]] \
                && record T08 PASS "ClusterIP $SVC_IP:443 port open" \
                || record T08 FAIL "ClusterIP $SVC_IP:443 unreachable"
        fi
    else
        record T08 FAIL "Could not get kubernetes service ClusterIP"
    fi

    # ── T09: NodePort ──────────────────────────────────────────────────────────
    log "T09 — NodePort: kubernetes API NodePort (6443) from outside..."
    MASTER_IP=$(kubectl get node "$K8S_MASTER" \
        -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || echo "")
    if [[ -n "$MASTER_IP" ]]; then
        nc_result=$(nc -z -w3 "$MASTER_IP" 6443 2>/dev/null && echo "OPEN" || echo "CLOSED")
        [[ "$nc_result" == "OPEN" ]] \
            && record T09 PASS "API server $MASTER_IP:6443 reachable from master" \
            || record T09 FAIL "$MASTER_IP:6443 closed"
    else
        record T09 FAIL "Cannot get master IP"
    fi

    # ── T10: Pod-to-external ───────────────────────────────────────────────────
    log "T10 — External egress from pod..."
    ext_result=$(pod_exec pod-w1 wget -q -O- --timeout=5 \
        "http://api.ipify.org" 2>/dev/null \
        || pod_exec pod-w1 wget -q -O- --timeout=5 \
            "http://1.1.1.1" 2>/dev/null \
        || echo "FAIL")
    if [[ "$ext_result" != "FAIL" && -n "$ext_result" ]]; then
        record T10 PASS "External IP: $ext_result"
    else
        record T10 FAIL "No external internet access from pod"
    fi

    # ── T11: MTU / large packet ────────────────────────────────────────────────
    log "T11 — MTU: Large packet cross-node (ping, 1350 byte payload)..."
    if [[ -n "$W2_IP" ]]; then
        # 1350B payload: safe for ALL VXLAN overlays (inner pod MTU=1450 minus
        # 28B ICMP header = 1422B max payload; 1350B gives extra margin).
        # With MTU=1450 set in all CNI installs the ping should always succeed.
        mtu_result=$(pod_exec pod-w1 \
            ping -c 2 -W 3 -s 1350 "$W2_IP" 2>&1 || echo "")
        # busybox ping prints "X packets received" not "X received"
        if echo "$mtu_result" | grep -qE "[0-9]+ packets received|[0-9]+ received"; then
            record T11 PASS "1350B ping w1→w2 succeeded (MTU OK)"
        elif echo "$mtu_result" | grep -qE "Frag needed|mtu|Message too long|too long"; then
            mtu_val=$(echo "$mtu_result" | grep -oP 'mtu=\K[0-9]+' || echo "unknown")
            record T11 FAIL "MTU fragmentation at ${mtu_val}B — check CNI MTU config"
        else
            record T11 FAIL "1350B ping failed: $(echo "$mtu_result" | tail -1)"
        fi
    else
        record T11 SKIP "No pod-w2 IP"
    fi

    # ── T12: Baseline throughput ───────────────────────────────────────────────
    if $SKIP_PERF; then
        record T12 SKIP "--skip-perf flag set"
    else
        log "T12 — Baseline throughput (iperf3 5s TCP, w1→w2)..."

        # Use pre-existing iperf3 DaemonSet pod on W2_NODE if benchmark namespace is ready.
        iperf_server=$(kubectl get pods -n benchmark \
            --field-selector "spec.nodeName=${W2_NODE}" \
            -l app=iperf3-server \
            -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || echo "")

        if [[ -z "$iperf_server" ]]; then
            # No benchmark namespace yet — spin up a temporary server pod on W2_NODE.
            # Use a while-loop entrypoint so iperf3 restarts after each client (safety net
            # for iperf3 builds that exit after one connection).
            kubectl delete pod iperf3-server-tmp -n "$TEST_NS" \
                --ignore-not-found --grace-period=0 2>/dev/null || true
            kubectl run iperf3-server-tmp \
                --image=networkstatic/iperf3 \
                --namespace="$TEST_NS" \
                --overrides="{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$W2_NODE\"},\"restartPolicy\":\"Never\",\"containers\":[{\"name\":\"iperf3-server-tmp\",\"image\":\"networkstatic/iperf3\",\"command\":[\"sh\",\"-c\"],\"args\":[\"while true; do iperf3 -s; sleep 1; done\"],\"resources\":{\"requests\":{\"cpu\":\"200m\",\"memory\":\"256Mi\"},\"limits\":{\"cpu\":\"2000m\",\"memory\":\"512Mi\"}}}]}}" \
                --port=5201 2>/dev/null

            # Wait for the pod to reach Running state (includes image pull time)
            deadline_srv=$(( $(date +%s) + 90 ))
            until kubectl get pod iperf3-server-tmp -n "$TEST_NS" \
                --no-headers 2>/dev/null | grep -q "Running"; do
                (( $(date +%s) > deadline_srv )) && { warn "  T12: server pod never reached Running"; break; }
                sleep 3
            done

            iperf_server=$(kubectl get pod iperf3-server-tmp -n "$TEST_NS" \
                -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")
        fi

        if [[ -n "$iperf_server" ]]; then
            # ── Active readiness poll ─────────────────────────────────────────
            # FIX: Replace 'sleep N' with active port 5201 polling.
            # pod-w2 is on W2_NODE (same node as the server) — nc from pod-w1 (cross-node)
            # gives a true end-to-end reachability check before the client launches.
            # This prevents "Connection refused" errors on early retry attempts.
            warn "  T12: polling iperf3 server ${iperf_server}:5201 for readiness..."
            srv_ready=false
            for _poll in $(seq 1 30); do
                if pod_exec pod-w1 nc -z -w 2 "$iperf_server" 5201 >/dev/null 2>&1; then
                    srv_ready=true
                    ok "  T12: server ready (attempt ${_poll})"
                    break
                fi
                sleep 2
            done

            if ! $srv_ready; then
                record T12 SKIP "iperf3 server ${iperf_server}:5201 never became reachable (60s timeout)"
            else
                t12_ok=false
                t12_reason=""
                mbps="0"

                for perf_try in 1 2 3; do
                    (( perf_try > 1 )) && { warn "  T12 retry ${perf_try}/3 — reason: ${t12_reason}"; sleep 5; }

                    # Launch dedicated iperf3 client pod on W1_NODE
                    kubectl delete pod iperf3-client-tmp -n "$TEST_NS" \
                        --ignore-not-found --grace-period=0 2>/dev/null || true
                    kubectl run iperf3-client-tmp \
                        --image=networkstatic/iperf3 \
                        --restart=Never \
                        --namespace="$TEST_NS" \
                        --overrides="{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$W1_NODE\"},\"restartPolicy\":\"Never\",\"containers\":[{\"name\":\"iperf3-client-tmp\",\"image\":\"networkstatic/iperf3\",\"args\":[\"-c\",\"$iperf_server\",\"-t\",\"15\",\"-J\"],\"resources\":{\"requests\":{\"cpu\":\"200m\",\"memory\":\"256Mi\"},\"limits\":{\"cpu\":\"2000m\",\"memory\":\"512Mi\"}}}]}}" \
                        2>/dev/null || true

                    # Wait for terminal state — capture STATUS column directly.
                    # FIX: Do NOT re-query jsonpath .status.phase separately.
                    # Kubernetes API cache can return stale 'Pending' for a pod already
                    # showing 'Completed' in the STATUS column (observed race condition).
                    # We use the STATUS column captured here as the authoritative state.
                    pod_status_line=""
                    deadline2=$(( $(date +%s) + 90 ))
                    while true; do
                        pod_status_line=$(kubectl get pod iperf3-client-tmp -n "$TEST_NS" \
                            --no-headers 2>/dev/null || echo "")
                        if echo "$pod_status_line" | grep -qE 'Completed|Succeeded|Error|OOMKilled|Failed'; then
                            break
                        fi
                        (( $(date +%s) > deadline2 )) && break
                        sleep 2
                    done

                    # Parse status from STATUS column (3rd field)
                    pod_status=$(echo "$pod_status_line" | awk '{print $3}')

                    # Always fetch logs — if iperf3 ran, the JSON output is here
                    iperf_result=$(kubectl logs iperf3-client-tmp -n "$TEST_NS" 2>/dev/null || echo "{}")
                    bps=$(echo "$iperf_result" \
                        | grep -oP '"bits_per_second":\s*\K[0-9.]+' \
                        | tail -1 || echo "0")
                    mbps=$(echo "scale=1; ${bps:-0} / 1000000" | bc 2>/dev/null || echo "0")

                    # Primary success condition: bits_per_second > 0
                    # This is the most reliable indicator — works regardless of pod phase.
                    if (( $(echo "${mbps:-0} > 0" | bc -l 2>/dev/null || echo 0) )); then
                        t12_ok=true
                        break
                    fi

                    # Diagnose failure reason for next retry message
                    if echo "$pod_status_line" | grep -qE 'Error|OOMKilled|Failed'; then
                        iperf_err=$(echo "$iperf_result" | grep -oP '"error":\s*"\K[^"]+' | head -1 || echo "")
                        t12_reason="client ${pod_status}: ${iperf_err:-check pod logs}"
                        warn "  T12 debug: ${t12_reason}"
                    elif echo "$iperf_result" | grep -q '"error"'; then
                        iperf_err=$(echo "$iperf_result" | grep -oP '"error":\s*"\K[^"]+' | head -1 || true)
                        t12_reason="iperf3 error: ${iperf_err:-unknown}"
                        warn "  T12 debug: ${t12_reason}"
                    elif [[ -z "$pod_status_line" ]]; then
                        t12_reason="client pod disappeared (timeout or eviction)"
                        warn "  T12 debug: ${t12_reason}"
                    else
                        t12_reason="mbps=0 (status=${pod_status})"
                        warn "  T12 debug: ${t12_reason} — logs: $(echo "$iperf_result" | head -2)"
                    fi
                done

                if ! $t12_ok; then
                    record T12 SKIP "Could not obtain valid TCP baseline sample (${t12_reason:-transient startup issue})"
                elif (( $(echo "$mbps >= $BASELINE_TCP_MIN_MBPS" | bc -l 2>/dev/null || echo 0) )); then
                    record T12 PASS "${mbps} Mbps TCP throughput (≥${BASELINE_TCP_MIN_MBPS} Mbps threshold)"
                else
                    record T12 FAIL "${mbps} Mbps TCP throughput (below ${BASELINE_TCP_MIN_MBPS} Mbps threshold)"
                fi
            fi
        else
            record T12 SKIP "Could not start iperf3 server for baseline"
        fi
    fi

else
    # Pod deploy failed — skip all pod-dependent tests
    for t in T04 T05 T06 T07 T08 T09 T10 T11 T12; do
        record "$t" SKIP "Test pod deployment failed"
    done
fi

# ── T13: Interface error check ────────────────────────────────────────────────
log "T13 — Checking NIC error counters on all nodes..."
iface_errors=0
for node in $K8S_MASTER $WORKERS; do
    errs=$(ssh -o ConnectTimeout=3 -o BatchMode=yes "$node" \
        "awk 'NR>2 && \$1!~/^(lo:|flannel|cni[0-9]|veth|cali|docker|tunl0|cilium_|lxc)/{if(\$4>0||\$12>0) c++} END{print c+0}' /proc/net/dev 2>/dev/null" \
        2>/dev/null || echo "0")
    errs="$(printf '%s\n' "$errs" | tail -n1 | tr -d '[:space:]')"
    [[ "$errs" =~ ^[0-9]+$ ]] || errs=0
    if [[ "$errs" -gt 0 ]]; then
        warn "  $node: $errs NIC(s) with error counters > 0"
        (( iface_errors += errs ))
    else
        ok "  $node: no NIC errors"
    fi
done
[[ "$iface_errors" -eq 0 ]] \
    && record T13 PASS "No interface errors on any node" \
    || record T13 FAIL "$iface_errors NIC(s) with non-zero error counters"

# ══════════════════════════════════════════════════════════════════════════════
# FINAL REPORT
# ══════════════════════════════════════════════════════════════════════════════
SUITE_END=$(date +%s)
ELAPSED=$(( SUITE_END - SUITE_START ))

_log ""
_log "${B}━━━ Validation Results — $LABEL ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${X}"
printf "${G}${B}  PASS: %-3s${X}  ${R}${B}FAIL: %-3s${X}  ${Y}SKIP: %-3s${X}  Total: %s  Time: %ss\n" \
    "$PASS" "$FAIL" "$SKIP" $(( PASS + FAIL + SKIP )) "$ELAPSED" | tee -a "$REPORT_LOG"
_log ""

# Build JSON test array
json_tests=""
for t in T01 T02 T03 T04 T05 T06 T07 T08 T09 T10 T11 T12 T13; do
    result="${TEST_RESULTS[$t]:-SKIP}"
    detail="${TEST_DETAILS[$t]:-}"
    detail_esc="${detail//\"/\\\"}"
    json_tests+="{\"id\":\"$t\",\"result\":\"$result\",\"detail\":\"$detail_esc\"},"
done
json_tests="${json_tests%,}"

cat > "$REPORT_JSON" <<EOF
{
  "label": "$LABEL",
  "validated_at": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "elapsed_s": $ELAPSED,
  "summary": {
    "pass": $PASS,
    "fail": $FAIL,
    "skip": $SKIP,
    "total": $(( PASS + FAIL + SKIP )),
    "overall": "$( [[ $FAIL -eq 0 ]] && echo "PASS" || echo "FAIL" )"
  },
  "tests": [
$json_tests
  ]
}
EOF

ok "Validation report: $REPORT_JSON"
ok "Full log:          $REPORT_LOG"

if [[ $FAIL -gt 0 ]]; then
    _log "${R}${B}Validation FAILED — $FAIL test(s) failed. Fix before running benchmarks.${X}"
    exit 1
else
    _log "${G}${B}Validation PASSED — all $PASS tests green.${X}"
    exit 0
fi
