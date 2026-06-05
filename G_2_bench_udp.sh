#!/bin/bash
# =============================================================================
# G_2_bench_udp.sh — UDP Throughput + Packet Loss Benchmark (cross-node)
# Group 2 | Part 3.4
#
# Usage:
#   bash G_2_bench_udp.sh <cni_label>
#   bash G_2_bench_udp.sh <cni_label> [--runs N] [--duration S] [--bandwidth BPS] [--length BYTES]
#
# Examples:
#   bash G_2_bench_udp.sh cilium
#   bash G_2_bench_udp.sh flannel --runs 3 --duration 30 --bandwidth 100M
#   bash G_2_bench_udp.sh flannel --runs 3 --duration 30 --bandwidth 100M --length 1200
#   bash G_2_bench_udp.sh calico_bgp --bandwidth 500M
#
# Output:
#   results/udp/<cni_label>_udp_run{1..N}.json
#
# What it measures:
#   3 independent iPerf3 UDP tests by default, each 30s long at configurable
#   target bandwidth (default 100M).
#   Near-line-rate UDP exposes CNI packet loss differences due to kernel
#   processing overhead (VXLAN encapsulation, iptables, eBPF hooks).
#   Records: bits_per_second, lost_packets, lost_percent, packets.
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

# ── Parse arguments ───────────────────────────────────────────────────────────
[[ $# -lt 1 ]] && err "Usage: $0 <cni_label> [--runs N] [--duration S] [--bandwidth BPS] [--length BYTES]"

CNI_LABEL="$1"; shift

RUNS=3
DURATION=30
DEFAULT_BANDWIDTH="100M"
BANDWIDTH="$DEFAULT_BANDWIDTH"
RETRY_MAX=2
UDP_LENGTH=""      # UDP payload bytes; empty = auto fallback (1460 -> 1350 -> 1200)

while [[ $# -gt 0 ]]; do
    case "$1" in
        --runs)      RUNS="$2";      shift 2 ;;
        --duration)  DURATION="$2";  shift 2 ;;
        --bandwidth) BANDWIDTH="$2"; shift 2 ;;
        --length)    UDP_LENGTH="$2"; shift 2 ;;
        *) warn "Unknown flag: $1"; shift ;;
    esac
done

if [[ -n "$UDP_LENGTH" && ! "$UDP_LENGTH" =~ ^[0-9]+$ ]]; then
    err "--length must be a positive integer (bytes)"
fi

# ── Paths ─────────────────────────────────────────────────────────────────────
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
RESULTS_DIR="$PROJECT_ROOT/results/udp"
mkdir -p "$RESULTS_DIR"

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
export KUBECONFIG

NAMESPACE="benchmark"
readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
read -r -a BENCH_WORKERS <<< "$K8S_WORKERS"
CLIENT_NODE="${BENCH_CLIENT_NODE:-${BENCH_WORKERS[0]:-k8s-worker1}}"
SERVER_NODE="${BENCH_SERVER_NODE:-${BENCH_WORKERS[1]:-${BENCH_WORKERS[0]:-k8s-worker2}}}"
IPERF3_PORT=5201
RUN_ID="$(date +%s)"

# ── MTU-aware starting payload ───────────────────────────────────────────────
# VXLAN CNIs (flannel, calico_vxlan) encapsulate with 50-byte overhead,
# reducing effective pod MTU to ~1450. The 1460-byte attempt always fails.
# Start the auto-fallback sequence at 1350 to skip the wasted pod spin-up.
if [[ -z "$UDP_LENGTH" && "$CNI_LABEL" =~ ^(flannel|calico_vxlan) ]]; then
    AUTO_START_IDX=1   # skip 1460, begin at 1350
else
    AUTO_START_IDX=0   # default: start at 1460
fi

ui_blank
ui_header "UDP Benchmark" "CNI=${CNI_LABEL}"
ui_kv "Runs" "$RUNS"
ui_kv "Duration" "${DURATION}s"
ui_kv "Bandwidth" "$BANDWIDTH"
if [[ -n "$UDP_LENGTH" ]]; then
    ui_kv "UDP length" "${UDP_LENGTH}B"
elif (( AUTO_START_IDX == 1 )); then
    ui_kv "UDP length" "auto (1350 -> 1200, VXLAN-aware)"
else
    ui_kv "UDP length" "auto (1460 -> 1350 -> 1200)"
fi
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

log "Discovering iPerf3 server pod on ${SERVER_NODE}"

