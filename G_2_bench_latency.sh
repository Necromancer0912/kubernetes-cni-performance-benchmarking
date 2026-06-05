#!/bin/bash
# =============================================================================
# G_2_bench_latency.sh — ICMP Round-Trip Latency Benchmark (cross-node)
# Group 2 | Part 3.3
#
# Usage:
#   bash G_2_bench_latency.sh <cni_label>
#   bash G_2_bench_latency.sh <cni_label> [--runs N] [--count C] [--size B]
#
# Examples:
#   bash G_2_bench_latency.sh cilium
#   bash G_2_bench_latency.sh flannel --runs 5 --count 1000
#   bash G_2_bench_latency.sh calico_bgp --count 500 --size 64
#
# Output:
#   results/latency/<cni_label>_ping_run{1..N}.txt
#
# What it measures:
#   5 independent ping sweeps of 1000 ICMP echo requests each (1 per second,
#   hard-capped at COUNT+30s by -w flag), client pod on k8s-worker1 pinging
#   the iPerf3 server pod IP on k8s-worker2 (cross-node — REQUIRED).
#   Records: min/avg/max RTT in milliseconds.
#   Note: busybox 1.28 ping does not support -i (interval); rate ≈ 1 ping/s.
#
# Wall-clock budget: COUNT*2+180s  (was COUNT+120s which could expire before
#   1000 slow pings finished on high-latency CNIs like Flannel).
# Scaled to: 512 MB memory tier (was 128 MB)
# =============================================================================

set -euo pipefail

# ── Colour & logging ──────────────────────────────────────────────────────────
_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); C=$(_c "1;34"); G=$(_c "0;32"); R=$(_c "0;31"); Y=$(_c "0;33"); D=$(_c "2"); X=$(_c "0")

ts()   { date '+%H:%M:%S'; }
log()  { echo -e "${C}${B}[$(ts)] ==> $*${X}"; }
ok()   { echo -e "${G}  ✔ $*${X}"; }
warn() { echo -e "${Y}  ⚠ $*${X}"; }
err()  { echo -e "${R}  ✘ $*${X}" >&2; exit 1; }
section() { echo ""; echo -e "${C}${B}━━━ $* ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${X}"; }
kv() { printf "${D}    %-14s %s${X}\n" "$1:" "$2"; }

# ── Parse arguments ───────────────────────────────────────────────────────────
[[ $# -lt 1 ]] && err "Usage: $0 <cni_label> [--runs N] [--count C] [--size B]"

CNI_LABEL="$1"; shift

DEFAULT_RUNS="${BENCH_LATENCY_RUNS:-5}"
DEFAULT_COUNT="${BENCH_LATENCY_PING_COUNT:-1000}"
DEFAULT_PKTSIZE="${BENCH_LATENCY_PACKET_SIZE:-56}"

RUNS="$DEFAULT_RUNS"
COUNT="$DEFAULT_COUNT"    # ICMP echo requests per run; busybox 1.28 processes ~1 ping/s,
             # so -w $(( COUNT + 30 )) gives a safe wall-clock cap
PKTSIZE="$DEFAULT_PKTSIZE"   # default ICMP data bytes (standard ping)
RETRY_MAX=2

while [[ $# -gt 0 ]]; do
    case "$1" in
        --runs)  RUNS="$2";   shift 2 ;;
        --count) COUNT="$2";  shift 2 ;;
        --size)  PKTSIZE="$2";shift 2 ;;
        *) warn "Unknown flag: $1"; shift ;;
    esac
done

# ── Paths ─────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
RESULTS_DIR="$PROJECT_ROOT/results/latency"
mkdir -p "$RESULTS_DIR"

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
export KUBECONFIG

NAMESPACE="benchmark"
readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
read -r -a BENCH_WORKERS <<< "$K8S_WORKERS"
CLIENT_NODE="${BENCH_CLIENT_NODE:-${BENCH_WORKERS[0]:-k8s-worker1}}"
SERVER_NODE="${BENCH_SERVER_NODE:-${BENCH_WORKERS[1]:-${BENCH_WORKERS[0]:-k8s-worker2}}}"
RUN_ID="$(date +%s)"

# ── Cross-node sanity check ───────────────────────────────────────────────────
# ICMP must cross the CNI overlay to measure real CNI latency.
# Same-node pings go through loopback/veth and give unrealistically low RTT.
if [[ "$CLIENT_NODE" == "$SERVER_NODE" ]]; then
    warn "WARNING: CLIENT_NODE == SERVER_NODE (${CLIENT_NODE})!"
    warn "         Same-node ICMP bypasses CNI overlay — RTT will NOT reflect CNI latency."
    warn "         Set BENCH_CLIENT_NODE and BENCH_SERVER_NODE to different nodes."
fi

