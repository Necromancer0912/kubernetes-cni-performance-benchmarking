#!/bin/bash
# =============================================================================
# G_2_collect_overhead.sh — CNI Daemon CPU & Memory Overhead Collector
# Group 2 | Part 3.5
#
# Usage:
#   bash G_2_collect_overhead.sh <cni_label> &
#   PID=$!; ... run benchmarks ...; kill $PID
#
# Or with explicit stop signal:
#   bash G_2_collect_overhead.sh <cni_label> --duration 600
#   (auto-stops after 600 seconds)
#
# Output:
#   results/overhead/<cni_label>_overhead.csv
#   results/overhead/<cni_label>_overhead_summary.json
#
# What it measures:
#   Every 10 seconds, samples kubelet stats (via kubectl proxy API) for CNI
#   daemon pods (cilium-*, calico-node-*, kube-flannel-ds-*) across all nodes.
#   Logs: timestamp, phase(idle|loaded), pod, container, node, cpu_m, mem_mib
#
#   "idle" phase: first 60s of collection (before benchmarks start)
#   "loaded" phase: all subsequent samples (during active iPerf3 traffic)
#
#   Primary: kubectl get --raw /api/v1/nodes/<node>/proxy/stats/summary
#   (works without metrics-server; uses kubelet built-in stats endpoint)
# =============================================================================

set -euo pipefail

# ── Colour & logging ──────────────────────────────────────────────────────────
_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); C=$(_c "1;34"); G=$(_c "0;32"); Y=$(_c "0;33"); X=$(_c "0")

ts()   { date '+%H:%M:%S'; }
log()  { echo -e "${C}${B}[$(ts)] $*${X}" >&2; }
warn() { echo -e "${Y}  ⚠ $*${X}" >&2; }

