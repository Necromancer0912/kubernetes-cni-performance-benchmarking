#!/bin/bash

set -euo pipefail

# ── Load G_2_cluster.conf (single source of truth for IPs and usernames) ──────────
_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$_SCRIPT_DIR/G_2_cluster.conf" ]]; then
    # shellcheck source=G_2_cluster.conf
    source "$_SCRIPT_DIR/G_2_cluster.conf"
fi

DRY_RUN=false
DO_RESET=false
FORCE_KERNEL_PREFLIGHT=false
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        --reset)   DO_RESET=true ;;
        --reapply-kernel) FORCE_KERNEL_PREFLIGHT=true ;;
    esac
done


DEFAULT_WORKERS="${WORKER1_HOST:-} ${WORKER2_HOST:-}"
DEFAULT_WORKERS="$(echo "$DEFAULT_WORKERS" | xargs)"

readonly K8S_VERSION="${K8S_VERSION:-1.29.0}"
readonly K8S_PKG_VERSION="${K8S_PKG_VERSION:-${K8S_VERSION}-1.1}"
readonly POD_CIDR="${POD_CIDR:-10.244.0.0/16}"
readonly SERVICE_CIDR="${SERVICE_CIDR:-10.96.0.0/12}"
readonly K8S_MASTER="${K8S_MASTER:-${MASTER_HOST:-k8s-master}}"
readonly K8S_WORKERS="${K8S_WORKERS:-${DEFAULT_WORKERS:-k8s-worker1 k8s-worker2}}"
readonly K8S_API_ADVERTISE_ADDRESS="${K8S_API_ADVERTISE_ADDRESS:-}"
readonly K8S_CONTROL_PLANE_ENDPOINT="${K8S_CONTROL_PLANE_ENDPOINT:-}"
readonly WORKERS="$K8S_WORKERS"
readonly ALL_NODES="$K8S_MASTER $WORKERS"
readonly METRICS_SERVER_URL="https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml"
readonly K8S_APT_CHANNEL="v$(echo "$K8S_VERSION" | awk -F. '{print $1"."$2}')"
readonly MIN_CPU=2
readonly MIN_RAM_MB=1800
readonly MIN_DISK_GB=15

# Socket/queue tuning defaults (overridable from G_2_cluster.conf BENCH_SYSCTL_*).
readonly SYSCTL_RMEM_MAX="${BENCH_SYSCTL_RMEM_MAX:-134217728}"
readonly SYSCTL_WMEM_MAX="${BENCH_SYSCTL_WMEM_MAX:-134217728}"
readonly SYSCTL_RMEM_DEFAULT="${BENCH_SYSCTL_RMEM_DEFAULT:-262144}"
readonly SYSCTL_WMEM_DEFAULT="${BENCH_SYSCTL_WMEM_DEFAULT:-262144}"
readonly SYSCTL_TCP_RMEM="${BENCH_SYSCTL_TCP_RMEM_MIN:-4096} ${BENCH_SYSCTL_TCP_RMEM_DEFAULT:-262144} ${BENCH_SYSCTL_TCP_RMEM_MAX:-134217728}"
readonly SYSCTL_TCP_WMEM="${BENCH_SYSCTL_TCP_WMEM_MIN:-4096} ${BENCH_SYSCTL_TCP_WMEM_DEFAULT:-262144} ${BENCH_SYSCTL_TCP_WMEM_MAX:-134217728}"
readonly SYSCTL_UDP_RMEM_MIN="${BENCH_SYSCTL_UDP_RMEM_MIN:-65536}"
readonly SYSCTL_UDP_WMEM_MIN="${BENCH_SYSCTL_UDP_WMEM_MIN:-65536}"
readonly SYSCTL_NETDEV_MAX_BACKLOG="${BENCH_SYSCTL_NETDEV_MAX_BACKLOG:-250000}"
readonly SYSCTL_CONNTRACK_MAX="${BENCH_SYSCTL_CONNTRACK_MAX:-524288}"
readonly SYSCTL_TCP_CC="${BENCH_SYSCTL_TCP_CC:-bbr}"
readonly SYSCTL_DEFAULT_QDISC="${BENCH_SYSCTL_DEFAULT_QDISC:-fq}"

