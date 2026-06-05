#!/bin/bash

set -euo pipefail

CNI="${1:-unknown}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
CONFIG_FILE="${GRS_CLUSTER_CONF:-$PROJECT_ROOT/G_2_cluster.conf}"
[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"

MAX_CONCURRENCY="${BENCH_STRESS_CONCURRENCY:-16}"
RAMPUP_SECONDS="${BENCH_STRESS_RAMPUP_SECONDS:-45}"

for arg in "${@:2}"; do
    case "$arg" in
        --concurrency=*) MAX_CONCURRENCY="${arg#*=}" ;;
        --rampup=*)      RAMPUP_SECONDS="${arg#*=}" ;;
    esac
done

OUTDIR="$PROJECT_ROOT/results/workload"
mkdir -p "$OUTDIR"

CSV_FILE="$OUTDIR/${CNI}_http.csv"
STATS_FILE="$OUTDIR/${CNI}_http_stats.log"
SUMMARY_FILE="$OUTDIR/${CNI}_http_summary.json"

SESSION_START=$(date +%s)


ts()   { date '+%Y-%m-%dT%H:%M:%S'; }
log()  { echo "[$(ts)] [stress] $*" >&2; }
warn() { echo "[$(ts)] [stress] WARN: $*" >&2; }

check_dependencies() {
    local missing=0
    for cmd in kubectl curl awk grep cut; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            warn "Missing dependency: $cmd"
            (( missing++ ))
        fi
    done
    (( missing == 0 )) || { log "ERROR: Missing $missing required command(s)"; exit 1; }
}

check_dependencies

readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
read -r -a WORKER_NODES <<< "$K8S_WORKERS"
PREFERRED_NODE="${WORKER_NODES[1]:-${WORKER_NODES[0]:-}}"
FALLBACK_NODE="${WORKER_NODES[0]:-}"

if [[ -z "$PREFERRED_NODE" ]]; then
    log "ERROR: No worker nodes configured. Set K8S_WORKERS env var."
    exit 1
fi


WORKER2_IP=$(kubectl get node "$PREFERRED_NODE" \
    -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)

