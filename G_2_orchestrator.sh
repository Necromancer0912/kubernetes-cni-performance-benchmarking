#!/bin/bash

set -euo pipefail

CNI="${1:-}"
MODE=""
SKIP_RESET=false
DRY_RUN=false
FROM_STEP=1
FROM_STEP_EXPLICIT=false
NO_HPA=false
UDP_BANDWIDTH=""
CILIUM_PROFILE=""
# Throughput-first default: skip latency unless explicitly requested.
SKIP_LATENCY=true
# Optional latency quick-profile defaults (kept minimal by design).
LATENCY_RUNS="${LATENCY_RUNS:-1}"
LATENCY_COUNT="${LATENCY_COUNT:-30}"

show_usage() {
    echo "Usage: bash G_2_orchestrator.sh <flannel|calico|cilium> [mode] [--flags]"
    echo "       modes: calico -> bgp|vxlan, cilium -> vxlan|ebpf"
    echo "       flags: --with-latency --skip-latency --skip-reset --no-hpa --dry-run --from-step=N"
    echo "              --bandwidth=22M | --bandwidth 22M (UDP benchmark target)"
    echo "              --cilium-profile=safe|ebpf-strict (cilium only)"
    echo "       note:  latency is skipped by default for throughput-focused runs"
    echo "       note:  --with-latency uses quick profile (runs=${LATENCY_RUNS}, count=${LATENCY_COUNT})"
    echo "       bash G_2_orchestrator.sh calico bgp --skip-reset"
    echo "       bash G_2_orchestrator.sh cilium ebpf --bandwidth 22M --from-step=1"
    echo "       bash G_2_orchestrator.sh cilium ebpf --cilium-profile ebpf-strict"
}

if [[ "${2:-}" =~ ^(bgp|vxlan|ebpf)$ ]]; then
    MODE="${2}"
    shift 2 2>/dev/null || shift "$#" 2>/dev/null || true
else
    shift 1 2>/dev/null || true
fi

UNKNOWN_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-reset)
            SKIP_RESET=true
            ;;
        --skip-latency)
            SKIP_LATENCY=true
            ;;
        --with-latency)
            SKIP_LATENCY=false
            ;;
        --dry-run)
            DRY_RUN=true
            ;;
        --no-hpa)
            NO_HPA=true
            ;;
        --from-step=*)
            FROM_STEP="${1#*=}"
            FROM_STEP_EXPLICIT=true
            ;;
        --from-step)
            [[ $# -ge 2 ]] || { echo "Missing value for --from-step"; show_usage; exit 1; }
            FROM_STEP="$2"
            FROM_STEP_EXPLICIT=true
            shift
            ;;
        --bandwidth=*)
            UDP_BANDWIDTH="${1#*=}"
            ;;
        --bandwidth|--udp-bandwidth)
            [[ $# -ge 2 ]] || { echo "Missing value for $1"; show_usage; exit 1; }
            UDP_BANDWIDTH="$2"
            shift
            ;;
        --udp-bandwidth=*)
            UDP_BANDWIDTH="${1#*=}"
            ;;
        --cilium-profile=*)
            CILIUM_PROFILE="${1#*=}"
            ;;
        --cilium-profile)
            [[ $# -ge 2 ]] || { echo "Missing value for --cilium-profile"; show_usage; exit 1; }
            CILIUM_PROFILE="$2"
            shift
            ;;
        --help|-h)
            show_usage
            exit 0
            ;;
        --*)
            UNKNOWN_ARGS+=("$1")
            ;;
        *)
            UNKNOWN_ARGS+=("$1")
            ;;
    esac
    shift
done

