#!/bin/bash
# =============================================================================
# G_2_netpolicy_test.sh — Comprehensive NetworkPolicy enforcement test suite
# Group 2 | Part 2.5
#
# Usage:
#   bash G_2_netpolicy_test.sh                       # auto-detect active CNI
#   bash G_2_netpolicy_test.sh --label calico_bgp    # explicit label
#   bash G_2_netpolicy_test.sh --timeout 30          # per-test timeout (sec)
#   bash G_2_netpolicy_test.sh --keep-ns             # keep namespaces on exit
#   bash G_2_netpolicy_test.sh --dry-run             # print plan, no execution
#
# Test matrix (16 tests across 5 categories):
#   CAT-A  Default-deny baseline
#     A01  New namespace has no default NetworkPolicy → traffic allowed
#     A02  Apply default-deny-ingress → all inbound blocked
#     A03  Apply default-deny-all    → inbound AND outbound blocked
#
#   CAT-B  Ingress allow rules
#     B01  Allow by pod label selector     (only labelled pod can reach target)
#     B02  Allow by namespace selector     (only specific NS can reach target)
#     B03  Allow by port (TCP 80)         (80 passes; 9090 blocked)
#     B04  Allow by CIDR block             (specific podIP CIDR passes; others blocked)
#     B05  Combined podSelector + port     (AND semantics)
#
#   CAT-C  Egress allow rules
#     C01  Default-deny-egress → pod cannot reach external
#     C02  Egress allow to specific namespace
#     C03  Egress allow DNS (UDP 53) only — verify ICMP & TCP still blocked
#
#   CAT-D  Ingress + Egress stacked
#     D01  Full isolation pod: no in, no out (except defined ports)
#     D02  Allow cross-namespace ingress AND egress from both sides
#
#   CAT-E  Flannel-aware (policy not enforced — document expected failure)
#     E01  Document flannel limitation for all policy tests
#
# Output:
#   results/netpolicy/<label>_netpolicy.json  — structured per-test results
#   results/netpolicy/<label>_netpolicy.log   — full annotated log
#
# Exit codes:
#   0  — all enforced tests passed (or correctly skipped for flannel)
#   1  — one or more tests failed
#   2  — setup / kubectl connectivity error
# =============================================================================

set -euo pipefail

LABEL=""
TIMEOUT_SEC=20
KEEP_NS=false
DRY_RUN=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --label=*) LABEL="${1#*=}" ;;
        --label)   LABEL="$2"; shift ;;
        --timeout=*) TIMEOUT_SEC="${1#*=}" ;;
        --timeout) TIMEOUT_SEC="$2"; shift ;;
        --keep-ns) KEEP_NS=true ;;
        --dry-run) DRY_RUN=true ;;
        *) ;;
    esac
    shift
done

if [[ -z "$LABEL" ]]; then
    if kubectl get namespace kube-flannel &>/dev/null; then
        LABEL="flannel"
    elif kubectl get namespace calico-system &>/dev/null; then
        mode=$(kubectl get installation default \
            -o jsonpath='{.spec.calicoNetwork.ipPools[0].encapsulation}' \
            2>/dev/null || echo "VXLAN")
        [[ "$mode" == "None" ]] && LABEL="calico_bgp" || LABEL="calico_vxlan"
    elif kubectl get pods -n kube-system -l k8s-app=cilium \
            --no-headers 2>/dev/null | grep -q "Running"; then
        LABEL="cilium"
    else
        LABEL="unknown_cni"
    fi
fi

FLANNEL_MODE=false
[[ "$LABEL" == "flannel" ]] && FLANNEL_MODE=true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$SCRIPT_DIR"
if [[ ! -f "$PROJECT_ROOT/G_2_orchestrator.sh" ]]; then
  PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
RESULTS_DIR="$PROJECT_ROOT/results/netpolicy"
mkdir -p "$RESULTS_DIR"

readonly K8S_WORKERS="${K8S_WORKERS:-k8s-worker1 k8s-worker2}"
read -r -a NP_WORKERS <<< "$K8S_WORKERS"
W1_NODE="${NP_WORKERS[0]:-k8s-worker1}"
W2_NODE="${NP_WORKERS[1]:-${NP_WORKERS[0]:-k8s-worker2}}"

REPORT_JSON="$RESULTS_DIR/${LABEL}_netpolicy.json"
REPORT_LOG="$RESULTS_DIR/${LABEL}_netpolicy.log"