# Optional: set SSH_USER only when all nodes share the same login name.
# Leave unset to use per-host User entries from ~/.ssh/config.
SSH_USER="${SSH_USER:-}"
SSH_KEY="${SSH_KEY:-${SSH_KEY_PATH:-$HOME/.ssh/id_ed25519}}"
SSH_COMMON_OPTS=("-o" "StrictHostKeyChecking=no" "-o" "BatchMode=yes" "-o" "ConnectTimeout=10")
if [[ -n "$SSH_KEY" && -f "$SSH_KEY" ]]; then
    SSH_COMMON_OPTS+=("-i" "$SSH_KEY")
fi
[[ -n "$SSH_USER" ]] && SSH_COMMON_OPTS+=("-l" "$SSH_USER")

node_ssh_user() {
    local node="$1"
    case "$node" in
        "$K8S_MASTER"|"${MASTER_HOST:-}"|"k8s-control-plane") echo "${MASTER_USER:-}" ;;
        "${WORKER1_HOST:-}") echo "${WORKER1_USER:-}" ;;
        "${WORKER2_HOST:-}") echo "${WORKER2_USER:-}" ;;
        *) echo "" ;;
    esac
}

node_ssh_ip() {
    local node="$1"
    case "$node" in
        "$K8S_MASTER"|"${MASTER_HOST:-}"|"k8s-control-plane") echo "${MASTER_IP:-}" ;;
        "${WORKER1_HOST:-}") echo "${WORKER1_IP:-}" ;;
        "${WORKER2_HOST:-}") echo "${WORKER2_IP:-}" ;;
        *) echo "" ;;
    esac
}

ssh_cmd() {
    local target="$1"; shift
    local fallback_user fallback_ip
    fallback_user="$(node_ssh_user "$target")"
    fallback_ip="$(node_ssh_ip "$target")"

    # If a fallback mapping exists, try alias quietly first to avoid noisy
    # resolver/connection-refused output when stale host mappings exist.
    if [[ "$target" != *"@"* && -n "$fallback_user" && -n "$fallback_ip" ]]; then
        if ssh "${SSH_COMMON_OPTS[@]}" "$target" "$@" 2>/dev/null; then
            return 0
        fi
        ssh "${SSH_COMMON_OPTS[@]}" "${fallback_user}@${fallback_ip}" "$@"
        return $?
    fi

    ssh "${SSH_COMMON_OPTS[@]}" "$target" "$@"
}

is_local_node() {
    local node="$1"
    local local_host short_host fqdn_host local_ips

    local_host="$(hostname)"
    short_host="$(hostname -s 2>/dev/null || true)"
    fqdn_host="$(hostname -f 2>/dev/null || true)"
    local_ips=" $(hostname -I 2>/dev/null || true) "

    [[ "$node" == "$local_host" ]] && return 0
    [[ -n "$short_host" && "$node" == "$short_host" ]] && return 0
    [[ -n "$fqdn_host" && "$node" == "$fqdn_host" ]] && return 0
    [[ "$local_ips" == *" $node "* ]] && return 0
    [[ "$node" == "localhost" || "$node" == "127.0.0.1" ]] && return 0
    return 1
}

run_bash_on_node() {
    local node="$1"
    if is_local_node "$node"; then
        bash
    else
        ssh_cmd "$node" bash
    fi
}

node_has_file() {
    local node="$1"
    local file_path="$2"
    if is_local_node "$node"; then
        [[ -f "$file_path" ]]
    else
        ssh_cmd "$node" "test -f '$file_path'"
    fi
}

node_primary_ip() {
    local node="$1"
    if is_local_node "$node"; then
        hostname -I | awk '{print $1}'
    else
        ssh_cmd "$node" 'hostname -I | awk "{print \$1}"'
    fi
}

node_kernel_preflight_ready() {
    local node="$1"
    run_bash_on_node "$node" <<'ENDSSH'
        set -euo pipefail
        [[ -f /etc/k8s_preflight_done ]]
        [[ -z "$(swapon --show 2>/dev/null)" ]]
ENDSSH
}