SERVER_IP=""; SERVER_POD=""
for _i in $(seq 1 24); do
    SERVER_POD=$(kubectl get pods -n "$NAMESPACE" -l app=iperf3-server \
        --field-selector "spec.nodeName=${SERVER_NODE}" \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    SERVER_IP=$(kubectl get pods -n "$NAMESPACE" -l app=iperf3-server \
        --field-selector "spec.nodeName=${SERVER_NODE}" \
        -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)
    if [[ -n "$SERVER_IP" && -n "$SERVER_POD" ]]; then
        PHASE=$(kubectl get pod "$SERVER_POD" -n "$NAMESPACE" \
            -o jsonpath='{.status.phase}' 2>/dev/null || true)
        [[ "$PHASE" == "Running" ]] && break
    fi
    echo -n "."; sleep 5
done
echo ""
[[ -z "$SERVER_IP" ]] && err "Could not discover server pod IP on ${SERVER_NODE}"
ok "Server pod: ${SERVER_POD}  IP: ${SERVER_IP}"

# ── Benchmark loop ────────────────────────────────────────────────────────────
log "Starting ${RUNS} UDP benchmark runs (duration=${DURATION}s, target=${BANDWIDTH})"
ui_blank

declare -a UDP_GBPS=()
declare -a LOSS_PCTS=()
FAILED_RUNS=0

run_single_udp() {
    local run_num="$1"
    local output_file="$2"
    local attempt=0
    local -a auto_lengths=(1460 1350 1200)
    local len_index=${AUTO_START_IDX:-0}   # VXLAN CNIs skip 1460
    local udp_len=""

    if [[ -n "$UDP_LENGTH" ]]; then
        udp_len="$UDP_LENGTH"
    else
        udp_len="${auto_lengths[$len_index]}"
    fi

    while (( attempt <= RETRY_MAX )); do
        (( attempt > 0 )) && { warn "  Run ${run_num} retry ${attempt}/${RETRY_MAX}..."; sleep 5; }

        CLIENT_POD="iperf3-udp-${CNI_LABEL//_/-}-r${run_num}-${RUN_ID}"

        kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" \
            --ignore-not-found --grace-period=0 &>/dev/null || true

        cat <<EOF | kubectl apply -f - &>/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: ${CLIENT_POD}
  namespace: ${NAMESPACE}
  labels:
    app: iperf3-udp-client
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
        requests: { cpu: "200m", memory: "32Mi" }
        limits:   { cpu: "2000m", memory: "128Mi" }
      command:
        - iperf3
        - "-c"
        - "${SERVER_IP}"
        - "-p"
        - "${IPERF3_PORT}"
        - "-u"
        - "-b"
        - "${BANDWIDTH}"
        - "-l"
        - "${udp_len}"
        - "-t"
        - "${DURATION}"
        - "--json"
EOF

        local deadline=$(( $(date +%s) + DURATION + 60 ))
        local phase=""
        while (( $(date +%s) < deadline )); do
            phase=$(kubectl get pod "$CLIENT_POD" -n "$NAMESPACE" \
                -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
            case "$phase" in
                Succeeded|Completed) break ;;
                Failed)    warn "  UDP pod exited Failed on run ${run_num}"; break ;;
                *) echo -n "."; sleep 3 ;;
            esac
        done
        echo ""

        if [[ "$phase" != "Succeeded" && "$phase" != "Completed" ]]; then
            kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" --grace-period=0 &>/dev/null || true
            (( attempt++ )); continue
        fi

        # Retrieve JSON from logs (iperf3 --json writes to stdout)
        sleep 2
        kubectl logs "$CLIENT_POD" -n "$NAMESPACE" 2>/dev/null > "${output_file}.tmp" || true
        if python3 - "${output_file}.tmp" "$output_file" > "${output_file}.reason" 2>&1 << 'PYEOF'
import json
import sys
from pathlib import Path

src = Path(sys.argv[1])
dst = Path(sys.argv[2])

raw = src.read_text(encoding="utf-8", errors="ignore")
if not raw.strip():
    print("empty log output")
    sys.exit(1)

def parse_payload(text: str):
    try:
        return json.loads(text)
    except Exception:
        pass
    l = text.find("{")
    r = text.rfind("}")
    if l == -1 or r == -1 or r <= l:
        raise ValueError("no JSON object found in pod logs")
    return json.loads(text[l:r+1])

try:
    d = parse_payload(raw)
except Exception as e:
    print(f"json decode failed: {e}")
    preview = " ".join(raw.strip().splitlines()[:2])
    if preview:
        print(f"log preview: {preview[:220]}")
    sys.exit(1)

if d.get("error"):
    print(f"iperf3 error: {d.get('error')}")
    sys.exit(1)

end = d.get("end", {})
sum_obj = end.get("sum") or end.get("sum_received") or end.get("sum_sent")
if not isinstance(sum_obj, dict) or "bits_per_second" not in sum_obj:
    print("missing UDP summary fields in JSON (expected end.sum*/bits_per_second)")
    print(f"available end keys: {sorted(end.keys()) if isinstance(end, dict) else 'none'}")
    sys.exit(1)

