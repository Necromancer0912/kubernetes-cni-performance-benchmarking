#!/bin/bash

set -uo pipefail

CNI="${1:-unknown}"
INTERVAL=5
OUTPUT_JSON=true

# Parse optional flags
ARGS=("${@:2}")
i=0
while (( i < ${#ARGS[@]} )); do
    arg="${ARGS[$i]}"
    case "$arg" in
        --interval)
            if (( i + 1 >= ${#ARGS[@]} )); then
                echo "Missing value for --interval" >&2
                exit 1
            fi
            INTERVAL="${ARGS[$((i + 1))]}"
            i=$((i + 2))
            ;;
        --interval=*)
            INTERVAL="${arg#*=}"
            i=$((i + 1))
            ;;
        --no-json)
            OUTPUT_JSON=false
            i=$((i + 1))
            ;;
        --json)
            OUTPUT_JSON=true
            i=$((i + 1))
            ;;
        *)
            i=$((i + 1))
            ;;
    esac
done

[[ "$INTERVAL" =~ ^[0-9]+$ ]] || { echo "INTERVAL must be a positive integer" >&2; exit 1; }
(( INTERVAL > 0 )) || { echo "INTERVAL must be > 0" >&2; exit 1; }

readonly K8S_MASTER="${K8S_MASTER:-k8s-master}"
readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
readonly WORKERS="$K8S_WORKERS"
readonly ALL_NODES="$K8S_MASTER $WORKERS"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
OUTDIR="$PROJECT_ROOT/results/node_stats"
mkdir -p "$OUTDIR"

ts() { date '+%Y-%m-%dT%H:%M:%S'; }
log() { echo "[$(ts)] [monitor] $*"; }

log "Starting telemetry collector: CNI=$CNI INTERVAL=${INTERVAL}s JSON=$OUTPUT_JSON PID=$$"
log "Output: $OUTDIR/"

collect_node() {
    local node=$1
    local ext
    if $OUTPUT_JSON; then ext="ndjson"; else ext="log"; fi
    local outfile="$OUTDIR/${CNI}_${node}.${ext}"

    if $OUTPUT_JSON; then
        echo '{"_type":"header","cni":"'"$CNI"'","node":"'"$node"'","started":"'"$(ts)"'","interval_s":'"$INTERVAL"'}' \
            > "$outfile"
    else
        printf "# Node: %s | CNI: %s | Started: %s | Interval: %ss\n" \
            "$node" "$CNI" "$(ts)" "$INTERVAL" > "$outfile"
        printf "# TS CPU_PCT MEM_USED_MB MEM_AVAIL_MB NET_RX_BYTES NET_TX_BYTES CONNTRACK_USED DISK_UTIL\n" \
            >> "$outfile"
    fi

    while true; do
        # Run locally on master to avoid SSH-to-self password prompt
        if [[ "$node" == "$K8S_MASTER" || "$node" == "$(hostname)" || "$node" == "localhost" ]]; then
            raw=$(bash <<'REMOTE' 2>/dev/null

            cpu1=$(awk '/^cpu / {print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat)
            sleep 1
            cpu2=$(awk '/^cpu / {print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat)

            read u1 n1 s1 i1 w1 r1 o1 e1 <<< "$cpu1"
            read u2 n2 s2 i2 w2 r2 o2 e2 <<< "$cpu2"
            total=$(( (u2+n2+s2+i2+w2+r2+o2+e2) - (u1+n1+s1+i1+w1+r1+o1+e1) ))
            idle=$(( i2 - i1 ))
            iowait=$(( w2 - w1 ))
            steal=$(( e2 - e1 ))
            cpu_pct=0; iowait_pct=0; steal_pct=0
            if [ "$total" -gt 0 ]; then
                cpu_pct=$(( 100 * (total - idle) / total ))
                iowait_pct=$(( 100 * iowait / total ))
                steal_pct=$(( 100 * steal / total ))
            fi

            mem_total=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
            mem_free=$(awk '/^MemFree:/{print $2}' /proc/meminfo)
            mem_avail=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)
            mem_buffers=$(awk '/^Buffers:/{print $2}' /proc/meminfo)
            mem_cached=$(awk '/^Cached:/{print $2}' /proc/meminfo)
            mem_used=$(( (mem_total - mem_free - mem_buffers - mem_cached) / 1024 ))
            mem_avail_mb=$(( mem_avail / 1024 ))
            mem_total_mb=$(( mem_total / 1024 ))

            net_line=$(awk '
                /^\s*(eth|ens|enp|wlan|bond|flannel|cali|tunl|cilium)/{
                    gsub(/:/,"",$1);
                    rx_bytes+=$2; rx_pkts+=$3; rx_err+=$4; rx_drop+=$5;
                    tx_bytes+=$10; tx_pkts+=$11; tx_err+=$12; tx_drop+=$13;
                }
                END {printf "%d %d %d %d %d %d %d %d", rx_bytes,rx_pkts,rx_err,rx_drop,tx_bytes,tx_pkts,tx_err,tx_drop}
            ' /proc/net/dev)

            disk_line=$(awk '
                $3 ~ /^(sd[a-z]|vd[a-z]|xvd[a-z]|nvme[0-9]n[0-9])$/ {
                    printf "%s %d %d", $3, $4, $8; exit
                }
            ' /proc/diskstats)

            ct_used=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo 0)
            ct_max=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo 0)

            read la1 la5 la15 _ <<< "$(cat /proc/loadavg)"

            echo "${cpu_pct} ${iowait_pct} ${steal_pct} ${mem_used} ${mem_avail_mb} ${mem_total_mb} ${net_line} ${disk_line} ${ct_used} ${ct_max} ${la1} ${la5} ${la15}"
REMOTE
            )
        else
            raw=$(ssh -o ConnectTimeout=3 -o BatchMode=yes "$node" bash <<'REMOTE' 2>/dev/null

            cpu1=$(awk '/^cpu / {print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat)
            sleep 1
            cpu2=$(awk '/^cpu / {print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat)

            read u1 n1 s1 i1 w1 r1 o1 e1 <<< "$cpu1"
            read u2 n2 s2 i2 w2 r2 o2 e2 <<< "$cpu2"
            total=$(( (u2+n2+s2+i2+w2+r2+o2+e2) - (u1+n1+s1+i1+w1+r1+o1+e1) ))
            idle=$(( i2 - i1 ))
            iowait=$(( w2 - w1 ))
            steal=$(( e2 - e1 ))
            cpu_pct=0; iowait_pct=0; steal_pct=0
            if [ "$total" -gt 0 ]; then
                cpu_pct=$(( 100 * (total - idle) / total ))
                iowait_pct=$(( 100 * iowait / total ))
                steal_pct=$(( 100 * steal / total ))
            fi


            mem_total=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
            mem_free=$(awk '/^MemFree:/{print $2}' /proc/meminfo)
            mem_avail=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)
            mem_buffers=$(awk '/^Buffers:/{print $2}' /proc/meminfo)
            mem_cached=$(awk '/^Cached:/{print $2}' /proc/meminfo)
            mem_used=$(( (mem_total - mem_free - mem_buffers - mem_cached) / 1024 ))
            mem_avail_mb=$(( mem_avail / 1024 ))
            mem_total_mb=$(( mem_total / 1024 ))


            net_line=$(awk '
                /^\s*(eth|ens|enp|wlan|bond|flannel|cali|tunl|cilium)/{
                    gsub(/:/,"",$1);
                    rx_bytes+=$2; rx_pkts+=$3; rx_err+=$4; rx_drop+=$5;
                    tx_bytes+=$10; tx_pkts+=$11; tx_err+=$12; tx_drop+=$13;
                }
                END {printf "%d %d %d %d %d %d %d %d", rx_bytes,rx_pkts,rx_err,rx_drop,tx_bytes,tx_pkts,tx_err,tx_drop}
            ' /proc/net/dev)


            disk_line=$(awk '
                $3 ~ /^(sd[a-z]|vd[a-z]|xvd[a-z]|nvme[0-9]n[0-9])$/ {
                    printf "%s %d %d", $3, $4, $8; exit
                }
            ' /proc/diskstats)

            ct_used=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo 0)
            ct_max=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo 0)


            read la1 la5 la15 _ <<< "$(cat /proc/loadavg)"


            echo "${cpu_pct} ${iowait_pct} ${steal_pct} ${mem_used} ${mem_avail_mb} ${mem_total_mb} ${net_line} ${disk_line} ${ct_used} ${ct_max} ${la1} ${la5} ${la15}"
REMOTE
            )
        fi

        if [[ -z "$raw" ]]; then
            sleep "$INTERVAL"
            continue
        fi

        read -r cpu iowait steal mem_used mem_avail mem_total \
             net_rx_b net_rx_p net_rx_e net_rx_d \
             net_tx_b net_tx_p net_tx_e net_tx_d \
             disk_dev disk_reads disk_writes \
             ct_used ct_max la1 la5 la15 \
             <<< "$raw"

        local timestamp; timestamp=$(ts)

        if $OUTPUT_JSON; then
            printf '{"_type":"sample","ts":"%s","node":"%s","cni":"%s","cpu":{"pct":%s,"iowait":%s,"steal":%s},"mem":{"used_mb":%s,"avail_mb":%s,"total_mb":%s},"net":{"rx_bytes":%s,"rx_pkts":%s,"rx_errs":%s,"rx_drops":%s,"tx_bytes":%s,"tx_pkts":%s,"tx_errs":%s,"tx_drops":%s},"disk":{"dev":"%s","reads":%s,"writes":%s},"conntrack":{"used":%s,"max":%s},"load":{"1m":%s,"5m":%s,"15m":%s}}\n' \
                "$timestamp" "$node" "$CNI" \
                "$cpu" "$iowait" "$steal" \
                "$mem_used" "$mem_avail" "$mem_total" \
                "$net_rx_b" "$net_rx_p" "$net_rx_e" "$net_rx_d" \
                "$net_tx_b" "$net_tx_p" "$net_tx_e" "$net_tx_d" \
                "${disk_dev:-unknown}" "${disk_reads:-0}" "${disk_writes:-0}" \
                "$ct_used" "$ct_max" \
                "$la1" "$la5" "$la15" \
                >> "$outfile"
        else
            printf "%s cpu=%s%% iowait=%s%% steal=%s%% mem_used=%sMB mem_avail=%sMB " \
                "$timestamp" "$cpu" "$iowait" "$steal" "$mem_used" "$mem_avail" >> "$outfile"
            printf "net_rx=%sB net_tx=%sB ct=%s/%s load=%s\n" \
                "$net_rx_b" "$net_tx_b" "$ct_used" "$ct_max" "$la1" >> "$outfile"
        fi

        sleep "$INTERVAL"
    done
}

collect_cni_specific() {
    local outfile="$OUTDIR/${CNI}_cni_specific.ndjson"
    echo '{"_type":"header","cni":"'"$CNI"'","started":"'"$(ts)"'"}' > "$outfile"

    while true; do
        local timestamp; timestamp=$(ts)

        case "$CNI" in
            cilium)
                local bpf_progs=0
                local cilium_pod
                cilium_pod=$(kubectl get pods -n kube-system \
                    -l k8s-app=cilium \
                    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
                if [[ -n "$cilium_pod" ]]; then
                    bpf_progs=$(kubectl exec -n kube-system "$cilium_pod" \
                        -- cilium bpf prog list 2>/dev/null | wc -l || echo 0)
                fi
                local endpoints=0
                endpoints=$(kubectl get ciliumendpoints -A --no-headers 2>/dev/null | wc -l || echo 0)

                printf '{"_type":"cni","ts":"%s","plugin":"cilium","bpf_progs":%s,"endpoints":%s}\n' \
                    "$timestamp" "$bpf_progs" "$endpoints" >> "$outfile"
                ;;

            flannel)
                local flannel_stats
                # Read directly on master — no SSH needed
                flannel_stats=$(awk '/flannel/{gsub(/:/,"",$1); printf "%s %s", $2, $10}' /proc/net/dev 2>/dev/null || echo "0 0")
                read -r fl_rx fl_tx <<< "$flannel_stats"
                printf '{"_type":"cni","ts":"%s","plugin":"flannel","flannel1_rx_bytes":%s,"flannel1_tx_bytes":%s}\n' \
                    "$timestamp" "${fl_rx:-0}" "${fl_tx:-0}" >> "$outfile"
                ;;

            calico)
                local cali_ifaces=0
                # Read directly on master — no SSH needed
                cali_ifaces=$(ip link show 2>/dev/null | grep -c '^[0-9]*: cali' || echo 0)
                printf '{"_type":"cni","ts":"%s","plugin":"calico","cali_ifaces":%s}\n' \
                    "$timestamp" "$cali_ifaces" >> "$outfile"
                ;;
        esac

        sleep $(( INTERVAL * 4 ))
    done
}

collect_ktop_nodes() {
    local outfile="$OUTDIR/${CNI}_ktop_nodes.log"
    echo "# kubectl top nodes | cni=$CNI | started=$(ts)" > "$outfile"

    while true; do
        local snapshot
        snapshot=$(kubectl top nodes --no-headers 2>/dev/null || true)
        if [[ -n "$snapshot" ]]; then
            local t; t=$(ts)
            echo "$snapshot" | awk -v ts="$t" '{print ts, $0}' >> "$outfile"
        fi
        sleep "$INTERVAL"
    done
}

collect_ktop_pods() {
    local outfile="$OUTDIR/${CNI}_ktop_pods.log"
    echo "# kubectl top pods (CNI + benchmark namespaces) | cni=$CNI | started=$(ts)" > "$outfile"

    while true; do
        local snapshot
        snapshot=$(kubectl top pods -A --containers --no-headers 2>/dev/null || true)
        if [[ -n "$snapshot" ]]; then
            local t; t=$(ts)
            echo "$snapshot" | awk -v ts="$t" '{print ts, $0}' >> "$outfile"
        fi
        sleep $(( INTERVAL * 2 ))
    done
}

rolling_summary() {
    local sumfile="$OUTDIR/${CNI}_summary.log"
    echo "# Rolling 60s summary | cni=$CNI | started=$(ts)" > "$sumfile"
    printf "%-20s %-10s %-12s %-12s %-12s %-14s\n" \
        "TIMESTAMP" "NODE" "CPU_AVG%" "CPU_MAX%" "MEM_AVG_MB" "NET_RX_AVG_B" \
        >> "$sumfile"

    while true; do
        sleep 60
        local t; t=$(ts)

        for node in $ALL_NODES; do
            local ndf="$OUTDIR/${CNI}_${node}.ndjson"
            [[ -f "$ndf" ]] || continue
            local stats
            stats=$(tail -n $(( 60 / INTERVAL + 2 )) "$ndf" 2>/dev/null \
                | grep '"_type":"sample"' \
                | awk -F'"pct":' '
                    NR>0 {
                        split($2, a, /[^0-9]/);
                        cpu[NR]=a[1]+0
                    }
                    END {
                        n=NR; if(n==0) exit
                        s=0; mx=0
                        for(i=1;i<=n;i++){s+=cpu[i]; if(cpu[i]>mx) mx=cpu[i]}
                        printf "%.1f %.1f", s/n, mx
                    }' 2>/dev/null || echo "0 0")
            read -r cpu_avg cpu_max <<< "$stats"

            local mem_avg
            mem_avg=$(tail -n $(( 60 / INTERVAL + 2 )) "$ndf" 2>/dev/null \
                | grep '"_type":"sample"' \
                | awk -F'"used_mb":' 'NR>0{split($2,a,/[^0-9]/); s+=a[1]+0; n++} END{if(n>0) printf "%.0f", s/n; else print 0}' \
                2>/dev/null || echo 0)

            printf "%-20s %-10s %-12s %-12s %-12s\n" \
                "$t" "$node" "$cpu_avg" "$cpu_max" "$mem_avg" \
                | tee -a "$sumfile"
        done
        echo "---" >> "$sumfile"
    done
}

declare -a ALL_PIDS=()
SHUTDOWN_DONE=0

for node in $ALL_NODES; do
    collect_node "$node" &
    ALL_PIDS+=($!)
done

collect_cni_specific &
ALL_PIDS+=($!)

collect_ktop_nodes &
ALL_PIDS+=($!)

collect_ktop_pods &
ALL_PIDS+=($!)

rolling_summary &
ALL_PIDS+=($!)

log "All collectors running. PIDs: ${ALL_PIDS[*]}"
log "Stop with: kill $$"

shutdown_collectors() {
    (( SHUTDOWN_DONE == 1 )) && return 0
    SHUTDOWN_DONE=1

    log "Stopping all collectors..."
    for pid in "${ALL_PIDS[@]}"; do
        [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
    done
    [[ ${#ALL_PIDS[@]} -gt 0 ]] && wait "${ALL_PIDS[@]}" 2>/dev/null || true
    exit 0
}

trap shutdown_collectors SIGTERM SIGINT

wait