if (( ${#UNKNOWN_ARGS[@]} > 0 )); then
    echo "Unknown flag(s): ${UNKNOWN_ARGS[*]}"
    show_usage
    exit 1
fi

[[ "$FROM_STEP" =~ ^[0-9]+$ ]] || { echo "--from-step must be a positive integer"; exit 1; }
(( FROM_STEP >= 1 )) || { echo "--from-step must be >= 1"; exit 1; }

if [[ -n "$UDP_BANDWIDTH" && ! "$UDP_BANDWIDTH" =~ ^[0-9]+([kKmMgG])?$ ]]; then
    echo "--bandwidth must look like 22M, 800M, 1G or raw bps"
    exit 1
fi


if [[ -z "$CNI" || ! "$CNI" =~ ^(flannel|calico|cilium)$ ]]; then
    show_usage
    exit 1
fi

if [[ "$CNI" == "calico" ]]; then
    [[ "$MODE" =~ ^(bgp|vxlan)$ ]] || { echo "calico requires a mode: bgp or vxlan"; exit 1; }
elif [[ "$CNI" == "cilium" ]]; then
    [[ -z "$MODE" || "$MODE" =~ ^(vxlan|ebpf)$ ]] || { echo "cilium mode must be vxlan or ebpf"; exit 1; }
    if [[ -z "$CILIUM_PROFILE" ]]; then
        [[ "$MODE" == "ebpf" ]] && CILIUM_PROFILE="ebpf-strict" || CILIUM_PROFILE="safe"
    fi
    [[ "$CILIUM_PROFILE" =~ ^(safe|ebpf-strict)$ ]] || { echo "--cilium-profile must be safe or ebpf-strict"; exit 1; }
else
    [[ -n "$MODE" ]] && { echo "MODE is only supported for calico and cilium"; exit 1; }
    [[ -n "$CILIUM_PROFILE" ]] && { echo "--cilium-profile is only valid with cilium"; exit 1; }
fi

LABEL="${CNI}${MODE:+_${MODE}}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi

PART2="$PROJECT_ROOT"
PART3="$PROJECT_ROOT"
[[ -d "$PROJECT_ROOT/part2" ]] && PART2="$PROJECT_ROOT/part2"
[[ -d "$PROJECT_ROOT/part3" ]] && PART3="$PROJECT_ROOT/part3"

RESULTS_DIR="$PROJECT_ROOT/results"
LOGDIR="$RESULTS_DIR/logs"
STATE_DIR="$RESULTS_DIR/state"
SUMMARY_DIR="$RESULTS_DIR/summary"
mkdir -p "$LOGDIR" "$STATE_DIR" "$SUMMARY_DIR"

RUNLOG="$LOGDIR/${LABEL}_run_$(date +%Y%m%d_%H%M%S).log"
STATE_FILE="$STATE_DIR/${LABEL}_state.json"


_c()  { printf '\033[%sm' "$1"; }
BOLD=$(_c "1"); BLUE=$(_c "1;34"); GREEN=$(_c "0;32")
RED=$(_c "0;31"); YELLOW=$(_c "0;33"); CYAN=$(_c "0;36"); RESET=$(_c "0")

ts()   { date '+%H:%M:%S'; }
log()  { local m; m="[$(ts)] $*"; echo -e "${BLUE}${BOLD}$m${RESET}" | tee -a "$RUNLOG"; }
ok()   { echo -e "${GREEN}  ✔ $*${RESET}" | tee -a "$RUNLOG"; }
warn() { echo -e "${YELLOW}  ! $*${RESET}" | tee -a "$RUNLOG"; }
err()  { echo -e "${RED}  ✘ $*${RESET}" | tee -a "$RUNLOG"; exit 1; }
dryrun() { $DRY_RUN && { echo -e "${YELLOW}  [DRY-RUN] $*${RESET}"; return 0; }; return 1; }


declare -A STEP_TIMES
EXPERIMENT_START=$(date +%s)
CURRENT_STEP=""

begin_step() {
    CURRENT_STEP="$1"
    STEP_TIMES["${CURRENT_STEP}_start"]=$(date +%s)
    log "━━━ Step $CURRENT_STEP ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

end_step() {
    local step="${1:-$CURRENT_STEP}"
    local start="${STEP_TIMES["${step}_start"]:-$(date +%s)}"
    local elapsed=$(( $(date +%s) - start ))
    STEP_TIMES["${step}_elapsed"]=$elapsed
    ok "Step $step done in ${elapsed}s"
    save_state "$step"
}

fail_step() {
    local step="${1:-$CURRENT_STEP}"
    err "Step $step FAILED — run with --from-step=$step to retry"
}

save_state() {
    local completed_step="$1"
    cat > "$STATE_FILE" <<EOF
{
  "label": "$LABEL",
  "cni": "$CNI",
  "mode": "$MODE",
  "last_completed_step": $completed_step,
  "saved_at": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
}
EOF
}

load_state() {
    [[ -f "$STATE_FILE" ]] || return 0

    if $FROM_STEP_EXPLICIT; then
        warn "Explicit --from-step provided — ignoring saved state file"
        return 0
    fi

    # ── Stale-state guard ──────────────────────────────────────────────────────
    # A reset wipes the cluster but leaves the state file intact (the script
    # exits before it can clean it up when ERR fires). Resuming from a stale
    # step puts the orchestrator into an inconsistent state (e.g. step 2
    # validation with no CNI installed → "unknown_cni"). Detect this by
    # checking whether the expected CNI is actually running, and if not,
    # discard the stale state and restart from step 1.
    local cni_present=false
    case "$CNI" in
        flannel) kubectl get namespace kube-flannel &>/dev/null 2>&1 && cni_present=true ;;
        calico)  kubectl get namespace calico-system &>/dev/null 2>&1 && cni_present=true ;;
        cilium)  kubectl get pods -n kube-system -l k8s-app=cilium \
                     --no-headers 2>/dev/null | grep -q "Running" && cni_present=true ;;
    esac

    if ! $cni_present; then
        warn "State file found but $CNI is NOT installed on the cluster — discarding stale state"
        rm -f "$STATE_FILE"
        return 0
    fi

    local last
    last=$(grep -oP '"last_completed_step":\s*\K[0-9]+' "$STATE_FILE" 2>/dev/null || echo 0)
    if [[ "$last" -ge "$FROM_STEP" && "$FROM_STEP" -eq 1 ]]; then
        FROM_STEP=$(( last + 1 ))
        warn "State file found — resuming from step $FROM_STEP (use --from-step=1 to restart)"
    fi
}

ensure_namespace_active() {
    local ns="$1"
    local timeout="${2:-180}"
    local deadline=$(( $(date +%s) + timeout ))
    local phase=""

    phase=$(kubectl get namespace "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [[ "$phase" != "Terminating" ]] && return 0

    warn "Namespace $ns is Terminating — waiting for deletion"
    while kubectl get namespace "$ns" &>/dev/null; do
        if (( $(date +%s) > deadline )); then
            break
        fi
        sleep 3
    done

    phase=$(kubectl get namespace "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [[ "$phase" == "Terminating" ]]; then
        warn "Namespace $ns still Terminating — force-clearing finalizers"
        kubectl get namespace "$ns" -o json 2>/dev/null \
            | python3 -c "import sys,json; d=json.load(sys.stdin); d.setdefault('spec',{}); d['spec']['finalizers']=[]; print(json.dumps(d))" 2>/dev/null \
            | kubectl replace --raw "/api/v1/namespaces/$ns/finalize" -f - >/dev/null 2>&1 || true

        deadline=$(( $(date +%s) + 60 ))
        while kubectl get namespace "$ns" &>/dev/null; do
            (( $(date +%s) > deadline )) && break
            sleep 2
        done
    fi

    phase=$(kubectl get namespace "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [[ "$phase" == "Terminating" ]] && return 1
    return 0
}

apply_manifest_with_retry() {
    local manifest="$1"
    local namespace="${2:-}"
    local attempts="${3:-6}"
    local delay_s="${4:-5}"
    local attempt=1

    while (( attempt <= attempts )); do
        if kubectl apply -f "$manifest" 2>&1 | tee -a "$RUNLOG"; then
            return 0
        fi

        warn "kubectl apply failed for $manifest (attempt $attempt/$attempts)"
        [[ -n "$namespace" ]] && ensure_namespace_active "$namespace" 120 || true
        (( attempt++ ))
        sleep "$delay_s"
    done

    return 1
}

MONITOR_PID=""
OVERHEAD_PID=""
STRESS_PID=""
EMERGENCY_CLEANUP_RUNNING=0

stop_monitors() {
    log "Stopping background monitors..."
    for pid in "$MONITOR_PID" "$OVERHEAD_PID" "$STRESS_PID"; do
        [[ -n "$pid" ]] && { kill "$pid" 2>/dev/null || true; }
    done
    MONITOR_PID="" OVERHEAD_PID="" STRESS_PID=""
}

emergency_cleanup() {
    local reason="${1:-ERR}"
    (( EMERGENCY_CLEANUP_RUNNING == 1 )) && return 0
    EMERGENCY_CLEANUP_RUNNING=1
    trap - ERR SIGINT SIGTERM

    warn "Emergency cleanup triggered (${reason})..."
    stop_monitors
    kubectl delete -f "$PART3/G_2_iperf3_ds.yaml" \
        --ignore-not-found=true --wait=false --timeout=30s 2>/dev/null || true
    kubectl delete -f "$SCRIPT_DIR/G_2_microservice_workload.yaml" \
        --ignore-not-found=true --wait=false --timeout=30s 2>/dev/null || true
    write_final_report "aborted"
    local resume_step="${CURRENT_STEP:-1}"
    [[ "$resume_step" =~ ^[0-9]+$ ]] || resume_step=1
    warn "State saved to $STATE_FILE — resume with: bash G_2_orchestrator.sh $CNI${MODE:+ $MODE} --from-step=${resume_step}"
}
trap 'emergency_cleanup ERR' ERR
trap 'emergency_cleanup SIGINT; exit 130' SIGINT
trap 'emergency_cleanup SIGTERM; exit 143' SIGTERM

check_prereqs() {
    log "Checking prerequisites..."
    local missing=0
    local files=(
        "$SCRIPT_DIR/G_2_node_monitor.sh"
        "$SCRIPT_DIR/G_2_workload_stress.sh"
        "$SCRIPT_DIR/G_2_reset_cni.sh"
        "$SCRIPT_DIR/G_2_microservice_workload.yaml"
        "$PART2/G_2_validate_cni.sh"
        "$PART3/G_2_bench_throughput.sh"
        "$PART3/G_2_bench_latency.sh"
        "$PART3/G_2_bench_udp.sh"
        "$PART3/G_2_collect_overhead.sh"
        "$PART3/G_2_iperf3_ds.yaml"
    )

    case "$CNI" in
        flannel) files+=("$PART2/G_2_install_flannel.sh") ;;
        calico)  files+=("$PART2/G_2_install_calico.sh") ;;
        cilium)  files+=("$PART2/G_2_install_cilium.sh") ;;
    esac

    for f in "${files[@]}"; do
        if [[ -f "$f" ]]; then
            ok "  $f"
        else
            warn "  MISSING: $f"
            (( missing++ ))
        fi
    done

    [[ $missing -gt 0 ]] && err "$missing required file(s) missing — run Part 2/3 setup first"
    ok "All prerequisites present"
}

validate_results() {
    log "Validating result files..."
    local missing=0
    local expected=(
        "$RESULTS_DIR/throughput/${LABEL}_tcp_run1.json"
        "$RESULTS_DIR/udp/${LABEL}_udp_run1.json"
        "$RESULTS_DIR/overhead/${LABEL}_overhead.csv"
    )
    if ! $SKIP_LATENCY; then
        expected+=("$RESULTS_DIR/latency/${LABEL}_ping_run1.txt")
    fi
    for f in "${expected[@]}"; do
        if [[ -f "$f" && -s "$f" ]]; then
            ok "  Found: $f"
        else
            warn "  Missing or empty: $f"
            (( missing++ ))
        fi
    done
    [[ $missing -gt 0 ]] && warn "$missing result file(s) missing — benchmarks may have failed"
    return 0
}


write_final_report() {
    local outcome="${1:-complete}"
    local elapsed=$(( $(date +%s) - EXPERIMENT_START ))
    local report="$SUMMARY_DIR/${LABEL}_summary.json"

    local tcp_runs;   tcp_runs=$(find   "$RESULTS_DIR/throughput" -name "${LABEL}_tcp_run*.json"  2>/dev/null | wc -l || echo 0)
    local ping_runs;  ping_runs=$(find  "$RESULTS_DIR/latency"    -name "${LABEL}_ping_run*.txt"  2>/dev/null | wc -l || echo 0)
    local udp_runs;   udp_runs=$(find   "$RESULTS_DIR/udp"        -name "${LABEL}_udp_run*.json"  2>/dev/null | wc -l || echo 0)
    local http_reqs
    http_reqs=$(tail -1 "$RESULTS_DIR/workload/${LABEL}_http_summary.json" 2>/dev/null \
        | grep -oP '"total_requests":\s*\K[0-9]+' || echo 0)

    local step_timings_json=''
    for _st in 1 2 3 4 5 6 7 8; do
        _elapsed="${STEP_TIMES["${_st}_elapsed"]:-null}"
        step_timings_json+="{\"step\":${_st},\"elapsed_s\":${_elapsed}},"
    done
    step_timings="${step_timings_json%,}"

    cat > "$report" <<EOF
{
  "group": 2,
  "cni": "$CNI",
  "mode": "$MODE",
  "label": "$LABEL",
  "outcome": "$outcome",
  "experiment_start": "$(date -d@"$EXPERIMENT_START" -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -r "$EXPERIMENT_START" -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo 'unknown')",
  "experiment_end": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "total_elapsed_s": $elapsed,
  "results": {
    "tcp_throughput_runs": $tcp_runs,
    "ping_latency_runs": $ping_runs,
    "udp_runs": $udp_runs,
    "http_stress_requests": $http_reqs
  },
  "step_times": [$step_timings],
  "flags": {
    "skip_reset": $SKIP_RESET,
        "skip_latency": $SKIP_LATENCY,
        "udp_bandwidth": "${UDP_BANDWIDTH}",
        "cilium_profile": "${CILIUM_PROFILE}",
    "dry_run": $DRY_RUN
  }
}
EOF
    ok "Final report: $report"
}

echo -e "${CYAN}${BOLD}╔══════════════════════════════════════════════════════════════╗${RESET}" | tee -a "$RUNLOG"
echo -e "${CYAN}${BOLD}║  CNI Experiment Pipeline                                     ║${RESET}" | tee -a "$RUNLOG"
echo -e "${CYAN}${BOLD}║  Label:   $LABEL${RESET}" | tee -a "$RUNLOG"
echo -e "${CYAN}${BOLD}║  Started: $(date)${RESET}" | tee -a "$RUNLOG"
echo -e "${CYAN}${BOLD}╚══════════════════════════════════════════════════════════════╝${RESET}" | tee -a "$RUNLOG"
echo "" | tee -a "$RUNLOG"

check_prereqs
load_state

if $SKIP_LATENCY; then
    warn "Latency benchmark disabled (throughput-first mode). Use --with-latency to enable."
fi


if (( FROM_STEP <= 1 )); then
    begin_step 1
    if dryrun "bash $PART2/G_2_install_${CNI}.sh $MODE"; then :
    else
        case "$CNI" in
            flannel) bash "$PART2/G_2_install_flannel.sh" 2>&1 | tee -a "$RUNLOG" ;;
            calico)  bash "$PART2/G_2_install_calico.sh" "$MODE" 2>&1 | tee -a "$RUNLOG" ;;
            cilium)
                # Note: no 'local' here — this runs at script top-level, not in a function
                cilium_args=()
                [[ "$MODE" == "vxlan" ]] && cilium_args=("--tunnel=vxlan")
                [[ "$MODE" == "ebpf" ]] && cilium_args=("--tunnel=disabled")
                [[ -n "$CILIUM_PROFILE" ]] && cilium_args+=("--profile=${CILIUM_PROFILE}")
                bash "$PART2/G_2_install_cilium.sh" "${cilium_args[@]}" 2>&1 | tee -a "$RUNLOG"
                ;;
        esac || fail_step 1
    fi
    end_step 1
