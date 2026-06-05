# Performance Benchmarking of Kubernetes CNI Plugins -- 512 MB Workload

This branch contains the refined benchmarking codebase and experimental data for the **512 MB workload tier** of the Kubernetes CNI plugin performance evaluation.

For project overview, testbed configuration, and cross-workload conclusions, see the [main branch](../../tree/main).

---

## Workload Configuration

- **Transfer size**: 512 MB per iperf3 session
- **Protocol**: TCP (throughput), ICMP (latency), UDP (packet loss and throughput)
- **Topology**: Cross-node pod-to-pod traffic on a 3-node Kubernetes v1.29 cluster
- **CNI plugins tested**: Flannel (VXLAN), Calico (BGP), Calico (VXLAN), Cilium (eBPF)

---

## What Changed From the Baseline

Compared to the `main` (128 MB) branch, this codebase includes:

- **New cluster management scripts**: `G_2_cluster_setup.sh`, `G_2_cluster.conf`, `G_2_setup_env.sh`, `G_2_reset_cluster.sh`, `G_2_restart_cluster.sh` for improved cluster lifecycle management
- **Analysis shim layer**: `G_2_cni_analysis_common_shim.py` for compatibility between analysis script versions
- **Performance summary**: `G_2_cni_performance_summary.csv` with pre-computed rankings
- **Revised benchmark scripts**: Updated throughput, latency, and UDP scripts with 512 MB-specific configurations
- **Updated CNI installers**: Revised Flannel, Calico, and Cilium installation scripts with bug fixes
- **Improved orchestration**: Enhanced `G_2_orchestrator.sh` with better error handling and state management

Compared to `workload-512mb-intermediate`, this branch contains the final refined versions of all scripts with additional bug fixes and the analysis shim layer.

---

## Results Summary

### TCP Throughput (Gbps)

| CNI | Run 1 | Run 2 | Run 3 | Run 4 | Run 5 | Mean |
|---|---|---|---|---|---|---|
| Flannel (VXLAN) | 0.0929 | 0.0748 | 0.0677 | 0.0660 | 0.0770 | 0.0757 |
| Calico (VXLAN) | 0.0910 | 0.0939 | 0.0817 | 0.0655 | 0.0831 | 0.0830 |
| Calico (BGP) | 0.0573 | 0.0681 | 0.0897 | 0.0932 | 0.0946 | 0.0806 |
| Cilium (eBPF) | 0.0904 | 0.0893 | 0.0956 | 0.0814 | 0.0808 | 0.0875 |

### Latency (ms)

| CNI | Avg Latency | Min | Max |
|---|---|---|---|
| Flannel (VXLAN) | 50.47 | 4.58 | 347.39 |
| Calico (VXLAN) | 81.95 | 5.28 | 997.77 |
| Calico (BGP) | 47.08 | 4.06 | 278.04 |
| Cilium (eBPF) | 69.03 | 3.96 | 506.63 |

### UDP Performance

| CNI | Throughput (Gbps, mean) | Packet Loss (%, mean) |
|---|---|---|
| Flannel (VXLAN) | 0.0497 | 0.26 |
| Calico (VXLAN) | 0.0495 | 0.89 |
| Calico (BGP) | 0.0499 | 0.07 |
| Cilium (eBPF) | 0.0495 | 0.83 |

### Resource Overhead

| CNI | CPU Idle (millicores) | CPU Loaded (millicores) | Memory Idle (MiB) | Memory Loaded (MiB) |
|---|---|---|---|---|
| Calico (VXLAN) | 63.1 | 58.2 | 69.9 | 69.0 |
| Calico (BGP) | 12.2 | 14.8 | 126.4 | 126.2 |
| Cilium (eBPF) | 34.0 | 40.4 | 61.5 | 63.5 |

---

## Key Observations

1. **Throughput convergence**: At 512 MB, all CNIs achieve between 0.076--0.088 Gbps, a much narrower range compared to the 128 MB tier where Cilium dominated. Cilium still leads but only marginally.

2. **Latency**: Calico (BGP) achieves the lowest latency (47.08 ms) due to direct routing without encapsulation overhead. Flannel and Cilium show moderate latency. Calico VXLAN surprisingly has the highest average latency (81.95 ms).

3. **UDP reliability improvement**: All CNIs show dramatically lower packet loss compared to the 128 MB tier. Calico (BGP) achieves 0.07% loss, while even Flannel drops from 83.5% (128 MB) to 0.26%.

4. **Resource overhead**: Calico (VXLAN) has the highest CPU overhead (58--63 millicores). Calico (BGP) consumes the most memory (126 MiB) due to routing tables. Flannel overhead data was not captured in this sampling window.

5. **Throughput-latency trade-off**: Cilium achieves the best balance under high-load conditions. eBPF-based datapath prioritizes throughput efficiency, though latency may increase under CPU contention.

---

## Files Unique to This Branch

- `G_2_cluster_setup.sh` -- Cluster setup automation
- `G_2_cluster.conf` -- Cluster configuration file
- `G_2_setup_env.sh` -- Environment variable setup
- `G_2_reset_cluster.sh` -- Full cluster reset
- `G_2_restart_cluster.sh` -- Cluster restart without full reset
- `G_2_cni_analysis_common_shim.py` -- Analysis compatibility shim
- `G_2_cni_performance_summary.csv` -- Pre-computed performance rankings

## Quick Start

```bash
bash G_2_orchestrator.sh flannel
bash G_2_orchestrator.sh calico bgp
bash G_2_orchestrator.sh calico vxlan
bash G_2_orchestrator.sh cilium

python3 G_2_parse_results.py
python3 G_2_stats.py --json
python3 G_2_analyze_cni_performance.py
```

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE).
