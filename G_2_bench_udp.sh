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
#   bash G_2_bench_udp.sh flannel --runs 3 --duration 30 --bandwidth 50M
#   bash G_2_bench_udp.sh flannel --runs 3 --duration 30 --bandwidth 50M --length 1200
#   bash G_2_bench_udp.sh calico_bgp --bandwidth 500M
#
# Output:
#   results/udp/<cni_label>_udp_run{1..N}.json
#
# What it measures:
#   3 independent iPerf3 UDP tests at a Wi-Fi-safe target bandwidth (default 50M),
#   each 30s long. This emphasizes usable throughput and packet loss rather than
#   saturating a theoretical 1GbE path on a wireless lab.
#   Records: bits_per_second, lost_packets, lost_percent, packets.
#
# Pod tier: 512 Mi client / 1 Gi server — scaled from the old 128Mi/128Mi tier
# Scaled to: 512 Mi client / 1 Gi server memory tier
# =============================================================================

set -euo pipefail

# ── Colour & logging ──────────────────────────────────────────────────────────
_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); C=$(_c "1;34"); G=$(_c "0;32"); R=$(_c "0;31"); Y=$(_c "0;33"); X=$(_c "0")

ts()   { date '+%H:%M:%S'; }
log()  { echo -e "${C}${B}[$(ts)] ==> $*${X}"; }
ok()   { echo -e "${G}  ✔ $*${X}"; }
warn() { echo -e "${Y}  ⚠ $*${X}"; }
err()  { echo -e "${R}  ✘ $*${X}" >&2; exit 1; }