# ── Parse arguments ───────────────────────────────────────────────────────────
[[ $# -lt 1 ]] && { echo "Usage: $0 <cni_label> [--interval S] [--duration S] [--idle-window S]" >&2; exit 1; }

CNI_LABEL="$1"; shift

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
CONFIG_FILE="${GRS_CLUSTER_CONF:-$PROJECT_ROOT/G_2_cluster.conf}"
[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"

INTERVAL="${BENCH_OVERHEAD_INTERVAL:-5}"          # sampling interval — 5s gives better resolution on 30s UDP runs
DURATION=0          # 0 = run until SIGTERM/SIGINT
IDLE_WINDOW="${BENCH_OVERHEAD_IDLE_WINDOW:-90}"      # first 90s classified as "idle" (was 60s; bench startup takes ~60s)

while [[ $# -gt 0 ]]; do
    case "$1" in
        --interval)    INTERVAL="$2";    shift 2 ;;
        --duration)    DURATION="$2";    shift 2 ;;
        --idle-window) IDLE_WINDOW="$2"; shift 2 ;;
        *) warn "Unknown flag: $1"; shift ;;
    esac
done

[[ "$INTERVAL" =~ ^[0-9]+$ ]]    || { echo "--interval must be a positive integer" >&2; exit 1; }
[[ "$DURATION" =~ ^[0-9]+$ ]]    || { echo "--duration must be a non-negative integer" >&2; exit 1; }
[[ "$IDLE_WINDOW" =~ ^[0-9]+$ ]] || { echo "--idle-window must be a non-negative integer" >&2; exit 1; }
(( INTERVAL > 0 )) || { echo "--interval must be > 0" >&2; exit 1; }

# ── Paths ─────────────────────────────────────────────────────────────────────
RESULTS_DIR="$PROJECT_ROOT/results/overhead"
mkdir -p "$RESULTS_DIR"

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
export KUBECONFIG

CSV_FILE="${RESULTS_DIR}/${CNI_LABEL}_overhead.csv"
SUMMARY_FILE="${RESULTS_DIR}/${CNI_LABEL}_overhead_summary.json"

# CNI keyword (strip _bgp / _vxlan suffix): cilium | calico | flannel
CNI_KW="${CNI_LABEL%%_*}"

TMP_BASE="/tmp/_overhead_${CNI_LABEL}_$$"
SAMPLE_HELPER="${TMP_BASE}_sample.py"
SUMMARY_HELPER="${TMP_BASE}_summary.py"

# ── Write Python helpers to /tmp ───────────────────────────────────────────────
cat > "$SAMPLE_HELPER" << 'PYEOF'
#!/usr/bin/env python3
"""Sample CNI pod metrics from all nodes via kubelet proxy stats API."""
import json, sys, subprocess

cni_kw   = sys.argv[1]
ts_str   = sys.argv[2]
epoch    = sys.argv[3]
phase    = sys.argv[4]
csv_path = sys.argv[5]

res = subprocess.run(
    ['kubectl', 'get', 'nodes', '-o', 'json'],
    capture_output=True, text=True, timeout=15
)
if res.returncode != 0 or not res.stdout.strip():
    sys.exit(0)

try:
    nodes = json.loads(res.stdout)['items']
except (json.JSONDecodeError, KeyError):
    sys.exit(0)

rows = []
for node in nodes:
    node_name = node['metadata']['name']
    r = subprocess.run(
        ['kubectl', 'get', '--raw',
         '/api/v1/nodes/' + node_name + '/proxy/stats/summary'],
        capture_output=True, text=True, timeout=10
    )
    if r.returncode != 0 or not r.stdout.strip():
        continue
    try:
        summary = json.loads(r.stdout)
    except json.JSONDecodeError:
        continue

    for pod in summary.get('pods', []):
        ref = pod.get('podRef', {})
        pod_ns = ref.get('namespace', '')
        if pod_ns not in ('kube-system', 'kube-flannel', 'calico-system', 'tigera-operator'):
            continue
        pod_name = ref.get('name', '')
        if cni_kw.lower() not in pod_name.lower():
            continue
        for c in pod.get('containers', []):
            cpu_nc  = c.get('cpu', {}).get('usageNanoCores') or 0
            mem_b   = c.get('memory', {}).get('workingSetBytes') or 0
            cpu_m   = round(cpu_nc / 1_000_000, 2)
            mem_mib = round(mem_b  / 1_048_576, 2)
            rows.append(
                f"{ts_str},{epoch},{phase},{node_name},{pod_name},{c['name']},{cpu_m},{mem_mib}"
            )

with open(csv_path, 'a') as f:
    for row in rows:
        print(row, file=f)
print(f"sampled {len(rows)} row(s) [{cni_kw}]", file=sys.stderr)
PYEOF

cat > "$SUMMARY_HELPER" << 'PYEOF'
#!/usr/bin/env python3
import json, csv, sys, statistics
from collections import defaultdict

rows_by_phase = defaultdict(list)
with open(sys.argv[1]) as f:
    for row in csv.DictReader(f):
        try:
            rows_by_phase[row['phase']].append({
                'cpu_m':   float(row['cpu_m']),
                'mem_mib': float(row['mem_mib']),
            })
        except (ValueError, KeyError):
            pass

summary = {}
for phase, rows in rows_by_phase.items():
    cv = [r['cpu_m']   for r in rows]
    mv = [r['mem_mib'] for r in rows]
    summary[phase] = {
        'samples': len(rows),
        'cpu_m':   {'mean': statistics.mean(cv)  if cv else 0,
                    'stdev': statistics.stdev(cv) if len(cv)>1 else 0,
                    'max':   max(cv) if cv else 0},
        'mem_mib': {'mean': statistics.mean(mv)  if mv else 0,
                    'stdev': statistics.stdev(mv) if len(mv)>1 else 0,
                    'max':   max(mv) if mv else 0},
    }

with open(sys.argv[2], 'w') as f:
    json.dump(summary, f, indent=2)
print(json.dumps(summary, indent=2), file=sys.stderr)
PYEOF

chmod +x "$SAMPLE_HELPER" "$SUMMARY_HELPER"

# ── Cleanup + summary on exit ─────────────────────────────────────────────────
SAMPLES=0
START_TS=$(date +%s)

cleanup() {
    log "Overhead collector stopping (${CNI_LABEL}) — ${SAMPLES} samples"
    python3 "$SUMMARY_HELPER" "$CSV_FILE" "$SUMMARY_FILE" 2>&1 | head -30 >&2 || true
    log "Summary written to ${SUMMARY_FILE}"
    rm -f "$SAMPLE_HELPER" "$SUMMARY_HELPER"
}
trap cleanup EXIT
trap 'exit 0' SIGTERM SIGINT

# ── Write CSV header ──────────────────────────────────────────────────────────
echo "timestamp,epoch,phase,node,pod,container,cpu_m,mem_mib" > "$CSV_FILE"

log "Starting overhead collector: CNI=${CNI_LABEL} keyword=${CNI_KW}"
log "Output: ${CSV_FILE}"
log "Interval: ${INTERVAL}s | Idle window: ${IDLE_WINDOW}s | Duration: ${DURATION}s (0=forever)"

LAST_PROGRESS_LOG=0

# Detect metrics-server
METRICS_OK=false
if kubectl top pods -A --no-headers &>/dev/null 2>&1; then
    METRICS_OK=true
    log "Backend: kubectl top (metrics-server available)"
else
    warn "metrics-server unavailable — using kubelet proxy stats API"
fi

# CNI label selector (for kubectl top path)
case "$CNI_KW" in
    flannel)  SELECTOR="k8s-app=flannel"; CNI_NS="kube-flannel" ;;   # Upstream flannel DaemonSet labels: k8s-app=flannel
    calico)   SELECTOR="";               CNI_NS="calico-system" ;;   # operator installs in calico-system; no label filter needed
    cilium)   SELECTOR="k8s-app=cilium"; CNI_NS="kube-system" ;;
    *)        SELECTOR="k8s-app=${CNI_KW}"; CNI_NS="kube-system" ;;