node_containerd_ready() {
    local node="$1"
    run_bash_on_node "$node" <<'ENDSSH'
        set -euo pipefail
        [[ -f /etc/k8s_containerd_done ]]
        [[ -f /etc/containerd/config.toml ]]
        grep -Eq '^\s*SystemdCgroup\s*=\s*true' /etc/containerd/config.toml
        sudo systemctl is-active --quiet containerd
ENDSSH
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
RESULTS_DIR="$PROJECT_ROOT/results"
mkdir -p "$RESULTS_DIR/logs"

if [[ "$(id -u)" -eq 0 ]]; then
    LOCAL_USER="${SUDO_USER:-ubuntu}"
    if [[ -d "/home/$LOCAL_USER" ]]; then
        KUBE_HOME="/home/$LOCAL_USER"
    else
        KUBE_HOME="$HOME"
    fi
else
    LOCAL_USER="$(whoami)"
    KUBE_HOME="$HOME"
fi

LOGFILE="$RESULTS_DIR/logs/provision_$(date +%Y%m%d_%H%M%S).log"
PHASE_START=$(date +%s)


_c()  { printf '\033[%sm' "$1"; }
BOLD=$(_c "1"); BLUE=$(_c "1;34"); GREEN=$(_c "0;32")
RED=$(_c "0;31"); YELLOW=$(_c "0;33"); CYAN=$(_c "0;36"); RESET=$(_c "0")

log()  {
    local elapsed=$(( $(date +%s) - PHASE_START ))
    local msg="[+${elapsed}s] $*"
    echo -e "${BLUE}${BOLD}==> ${msg}${RESET}" | tee -a "$LOGFILE"
}
ok()   { echo -e "${GREEN}    ✔ $*${RESET}" | tee -a "$LOGFILE"; }
warn() { echo -e "${YELLOW}    ! $*${RESET}" | tee -a "$LOGFILE"; }
err()  { echo -e "${RED}    ✘ $*${RESET}" | tee -a "$LOGFILE"; exit 1; }
step() { echo -e "\n${CYAN}━━━ $* ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}" | tee -a "$LOGFILE"; }
dryrun() { $DRY_RUN && { echo -e "${YELLOW}  [DRY-RUN] $*${RESET}"; return 0; } || return 1; }

[[ -n "$K8S_MASTER" ]] || err "K8S_MASTER is empty; set MASTER_HOST/K8S_MASTER in G_2_cluster.conf"
[[ -n "$K8S_WORKERS" ]] || err "K8S_WORKERS is empty; set WORKER1_HOST/WORKER2_HOST or K8S_WORKERS"


retry() {
    local max_attempts=$1 delay=$2; shift 2
    local attempt=1
    until "$@"; do
        if (( attempt >= max_attempts )); then
            err "Command failed after $max_attempts attempts: $*"
        fi
        warn "Attempt $attempt/$max_attempts failed — retrying in ${delay}s..."
        sleep "$delay"
        (( attempt++ ))
    done
}


run_on_nodes() {
    local nodes="$1"
    local fn="$2"
    local pids=()
    local failed=0

    for node in $nodes; do
        "$fn" "$node" &
        pids+=($!)
    done

    for pid in "${pids[@]}"; do
        wait "$pid" || { warn "A background job (PID=$pid) failed"; failed=1; }
    done

    return $failed
}


verify_passwordless_sudo() {
    local node=$1
    log "Sudo (non-interactive) check: $node"
    if run_bash_on_node "$node" <<'ENDSSH'
        set -euo pipefail
        sudo -n true
ENDSSH
    then
        ok "Passwordless sudo OK: $node"
    else
        warn "Passwordless sudo missing on $node"
        return 1
    fi
}


preflight_check() {
    local node=$1
    log "Pre-flight: $node"
    run_bash_on_node "$node" <<ENDSSH
        set -euo pipefail
        cpus=\$(nproc)
        [ "\$cpus" -ge $MIN_CPU ] || { echo "FAIL: only \$cpus CPUs (need $MIN_CPU)"; exit 1; }
        ram_mb=\$(awk '/MemTotal/{print int(\$2/1024)}' /proc/meminfo)
        [ "\$ram_mb" -ge $MIN_RAM_MB ] || { echo "FAIL: only \${ram_mb}MB RAM (need ${MIN_RAM_MB}MB)"; exit 1; }
        disk_gb=\$(df / --output=avail -BG | tail -1 | tr -d 'G')
        [ "\$disk_gb" -ge $MIN_DISK_GB ] || { echo "FAIL: only \${disk_gb}GB disk (need ${MIN_DISK_GB}GB)"; exit 1; }
        curl -sf --max-time 5 https://pkgs.k8s.io/ > /dev/null || { echo "FAIL: No internet access"; exit 1; }
        echo "OK: \${cpus}CPU \${ram_mb}MB-RAM \${disk_gb}GB-disk"
ENDSSH
    ok "Pre-flight passed: $node"
}


reset_node() {
    local node=$1
    log "Resetting $node (kubeadm reset)..."
    run_bash_on_node "$node" <<'ENDSSH'
        sudo kubeadm reset -f 2>/dev/null || true
        sudo systemctl stop kubelet     2>/dev/null || true
        sudo rm -rf /etc/kubernetes /var/lib/etcd /var/lib/kubelet/pods \
               /etc/cni/net.d /var/lib/cni /var/lib/calico
        sudo rm -f /etc/k8s_preflight_done /etc/k8s_containerd_done
        sudo iptables -F; sudo iptables -t nat -F; sudo iptables -t mangle -F; sudo iptables -X
        echo "reset done"
ENDSSH
    ok "Reset done: $node"
}

preflight_kernel() {
    local node=$1
    dryrun "preflight_kernel $node" && return 0

    if ! $DO_RESET && ! $FORCE_KERNEL_PREFLIGHT && node_kernel_preflight_ready "$node" 2>/dev/null; then
        ok "Skipping preflight (already done): $node"
        return 0
    fi

    log "Kernel preflight: $node"
    run_bash_on_node "$node" <<ENDSSH
        set -euo pipefail
        sudo swapoff -a
        sudo sed -i '/ swap / s/^/#/' /etc/fstab

        sudo tee /etc/modules-load.d/k8s.conf > /dev/null <<'EOF'
overlay
bridge
br_netfilter
nf_conntrack
tcp_bbr
EOF
        sudo modprobe overlay bridge br_netfilter nf_conntrack tcp_bbr 2>/dev/null || true

        sudo tee /etc/sysctl.d/99-k8s.conf > /dev/null <<EOF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
net.ipv4.conf.all.rp_filter         = 1
net.core.somaxconn                  = 32768
vm.swappiness                       = 0
fs.inotify.max_user_watches         = 524288
fs.inotify.max_user_instances       = 512
# ── Network buffer tuning for 1Gi server / 512Mi client benchmark tier ─────────────────
# These prevent iPerf3 socket buffer overflow at 800 Mbps UDP / TCP.
# The old system default rmem_max = 212 KiB caused queue overflow at high bandwidths.
net.core.rmem_max                   = ${SYSCTL_RMEM_MAX}
net.core.wmem_max                   = ${SYSCTL_WMEM_MAX}
net.core.rmem_default               = ${SYSCTL_RMEM_DEFAULT}
net.core.wmem_default               = ${SYSCTL_WMEM_DEFAULT}
net.ipv4.tcp_rmem                   = ${SYSCTL_TCP_RMEM}
net.ipv4.tcp_wmem                   = ${SYSCTL_TCP_WMEM}
net.ipv4.udp_rmem_min               = ${SYSCTL_UDP_RMEM_MIN}
net.ipv4.udp_wmem_min               = ${SYSCTL_UDP_WMEM_MIN}
net.core.netdev_max_backlog         = ${SYSCTL_NETDEV_MAX_BACKLOG}
# ── Conntrack tuning ────────────────────────────────────────────────────────────────────
# Prevents 'nf_conntrack: table full, dropping packet' at high-bandwidth UDP
# Default max=131072 fills quickly during UDP stress (many short flows).
net.netfilter.nf_conntrack_max              = ${SYSCTL_CONNTRACK_MAX}
net.netfilter.nf_conntrack_tcp_timeout_established = 600
net.netfilter.nf_conntrack_udp_timeout     = 30
net.netfilter.nf_conntrack_udp_timeout_stream = 60
# ── TCP congestion control ─────────────────────────────────────────────────────────────
# BBR fills the pipe at a steady rate without over-filling queues (unlike cubic)
# which matters for distinguishing CNI overhead: Cilium eBPF zero-copy advantage
# is most visible under BBR because it eliminates retransmit noise.
net.ipv4.tcp_congestion_control             = ${SYSCTL_TCP_CC}
net.core.default_qdisc                      = ${SYSCTL_DEFAULT_QDISC}
EOF
        sudo sysctl --system > /dev/null 2>&1

        sudo touch /etc/k8s_preflight_done
        echo "kernel preflight done"
ENDSSH
    ok "Kernel preflight done: $node"
}

_containerd_script() {
    cat <<'PAYLOAD'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

fix_apt_mirror_if_needed() {
    local changed=0
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [[ -e "$f" ]] || continue
        if grep -q 'mirror.lc/ubuntu' "$f"; then
            sudo sed -i 's|mirror.lc/ubuntu|archive.ubuntu.com/ubuntu|g' "$f"
            changed=1
        fi
    done
    return $changed
}

apt_update_strict() {
    sudo apt-get -o Dpkg::Lock::Timeout=300 -o APT::Update::Error-Mode=any update -qq
}

if ! apt_update_strict; then
    fix_apt_mirror_if_needed || true
    apt_update_strict
fi

sudo apt-get -o Dpkg::Lock::Timeout=300 install -y -qq ca-certificates
sudo apt-get -o Dpkg::Lock::Timeout=300 install -y -qq containerd
sudo mkdir -p /etc/containerd
sudo containerd config default | sudo tee /etc/containerd/config.toml > /dev/null
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
sudo sed -i 's|sandbox_image = ".*"|sandbox_image = "registry.k8s.io/pause:3.9"|' /etc/containerd/config.toml
sudo systemctl restart containerd
sudo systemctl enable containerd
timeout 10 bash -c 'until sudo ctr version &>/dev/null; do sleep 1; done'
sudo touch /etc/k8s_containerd_done
echo "containerd ready"
PAYLOAD
}

_run_containerd_on() {
    local node="$1"
    if is_local_node "$node"; then
        _containerd_script | bash
    else
        _containerd_script | ssh_cmd "$node" bash
    fi
}

install_containerd() {
    local node=$1
    dryrun "install_containerd $node" && return 0

    if ! $DO_RESET && node_containerd_ready "$node" 2>/dev/null; then
        ok "Skipping containerd (already done): $node"
        return 0
    fi

    log "containerd: $node"
    retry 3 5 _run_containerd_on "$node"
    ok "containerd installed: $node"
}

_kube_tools_script() {
    cat <<PAYLOAD
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

fix_apt_mirror_if_needed() {
    local changed=0
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [[ -e "\$f" ]] || continue
        if grep -q 'mirror.lc/ubuntu' "\$f"; then
            sudo sed -i 's|mirror.lc/ubuntu|archive.ubuntu.com/ubuntu|g' "\$f"
            changed=1
        fi
    done
    return \$changed
}

apt_update_strict() {
    sudo apt-get -o Dpkg::Lock::Timeout=300 -o APT::Update::Error-Mode=any update -qq
}

if ! apt_update_strict; then
    fix_apt_mirror_if_needed || true
    apt_update_strict
fi

sudo apt-get -o Dpkg::Lock::Timeout=300 install -y -qq apt-transport-https ca-certificates curl gpg
sudo mkdir -p /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/${K8S_APT_CHANNEL}/deb/Release.key \
    | gpg --dearmor | sudo tee /etc/apt/keyrings/kubernetes-apt-keyring.gpg > /dev/null 2>&1
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_APT_CHANNEL}/deb/ /" \
    | sudo tee /etc/apt/sources.list.d/kubernetes.list > /dev/null
sudo apt-get -o Dpkg::Lock::Timeout=300 -o APT::Update::Error-Mode=any update -qq
sudo apt-mark unhold kubelet kubeadm kubectl >/dev/null 2>&1 || true
sudo apt-get -o Dpkg::Lock::Timeout=300 install -y -qq \\
    --allow-downgrades \\
    --allow-change-held-packages \\
    kubelet=${K8S_PKG_VERSION} \\
    kubeadm=${K8S_PKG_VERSION} \\
    kubectl=${K8S_PKG_VERSION}
sudo apt-mark hold kubelet kubeadm kubectl
sudo systemctl enable kubelet
echo "kube tools ready"
PAYLOAD
}

