#!/bin/bash
# =============================================================================
# G_2_bench_throughput.sh — TCP Throughput Benchmark (pod-to-pod, cross-node)
# Group 2 | Part 3.2
#
# Usage:
#   bash G_2_bench_throughput.sh <cni_label>
#   bash G_2_bench_throughput.sh <cni_label> [--runs N] [--duration S] [--streams P]
#
# Examples:
#   bash G_2_bench_throughput.sh cilium
#   bash G_2_bench_throughput.sh flannel --runs 5 --duration 60
#   bash G_2_bench_throughput.sh calico_bgp --streams 4
#
# Output:
#   results/throughput/<cni_label>_tcp_run{1..N}.json
#
# What it measures:
#   5 independent iPerf3 TCP transfers, each 60 seconds by default, client on
#   BENCH_CLIENT_NODE (defaults to first worker) and server on BENCH_SERVER_NODE
#   (defaults to second worker). Records bytes transferred, bits_per_second,
#   retransmits, and RTT from iPerf3's JSON output.
# =============================================================================

set -uo pipefail

# ── UI helpers ────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UI_HELPER="$SCRIPT_DIR/G_2_cli_ui.sh"
[[ -f "$UI_HELPER" ]] || { echo "Missing UI helper: $UI_HELPER" >&2; exit 1; }
# shellcheck source=G_2_cli_ui.sh
source "$UI_HELPER"

log()  { ui_info "$*"; }
ok()   { ui_ok "$*"; }
warn() { ui_warn "$*"; }
err()  { ui_die "$*"; }
info() { ui_kv "Info" "$*"; }

# ── Parse arguments ───────────────────────────────────────────────────────────
[[ $# -lt 1 ]] && err "Usage: $0 <cni_label> [--runs N] [--duration S] [--streams P]"

CNI_LABEL="$1"; shift

RUNS=5
DURATION=60
STREAMS=1   # single stream preserves per-transmission stats
RETRY_MAX=2

while [[ $# -gt 0 ]]; do
    case "$1" in
        --runs)      RUNS="$2";     shift 2 ;;
        --duration)  DURATION="$2"; shift 2 ;;
        --streams)   STREAMS="$2";  shift 2 ;;
        *) warn "Unknown flag: $1"; shift ;;
    esac
done

# ── Paths ─────────────────────────────────────────────────────────────────────
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
RESULTS_DIR="$PROJECT_ROOT/results/throughput"
mkdir -p "$RESULTS_DIR"

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
export KUBECONFIG

NAMESPACE="benchmark"
readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
read -r -a BENCH_WORKERS <<< "$K8S_WORKERS"
CLIENT_NODE="${BENCH_CLIENT_NODE:-${BENCH_WORKERS[0]:-k8s-worker1}}"
SERVER_NODE="${BENCH_SERVER_NODE:-${BENCH_WORKERS[1]:-${BENCH_WORKERS[0]:-k8s-worker2}}}"
IPERF3_PORT=5201
# Unique run ID prevents pod name collisions if re-run
RUN_ID="$(date +%s)"

ui_blank
ui_header "TCP Throughput Benchmark" "CNI=${CNI_LABEL}"
ui_kv "Runs" "$RUNS"
ui_kv "Duration" "${DURATION}s"
ui_kv "Streams" "$STREAMS"
ui_kv "Client node" "$CLIENT_NODE"
ui_kv "Server node" "$SERVER_NODE"
ui_kv "Results" "$RESULTS_DIR"
ui_blank

# ── Prerequisite checks ───────────────────────────────────────────────────────
log "Checking prerequisites"

if ! kubectl get ns "$NAMESPACE" &>/dev/null; then
    warn "Namespace '$NAMESPACE' not found — applying iperf3 DaemonSet..."
    kubectl apply -f "$SCRIPT_DIR/G_2_iperf3_ds.yaml" 2>&1
    sleep 10
fi

# Discover the iPerf3 server pod IP on the target worker node
log "Discovering iPerf3 server pod on ${SERVER_NODE}"

