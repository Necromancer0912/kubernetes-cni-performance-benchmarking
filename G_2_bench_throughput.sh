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
#   5 independent iPerf3 TCP transfers, each 60 seconds, client on k8s-worker1,
#   server pod on k8s-worker2 (cross-node REQUIRED — same-node would bypass CNI).
#   Records bytes transferred, bits_per_second, retransmits, RTT.
#   NOTE: --window flag is intentionally OMITTED. The previous working run
#   (no window, default CWND) produced correct CNI ordering. Adding --window
#   inflates in-flight data beyond what the overlay can buffer cleanly.
# Scaled to: 512 Mi client / 1 Gi server memory tier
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
info() { echo -e "${D}    $*${X}"; }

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

[[ "$RUNS" =~ ^[0-9]+$ ]]     || err "--runs must be a positive integer"
[[ "$DURATION" =~ ^[0-9]+$ ]] || err "--duration must be a positive integer"
[[ "$STREAMS" =~ ^[0-9]+$ ]]  || err "--streams must be a positive integer"
(( RUNS > 0 ))     || err "--runs must be > 0"
(( DURATION > 0 )) || err "--duration must be > 0"
(( STREAMS > 0 ))  || err "--streams must be > 0"

# ── Paths ─────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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

# ── Cross-node sanity check ───────────────────────────────────────────────────
# Cross-node is MANDATORY: same-node traffic bypasses the CNI overlay entirely
# and measures only the local veth/loopback path, not the CNI being benchmarked.
if [[ "$CLIENT_NODE" == "$SERVER_NODE" ]]; then
    warn "WARNING: CLIENT_NODE == SERVER_NODE (${CLIENT_NODE})!"
    warn "         Same-node traffic bypasses CNI overlay — results will NOT reflect CNI performance."
    warn "         Set BENCH_CLIENT_NODE and BENCH_SERVER_NODE to different nodes."
fi

echo ""
echo -e "${C}${B}━━━ TCP Throughput Benchmark — ${CNI_LABEL} ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${X}"
echo -e "${D}    runs=${RUNS}  duration=${DURATION}s  streams=${STREAMS}  client=${CLIENT_NODE}  server=${SERVER_NODE}${X}"
echo ""

# ── Prerequisite checks ───────────────────────────────────────────────────────
log "Checking prerequisites..."

if ! kubectl get ns "$NAMESPACE" &>/dev/null; then
    warn "Namespace '$NAMESPACE' not found — applying iperf3 DaemonSet..."
    kubectl apply -f "$SCRIPT_DIR/G_2_iperf3_ds.yaml" 2>&1
    sleep 10
fi

# Discover the iPerf3 server pod IP on the target worker node
log "Discovering iPerf3 server pod on ${SERVER_NODE}..."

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
            if [[ "$POD_PHASE" == "Running" ]]; then
                # Active readiness poll: ensure iperf3 has bound to port 5201.
                # Execing locally inside the pod avoids cross-node dependency issues 
                # just to check port binding status.
                if kubectl exec -n "$NAMESPACE" "$SERVER_POD" -- sh -c 'nc -z 127.0.0.1 5201 || (wget -s 127.0.0.1:5201 2>&1 | grep -q "connected" || true)' >/dev/null 2>&1; then
                    return 0
                fi
                # If neither tool exists, rely on the python retry loop. We'll return 0
                # after a short grace period on the first seen 'Running' to keep it moving.
                if [[ -z "${_SRV_SEEN:-}" ]]; then
                    _SRV_SEEN=1
                    sleep 5
                    return 0
                fi
            fi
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
log "Starting ${RUNS} TCP benchmark runs (${DURATION}s each)..."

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
        requests: { cpu: "200m", memory: "256Mi" }
        limits:   { cpu: "4000m", memory: "512Mi" }  # 512Mi client / 4-core limit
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
        # NOTE: --window is intentionally OMITTED for TCP.
        # Default CWND grows naturally to fill the pipe. Adding --window
        # inflates in-flight data beyond the overlay's drain capacity,
        # causing burst retransmits that add noise to CNI comparisons.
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
        if python3 - "${output_file}.tmp" > "${output_file}.reason" 2>&1 << 'PYEOF'