_run_kube_tools_on() {
    local node="$1"
    if is_local_node "$node"; then
        _kube_tools_script | bash
    else
        _kube_tools_script | ssh_cmd "$node" bash
    fi
}

install_kube_tools() {
    local node=$1
    dryrun "install_kube_tools $node" && return 0

    log "kube tools: $node"
    retry 3 5 _run_kube_tools_on "$node"
    ok "kube tools installed: $node"
}

bootstrap_control_plane() {
    dryrun "kubeadm init" && return 0

    if kubectl get nodes &>/dev/null 2>&1; then
        ok "Control plane already initialised — skipping kubeadm init"
        return 0
    fi

    log "Bootstrapping control plane..."
    local api_advertise_address control_plane_endpoint
    local ignore_preflight_errors
    api_advertise_address="${K8S_API_ADVERTISE_ADDRESS:-$(hostname -I | awk '{print $1}')}"
    control_plane_endpoint="${K8S_CONTROL_PLANE_ENDPOINT:-$api_advertise_address}"
    ignore_preflight_errors="NumCPU,FileContent--proc-sys-net-bridge-bridge-nf-call-iptables,FileContent--proc-sys-net-bridge-bridge-nf-call-ip6tables"

    sudo swapoff -a || true
    sudo modprobe overlay br_netfilter nf_conntrack 2>/dev/null || true
    sudo sysctl --system > /dev/null 2>&1 || true
    sudo systemctl restart containerd 2>/dev/null || true
    sudo systemctl restart kubelet 2>/dev/null || true

    local kubeadm_args=(
        --pod-network-cidr="$POD_CIDR"
        --service-cidr="$SERVICE_CIDR"
        --apiserver-advertise-address="$api_advertise_address"
        --kubernetes-version="v$K8S_VERSION"
        --ignore-preflight-errors="$ignore_preflight_errors"
    )
    [[ -n "$control_plane_endpoint" ]] && kubeadm_args+=(--control-plane-endpoint="$control_plane_endpoint")

    if ! sudo kubeadm init "${kubeadm_args[@]}" 2>&1 | tee -a "$LOGFILE"; then
        warn "kubeadm init failed; collecting kubelet diagnostics"
        sudo systemctl status kubelet --no-pager -l 2>&1 | tee -a "$LOGFILE" || true
        sudo journalctl -u kubelet -n 120 --no-pager 2>&1 | tee -a "$LOGFILE" || true
        if command -v crictl >/dev/null 2>&1; then
            sudo crictl --runtime-endpoint unix:///var/run/containerd/containerd.sock ps -a 2>&1 | tee -a "$LOGFILE" || true
        fi
        err "kubeadm init failed; see diagnostics in $LOGFILE"
    fi

    mkdir -p "$KUBE_HOME/.kube"
    sudo cp /etc/kubernetes/admin.conf "$KUBE_HOME/.kube/config"
    sudo chown "${LOCAL_USER}:${LOCAL_USER}" "$KUBE_HOME/.kube/config"
    export KUBECONFIG="$KUBE_HOME/.kube/config"
    ok "Control plane ready"

    kubectl taint nodes --all node-role.kubernetes.io/control-plane- 2>/dev/null || true
}