wait_for_server_pod() {
    local attempts=0 max=24
    while (( attempts++ < max )); do
        SERVER_POD=$(kubectl get pods -n "$NAMESPACE" -l app=iperf3-server \
            --field-selector "spec.nodeName=${SERVER_NODE}" \
            -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
        SERVER_IP=$(kubectl get pods -n "$NAMESPACE" -l app=iperf3-server \
            --field-selector "spec.nodeName=${SERVER_NODE}" \
            -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)
        if [[ -n "$SERVER_POD" && -n "$SERVER_IP" ]]; then
            POD_PHASE=$(kubectl get pod "$SERVER_POD" -n "$NAMESPACE" \
                -o jsonpath='{.status.phase}' 2>/dev/null || true)
            [[ "$POD_PHASE" == "Running" ]] && return 0
        fi
        echo -n "."; sleep 5
    done
    return 1
}

if ! wait_for_server_pod; then
    err "iPerf3 server pod on ${SERVER_NODE} never became Running. Check DaemonSet health."
fi
echo ""
ok "Server pod: ${SERVER_POD}  IP: ${SERVER_IP}"

# ── Benchmark loop ────────────────────────────────────────────────────────────
log "Starting ${RUNS} TCP benchmark runs (duration=${DURATION}s, streams=${STREAMS})"

declare -a THROUGHPUTS_GBPS=()
declare -a RETRANSMITS=()
FAILED_RUNS=0

run_single_iperf3() {
    local run_num="$1"
    local output_file="$2"
    local attempt=0

    while (( attempt <= RETRY_MAX )); do
        (( attempt > 0 )) && { warn "  Run ${run_num} retry ${attempt}/${RETRY_MAX}..."; sleep 5; }

        CLIENT_POD="iperf3-client-${CNI_LABEL//_/-}-r${run_num}-${RUN_ID}"

        # Clean up any stale client pod from previous attempts
        kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" --ignore-not-found \
            --grace-period=0 &>/dev/null || true

        # Create client pod pinned to CLIENT_NODE
        cat <<EOF | kubectl apply -f - &>/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: ${CLIENT_POD}
  namespace: ${NAMESPACE}
  labels:
    app: iperf3-client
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
    - name: iperf3
      image: networkstatic/iperf3:latest
      imagePullPolicy: IfNotPresent
      resources:
        requests: { cpu: "100m", memory: "32Mi" }
        limits:   { cpu: "2000m", memory: "128Mi" }
      command:
        - iperf3
        - "-c" 
        - "${SERVER_IP}"
        - "-p"
        - "${IPERF3_PORT}"
        - "-t"
        - "${DURATION}"
        - "-P"
        - "${STREAMS}"
        - "--json"
EOF

        # Wait for pod to complete (timeout = duration + 60s overhead)
        local deadline=$(( $(date +%s) + DURATION + 90 ))
        local phase=""
        while (( $(date +%s) < deadline )); do
            phase=$(kubectl get pod "$CLIENT_POD" -n "$NAMESPACE" \
                -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
            case "$phase" in
                Succeeded|Completed) break ;;
                Failed)    warn "  Pod exited Failed on run ${run_num}"; break ;;
                *) echo -n "."; sleep 3 ;;
            esac
        done
        echo ""

        if [[ "$phase" != "Succeeded" && "$phase" != "Completed" ]]; then
            kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" --grace-period=0 &>/dev/null || true
            (( attempt++ )); continue
        fi

        # Retrieve JSON output from pod logs (iperf3 --json writes to stdout)
        sleep 2
        kubectl logs "$CLIENT_POD" -n "$NAMESPACE" 2>/dev/null > "${output_file}.tmp" || true
        if python3 -c "import json,sys; d=json.load(open('${output_file}.tmp')); sys.exit(0 if 'end' in d else 1)" \
                2>/dev/null; then
            mv "${output_file}.tmp" "$output_file"
            kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" --grace-period=0 &>/dev/null || true
            return 0
        else
            warn "  JSON validation failed for run ${run_num} (logs empty or invalid)"
        fi

        kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" --grace-period=0 &>/dev/null || true
        rm -f "${output_file}.tmp"
        (( attempt++ ))
    done
    return 1
}

for run in $(seq 1 "$RUNS"); do
    OUT_FILE="${RESULTS_DIR}/${CNI_LABEL}_tcp_run${run}.json"

    log "Run ${run}/${RUNS} | tcp duration=${DURATION}s streams=${STREAMS} client=${CLIENT_NODE} server=${SERVER_IP}"

    if run_single_iperf3 "$run" "$OUT_FILE"; then
        # Parse key metrics inline
        read -r GBPS RETX RTT_MEAN <<< "$(python3 - "$OUT_FILE" << 'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
rcv = d["end"]["sum_received"]
snd = d["end"]["sum_sent"]
gbps = rcv["bits_per_second"] / 1e9
retx = snd.get("retransmits", 0)
try:
    rtt = d["end"]["streams"][0]["sender"].get("mean_rtt", 0) / 1000.0  # µs → ms
except Exception:
    rtt = 0.0
print(f"{gbps:.4f} {retx} {rtt:.3f}")
PYEOF
)"
        ok "  Run ${run}: ${GBPS} Gbps  retransmits=${RETX}  rtt=${RTT_MEAN}ms  → $(basename "$OUT_FILE")"
        THROUGHPUTS_GBPS+=("$GBPS")
        RETRANSMITS+=("$RETX")
    else
        warn "  Run ${run}: FAILED after ${RETRY_MAX} retries — skipping"
        (( FAILED_RUNS++ ))
    fi
done

# ── Summary statistics ────────────────────────────────────────────────────────
ui_blank
ui_rule "TCP Throughput Summary (${CNI_LABEL})"

TOTAL_RUNS="${#THROUGHPUTS_GBPS[@]}"
if (( TOTAL_RUNS > 0 )); then
    python3 - "${THROUGHPUTS_GBPS[@]}" "${RETRANSMITS[@]}" "$TOTAL_RUNS" << 'PYEOF'
import sys, statistics
n = int(sys.argv[-1])
vals = [float(x) for x in sys.argv[1:n+1]]
retx = [int(x) for x in sys.argv[n+1:-1]]
print(f"  Throughput (Gbps):  mean={statistics.mean(vals):.4f}  "
      f"stdev={statistics.stdev(vals) if len(vals)>1 else 0:.4f}  "
      f"min={min(vals):.4f}  max={max(vals):.4f}")
print(f"  Retransmits:        total={sum(retx)}  mean/run={statistics.mean(retx):.1f}")
PYEOF
fi

if (( FAILED_RUNS > 0 )); then
    warn "${FAILED_RUNS} run(s) failed — result set is incomplete"
fi

ok "Results in: ${RESULTS_DIR}/${CNI_LABEL}_tcp_run*.json"
ui_blank