# ── Parse arguments ───────────────────────────────────────────────────────────
[[ $# -lt 1 ]] && err "Usage: $0 <cni_label> [--runs N] [--duration S] [--bandwidth BPS] [--length BYTES]"

CNI_LABEL="$1"; shift

RUNS=3
DURATION=30
BANDWIDTH="50M"    # UDP target bandwidth scaled to the actual cluster network capacity.
                   #
                   # Environment: nodes are connected over Wi-Fi (wlp0s20f3), NOT wired GbE.
                   # Observed pod-to-pod TCP ceiling:  ~30-60 Mbps (5s iperf3).
                   # Effective UDP ceiling (no congestion ctrl): approximately the same.
                   #
                   # Operating-point rationale:
                   #   - 50M = ~80% of the ~60 Mbps Wi-Fi ceiling → exposes CNI loss without flood
                   #   - VXLAN encap (50 B/pkt overhead) at 50M is measurable
                   #   - 800M (old wired setting) caused 98%+ packet loss on Wi-Fi — unusable
                   #
                   # Override if your cluster has a wired 1 GbE link:
                   #   bash G_2_bench_udp.sh <cni> --bandwidth 800M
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

[[ "$RUNS" =~ ^[0-9]+$ ]]     || err "--runs must be a positive integer"
[[ "$DURATION" =~ ^[0-9]+$ ]] || err "--duration must be a positive integer"
[[ "$BANDWIDTH" =~ ^[0-9]+([kKmMgG])?$ ]] || err "--bandwidth must look like 50M, 800M, 1G or raw bps"
(( RUNS > 0 ))     || err "--runs must be > 0"
(( DURATION > 0 )) || err "--duration must be > 0"

# ── Paths ─────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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

# ── Cross-node sanity check ───────────────────────────────────────────────────
# UDP loss measurements only make sense cross-node: same-node UDP goes via
# loopback/veth with no VXLAN encap, giving misleading 0% loss for all CNIs.
if [[ "$CLIENT_NODE" == "$SERVER_NODE" ]]; then
    warn "WARNING: CLIENT_NODE == SERVER_NODE (${CLIENT_NODE})!"
    warn "         Same-node UDP bypasses CNI VXLAN encap — packet loss will be artificially 0%."
    warn "         Set BENCH_CLIENT_NODE and BENCH_SERVER_NODE to different nodes."
fi

# ── MTU-aware starting payload ───────────────────────────────────────────────
# VXLAN CNIs (flannel, calico_vxlan) encapsulate with 50-byte overhead,
# reducing effective pod MTU to ~1450. The 1460-byte attempt always fails.
# Start the auto-fallback sequence at 1350 to skip the wasted pod spin-up.
if [[ -z "$UDP_LENGTH" && "$CNI_LABEL" =~ ^(flannel|calico_vxlan) ]]; then
    AUTO_START_IDX=1   # skip 1460, begin at 1350
else
    AUTO_START_IDX=0   # default: start at 1460
fi

echo ""
echo -e "${C}${B}━━━ UDP Benchmark — ${CNI_LABEL} ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${X}"
if [[ -n "$UDP_LENGTH" ]]; then
    echo -e "\033[2m    runs=${RUNS}  duration=${DURATION}s  target=${BANDWIDTH}  length=${UDP_LENGTH}B  client=${CLIENT_NODE}  server=${SERVER_NODE}${X}"
elif (( AUTO_START_IDX == 1 )); then
    echo -e "\033[2m    runs=${RUNS}  duration=${DURATION}s  target=${BANDWIDTH}  length=auto(1350->1200, VXLAN-aware)  client=${CLIENT_NODE}  server=${SERVER_NODE}${X}"
else
    echo -e "\033[2m    runs=${RUNS}  duration=${DURATION}s  target=${BANDWIDTH}  length=auto(1460->1350->1200)  client=${CLIENT_NODE}  server=${SERVER_NODE}${X}"
fi
echo ""

# ── Prerequisite checks ───────────────────────────────────────────────────────
log "Checking prerequisites..."

if ! kubectl get ns "$NAMESPACE" &>/dev/null; then
    warn "Namespace '$NAMESPACE' not found — applying iperf3 DaemonSet..."
    kubectl apply -f "$SCRIPT_DIR/G_2_iperf3_ds.yaml" 2>&1
    sleep 10
fi

log "Discovering iPerf3 server pod on ${SERVER_NODE}..."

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
        if [[ "$PHASE" == "Running" ]]; then
            if kubectl exec -n "$NAMESPACE" "$SERVER_POD" -- sh -c 'nc -z 127.0.0.1 5201 || (wget -s 127.0.0.1:5201 2>&1 | grep -q "connected" || true)' >/dev/null 2>&1; then
                break
            fi
            if [[ -z "${_SRV_SEEN:-}" ]]; then
                _SRV_SEEN=1
                sleep 5
                break
            fi
        fi
    fi
    echo -n "."; sleep 5
done
echo ""
[[ -z "$SERVER_IP" ]] && err "Could not discover server pod IP on ${SERVER_NODE}"
ok "Server pod: ${SERVER_POD}  IP: ${SERVER_IP}"

# ── Benchmark loop ────────────────────────────────────────────────────────────
log "Starting ${RUNS} UDP benchmark runs (${DURATION}s × ${BANDWIDTH} target)..."
echo ""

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
        requests: { cpu: "400m", memory: "256Mi" }
        limits:   { cpu: "4000m", memory: "512Mi" }  # 512Mi client / 4-core limit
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
        # NOTE: --window is intentionally OMITTED for UDP.
        # UDP has no flow control: a large socket send buffer causes iPerf3 to
        # burst ABOVE the target bandwidth in microsecond intervals, overflowing
        # the server NIC RX ring before any CNI can drain it -> 86%+ loss.
        # The bandwidth (-b) flag alone is sufficient rate control for UDP.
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
        log "Run ${run}/${RUNS} — iPerf3 UDP ${DURATION}s @ ${BANDWIDTH} len=${UDP_LENGTH}B  [${CLIENT_NODE} → ${SERVER_IP}]"
    else
        log "Run ${run}/${RUNS} — iPerf3 UDP ${DURATION}s @ ${BANDWIDTH} len=auto  [${CLIENT_NODE} → ${SERVER_IP}]"
    fi

    if run_single_udp "$run" "$OUT_FILE"; then
        if parsed_metrics=$(python3 - "$OUT_FILE" << 'PYEOF'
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
    ); then
            read -r GBPS LOST_PCT LOST_PKT TOTAL_PKT <<< "$parsed_metrics"
            ok "  Run ${run}: ${GBPS} Gbps  lost=${LOST_PCT}%  (${LOST_PKT}/${TOTAL_PKT} pkts)"
            UDP_GBPS+=("$GBPS")
            LOSS_PCTS+=("$LOST_PCT")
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
log "━━━ UDP Summary — ${CNI_LABEL} ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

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
echo ""