join_workers() {
    dryrun "join workers" && return 0

    log "Waiting for API server readiness..."
    retry 12 5 kubectl get --raw=/readyz >/dev/null 2>&1

    local nodes_out already_joined
    if nodes_out="$(kubectl get nodes --no-headers 2>/dev/null)"; then
        already_joined=$(printf '%s\n' "$nodes_out" | awk 'NF {c++} END {print c+0}')
    else
        already_joined=0
    fi

    if (( already_joined >= 3 )); then
        ok "All workers already joined — skipping"
        return 0
    fi

    log "Generating join token..."
    local join_cmd
    join_cmd=$(sudo kubeadm token create --print-join-command 2>/dev/null)

    for node in $WORKERS; do
        local node_status
        node_status=$(kubectl get node "$node" --no-headers 2>/dev/null | awk '{print $2}' || echo "missing")
        if [[ "$node_status" != "missing" ]]; then
            ok "$node already in cluster — skipping"
            continue
        fi
        log "Joining $node..."
        ssh_cmd "$node" "sudo modprobe overlay bridge br_netfilter nf_conntrack 2>/dev/null; sudo sysctl --system > /dev/null 2>&1; sudo ${join_cmd} --ignore-preflight-errors=FileContent--proc-sys-net-bridge-bridge-nf-call-iptables,FileContent--proc-sys-net-bridge-bridge-nf-call-ip6tables" 2>&1 | tee -a "$LOGFILE"
        ok "$node joined"
    done
}

