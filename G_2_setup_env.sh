#!/bin/bash
# =============================================================================
# G_2_setup_env.sh — One-shot cluster bootstrap: SSH keys, /etc/hosts, sudo, env
# Group 2 | Utility
#
# Run this ONCE after editing G_2_cluster.conf (new network, new machines, new IPs).
# It automates everything that was previously manual:
#
#   Step 1 — Validate G_2_cluster.conf
#   Step 2 — Generate SSH keypair (if not present)
#   Step 3 — Write ~/.ssh/config from G_2_cluster.conf
#   Step 4 — Copy SSH key to workers (prompts for SSH password once per worker)
#   Step 5 — Write /etc/hosts on ALL nodes (master + workers)
#   Step 6 — Set Kubernetes hostnames on workers (via SSH)
#   Step 7 — Setup passwordless sudo on all nodes
#   Step 8 — Write ~/grs_env.sh from G_2_cluster.conf
#   Step 9 — Verify everything works (connectivity + sudo)
#
# Usage:
#   bash G_2_setup_env.sh             # full setup
#   bash G_2_setup_env.sh --skip-sudo # skip sudo setup (if already configured)
#   bash G_2_setup_env.sh --verify    # only run step 9 (connectivity check)
#   bash G_2_setup_env.sh --dry-run   # print actions without executing
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="$SCRIPT_DIR/G_2_cluster.conf"

# ── Parse flags ───────────────────────────────────────────────────────────────
SKIP_SUDO=false
VERIFY_ONLY=false
DRY_RUN=false

for arg in "$@"; do
    case "$arg" in
        --skip-sudo)  SKIP_SUDO=true ;;
        --verify)     VERIFY_ONLY=true ;;
        --dry-run)    DRY_RUN=true ;;
        *) echo "Unknown flag: $arg"; exit 1 ;;
    esac
done

# ── Colours ───────────────────────────────────────────────────────────────────
_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); C=$(_c "1;34"); G=$(_c "0;32"); R=$(_c "0;31"); Y=$(_c "0;33"); X=$(_c "0")
ts()   { date '+%H:%M:%S'; }
log()  { echo -e "${C}${B}[$(ts)] ==> $*${X}"; }
ok()   { echo -e "${G}  ✔ $*${X}"; }
warn() { echo -e "${Y}  ! $*${X}"; }
err()  { echo -e "${R}  ✘ $*${X}"; exit 1; }
step() { echo -e "\n${C}${B}━━━ Step $* ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${X}"; }
cmd()  { $DRY_RUN && { echo -e "${Y}  [DRY-RUN] $*${X}"; return 0; }; eval "$@"; }

echo ""
echo -e "${C}${B}╔══════════════════════════════════════════════════════════════╗${X}"
echo -e "${C}${B}║  GRS Cluster Environment Setup                              ║${X}"
echo -e "${C}${B}╚══════════════════════════════════════════════════════════════╝${X}"
echo ""

# ── Step 1: Load and validate G_2_cluster.conf ────────────────────────────────────
step "1 — Loading G_2_cluster.conf"

[[ -f "$CONF" ]] || err "G_2_cluster.conf not found at $CONF — create it first"

# shellcheck source=/dev/null
source "$CONF"

# Validate required fields are set and non-empty
for var in MASTER_HOST MASTER_IP MASTER_USER \
           WORKER1_HOST WORKER1_IP WORKER1_USER \
           WORKER2_HOST WORKER2_IP WORKER2_USER; do
    [[ -n "${!var:-}" ]] || err "G_2_cluster.conf: $var is not set"
    [[ "${!var}" != CHANGE_ME* ]] || err "G_2_cluster.conf: $var still has placeholder value"
done

ok "G_2_cluster.conf loaded"
echo -e "${Y}  Master:  $MASTER_HOST ($MASTER_IP) — user: $MASTER_USER${X}"
echo -e "${Y}  Worker1: $WORKER1_HOST ($WORKER1_IP) — user: $WORKER1_USER${X}"
echo -e "${Y}  Worker2: $WORKER2_HOST ($WORKER2_IP) — user: $WORKER2_USER${X}"

POD_CIDR="${POD_CIDR:-10.244.0.0/16}"
SERVICE_CIDR="${SERVICE_CIDR:-10.96.0.0/12}"
K8S_VERSION="${K8S_VERSION:-1.29.0}"