fi

if (( FROM_STEP <= 2 )); then
    begin_step 2
    dryrun "bash $PART2/G_2_validate_cni.sh" || \
        bash "$PART2/G_2_validate_cni.sh" 2>&1 | tee -a "$RUNLOG" || fail_step 2
    end_step 2
fi


if (( FROM_STEP <= 3 )); then
    begin_step 3

    if ! dryrun "kubectl apply microservice + iperf3"; then
        ensure_namespace_active benchmark 180 || fail_step 3
        ensure_namespace_active microservice 180 || fail_step 3
        apply_manifest_with_retry "$PART3/G_2_iperf3_ds.yaml" benchmark 6 5 || fail_step 3
        apply_manifest_with_retry "$SCRIPT_DIR/G_2_microservice_workload.yaml" microservice 8 5 || fail_step 3

        log "  Waiting for iPerf3 DaemonSet..."
        kubectl rollout status daemonset/iperf3-server \
            -n benchmark --timeout=120s 2>&1 | tee -a "$RUNLOG"

        log "  Waiting for microservice backend..."
        kubectl rollout status deployment/backend \
            -n microservice --timeout=180s 2>&1 | tee -a "$RUNLOG" \
            || warn "backend startup slow — continuing"

        log "  Waiting for microservice frontend..."
        kubectl rollout status deployment/frontend \
            -n microservice --timeout=60s 2>&1 | tee -a "$RUNLOG" \
            || warn "frontend startup slow — continuing"

        if ! $NO_HPA; then
            log "  Waiting 30s for HPA initial metrics..."
            sleep 30
        fi
    fi
    end_step 3