esac

# ── Main sampling loop ────────────────────────────────────────────────────────
while true; do
    LOOP_START=$(date +%s)
    ELAPSED=$(( LOOP_START - START_TS ))
    PHASE="idle"
    (( ELAPSED >= IDLE_WINDOW )) && PHASE="loaded"
    TSSTR=$(date '+%Y-%m-%dT%H:%M:%S')

    if $METRICS_OK; then
        # ── kubectl top (metrics-server) ───────────────────────────────────
        _TOP_ARGS=( top pods -n "$CNI_NS" --no-headers --containers=true )
        [[ -n "$SELECTOR" ]] && _TOP_ARGS+=( -l "$SELECTOR" )
        kubectl "${_TOP_ARGS[@]}" 2>/dev/null | \
        while read -r POD_NAME CONTAINER_NAME CPU_STR MEM_STR; do
            [[ -z "$POD_NAME" ]] && continue
            if [[ "$CPU_STR" == *m ]]; then CPU_M="${CPU_STR%m}"
            else CPU_M=$(( CPU_STR * 1000 )); fi
            if [[ "$MEM_STR" == *Gi ]]; then
                MEM_MIB=$(awk "BEGIN{printf \"%.0f\", ${MEM_STR%Gi}*1024}")
            elif [[ "$MEM_STR" == *Mi ]]; then MEM_MIB="${MEM_STR%Mi}"
            elif [[ "$MEM_STR" == *Ki ]]; then
                MEM_MIB=$(awk "BEGIN{printf \"%.2f\", ${MEM_STR%Ki}/1024}")
            else MEM_MIB="$MEM_STR"; fi
            NODE=$(kubectl get pod "$POD_NAME" -n "$CNI_NS" \
                -o jsonpath='{.spec.nodeName}' 2>/dev/null || echo "unknown")
            echo "${TSSTR},${LOOP_START},${PHASE},${NODE},${POD_NAME},${CONTAINER_NAME},${CPU_M},${MEM_MIB}" >> "$CSV_FILE"
        done
    else
        # ── Kubelet proxy stats API fallback ──────────────────────────────
        python3 "$SAMPLE_HELPER" \
            "$CNI_KW" "$TSSTR" "$LOOP_START" "$PHASE" "$CSV_FILE" 2>&1 >&2 || true
    fi

    if (( ELAPSED - LAST_PROGRESS_LOG >= 60 )); then
        log "[${PHASE}] elapsed=${ELAPSED}s samples=${SAMPLES}"
        LAST_PROGRESS_LOG=$ELAPSED
    fi

    (( SAMPLES++ )) || true

    if (( DURATION > 0 && ELAPSED >= DURATION )); then
        log "Max duration (${DURATION}s) reached."
        break
    fi

    sleep "$INTERVAL"
done

log "Overhead collector done. Total time: $(( $(date +%s) - START_TS ))s"