LOCAL_HOST="$(hostname)"
LOCAL_SHORT="$(hostname -s 2>/dev/null || true)"
LOCAL_FQDN="$(hostname -f 2>/dev/null || true)"
LOCAL_IPS=" $(hostname -I 2>/dev/null || true) "

is_local_target() {
    local target_host="$1"
    local target_ip="${2:-}"

    [[ "$target_host" == "localhost" || "$target_host" == "127.0.0.1" ]] && return 0
    [[ "$target_host" == "$LOCAL_HOST" ]] && return 0
    [[ -n "$LOCAL_SHORT" && "$target_host" == "$LOCAL_SHORT" ]] && return 0
    [[ -n "$LOCAL_FQDN" && "$target_host" == "$LOCAL_FQDN" ]] && return 0

    if [[ -n "$target_ip" && "$LOCAL_IPS" == *" $target_ip "* ]]; then
        return 0
    fi
    return 1
}

if $VERIFY_ONLY; then
    log "Skipping to verification (--verify mode)"
    # Jump straight to step 9
fi

# ── Step 2: Generate SSH keypair ──────────────────────────────────────────────
step "2 — SSH keypair"

SSH_KEY="${SSH_KEY_PATH:-$HOME/.ssh/id_ed25519}"
SSH_DIR="$(dirname "$SSH_KEY")"

if [[ -f "$SSH_KEY" ]]; then
    ok "SSH key already exists: $SSH_KEY"
elif $VERIFY_ONLY; then
    warn "SSH key not found at $SSH_KEY"
else
    cmd "mkdir -p \"$SSH_DIR\""
    cmd "chmod 700 \"$SSH_DIR\""
    if ! $DRY_RUN; then
        ssh-keygen -t ed25519 -N "" -f "$SSH_KEY"
    fi
    ok "SSH key generated: $SSH_KEY"
fi

PUB_KEY="${SSH_KEY}.pub"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no)
[[ -f "$SSH_KEY" ]] && SSH_OPTS+=(-i "$SSH_KEY")

remote_exec() {
    local host="$1"
    local user="$2"
    local ip="$3"
    shift 3

    if ssh "${SSH_OPTS[@]}" "$host" "$@"; then
        return 0
    fi
    ssh "${SSH_OPTS[@]}" "${user}@${ip}" "$@"
}

# ── Step 3: Write ~/.ssh/config ───────────────────────────────────────────────
step "3 — Writing ~/.ssh/config"

if ! $VERIFY_ONLY; then
    cmd "mkdir -p ~/.ssh && chmod 700 ~/.ssh"
    if ! $DRY_RUN; then
        # Preserve any non-GRS entries and rewrite GRS block.
        # Keep managed block first so stale older Host entries cannot override
        # HostName/User for k8s aliases.
        TMPCONF=$(mktemp)
        TMPCONF_REST=$(mktemp)

        if [[ -f ~/.ssh/config ]]; then
            sed '/# BEGIN GRS CLUSTER/,/# END GRS CLUSTER/d' ~/.ssh/config > "$TMPCONF_REST" || cat ~/.ssh/config > "$TMPCONF_REST"
        else
            : > "$TMPCONF_REST"
        fi

        cat > "$TMPCONF" <<EOF
# BEGIN GRS CLUSTER — managed by G_2_setup_env.sh, do not edit manually
Host $MASTER_HOST k8s-control-plane
  HostName $MASTER_IP
  User $MASTER_USER
  IdentityFile $SSH_KEY
  StrictHostKeyChecking no
  BatchMode yes

Host $WORKER1_HOST
  HostName $WORKER1_IP
  User $WORKER1_USER
  IdentityFile $SSH_KEY
  StrictHostKeyChecking no

Host $WORKER2_HOST
  HostName $WORKER2_IP
  User $WORKER2_USER
  IdentityFile $SSH_KEY
  StrictHostKeyChecking no
# END GRS CLUSTER
EOF

        if [[ -s "$TMPCONF_REST" ]]; then
            printf "\n" >> "$TMPCONF"
            cat "$TMPCONF_REST" >> "$TMPCONF"
        fi

        mv "$TMPCONF" ~/.ssh/config
        rm -f "$TMPCONF_REST"
        chmod 600 ~/.ssh/config
    fi
    ok "~/.ssh/config written"
else
    ok "~/.ssh/config (skipped in verify mode)"
fi

# ── Step 4: Copy SSH key to workers ──────────────────────────────────────────
step "4 — Distributing SSH key to workers"

if $VERIFY_ONLY; then
    ok "Skipping key copy (verify mode)"