fi


if (( FROM_STEP <= 4 )); then
    begin_step 4

    if ! dryrun "start monitors"; then
        bash "$SCRIPT_DIR/G_2_node_monitor.sh" "$LABEL" \
            >> "$LOGDIR/${LABEL}_monitor.log" 2>&1 &
        MONITOR_PID=$!
        ok "Node monitor started (PID=$MONITOR_PID)"

        bash "$PART3/G_2_collect_overhead.sh" "$LABEL" \
            >> "$LOGDIR/${LABEL}_overhead.log" 2>&1 &
        OVERHEAD_PID=$!
        ok "Overhead collector started (PID=$OVERHEAD_PID)"

        bash "$SCRIPT_DIR/G_2_workload_stress.sh" "$LABEL" \
            >> "$LOGDIR/${LABEL}_stress.log" 2>&1 &
        STRESS_PID=$!
        ok "Workload stress started (PID=$STRESS_PID)"

        log "  Collecting idle baseline for 30s..."
        sleep 30
    fi
    end_step 4
fi


if (( FROM_STEP <= 5 )); then
    begin_step 5

    if ! dryrun "run all benchmarks"; then
        log "  [5a] TCP Throughput (5 × 60s iPerf3)..."
        bash "$PART3/G_2_bench_throughput.sh" "$LABEL" 2>&1 | tee -a "$RUNLOG" \
            || warn "Throughput benchmark had errors"

        if $SKIP_LATENCY; then
            warn "  [5b] Skipping ICMP latency benchmark (--skip-latency)"
        else
            log "  [5b] ICMP Latency quick sanity (~1-2 min)..."
            bash "$PART3/G_2_bench_latency.sh" "$LABEL" \
                --runs "$LATENCY_RUNS" --count "$LATENCY_COUNT" 2>&1 | tee -a "$RUNLOG" \
                || warn "Latency benchmark had errors"
        fi

        udp_target="${UDP_BANDWIDTH:-50M}"
        log "  [5c] UDP throughput + loss (3 × 30s at ${udp_target} target, no --window)..."
        udp_args=("$LABEL")
        [[ -n "$UDP_BANDWIDTH" ]] && udp_args+=(--bandwidth "$UDP_BANDWIDTH")
        bash "$PART3/G_2_bench_udp.sh" "${udp_args[@]}" 2>&1 | tee -a "$RUNLOG" \
            || warn "UDP benchmark had errors"
    fi
    end_step 5