if [[ -z "$WORKER2_IP" ]]; then
    warn "$PREFERRED_NODE IP not found — trying $FALLBACK_NODE..."
    WORKER2_IP=$(kubectl get node "$FALLBACK_NODE" \
        -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
fi

if [[ -z "$WORKER2_IP" ]]; then
    warn "No worker IP found — trying any Ready node..."
    WORKER2_IP=$(kubectl get nodes --no-headers 2>/dev/null \
        | grep " Ready" | head -1 \
        | awk '{print $1}' \
        | xargs -I{} kubectl get node {} \
            -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
fi

[[ -z "$WORKER2_IP" ]] && { log "ERROR: Cannot resolve any node IP for NodePort access"; exit 1; }

BASE_URL="http://${WORKER2_IP}:30080"

declare -a ENDPOINTS=(
    "$BASE_URL/"
    "$BASE_URL/"
    "$BASE_URL/"
    "$BASE_URL/load?n=20000"
    "$BASE_URL/health"
)
ENDPOINT_COUNT=${#ENDPOINTS[@]}


echo "timestamp,worker_id,endpoint,http_code,time_total,time_connect,time_starttransfer,time_pretransfer,speed_download,size_download,error" \
    > "$CSV_FILE"

log "Stress driver started: CNI=$CNI BASE=$BASE_URL CONCURRENCY=$MAX_CONCURRENCY PID=$$"
log "Ramp-up: ${RAMPUP_SECONDS}s then ${MAX_CONCURRENCY} workers"
log "CSV: $CSV_FILE"

COUNTER_DIR=$(mktemp -d)
echo 0 > "$COUNTER_DIR/total"
echo 0 > "$COUNTER_DIR/success"
echo 0 > "$COUNTER_DIR/errors"
echo 0 > "$COUNTER_DIR/streak"

cleanup_counters() { rm -rf "$COUNTER_DIR" 2>/dev/null || true; }

inc_counter() {
    local file="$COUNTER_DIR/$1"
    # flock prevents TOCTOU race when multiple workers call inc_counter simultaneously
    (
        flock -x 200
        local val; val=$(cat "$file" 2>/dev/null || echo 0)
        echo $(( val + 1 )) > "$file"
    ) 200>"${file}.lock"
}

get_counter() { cat "$COUNTER_DIR/$1" 2>/dev/null || echo 0; }

declare -a WORKER_PIDS=()
STATS_PID=""
SHUTDOWN_DONE=0

stop_children() {
    local pid
    [[ -n "${STATS_PID:-}" ]] && kill "$STATS_PID" 2>/dev/null || true
    if [[ ${#WORKER_PIDS[@]} -gt 0 ]]; then
        for pid in "${WORKER_PIDS[@]}"; do
            [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
        done
    fi

    [[ -n "${STATS_PID:-}" ]] && wait "$STATS_PID" 2>/dev/null || true
    [[ ${#WORKER_PIDS[@]} -gt 0 ]] && wait "${WORKER_PIDS[@]}" 2>/dev/null || true
}


worker_loop() {
    local worker_id=$1
    local consecutive_errors=0

    while true; do
        local idx=$(( RANDOM % ENDPOINT_COUNT ))
        local url="${ENDPOINTS[$idx]}"

        local result
        result=$(curl \
            --silent \
            --max-time 8 \
            --connect-timeout 3 \
            --write-out "%{http_code},%{time_total},%{time_connect},%{time_starttransfer},%{time_pretransfer},%{speed_download},%{size_download}" \
            --output /dev/null \
            "$url" 2>/dev/null) || result="000,0,0,0,0,0,0"

        local ts_now; ts_now=$(ts)
        local http_code; http_code=$(echo "$result" | cut -d, -f1)

        local err_flag=0
        if [[ "$http_code" -lt 200 || "$http_code" -ge 500 ]] 2>/dev/null; then
            err_flag=1
            (( consecutive_errors++ )) || true
        else
            consecutive_errors=0
        fi

        printf '%s,%s,%s,%s,%s\n' \
            "$ts_now" "$worker_id" "$url" "$result" "$err_flag" \
            >> "$CSV_FILE"

        inc_counter total
        if [[ $err_flag -eq 0 ]]; then
            inc_counter success
        else
            inc_counter errors
        fi

        if (( consecutive_errors >= 5 )); then
            local backoff=$(( consecutive_errors > 30 ? 5 : consecutive_errors / 6 + 1 ))
            sleep "$backoff"
        fi
    done
}


compute_percentiles() {
    local window=${1:-200}
    tail -n "$window" "$CSV_FILE" 2>/dev/null \
    | grep -v '^timestamp' \
    | awk -F',' '
        NF>=5 && $5+0 > 0 {
            times[NR] = $5+0
            n++
        }
        END {
            if (n == 0) { print "p50=N/A p95=N/A p99=N/A count=0"; exit }
            for (i=2; i<=n; i++) {
                key = times[i]
                j = i - 1
                while (j >= 1 && times[j] > key) {
                    times[j+1] = times[j]; j--
                }
                times[j+1] = key
            }
            p50 = times[int(n * 0.50) + 1]
            p95 = times[int(n * 0.95) + 1]
            p99 = times[int(n * 0.99) + 1]
            printf "p50=%.3fs p95=%.3fs p99=%.3fs count=%d\n", p50, p95, p99, n
        }
    '
}


stats_reporter() {
    echo "# Rolling stats | CNI=$CNI | started=$(ts)" > "$STATS_FILE"
    printf "%-22s %-8s %-8s %-8s %-8s %-8s %-8s %-8s\n" \
        "TIMESTAMP" "TOTAL" "SUCCESS" "ERRORS" "ERR_PCT" "P50" "P95" "P99" \
        >> "$STATS_FILE"

    local last_total=0

    while true; do
        sleep 30
        local total;   total=$(get_counter total)
        local success; success=$(get_counter success)
        local errors;  errors=$(get_counter errors)
        local ts_now;  ts_now=$(ts)

        local err_pct=0
        [[ "$total" -gt 0 ]] && err_pct=$(( errors * 100 / total ))

        local percentiles
        percentiles=$(compute_percentiles 200)
        local p50; p50=$(echo "$percentiles" | grep -oP 'p50=\S+' | cut -d= -f2)
        local p95; p95=$(echo "$percentiles" | grep -oP 'p95=\S+' | cut -d= -f2)
        local p99; p99=$(echo "$percentiles" | grep -oP 'p99=\S+' | cut -d= -f2)

        local interval_reqs=$(( total - last_total ))
        last_total=$total

        printf "%-22s %-8s %-8s %-8s %-8s%% %-8s %-8s %-8s  (+%s in 30s)\n" \
            "$ts_now" "$total" "$success" "$errors" "$err_pct" \
            "${p50:-N/A}" "${p95:-N/A}" "${p99:-N/A}" "$interval_reqs" \
            | tee -a "$STATS_FILE"

        if [[ "$err_pct" -gt 5 ]]; then
            warn "Error rate is ${err_pct}% — possible CNI issue!"
        fi
    done
}

write_summary() {
    local session_end=$(date +%s)
    local elapsed=$(( session_end - SESSION_START ))
    local total=$(get_counter total)
    local success=$(get_counter success)
    local errors=$(get_counter errors)
    local rps=0
    [[ $elapsed -gt 0 ]] && rps=$(echo "scale=2; $total / $elapsed" | bc 2>/dev/null || echo 0)

    local percentiles; percentiles=$(compute_percentiles 500)

    cat > "$SUMMARY_FILE" <<EOF
{
  "cni": "$CNI",
  "base_url": "$BASE_URL",
  "max_concurrency": $MAX_CONCURRENCY,
  "session_start": "$(date -d@"$SESSION_START" -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -r "$SESSION_START" -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo 'unknown')",
  "session_end": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "elapsed_s": $elapsed,
  "total_requests": $total,
  "successful": $success,
  "errors": $errors,
  "error_pct": $(( total > 0 ? errors * 100 / total : 0 )),
  "requests_per_sec": $rps,
  "latency": "$percentiles"
}
EOF
    log "Summary written: $SUMMARY_FILE"
}

shutdown_handler() {
    (( SHUTDOWN_DONE == 1 )) && return 0
    SHUTDOWN_DONE=1
    log "Shutting down..."
    stop_children
    write_summary
    cleanup_counters
    exit 0
}

trap shutdown_handler SIGTERM SIGINT


log "Waiting for frontend to respond..."
local_deadline=$(( $(date +%s) + 60 ))
until curl --silent --max-time 3 "$BASE_URL/nginx-health" | grep -q "nginx-ok" 2>/dev/null; do
    (( $(date +%s) > local_deadline )) && { log "Frontend not responding after 60s — starting anyway"; break; }
    sleep 3
done

log "Frontend ready. Beginning load..."

stats_reporter &
STATS_PID=$!

rampup_interval=$(( RAMPUP_SECONDS / MAX_CONCURRENCY ))
[[ $rampup_interval -lt 1 ]] && rampup_interval=1

for i in $(seq 1 "$MAX_CONCURRENCY"); do
    log "Adding worker $i / $MAX_CONCURRENCY"
    worker_loop "$i" &
    WORKER_PIDS+=("$!")
    sleep "$rampup_interval"
done

log "All $MAX_CONCURRENCY workers active. Sustaining load..."

# Run for a bounded duration then exit cleanly so write_summary() is always called.
# 600s covers the full benchmark window:
#   5 × 60s TCP + 5 × ~2200s latency-budget wall time (but actual ~1000s) + 3 × 30s UDP
#   In practice the entire bench suite completes in ~8-10 min; 600s keeps stress
#   running throughout. Override via STRESS_DURATION_SEC env var.
DURATION=${STRESS_DURATION_SEC:-${BENCH_STRESS_DURATION_SEC:-720}}
log "Load will run for ${DURATION}s (STRESS_DURATION_SEC=${DURATION})"
sleep "$DURATION"
shutdown_handler