else
    # Also add master's own key to authorized_keys (scripts SSH to master too)
    if ! $DRY_RUN; then
        mkdir -p ~/.ssh
        if [[ -f "$PUB_KEY" ]]; then
            if ! grep -qF "$(cat "$PUB_KEY")" ~/.ssh/authorized_keys 2>/dev/null; then
                cat "$PUB_KEY" >> ~/.ssh/authorized_keys
                chmod 600 ~/.ssh/authorized_keys
                ok "Master key added to own authorized_keys"
            else
                ok "Master key already in own authorized_keys"
            fi
        fi
    fi

    for entry in \
        "$WORKER1_USER@$WORKER1_IP:$WORKER1_HOST" \
        "$WORKER2_USER@$WORKER2_IP:$WORKER2_HOST"; do
        user_ip="${entry%%:*}"
        host="${entry##*:}"

        # Test if key auth already works
        if $DRY_RUN; then
            echo -e "${Y}  [DRY-RUN] verify key auth to $user_ip${X}"
        elif ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
                -i "$SSH_KEY" "$user_ip" "hostname" &>/dev/null; then
            ok "  $host: SSH key already authorized"
        else
            warn "  $host: key not yet authorized — will run ssh-copy-id (enter SSH password when prompted)"
            ssh-copy-id -i "$PUB_KEY" -o StrictHostKeyChecking=no "$user_ip" \
                || warn "  ssh-copy-id to $host failed — run manually: ssh-copy-id -i $PUB_KEY $user_ip"
        fi
    done
fi

# ── Step 5: Write /etc/hosts on all nodes ────────────────────────────────────
step "5 — Writing /etc/hosts on all nodes"

HOSTS_BLOCK="127.0.0.1 localhost
$MASTER_IP $MASTER_HOST k8s-control-plane
$WORKER1_IP $WORKER1_HOST
$WORKER2_IP $WORKER2_HOST"

apply_hosts() {
    local host="$1"
    local user="$2"
    local ip="$3"

    if $DRY_RUN; then
        echo -e "${Y}  [DRY-RUN] push /etc/hosts to $host (${ip})${X}"
        return 0
    fi

    if is_local_target "$host" "$ip"; then
        sudo tee /etc/hosts > /dev/null <<HOSTSEOF
$HOSTS_BLOCK
HOSTSEOF
        ok "  $host: /etc/hosts updated (local)"
        return 0
    fi

    if ssh "${SSH_OPTS[@]}" "$host" "sudo tee /etc/hosts > /dev/null << 'HOSTSEOF'
$HOSTS_BLOCK
HOSTSEOF" 2>/dev/null; then
        ok "  $host: /etc/hosts updated"
        return 0
    fi

    if ssh "${SSH_OPTS[@]}" "${user}@${ip}" "sudo tee /etc/hosts > /dev/null << 'HOSTSEOF'
$HOSTS_BLOCK
HOSTSEOF" 2>/dev/null; then
        ok "  $host: /etc/hosts updated via ${user}@${ip}"
        return 0
    fi

    warn "  Could not push /etc/hosts to $host (${ip}); verify SSH and sudo setup"
}

if ! $VERIFY_ONLY; then
    apply_hosts "$MASTER_HOST" "$MASTER_USER" "$MASTER_IP"
    apply_hosts "$WORKER1_HOST" "$WORKER1_USER" "$WORKER1_IP"
    apply_hosts "$WORKER2_HOST" "$WORKER2_USER" "$WORKER2_IP"
fi

# ── Step 6: Set hostnames on workers ─────────────────────────────────────────
step "6 — Setting Kubernetes hostnames on workers"

set_hostname() {
    local host="$1"
    local user="$2"
    local ip="$3"
    local target_hostname="$4"
    if $DRY_RUN; then
        echo -e "${Y}  [DRY-RUN] set hostname $target_hostname on $host${X}"
        return 0
    fi
    local current
    current=$(remote_exec "$host" "$user" "$ip" "hostname" 2>/dev/null || echo "unknown")
    if [[ "$current" == "$target_hostname" ]]; then
        ok "  $host: hostname already set to $target_hostname"
    else
        warn "  $host: current hostname='$current', setting to '$target_hostname'..."
        remote_exec "$host" "$user" "$ip" "sudo hostnamectl set-hostname '$target_hostname'" 2>/dev/null \
            && ok "  $host: hostname set to $target_hostname (reboot not required for kubeadm)" \
            || warn "  $host: failed to set hostname — do it manually: sudo hostnamectl set-hostname $target_hostname"
    fi
}