fi


if (( FROM_STEP <= 6 )); then
    begin_step 6
    dryrun "stop monitors" || stop_monitors
    end_step 6
fi


if (( FROM_STEP <= 7 )); then
    begin_step 7

    if ! dryrun "kubectl delete workloads"; then
        log "  Requesting workload teardown (non-blocking)..."
        kubectl delete -f "$PART3/G_2_iperf3_ds.yaml" \
            --ignore-not-found=true --wait=false --timeout=30s 2>&1 | tee -a "$RUNLOG" \
            || warn "iPerf3 teardown returned non-zero — continuing"
        kubectl delete -f "$SCRIPT_DIR/G_2_microservice_workload.yaml" \
            --ignore-not-found=true --wait=false --timeout=30s 2>&1 | tee -a "$RUNLOG" \
            || warn "Microservice teardown returned non-zero — continuing"

        for ns in benchmark microservice; do
            phase=$(kubectl get namespace "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)
            if [[ "$phase" == "Terminating" ]]; then
                warn "  Namespace $ns is Terminating (cleanup continues in background)"
            fi
        done
    fi
    end_step 7
fi


if (( FROM_STEP <= 8 )); then
    begin_step 8

    if $SKIP_RESET; then
        warn "Skipping CNI reset (--skip-reset flag)"
    elif ! dryrun "bash G_2_reset_cni.sh $CNI --force"; then
        bash "$SCRIPT_DIR/G_2_reset_cni.sh" "$CNI" --force 2>&1 | tee -a "$RUNLOG" \
            || warn "CNI reset had errors — check manually"
    fi
    end_step 8
fi

validate_results

rm -f "$STATE_FILE"
write_final_report "complete"

total_elapsed=$(( $(date +%s) - EXPERIMENT_START ))

echo "" | tee -a "$RUNLOG"
echo -e "${GREEN}${BOLD}╔════════════════════════════════════════════════════════════════╗${RESET}" | tee -a "$RUNLOG"
echo -e "${GREEN}${BOLD}║  EXPERIMENT COMPLETE: $LABEL${RESET}" | tee -a "$RUNLOG"
echo -e "${GREEN}${BOLD}║  Total time: ${total_elapsed}s${RESET}" | tee -a "$RUNLOG"
echo -e "${GREEN}${BOLD}╠════════════════════════════════════════════════════════════════╣${RESET}" | tee -a "$RUNLOG"
printf "${GREEN}${BOLD}║  %-8s %-38s %-8s ║${RESET}\n" "STEP" "NAME" "TIME(s)" | tee -a "$RUNLOG"
echo -e "${GREEN}${BOLD}║  ────── ────────────────────────────────── ──────── ║${RESET}" | tee -a "$RUNLOG"

declare -A STEP_NAMES=(
    [1]="Install CNI"
    [2]="Validate connectivity"
    [3]="Deploy workloads"
    [4]="Start monitors"
    [5]="Run benchmarks"
    [6]="Stop monitors"
    [7]="Teardown workloads"
    [8]="Reset CNI"
)
for step in 1 2 3 4 5 6 7 8; do
    local_elapsed="${STEP_TIMES["${step}_elapsed"]:-skipped}"
    printf "${GREEN}${BOLD}║  %-8s %-38s %-8s ║${RESET}\n" \
        "$step" "${STEP_NAMES[$step]}" "$local_elapsed" | tee -a "$RUNLOG"
done

echo -e "${GREEN}${BOLD}╠════════════════════════════════════════════════════════════════╣${RESET}" | tee -a "$RUNLOG"
echo -e "${GREEN}${BOLD}║  Results: $RESULTS_DIR/${RESET}" | tee -a "$RUNLOG"
echo -e "${GREEN}${BOLD}║  Report:  $SUMMARY_DIR/${LABEL}_summary.json${RESET}" | tee -a "$RUNLOG"
echo -e "${GREEN}${BOLD}╠════════════════════════════════════════════════════════════════╣${RESET}" | tee -a "$RUNLOG"
echo -e "${GREEN}${BOLD}║  Next experiments:${RESET}" | tee -a "$RUNLOG"
for next_exp in "flannel" "calico bgp" "calico vxlan" "cilium"; do
    [[ "$next_exp" == *"$LABEL"* ]] && continue
    echo -e "${CYAN}║    bash G_2_orchestrator.sh $next_exp${RESET}" | tee -a "$RUNLOG"
done
echo -e "${GREEN}${BOLD}╚════════════════════════════════════════════════════════════════╝${RESET}" | tee -a "$RUNLOG"