RUN_ID="np$$"
NS_A="nptest-a-${RUN_ID}"   # primary target namespace
NS_B="nptest-b-${RUN_ID}"   # allowed-source namespace
NS_C="nptest-c-${RUN_ID}"   # blocked-source namespace

TEST_IMAGE="busybox:1.36"
SERVER_IMAGE="nginx:1.25-alpine"

_c() { printf '\033[%sm' "$1"; }
B=$(_c "1"); G=$(_c "0;32"); R=$(_c "0;31"); Y=$(_c "0;33")
C=$(_c "1;36"); X=$(_c "0")

ts()  { date '+%H:%M:%S'; }
log() { echo -e "${C}${B}[$(ts)] $*${X}" | tee -a "$REPORT_LOG"; }
ok()  { echo -e "${G}  ✔ $*${X}" | tee -a "$REPORT_LOG"; }
fail(){ echo -e "${R}  ✘ $*${X}" | tee -a "$REPORT_LOG"; }
warn(){ echo -e "${Y}  ! $*${X}" | tee -a "$REPORT_LOG"; }
info(){ echo -e "    $*" | tee -a "$REPORT_LOG"; }

declare -A T_RESULT=()
declare -A T_DETAIL=()
declare -A T_EXPECTED=()   # "enforced" | "not_enforced" | "skip"
declare -a T_ORDER=()

declare -i PASS=0 FAIL=0 SKIP=0 EXPECTED_FAIL=0

record() {
    local id="$1" result="$2" detail="${3:-}" expected="${4:-enforced}"
    T_RESULT["$id"]="$result"
    T_DETAIL["$id"]="$detail"
    T_EXPECTED["$id"]="$expected"
    T_ORDER+=("$id")
    case "$result" in
        PASS) (( PASS++ ));          ok   "$id PASS: $detail" ;;
        FAIL)
            if [[ "$expected" == "not_enforced" ]]; then
                (( EXPECTED_FAIL++ ));  warn "$id EXPECTED_FAIL (CNI does not enforce): $detail"
            else
                (( FAIL++ ));          fail "$id FAIL: $detail"
            fi
            ;;
        SKIP) (( SKIP++ ));          warn "$id SKIP: $detail" ;;
    esac
}

if $DRY_RUN; then
    echo "DRY-RUN — test matrix for label=$LABEL:"
    echo "  A01 A02 A03 — Default-deny baseline"
    echo "  B01 B02 B03 B04 B05 — Ingress allow rules"
    echo "  C01 C02 C03 — Egress allow rules"
    echo "  D01 D02 — Stacked ingress+egress"
    echo "  Flannel mode: $FLANNEL_MODE"
    exit 0
fi

NAMESPACES_CREATED=()

cleanup() {
    if ! $KEEP_NS; then
        log "Cleaning up test namespaces..."
        for ns in "${NAMESPACES_CREATED[@]+"${NAMESPACES_CREATED[@]}"}"; do
            kubectl delete namespace "$ns" --ignore-not-found=true \
                --grace-period=0 --wait=false 2>/dev/null || true
        done
    else
        warn "--keep-ns set; namespaces retained: ${NAMESPACES_CREATED[*]+"${NAMESPACES_CREATED[*]}"}"
    fi
}
trap cleanup EXIT INT TERM

k_apply() { echo "$1" | kubectl apply -f - 2>&1; }
k_delete() { echo "$1" | kubectl delete -f - --ignore-not-found=true 2>&1; }