if ! $VERIFY_ONLY; then
    set_hostname "$WORKER1_HOST" "$WORKER1_USER" "$WORKER1_IP" "$WORKER1_HOST"
    set_hostname "$WORKER2_HOST" "$WORKER2_USER" "$WORKER2_IP" "$WORKER2_HOST"
fi

# ── Step 7: Passwordless sudo on all nodes ───────────────────────────────────
step "7 — Passwordless sudo on all nodes"

setup_local_sudo() {
    local user="$1"
    if $DRY_RUN; then
        echo -e "${Y}  [DRY-RUN] passwordless sudo for $user on local master${X}"
        return 0
    fi

    if sudo -n true &>/dev/null; then
        ok "  $MASTER_HOST: sudo already passwordless for $user"
        return 0
    fi

    warn "  $MASTER_HOST: sudo requires password — configuring passwordless sudo for $user"
    echo "${user} ALL=(ALL) NOPASSWD:ALL" | sudo tee "/etc/sudoers.d/99-${user}-nopasswd" > /dev/null \
        && sudo chmod 440 "/etc/sudoers.d/99-${user}-nopasswd" \
        && sudo visudo -cf "/etc/sudoers.d/99-${user}-nopasswd" > /dev/null \
        && ok "  $MASTER_HOST: passwordless sudo configured" \
        || warn "  $MASTER_HOST: failed to configure passwordless sudo automatically"
}

setup_sudo() {
    local host="$1"
    local user="$2"
    local ip="$3"
    if $DRY_RUN; then
        echo -e "${Y}  [DRY-RUN] passwordless sudo for $user on $host${X}"
        return 0
    fi
    # Test if already passwordless
    if remote_exec "$host" "$user" "$ip" "sudo -n true" &>/dev/null; then
        ok "  $host: sudo already passwordless for $user"
        return 0
    fi

    warn "  $host: sudo requires password — trying to set up passwordless sudo..."
    warn "  $host: You may be prompted for the sudo password on $host"
    # Use -t for a pty so sudo password prompt works
    if ssh -t -o ConnectTimeout=10 -o StrictHostKeyChecking=no "$host" \
        "echo '${user} ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/99-${user}-nopasswd > /dev/null && sudo chmod 440 /etc/sudoers.d/99-${user}-nopasswd && sudo visudo -cf /etc/sudoers.d/99-${user}-nopasswd" \
        || ssh -t -o ConnectTimeout=10 -o StrictHostKeyChecking=no "${user}@${ip}" \
        "echo '${user} ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/99-${user}-nopasswd > /dev/null && sudo chmod 440 /etc/sudoers.d/99-${user}-nopasswd && sudo visudo -cf /etc/sudoers.d/99-${user}-nopasswd"
    then
        ok "  $host: passwordless sudo configured"
    else
            warn "  $host: Could not set up passwordless sudo automatically."
            echo -e "${Y}  Run this manually on $host:${X}"
            echo "    USER_NAME=\$(id -un)"
            echo "    echo \"\${USER_NAME} ALL=(ALL) NOPASSWD:ALL\" | sudo tee /etc/sudoers.d/99-\${USER_NAME}-nopasswd"
            echo "    sudo chmod 440 /etc/sudoers.d/99-\${USER_NAME}-nopasswd"
    fi
}

if ! $VERIFY_ONLY && ! $SKIP_SUDO; then
    if is_local_target "$MASTER_HOST" "$MASTER_IP"; then
        local_master_user="$MASTER_USER"
        if [[ "$(id -un)" != "$MASTER_USER" ]]; then
            warn "  Local user ($(id -un)) differs from MASTER_USER ($MASTER_USER); configuring local user instead"
            local_master_user="$(id -un)"
        fi
        setup_local_sudo "$local_master_user"
    else
        warn "  Master appears remote from this shell; skipping local sudo setup for master"
    fi
    setup_sudo "$WORKER1_HOST" "$WORKER1_USER" "$WORKER1_IP"
    setup_sudo "$WORKER2_HOST" "$WORKER2_USER" "$WORKER2_IP"
elif $SKIP_SUDO; then
    warn "Skipping sudo setup (--skip-sudo)"
fi

# ── Step 8: Write ~/grs_env.sh ────────────────────────────────────────────────
step "8 — Writing ~/grs_env.sh"