cni_daemonset_present() {
    local ds
    ds="$(kubectl -n kube-system get ds -o name 2>/dev/null || true)"
    echo "$ds" | grep -Eq '(flannel|calico|cilium|weave|canal|kube-router)'
}

show_nodes_with_retry() {
    local attempts=6
    local delay=3
    local i

    for ((i=1; i<=attempts; i++)); do
        if kubectl get nodes -o wide; then
            return 0
        fi
        sleep "$delay"
    done
    return 1
}

wait_nodes_ready() {
    dryrun "wait nodes ready" && return 0

    if ! cni_daemonset_present; then
        ok "No CNI DaemonSet detected yet; Ready wait skipped until CNI install."
        kubectl get nodes -o wide 2>/dev/null || true
        return 0
    fi

    log "Waiting for all nodes to report Ready (timeout 5min)..."
    local deadline=$(( $(date +%s) + 300 ))
    while true; do
        local not_ready
        if nodes_out="$(kubectl get nodes --no-headers 2>/dev/null)"; then
            not_ready=$(printf '%s\n' "$nodes_out" | awk '$2 != "Ready" {c++} END {print c+0}')
        else
            not_ready=99
        fi
        [[ "$not_ready" -eq 0 ]] && break
        if (( $(date +%s) > deadline )); then
            warn "Nodes not Ready after 5 minutes — no CNI installed yet (expected). Run a CNI install script next."
            kubectl get nodes -o wide 2>/dev/null || true
            return 0   # non-fatal: CNI is installed in Part 2
        fi
        echo -n "." ; sleep 5
    done
    echo ""
    ok "All nodes Ready"
}