section "ICMP Latency Benchmark — ${CNI_LABEL}"
kv "runs" "${RUNS}"
kv "ping_count" "${COUNT}"
kv "packet_size" "${PKTSIZE}B"
kv "client_node" "${CLIENT_NODE}"
kv "server_node" "${SERVER_NODE}"

# ── Prerequisite checks ───────────────────────────────────────────────────────
log "Checking prerequisites..."

if ! kubectl get ns "$NAMESPACE" &>/dev/null; then
    warn "Namespace '$NAMESPACE' not found — applying iperf3 DaemonSet..."
    kubectl apply -f "$SCRIPT_DIR/G_2_iperf3_ds.yaml" 2>&1
    sleep 10
fi

# Discover server pod IP
log "Discovering server pod on ${SERVER_NODE}..."

SERVER_IP=""
for _i in $(seq 1 24); do
    SERVER_IP=$(kubectl get pods -n "$NAMESPACE" -l app=iperf3-server \
        --field-selector "spec.nodeName=${SERVER_NODE}" \
        -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)
    SERVER_POD=$(kubectl get pods -n "$NAMESPACE" -l app=iperf3-server \
        --field-selector "spec.nodeName=${SERVER_NODE}" \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    if [[ -n "$SERVER_IP" ]]; then
        PHASE=$(kubectl get pod "$SERVER_POD" -n "$NAMESPACE" \
            -o jsonpath='{.status.phase}' 2>/dev/null || true)
        [[ "$PHASE" == "Running" ]] && break
    fi
    echo -n "."; sleep 5
done
echo ""
[[ -z "$SERVER_IP" ]] && err "Could not discover server pod IP on ${SERVER_NODE}"
ok "Server pod ready: ${SERVER_POD}  (${SERVER_IP})"

# ── Benchmark loop ────────────────────────────────────────────────────────────
log "Starting ${RUNS} ICMP latency runs (${COUNT} pings each)..."
echo ""

declare -a AVG_RTTS=()
declare -a MIN_RTTS=()
declare -a MAX_RTTS=()
FAILED_RUNS=0

run_single_ping() {
    local run_num="$1"
    local output_file="$2"
    local attempt=0

    while (( attempt <= RETRY_MAX )); do
        (( attempt > 0 )) && { warn "  Run ${run_num} retry ${attempt}/${RETRY_MAX}..."; sleep 5; }

        CLIENT_POD="ping-client-${CNI_LABEL//_/-}-r${run_num}-${RUN_ID}"

        kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" \
            --ignore-not-found --grace-period=0 &>/dev/null || true

        # wall-clock timeout: generously sized to handle slow CNIs (Flannel can have
        # >1 ms RTT per hop, making 1000 pings take >1000 s in worst case).
        # Formula: COUNT*2 gives 2s per ping budget, +180s pod startup/teardown overhead.
        # The -w flag inside the pod is the actual hard cap (COUNT+30 s).
        local timeout_s=$(( COUNT * 2 + 180 ))

        cat <<EOF | kubectl apply -f - &>/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: ${CLIENT_POD}
  namespace: ${NAMESPACE}
  labels:
    app: ping-client
    cni: ${CNI_LABEL}
    run: "${run_num}"
spec:
  nodeName: ${CLIENT_NODE}
  restartPolicy: Never
  tolerations:
    - key: node-role.kubernetes.io/control-plane
      operator: Exists
      effect: NoSchedule
  containers:
    - name: ping
      image: busybox:1.36
      imagePullPolicy: IfNotPresent
      resources:
        requests: { cpu: "50m",  memory: "16Mi" }
        limits:   { cpu: "200m", memory: "32Mi" }
      command:
        - sh
        - -c
        - |
          ping -c ${COUNT} -s ${PKTSIZE} -w $(( COUNT + 30 )) ${SERVER_IP} > /tmp/ping.txt 2>&1
          echo "exit_code=\$?" >> /tmp/ping.txt
          cat /tmp/ping.txt
EOF

        # Wait for completion with live progress indicator
        local deadline=$(( $(date +%s) + timeout_s ))
        local phase=""
        while (( $(date +%s) < deadline )); do
            phase=$(kubectl get pod "$CLIENT_POD" -n "$NAMESPACE" \
                -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
            case "$phase" in
                Succeeded|Completed)
                    echo -e "\r\033[K      Progress: [100%] ${COUNT}/${COUNT} pings"
                    break ;;
                Failed)
                    echo ""
                    warn "  Ping pod failed on run ${run_num}"; break ;;
                Running)
                    # Live ping status via wc -l on the output file
                    local wc_out
                    wc_out=$(kubectl exec "$CLIENT_POD" -n "$NAMESPACE" -- wc -l /tmp/ping.txt 2>/dev/null | awk '{print $1}')
                    if [[ "$wc_out" =~ ^[0-9]+$ ]] && (( wc_out > 0 )); then
                        local lines=$(( wc_out - 1 )) # Subtract ping header line
                        [[ $lines -lt 0 ]] && lines=0
                        [[ $lines -gt $COUNT ]] && lines=$COUNT
                        local pct=$(( lines * 100 / COUNT ))
                        echo -ne "\r\033[K      Progress: [${pct}%] ${lines}/${COUNT} ($((COUNT - lines)) remaining)"
                    else
                        echo -ne "."
                    fi
                    sleep 3
                    ;;
                *)
                    echo -ne "."
                    sleep 3 ;;
            esac
        done
        echo ""

        if [[ "$phase" != "Succeeded" && "$phase" != "Completed" ]]; then
            kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" --grace-period=0 &>/dev/null || true
            (( attempt++ )); continue
        fi

        # Collect logs (ping output on stdout)
        local raw_output
        raw_output=$(kubectl logs "$CLIENT_POD" -n "$NAMESPACE" 2>/dev/null || true)

        # busybox 1.28: "round-trip min/avg/max = X/X/X ms" (no mdev, no "rtt" prefix)
        # standard Linux: "rtt min/avg/max/mdev = X/X/X/X ms"
        if echo "$raw_output" | grep -qE "(rtt|round-trip) min/avg/max"; then
            echo "$raw_output" > "$output_file"
            kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" \
                --grace-period=0 &>/dev/null || true
            return 0
        else
            warn "  RTT summary line not found in run ${run_num}"
            kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" \
                --grace-period=0 &>/dev/null || true
            (( attempt++ ))
            continue
        fi
    done
    return 1
}