if ! $VERIFY_ONLY && ! $DRY_RUN; then
    cat > ~/grs_env.sh <<EOF
# Auto-generated by G_2_setup_env.sh from G_2_cluster.conf — do not edit manually
# Re-generate with: bash $SCRIPT_DIR/G_2_setup_env.sh

export K8S_MASTER="$MASTER_HOST"
export K8S_WORKERS="$WORKER1_HOST $WORKER2_HOST"
export K8S_API_ADVERTISE_ADDRESS="$MASTER_IP"
export K8S_CONTROL_PLANE_ENDPOINT="$MASTER_IP"
export SSH_USER=""
export SSH_KEY="$SSH_KEY"
export POD_CIDR="$POD_CIDR"
export SERVICE_CIDR="$SERVICE_CIDR"
export K8S_VERSION="$K8S_VERSION"

# Auto-load if you add this to ~/.bashrc:
#   source ~/grs_env.sh
EOF
    ok "~/grs_env.sh written"
    echo -e "${Y}  Add to ~/.bashrc: source ~/grs_env.sh${X}"
else
    $DRY_RUN && echo -e "${Y}  [DRY-RUN] would write ~/grs_env.sh${X}" || ok "~/grs_env.sh (skipped in verify mode)"
fi

# ── Step 9: Verify everything ─────────────────────────────────────────────────
step "9 — Verifying connectivity"

PASS=0; FAIL=0

check() {
    local label="$1"; shift
    if $DRY_RUN; then
        echo -e "${Y}  [DRY-RUN] check: $label${X}"; return 0
    fi
    if "$@" &>/dev/null; then
        ok "  $label"
        (( PASS++ )) || true
    else
        warn "  FAIL: $label"
        (( FAIL++ )) || true
    fi
}

if is_local_target "$MASTER_HOST" "$MASTER_IP"; then
    check "$MASTER_HOST: local shell access" hostname
    check "$MASTER_HOST: passwordless sudo" sudo -n true
else
    check "SSH to $MASTER_HOST (key auth)" ssh -o BatchMode=yes -o ConnectTimeout=5 "$MASTER_HOST" hostname
    check "$MASTER_HOST: passwordless sudo" ssh -o BatchMode=yes "$MASTER_HOST" "sudo -n true"
fi
check "SSH to $WORKER1_HOST (key auth)" remote_exec "$WORKER1_HOST" "$WORKER1_USER" "$WORKER1_IP" "hostname"
check "SSH to $WORKER2_HOST (key auth)" remote_exec "$WORKER2_HOST" "$WORKER2_USER" "$WORKER2_IP" "hostname"
check "$WORKER1_HOST: passwordless sudo" remote_exec "$WORKER1_HOST" "$WORKER1_USER" "$WORKER1_IP" "sudo -n true"
check "$WORKER2_HOST: passwordless sudo" remote_exec "$WORKER2_HOST" "$WORKER2_USER" "$WORKER2_IP" "sudo -n true"

if ! $DRY_RUN; then
    if kubectl --request-timeout=10s cluster-info &>/dev/null; then
        check "kubectl cluster reachable" kubectl --request-timeout=15s get nodes
    else
        warn "kubectl: cluster not reachable (expected if no CNI installed yet)"
    fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
if (( FAIL == 0 )); then
    echo -e "${G}${B}╔══════════════════════════════════════════════════════════════╗${X}"
    echo -e "${G}${B}║  Environment setup COMPLETE — all checks passed             ║${X}"
    echo -e "${G}${B}╚══════════════════════════════════════════════════════════════╝${X}"
else
    echo -e "${Y}${B}╔══════════════════════════════════════════════════════════════╗${X}"
    echo -e "${Y}${B}║  Setup done — $FAIL check(s) failed (see warnings above)     ${X}"
    echo -e "${Y}${B}╚══════════════════════════════════════════════════════════════╝${X}"
fi
echo ""
echo -e "${C}Next steps:${X}"
echo "  1. source ~/grs_env.sh                  # load env into current shell"
echo "  2. bash G_2_reset_cluster.sh --force       # wipe + reinit cluster"
echo "     OR"
echo "  2. bash G_2_provision.sh --reset           # full provision (installs tools too)"
echo ""
echo -e "${C}To switch networks later:${X}"
echo "  1. Edit G_2_cluster.conf (update IPs/usernames)"
echo "  2. bash G_2_setup_env.sh                   # re-run this script"
echo "  3. bash G_2_reset_cluster.sh --force        # reinit with new IPs"
echo ""