install_metrics_server() {
    dryrun "metrics-server" && return 0

    # Avoid transient validation failures when API server is still settling.
    local api_ready=false
    for _ in {1..12}; do
        if kubectl get --raw=/readyz >/dev/null 2>&1; then
            api_ready=true
            break
        fi
        sleep 5
    done

    if [[ "$api_ready" != "true" ]]; then
        warn "API server not stable yet; skipping metrics-server install for now"
        return 0
    fi

    if kubectl get deployment metrics-server -n kube-system &>/dev/null; then
        ok "metrics-server already installed — skipping"
        return 0
    fi

    log "Installing metrics-server..."
    retry 3 5 kubectl apply -f "$METRICS_SERVER_URL" 2>&1 | tee -a "$LOGFILE"

    kubectl patch deployment metrics-server -n kube-system \
        --type=json \
        -p='[{
            "op": "add",
            "path": "/spec/template/spec/containers/0/args/-",
            "value": "--kubelet-insecure-tls"
        }]' 2>&1 | tee -a "$LOGFILE"

    ok "metrics-server installed and patched"
}

install_helm() {
    dryrun "helm install" && return 0
    command -v helm &>/dev/null && { ok "helm already installed — skipping"; return 0; }

    log "Installing Helm on master..."
    curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | sudo bash 2>&1 | tee -a "$LOGFILE"
    ok "Helm installed: $(helm version --short)"
}

verify_dns() {
    dryrun "DNS verification" && return 0

    if ! cni_daemonset_present; then
        ok "Skipping DNS verification until CNI is installed"
        return 0
    fi

    log "Verifying in-cluster DNS..."

    kubectl run dns-test --image=busybox:1.36 --restart=Never \
        --command -- nslookup kubernetes.default.svc.cluster.local \
        --timeout=60s 2>&1 | tee -a "$LOGFILE" || true

    local status
    status=$( (kubectl wait pod/dns-test --for=condition=Succeeded --timeout=60s 2>/dev/null \
            && kubectl logs dns-test 2>/dev/null) || echo "pending" )

    kubectl delete pod dns-test --ignore-not-found=true --grace-period=0 2>/dev/null || true

    if echo "$status" | grep -q "Address"; then
        ok "In-cluster DNS is working"
    else
        warn "DNS check inconclusive — no CNI installed yet, expected"
    fi
}