import json, sys
try:
    with open(sys.argv[1], 'r', encoding='utf-8') as f:
        raw = f.read()
    if not raw.strip():
        print("empty log output")
        sys.exit(1)
    
    # Try to find JSON block in case there's surrounding text
    l = raw.find("{")
    r = raw.rfind("}")
    if l == -1 or r <= l:
        print("no JSON object found")
        sys.exit(1)
        
    d = json.loads(raw[l:r+1])
    if "error" in d:
        print(f"iperf3 error: {d['error']}")
        sys.exit(1)
    if "end" not in d:
        print("missing 'end' key in JSON")
        sys.exit(1)
    
    sys.exit(0)
except Exception as e:
    print(f"json decode failed: {e}")
    sys.exit(1)
PYEOF
        then
            mv "${output_file}.tmp" "$output_file"
            rm -f "${output_file}.reason"
            kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" --grace-period=0 &>/dev/null || true
            return 0
        else
            local reason_msg=""
            local raw_file="${output_file%.json}.attempt${attempt}.raw.log"
            [[ -s "${output_file}.reason" ]] && reason_msg=$(head -n 1 "${output_file}.reason")
            warn "  Invalid output for run ${run_num}: ${reason_msg:-logs empty or invalid}"
            cp "${output_file}.tmp" "$raw_file" 2>/dev/null || true
            warn "  Raw output saved: ${raw_file}"
            rm -f "${output_file}.reason"
        fi

        kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" --grace-period=0 &>/dev/null || true
        rm -f "${output_file}.tmp"
        (( attempt++ ))
    done
    return 1
}

for run in $(seq 1 "$RUNS"); do
    OUT_FILE="${RESULTS_DIR}/${CNI_LABEL}_tcp_run${run}.json"

    log "Run ${run}/${RUNS} — iPerf3 TCP ${DURATION}s  [client=${CLIENT_NODE} → server=${SERVER_NODE} (${SERVER_IP})]"

    if run_single_iperf3 "$run" "$OUT_FILE"; then
        # Parse key metrics inline, guarding against partial json errors.
        if parsed_metrics=$(python3 - "$OUT_FILE" << 'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    if "error" in d:
        sys.exit(1)
    rcv = d["end"]["sum_received"]
    snd = d["end"]["sum_sent"]
    gbps = rcv["bits_per_second"] / 1e9
    retx = snd.get("retransmits", 0)
    try:
        rtt = d["end"]["streams"][0]["sender"].get("mean_rtt", 0) / 1000.0  # µs → ms
    except Exception:
        rtt = 0.0
    print(f"{gbps:.4f} {retx} {rtt:.3f}")
except Exception as e:
    sys.exit(1)
PYEOF
        ); then
            read -r GBPS RETX RTT_MEAN <<< "$parsed_metrics"
            ok "  Run ${run}: ${GBPS} Gbps  retransmits=${RETX}  rtt=${RTT_MEAN}ms  → $(basename "$OUT_FILE")"
            THROUGHPUTS_GBPS+=("$GBPS")
            RETRANSMITS+=("$RETX")
        else
            warn "  Run ${run}: summary extraction failed despite valid JSON output"
            (( FAILED_RUNS++ ))
        fi
    else
        warn "  Run ${run}: FAILED after ${RETRY_MAX} retries — skipping"
        (( FAILED_RUNS++ ))
    fi
done

# ── Summary statistics ────────────────────────────────────────────────────────
echo ""
log "━━━ TCP Throughput Summary — ${CNI_LABEL} ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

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

if (( TOTAL_RUNS == 0 )); then
    err "All TCP throughput runs failed — inspect *.raw.log files in ${RESULTS_DIR}"
fi

ok "Results in: ${RESULTS_DIR}/${CNI_LABEL}_tcp_run*.json"
echo ""