for run in $(seq 1 "$RUNS"); do
    OUT_FILE="${RESULTS_DIR}/${CNI_LABEL}_ping_run${run}.txt"

    log "Run ${run}/${RUNS} — ping -c ${COUNT} -s ${PKTSIZE}  [${CLIENT_NODE} → ${SERVER_IP}]"

    if run_single_ping "$run" "$OUT_FILE"; then
        # Extract RTT statistics from: rtt min/avg/max/mdev = 0.123/0.456/0.789/0.012 ms
        read -r PMIN PAVG PMAX PMDEV PLOSS <<< "$(
            python3 - "$OUT_FILE" << 'PYEOF'
import re, sys
txt = open(sys.argv[1]).read()
# busybox 1.28:  "round-trip min/avg/max = X/X/X ms"  (no mdev)
# standard ping: "rtt min/avg/max/mdev = X/X/X/X ms"
m = re.search(r'(?:rtt|round-trip) min/avg/max(?:/mdev)? = ([\d.]+)/([\d.]+)/([\d.]+)(?:/([\d.]+))?', txt)
lm = re.search(r'(\d+)% packet loss', txt)
if m:
    mdev = m.group(4) if m.group(4) else "0"
    print(m.group(1), m.group(2), m.group(3), mdev, lm.group(1) if lm else "0")
else:
    print("NA NA NA NA NA")
PYEOF
        )"
        if [[ "$PAVG" != "NA" ]]; then
            ok "  Run ${run}: avg=${PAVG}ms  min=${PMIN}ms  max=${PMAX}ms  mdev=${PMDEV}ms  loss=${PLOSS}%"
            AVG_RTTS+=("$PAVG")
            MIN_RTTS+=("$PMIN")
            MAX_RTTS+=("$PMAX")
        else
            warn "  Run ${run}: RTT extraction failed"
            (( FAILED_RUNS++ ))
        fi
    else
        warn "  Run ${run}: FAILED after ${RETRY_MAX} retries — skipping"
        (( FAILED_RUNS++ ))
    fi
done

# ── Summary statistics ────────────────────────────────────────────────────────
section "ICMP Latency Summary — ${CNI_LABEL}"

TOTAL_RUNS="${#AVG_RTTS[@]}"
if (( TOTAL_RUNS > 0 )); then
    python3 - "${AVG_RTTS[@]}" "${MAX_RTTS[@]}" "${MIN_RTTS[@]}" "$TOTAL_RUNS" << 'PYEOF'
import sys, statistics
n = int(sys.argv[-1])
avgs = [float(x) for x in sys.argv[1:n+1]]
maxs = [float(x) for x in sys.argv[n+1:2*n+1]]
mins = [float(x) for x in sys.argv[2*n+1:-1]]
print(f"  RTT avg (ms):  mean={statistics.mean(avgs):.3f}  "
      f"stdev={statistics.stdev(avgs) if len(avgs)>1 else 0:.3f}  "
      f"min={min(mins):.3f}  max={max(maxs):.3f}")
PYEOF
fi

(( FAILED_RUNS > 0 )) && warn "${FAILED_RUNS} run(s) failed"

ok "Results in: ${RESULTS_DIR}/${CNI_LABEL}_ping_run*.txt"
echo ""