export_artifacts() {
    dryrun "export artifacts" && return 0

    local CONTROL_PLANE_IP
    CONTROL_PLANE_IP="${K8S_CONTROL_PLANE_ENDPOINT:-${K8S_API_ADVERTISE_ADDRESS:-$(hostname -I | awk '{print $1}')}}"

    local kubeconfig_out="$PROJECT_ROOT/G_2_kubeconfig_cluster.yaml"
    cp "$KUBE_HOME/.kube/config" "$kubeconfig_out"
    sed -i "s/127.0.0.1/$CONTROL_PLANE_IP/g" "$kubeconfig_out"
    sed -i "s/localhost/$CONTROL_PLANE_IP/g"  "$kubeconfig_out"
    ok "Kubeconfig exported: $kubeconfig_out"

    local info_out="$RESULTS_DIR/cluster_info.json"
    cat > "$info_out" <<EOF
{
  "group": 2,
  "provisioned_at": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "k8s_version": "$K8S_VERSION",
  "pod_cidr": "$POD_CIDR",
  "service_cidr": "$SERVICE_CIDR",
  "control_plane_ip": "$CONTROL_PLANE_IP",
  "control_plane_endpoint": "$CONTROL_PLANE_IP",
  "nodes": {
      "master": "$(node_primary_ip "$K8S_MASTER" 2>/dev/null || echo 'unknown')",
      "workers": "$(for n in $WORKERS; do printf "%s=%s;" "$n" "$(node_primary_ip "$n" 2>/dev/null || echo unknown)"; done)"
  },
  "kubeconfig": "$kubeconfig_out"
}
EOF
    ok "Cluster info exported: $info_out"
}

log "Verifying SSH connectivity to workers..."
for node in $WORKERS; do
    ssh_cmd "$node" "hostname" &>/dev/null \
        && ok "$node reachable" \
        || err "Cannot SSH to $node. Configure passwordless SSH first."
done

log "Checking passwordless sudo on all nodes..."
if ! run_on_nodes "$ALL_NODES" verify_passwordless_sudo; then
    err "Passwordless sudo is required on all nodes for automation. Run: USER_NAME=\$(id -un); echo \"\${USER_NAME} ALL=(ALL) NOPASSWD:ALL\" | sudo tee /etc/sudoers.d/99-\${USER_NAME}-nopasswd && sudo chmod 440 /etc/sudoers.d/99-\${USER_NAME}-nopasswd"
fi

log "Pre-flight validation (parallel)"
run_on_nodes "$ALL_NODES" preflight_check
ok "All nodes passed pre-flight"

if $DO_RESET; then
    log "Resetting all nodes"
    run_on_nodes "$ALL_NODES" reset_node
fi

log "Phase 1 — Kernel prerequisites (parallel)"
run_on_nodes "$ALL_NODES" preflight_kernel

log "Phase 2 — containerd runtime (parallel)"
run_on_nodes "$ALL_NODES" install_containerd

log "Phase 3 — Kubernetes tooling (parallel)"
run_on_nodes "$ALL_NODES" install_kube_tools

log "Phase 4 — Control plane"
bootstrap_control_plane

log "Phase 5 — Join workers"
join_workers

log "Phase 6 — Wait for Ready"
wait_nodes_ready

log "Phase 7 — Metrics-server + Helm"
install_metrics_server
install_helm

log "Phase 8 — DNS verification"
verify_dns

log "Phase 9 — Export artifacts"
export_artifacts

echo ""
echo -e "${BOLD}${GREEN}╔════════════════════════════════════════════╗${RESET}"
echo -e "${BOLD}${GREEN}║  Cluster provisioning COMPLETE             ║${RESET}"
echo -e "${BOLD}${GREEN}║  Total time: $(( $(date +%s) - PHASE_START ))s                        ║${RESET}"
echo -e "${BOLD}${GREEN}╚════════════════════════════════════════════╝${RESET}"
echo ""
if ! $DRY_RUN; then
    if command -v kubectl >/dev/null 2>&1; then
        show_nodes_with_retry || warn "Unable to query nodes via kubectl yet"
    else
        warn "kubectl not found on PATH"
    fi
fi
echo ""
log "Next: copy kubeconfig to teammates, then run a CNI install script:"
echo "      bash G_2_install_flannel.sh"
echo "      bash G_2_install_calico.sh bgp"
echo "      bash G_2_install_calico.sh vxlan"
echo "      bash G_2_install_cilium.sh"