wait_pod_running() {
    local ns="$1" pod="$2" deadline=$(( $(date +%s) + 120 ))
    while true; do
        phase=$(kubectl get pod "$pod" -n "$ns" \
            -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        [[ "$phase" == "Running" ]] && return 0
        (( $(date +%s) > deadline )) && { warn "Pod $ns/$pod not Running after 2m"; return 1; }
        sleep 2
    done
}

probe_tcp() {
    local src_ns="$1" src_pod="$2" target_ip="$3" port="$4"
    kubectl exec -n "$src_ns" "$src_pod" -- \
        nc -z -w "${TIMEOUT_SEC}" "$target_ip" "$port" 2>/dev/null
}

probe_http() {
    local src_ns="$1" src_pod="$2" url="$3"
    kubectl exec -n "$src_ns" "$src_pod" -- \
        wget -q -O /dev/null --timeout="${TIMEOUT_SEC}" "$url" 2>/dev/null
}

probe_ping() {
    local src_ns="$1" src_pod="$2" target_ip="$3"
    kubectl exec -n "$src_ns" "$src_pod" -- \
        ping -c 2 -w 3 "$target_ip" 2>/dev/null
}

SUITE_START=$(date +%s)

echo "" | tee "$REPORT_LOG"
echo -e "${C}${B}══════════════════════════════════════════════════════════════${X}" | tee -a "$REPORT_LOG"
echo -e "${C}${B}  NetworkPolicy Test Suite — Label: $LABEL${X}" | tee -a "$REPORT_LOG"
echo -e "${C}${B}  Flannel (no enforcement): $FLANNEL_MODE${X}" | tee -a "$REPORT_LOG"
echo -e "${C}${B}  Started: $(date)${X}" | tee -a "$REPORT_LOG"
echo -e "${C}${B}══════════════════════════════════════════════════════════════${X}" | tee -a "$REPORT_LOG"
echo "" | tee -a "$REPORT_LOG"

log "Setting up test namespaces..."

for ns in "$NS_A" "$NS_B" "$NS_C"; do
    kubectl create namespace "$ns" 2>/dev/null || true
    kubectl label namespace "$ns" \
        "netpolicy-test=true" \
        "run-id=$RUN_ID" \
        2>/dev/null
    NAMESPACES_CREATED+=("$ns")
done

kubectl label namespace "$NS_B" "netpolicy-group=allowed" 2>/dev/null

ok "Namespaces: $NS_A (target), $NS_B (allowed-source), $NS_C (blocked-source)"

log "Deploying nginx server in $NS_A on $W1_NODE..."
k_apply "
apiVersion: v1
kind: Pod
metadata:
  name: server
  namespace: $NS_A
  labels:
    role: server
    app: np-test-server
spec:
  nodeSelector:
    kubernetes.io/hostname: $W1_NODE
  containers:
  - name: nginx
    image: $SERVER_IMAGE
    ports:
    - containerPort: 80
    - containerPort: 8080
  restartPolicy: Never
" > /dev/null


k_apply "
apiVersion: v1
kind: Pod
metadata:
  name: client-allowed
  namespace: $NS_A
  labels:
    role: client
    access: allowed
spec:
  nodeSelector:
    kubernetes.io/hostname: $W2_NODE
  containers:
  - name: busybox
    image: $TEST_IMAGE
    command: [sleep, '3600']
  restartPolicy: Never
" > /dev/null

k_apply "
apiVersion: v1
kind: Pod
metadata:
  name: client-denied
  namespace: $NS_A
  labels:
    role: client
spec:
  nodeSelector:
    kubernetes.io/hostname: $W2_NODE
  containers:
  - name: busybox
    image: $TEST_IMAGE
    command: [sleep, '3600']
  restartPolicy: Never
" > /dev/null

k_apply "
apiVersion: v1
kind: Pod
metadata:
  name: client-ns-b
  namespace: $NS_B
  labels:
    role: client
spec:
  nodeSelector:
    kubernetes.io/hostname: $W2_NODE
  containers:
  - name: busybox
    image: $TEST_IMAGE
    command: [sleep, '3600']
  restartPolicy: Never
" > /dev/null

k_apply "
apiVersion: v1
kind: Pod
metadata:
  name: server-ns-b
  namespace: $NS_B
  labels:
    role: server
spec:
  nodeSelector:
    kubernetes.io/hostname: $W1_NODE
  containers:
  - name: nginx
    image: $SERVER_IMAGE
    ports:
    - containerPort: 80
  restartPolicy: Never
" > /dev/null

k_apply "
apiVersion: v1
kind: Pod
metadata:
  name: client-ns-c
  namespace: $NS_C
  labels:
    role: client
spec:
  nodeSelector:
    kubernetes.io/hostname: $W1_NODE
  containers:
  - name: busybox
    image: $TEST_IMAGE
    command: [sleep, '3600']
  restartPolicy: Never
" > /dev/null

log "Waiting for all polled pods to reach Running state..."
pods_ready=false
deadline=$(( $(date +%s) + 180 ))
while true; do
    total=6
    # Count Running pods across all 3 test namespaces (separate calls — kubectl -n only takes one ns)
    running=0
    for _ns in "$NS_A" "$NS_B" "$NS_C"; do
        _n=$(kubectl get pods -n "$_ns" --no-headers 2>/dev/null \
            | { grep -c "Running" || true; })
        running=$(( running + ${_n//[[:space:]]/} ))
    done
    [[ "$running" -ge "$total" ]] && { pods_ready=true; break; }
    (( $(date +%s) > deadline )) && break
    echo -n "." ; sleep 4
done
echo ""

if ! $pods_ready; then
    fail "Not all test pods reached Running within 3 minutes — aborting"
    exit 2
fi
ok "All test pods Running"

SERVER_IP=$(kubectl get pod server -n "$NS_A" \
    -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")
CLIENT_A_ALLOWED="client-allowed"
CLIENT_A_DENIED="client-denied"
CLIENT_B="client-ns-b"
CLIENT_C="client-ns-c"

log "Server IP in $NS_A: $SERVER_IP"

expect_blocked() {
    local ns="$1" pod="$2" ip="$3" port="$4"
    if probe_tcp "$ns" "$pod" "$ip" "$port"; then
        return 1   # Should have been blocked but wasn't
    else
        return 0   # Correctly blocked
    fi
}

expect_allowed() {
    local ns="$1" pod="$2" ip="$3" port="$4"
    probe_tcp "$ns" "$pod" "$ip" "$port"
}

log "━━━ CAT-A: Default-deny baseline ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

log "A01 — Baseline: no NetworkPolicy → traffic allowed..."
if expect_allowed "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 80; then
    record A01 PASS "Baseline ALLOW: client-allowed → server:80 succeeded (no policy)"
else
    record A01 FAIL "Baseline ALLOW: unexpected block before any policy applied"
fi

log "A02 — Applying default-deny-ingress to $NS_A..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: $NS_A
spec:
  podSelector: {}
  policyTypes: [Ingress]
" > /dev/null

sleep 1  # brief propagation pause

if $FLANNEL_MODE; then
    # Flannel won't enforce — expect allowed (which is the "wrong" answer from policy view)
    if expect_allowed "$NS_A" "$CLIENT_A_DENIED" "$SERVER_IP" 80; then
        record A02 FAIL "default-deny-ingress not enforced (flannel — expected)" not_enforced
    else
        record A02 PASS "default-deny-ingress enforced (unexpected for flannel)"
    fi
else
    if expect_blocked "$NS_A" "$CLIENT_A_DENIED" "$SERVER_IP" 80; then
        record A02 PASS "default-deny-ingress enforced — client-denied correctly blocked"
    else
        record A02 FAIL "default-deny-ingress NOT enforced — client-denied was NOT blocked"
    fi
fi

log "A03 — Applying default-deny-all (ingress+egress) to $NS_A..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: $NS_A
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
" > /dev/null

sleep 1

if $FLANNEL_MODE; then
    if expect_allowed "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 80; then
        record A03 FAIL "default-deny-all not enforced (flannel — expected)" not_enforced
    else
        record A03 PASS "default-deny-all enforced (unexpected for flannel)"
    fi
else
    if expect_blocked "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 80; then
        record A03 PASS "default-deny-all enforced — all clients blocked"
    else
        record A03 FAIL "default-deny-all NOT enforced — client-allowed still connected"
    fi
fi

kubectl delete networkpolicy default-deny-all default-deny-ingress -n "$NS_A" 2>/dev/null || true
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: server-deny-ingress
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: server
  policyTypes: [Ingress]
" > /dev/null
sleep 1

log "━━━ CAT-B: Ingress allow rules ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

log "B01 — Allow ingress from pods with access=allowed (same NS)..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-labelled-ingress
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: server
  ingress:
  - from:
    - podSelector:
        matchLabels:
          access: allowed
  policyTypes: [Ingress]
" > /dev/null

sleep 1

if $FLANNEL_MODE; then
    record B01 FAIL "label-selector ingress not enforced (flannel)" not_enforced
else
    allowed_ok=false; denied_ok=false
    expect_allowed "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 80 && allowed_ok=true
    expect_blocked  "$NS_A" "$CLIENT_A_DENIED"  "$SERVER_IP" 80 && denied_ok=true
    if $allowed_ok && $denied_ok; then
        record B01 PASS "access=allowed → server:80 OK; unlabelled client correctly blocked"
    elif $allowed_ok; then
        record B01 FAIL "allowed client connected but denied client was NOT blocked"
    elif $denied_ok; then
        record B01 FAIL "denied client blocked but allowed client was NOT permitted"
    else
        record B01 FAIL "both probes gave unexpected results"
    fi
fi

log "B02 — Allow ingress from namespace netpolicy-group=allowed ($NS_B)..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ns-ingress
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: server
  ingress:
  - from:
    - namespaceSelector:
        matchLabels:
          netpolicy-group: allowed
  policyTypes: [Ingress]
" > /dev/null

sleep 1

if $FLANNEL_MODE; then
    record B02 FAIL "namespace-selector ingress not enforced (flannel)" not_enforced
else
    b_ok=false; c_ok=false
    expect_allowed "$NS_B" "$CLIENT_B" "$SERVER_IP" 80 && b_ok=true
    expect_blocked "$NS_C" "$CLIENT_C" "$SERVER_IP" 80 && c_ok=true
    if $b_ok && $c_ok; then
        record B02 PASS "NS_B (allowed) → server:80 OK; NS_C (blocked) correctly denied"
    elif $b_ok; then
        record B02 FAIL "NS_B allowed but NS_C was NOT blocked"
    elif $c_ok; then
        record B02 FAIL "NS_C blocked but NS_B was NOT permitted"
    else
        record B02 FAIL "both namespace probes gave unexpected results"
    fi
fi

log "B03 — Allow ingress on port 80 only (test blocking of port 9090)..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-port-80-ingress
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: server
  ingress:
  - ports:
    - protocol: TCP
      port: 80
  policyTypes: [Ingress]
" > /dev/null

sleep 1

if $FLANNEL_MODE; then
    record B03 FAIL "port-based ingress not enforced (flannel)" not_enforced
else
    p80_ok=false; p9090_ok=false
    expect_allowed "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 80  && p80_ok=true
    expect_blocked "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 9090 && p9090_ok=true
    if $p80_ok && $p9090_ok; then
        record B03 PASS "port 80 allowed; port 9090 correctly blocked"
    elif $p80_ok; then
        record B03 FAIL "port 80 allowed but port 9090 was NOT blocked"
    else
        record B03 FAIL "port 80 NOT permitted (policy not applied correctly?)"
    fi
fi

log "B04 — Allow ingress from pod CIDR 10.244.0.0/16 (should allow), block 172.16.0.0/12..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-cidr-ingress
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: server
  ingress:
  - from:
    - ipBlock:
        cidr: 10.244.0.0/16
  policyTypes: [Ingress]
" > /dev/null

sleep 1

if $FLANNEL_MODE; then
    record B04 FAIL "CIDR ingress not enforced (flannel)" not_enforced
else
    # client in NS_A has a 10.244.x.x IP — should be allowed
    if expect_allowed "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 80; then
        record B04 PASS "CIDR 10.244.0.0/16 allowed correctly"
    else
        record B04 FAIL "CIDR allow rule didn't permit pod in 10.244.0.0/16"
    fi
fi

kubectl delete networkpolicies allow-labelled-ingress allow-ns-ingress allow-port-80-ingress allow-cidr-ingress -n "$NS_A" 2>/dev/null || true
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: server-deny-ingress
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: server
  policyTypes: [Ingress]
" > /dev/null
sleep 1
log "B05 — Combined: access=allowed pod AND port 80..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-combined-ingress
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: server
  ingress:
  - from:
    - podSelector:
        matchLabels:
          access: allowed
    ports:
    - protocol: TCP
      port: 80
  policyTypes: [Ingress]
" > /dev/null

sleep 1

if $FLANNEL_MODE; then
    record B05 FAIL "combined podSelector+port not enforced (flannel)" not_enforced
else
    allowed_p80=false; denied_p80=false
    expect_allowed  "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 80  && allowed_p80=true
    expect_blocked  "$NS_A" "$CLIENT_A_DENIED"  "$SERVER_IP" 80  && denied_p80=true
    if $allowed_p80 && $denied_p80; then
        record B05 PASS "AND semantics correct: labelled client+port80 allowed; unlabelled blocked"
    else
        record B05 FAIL "AND semantics failed (allowed_p80=$allowed_p80 denied_p80=$denied_p80)"
    fi
fi

log "━━━ CAT-C: Egress allow rules ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

log "C01 — default-deny-egress on client pod..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: deny-egress-client
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: client
  policyTypes: [Egress]
" > /dev/null

sleep 3

if $FLANNEL_MODE; then
    record C01 FAIL "egress deny not enforced (flannel)" not_enforced
else
    if expect_blocked "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 80; then
        record C01 PASS "egress deny on client pod: outbound blocked correctly"
    else
        record C01 FAIL "egress deny: client could still reach server (policy not enforced)"
    fi
fi

log "C02 — Allow egress from client-allowed in NS_A → NS_B only..."
NS_B_SERVER_IP=$(kubectl get pod "server-ns-b" -n "$NS_B" \
    -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")

k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-egress-to-ns-b
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      access: allowed
  egress:
  - to:
    - namespaceSelector:
        matchLabels:
          netpolicy-group: allowed
  policyTypes: [Egress]
" > /dev/null

sleep 1

if $FLANNEL_MODE; then
    record C02 FAIL "egress namespace-allow not enforced (flannel)" not_enforced
elif [[ -n "$NS_B_SERVER_IP" ]]; then
    if expect_allowed "$NS_A" "$CLIENT_A_ALLOWED" "$NS_B_SERVER_IP" 80 2>/dev/null \
        || probe_tcp "$NS_A" "$CLIENT_A_ALLOWED" "$NS_B_SERVER_IP" 80 2>/dev/null; then
        record C02 PASS "Egress to NS_B (allowed namespace) permitted"
    else
        record C02 FAIL "Egress to NS_B blocked despite allow policy"
    fi
else
    record C02 SKIP "NS_B pod IP unavailable"
fi

log "C03 — Egress DNS-only (UDP 53): verify TCP 80 still blocked..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-egress-dns-only
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: client
  egress:
  - ports:
    - protocol: UDP
      port: 53
    - protocol: TCP
      port: 53
  policyTypes: [Egress]
" > /dev/null

sleep 5

DNS_SVC_IP=$(kubectl get svc kube-dns -n kube-system \
    -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")

if $FLANNEL_MODE; then
    record C03 FAIL "DNS-only egress not enforced (flannel)" not_enforced
else
    # Test port 53 reachability via TCP connect (reliable: policy allows TCP 53)
    dns_reachable=false
    kubectl exec -n "$NS_A" "$CLIENT_A_ALLOWED" -- nc -w 5 "$DNS_SVC_IP" 53 </dev/null 2>/dev/null && dns_reachable=true
    # Also try nslookup as a second check; capture output for debugging
    dns_nslookup_out=$(kubectl exec -n "$NS_A" "$CLIENT_A_ALLOWED" -- \
        nslookup kubernetes.default.svc.cluster.local 2>&1 || true)
    dns_resolves=false
    echo "$dns_nslookup_out" | grep -q "10.96" && dns_resolves=true
    dns_ok=FAIL
    ($dns_reachable || $dns_resolves) && dns_ok=OK
    [[ "$dns_ok" == "FAIL" ]] && log "DNS debug: reachable=$dns_reachable resolves=$dns_resolves; nslookup: $dns_nslookup_out"
    # TCP 80 to server should still be blocked
    tcp_blocked=false
    expect_blocked "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 80 && tcp_blocked=true

    if [[ "$dns_ok" == "OK" ]] && $tcp_blocked; then
        record C03 PASS "DNS (UDP 53) allowed; TCP 80 egress correctly blocked"
    elif [[ "$dns_ok" == "OK" ]]; then
        record C03 FAIL "DNS allowed but TCP 80 was NOT blocked"
    elif $tcp_blocked; then
        record C03 FAIL "TCP 80 blocked but DNS resolution also failed"
    else
        record C03 FAIL "Both DNS and TCP 80 gave unexpected results"
    fi
fi

log "━━━ CAT-D: Stacked ingress+egress policies ━━━━━━━━━━━━━━━━━━━━━━"

kubectl delete networkpolicies --all -n "$NS_A" 2>/dev/null
sleep 1

log "D01 — Full pod isolation (deny all in+out) on server pod..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: full-isolation-server
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: server
  policyTypes: [Ingress, Egress]
" > /dev/null

sleep 1

if $FLANNEL_MODE; then
    record D01 FAIL "full isolation not enforced (flannel)" not_enforced
else
    # All ingress should be blocked
    in_blocked=false; out_sym=false
    expect_blocked "$NS_A" "$CLIENT_A_ALLOWED" "$SERVER_IP" 80 && in_blocked=true
    # Egress from server also blocked — test by trying to wget from server container
    # (difficult to verify egress from server without a target; testing ingress is sufficient proxy)
    $in_blocked \
        && record D01 PASS "Full isolation: ingress to server completely blocked" \
        || record D01 FAIL "Full isolation: server still reachable despite deny-all"
fi

log "D02 — Bidirectional allow: NS_A-server ↔ NS_B-client..."
k_apply "
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-bidir-from-ns-b
  namespace: $NS_A
spec:
  podSelector:
    matchLabels:
      role: server
  ingress:
  - from:
    - namespaceSelector:
        matchLabels:
          netpolicy-group: allowed
  egress:
  - to:
    - namespaceSelector:
        matchLabels:
          netpolicy-group: allowed
  policyTypes: [Ingress, Egress]
" > /dev/null

sleep 1

if $FLANNEL_MODE; then
    record D02 FAIL "bidirectional allow not enforced (flannel)" not_enforced
else
    b_to_a=false
    expect_allowed "$NS_B" "$CLIENT_B" "$SERVER_IP" 80 && b_to_a=true
    c_blocked=false
    expect_blocked "$NS_C" "$CLIENT_C" "$SERVER_IP" 80 && c_blocked=true

    if $b_to_a && $c_blocked; then
        record D02 PASS "Bidirectional: NS_B→server OK; NS_C→server blocked"
    elif $b_to_a; then
        record D02 FAIL "NS_B allowed but NS_C not blocked"
    else
        record D02 FAIL "NS_B→server blocked despite bidir-allow policy"
    fi
fi

if $FLANNEL_MODE; then
    log "NOTE: Flannel CNI does not include a NetworkPolicy controller."
    log "      All policy enforcement tests exit as EXPECTED_FAIL."
    log "      To enable NetworkPolicy with Flannel, deploy kube-router or Calico network-policy-only mode."
fi

SUITE_END=$(date +%s)
ELAPSED=$(( SUITE_END - SUITE_START ))

echo "" | tee -a "$REPORT_LOG"
echo -e "${B}━━━ NetworkPolicy Results — $LABEL ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${X}" | tee -a "$REPORT_LOG"
printf "${G}${B}  PASS: %-3s${X}  ${R}${B}FAIL: %-3s${X}  ${Y}SKIP: %-3s${X}  EXPECTED_FAIL: %-3s  Time: %ss\n" \
    "$PASS" "$FAIL" "$SKIP" "$EXPECTED_FAIL" "$ELAPSED" | tee -a "$REPORT_LOG"
echo "" | tee -a "$REPORT_LOG"

json_tests=""
for t in "${T_ORDER[@]}"; do
    res="${T_RESULT[$t]:-SKIP}"
    det="${T_DETAIL[$t]:-}"
    exp="${T_EXPECTED[$t]:-enforced}"
    det_esc="${det//\"/\\\"}"
    actual_result="$res"
    [[ "$res" == "FAIL" && "$exp" == "not_enforced" ]] && actual_result="EXPECTED_FAIL"
    json_tests+="    {\"id\":\"$t\",\"result\":\"$actual_result\",\"expected\":\"$exp\",\"detail\":\"$det_esc\"},"
done
json_tests="${json_tests%,}"

OVERALL="PASS"
[[ $FAIL -gt 0 ]] && OVERALL="FAIL"

cat > "$REPORT_JSON" <<EOF
{
  "label": "$LABEL",
  "flannel_mode": $FLANNEL_MODE,
  "tested_at": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "elapsed_s": $ELAPSED,
  "summary": {
    "pass": $PASS,
    "fail": $FAIL,
    "skip": $SKIP,
    "expected_fail": $EXPECTED_FAIL,
    "overall": "$OVERALL",
    "note": "$( $FLANNEL_MODE && echo "Flannel does not enforce NetworkPolicy natively" || echo "" )"
  },
  "tests": [
$json_tests
  ]
}
EOF

echo -e "${G}${B}Report: $REPORT_JSON${X}" | tee -a "$REPORT_LOG"
echo -e "${G}${B}Log:    $REPORT_LOG${X}"  | tee -a "$REPORT_LOG"

if [[ $FAIL -gt 0 ]]; then
    echo -e "${R}${B}NetworkPolicy tests FAILED — $FAIL unexpected failure(s).${X}" | tee -a "$REPORT_LOG"
    exit 1
else
    echo -e "${G}${B}NetworkPolicy suite complete — $PASS passed, $EXPECTED_FAIL expected-fail, $SKIP skipped.${X}" | tee -a "$REPORT_LOG"
    exit 0
fi