dst.write_text(json.dumps(d, indent=2), encoding="utf-8")
print("ok")
PYEOF
        then
            rm -f "${output_file}.reason" "${output_file}.tmp"
            kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" --grace-period=0 &>/dev/null || true
            return 0
        else
            local reason_file="${output_file}.reason"
            local raw_file="${output_file%.json}.attempt${attempt}.raw.log"
            cp "${output_file}.tmp" "$raw_file" 2>/dev/null || true
            local reason_msg=""
            if [[ -s "$reason_file" ]]; then
                reason_msg="$(head -n 1 "$reason_file")"
                warn "  JSON validation failed for UDP run ${run_num}: ${reason_msg}"
            else
                warn "  JSON validation failed for UDP run ${run_num}"
            fi
            warn "  Raw output saved: ${raw_file}"

            if [[ -z "$UDP_LENGTH" && "$reason_msg" == *"Message too long"* ]]; then
                if (( len_index + 1 < ${#auto_lengths[@]} )); then
                    ((len_index++))
                    udp_len="${auto_lengths[$len_index]}"
                    warn "  MTU-limited path detected — retrying with UDP payload ${udp_len} bytes"
                fi
            fi
        fi

        rm -f "${output_file}.tmp" "${output_file}.reason"
        kubectl delete pod "$CLIENT_POD" -n "$NAMESPACE" --grace-period=0 &>/dev/null || true
        (( attempt++ ))
    done
    return 1
}

for run in $(seq 1 "$RUNS"); do
    OUT_FILE="${RESULTS_DIR}/${CNI_LABEL}_udp_run${run}.json"

    if [[ -n "$UDP_LENGTH" ]]; then
        log "Run ${run}/${RUNS} | udp duration=${DURATION}s target=${BANDWIDTH} len=${UDP_LENGTH}B client=${CLIENT_NODE} server=${SERVER_IP}"
    else
        log "Run ${run}/${RUNS} | udp duration=${DURATION}s target=${BANDWIDTH} len=auto client=${CLIENT_NODE} server=${SERVER_IP}"
    fi

    if run_single_udp "$run" "$OUT_FILE"; then
        read -r GBPS LOST_PCT LOST_PKT TOTAL_PKT <<< "$(
            python3 - "$OUT_FILE" << 'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
s = d["end"].get("sum") or d["end"].get("sum_received") or d["end"].get("sum_sent") or {}
if "bits_per_second" not in s:
    raise SystemExit("missing UDP summary in iperf3 JSON")
gbps = s["bits_per_second"] / 1e9
lost_pct = s.get("lost_percent", 0)
lost_pkt = s.get("lost_packets", 0)
total = s.get("packets", 0)
print(f"{gbps:.4f} {lost_pct:.4f} {lost_pkt} {total}")
PYEOF
        )"
        ok "  Run ${run}: ${GBPS} Gbps  lost=${LOST_PCT}%  (${LOST_PKT}/${TOTAL_PKT} pkts)"
        UDP_GBPS+=("$GBPS")
        LOSS_PCTS+=("$LOST_PCT")
    else
        warn "  Run ${run}: FAILED after ${RETRY_MAX} retries — skipping"
        (( FAILED_RUNS++ ))
    fi
done

# ── Summary statistics ────────────────────────────────────────────────────────
ui_blank
ui_rule "UDP Summary (${CNI_LABEL})"

TOTAL_RUNS="${#UDP_GBPS[@]}"
if (( TOTAL_RUNS > 0 )); then
    python3 - "${UDP_GBPS[@]}" "${LOSS_PCTS[@]}" "$TOTAL_RUNS" << 'PYEOF'
import sys, statistics
n = int(sys.argv[-1])
gbps = [float(x) for x in sys.argv[1:n+1]]
loss = [float(x) for x in sys.argv[n+1:-1]]
print(f"  UDP Throughput (Gbps): mean={statistics.mean(gbps):.4f}  "
      f"stdev={statistics.stdev(gbps) if len(gbps)>1 else 0:.4f}  "
      f"min={min(gbps):.4f}  max={max(gbps):.4f}")
print(f"  Packet loss (%):       mean={statistics.mean(loss):.4f}  "
      f"max={max(loss):.4f}  min={min(loss):.4f}")
PYEOF
fi

(( FAILED_RUNS > 0 )) && warn "${FAILED_RUNS} run(s) failed"

if (( TOTAL_RUNS == 0 )); then
    err "All UDP runs failed — check *.raw.log files in ${RESULTS_DIR} for the exact iperf/kubectl error"
fi

ok "Results in: ${RESULTS_DIR}/${CNI_LABEL}_udp_run*.json"
ui_blank
