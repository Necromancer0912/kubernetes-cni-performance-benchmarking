# Performance Benchmarking of Kubernetes CNI Plugins -- 1024 MB Workload

This branch contains the benchmarking codebase and experimental data for the **1024 MB workload tier** of the Kubernetes CNI plugin performance evaluation. This is the highest workload tier tested and reveals how CNI performance characteristics shift under sustained heavy load.

For project overview, testbed configuration, and cross-workload conclusions, see the [main branch](../../tree/main).

---

## Workload Configuration

- **Transfer size**: 1024 MB per iperf3 session
- **Protocol**: TCP (throughput), ICMP (latency), UDP (packet loss and throughput)
- **Topology**: Cross-node pod-to-pod traffic on a 3-node Kubernetes v1.29 cluster
- **CNI plugins tested**: Flannel (VXLAN), Calico (BGP), Calico (VXLAN), Cilium (eBPF)

---

## What Changed From the Baseline

Compared to the `main` (128 MB) and `workload-512mb` branches, this codebase includes:

- **UI utilities**: `G_2_ui_common.sh` providing shared CLI interface functions (not present in other branches)
- **Extended data files**: Both `G_2_latency.csv` and `G_2_latency_data.csv`, both `G_2_udp.csv` and `G_2_udp_data.csv` for richer data analysis
- **Hardcoded plot data**: `G_2_plot_hardcoded_dataset.py` with snapshot data tuned for 1024 MB results
- **Revised orchestrator**: Significantly updated `G_2_orchestrator.sh` (376 diff-lines vs main) with heavy-workload-specific tuning
- **Updated overhead analysis**: `G_2_overhead.py` rewritten (202 diff-lines vs main) for high-resource-usage scenarios
- **Updated CNI installers**: All installer scripts revised for 1024 MB workload requirements

---

## Results Summary

### TCP Throughput (Gbps)

| CNI | Run 1 | Run 2 | Run 3 | Run 4 | Run 5 | Mean |
|---|---|---|---|---|---|---|
| Flannel (VXLAN) | 0.0286 | 0.0558 | 0.0659 | 0.0617 | 0.0550 | 0.0534 |
| Calico (VXLAN) | 0.0562 | 0.0629 | 0.0527 | 0.0760 | 0.0828 | 0.0661 |
| Calico (BGP) | 0.0660 | 0.0508 | 0.0483 | 0.0556 | 0.0788 | 0.0599 |
| Cilium (eBPF) | 0.0717 | 0.0811 | 0.1032 | 0.0893 | 0.0886 | 0.0868 |

### Latency (ms)

| CNI | Avg Latency | Min | Max |
|---|---|---|---|
| Flannel (VXLAN) | 80.09 | 7.65 | 642.43 |
| Calico (VXLAN) | 10.76 | 4.96 | 27.05 |
| Calico (BGP) | 34.70 | 3.79 | 309.56 |
| Cilium (eBPF) | 9.58 | 3.70 | 38.71 |

### UDP Performance

| CNI | Throughput (Gbps, mean) | Packet Loss (%, mean) |
|---|---|---|
| Flannel (VXLAN) | 0.0217 | 0.043 |
| Calico (VXLAN) | 0.0220 | 0.004 |
| Calico (BGP) | 0.0220 | 0.035 |
| Cilium (eBPF) | 0.0220 | 0.004 |

### Resource Overhead

| CNI | CPU Idle (millicores) | CPU Loaded (millicores) | Memory Idle (MiB) | Memory Loaded (MiB) |
|---|---|---|---|---|
| Flannel (VXLAN) | 24.4 | 28.0 | 39.1 | 40.7 |
| Calico (VXLAN) | 338.5 | 320.6 | 517.5 | 471.4 |
| Calico (BGP) | 103.6 | 97.2 | 526.9 | 504.0 |
| Cilium (eBPF) | 524.7 | 509.8 | 497.3 | 507.5 |

---

## Key Observations

1. **Cilium achieves the lowest latency** (9.58 ms) at this tier -- a dramatic reversal from the 128 MB experiments where Cilium had the highest latency (283.8 ms). The eBPF datapath becomes optimized under sustained load.

2. **UDP throughput convergence**: All CNIs converge to approximately 0.022 Gbps with negligible packet loss (less than 0.05%). Network saturation, not CNI architecture, becomes the dominant factor.

3. **Resource overhead scales aggressively**: Cilium reaches approximately 510 millicores CPU and approximately 508 MiB memory. This is approximately 6x the CPU and approximately 11x the memory compared to Flannel.

4. **Composite ranking shifts**: Despite having the best throughput and latency, Cilium's resource overhead pushes it to third place in composite ranking. Calico (BGP) takes first due to balanced performance.

---

## Composite Ranking (1024 MB)

| Rank | CNI | Composite Score | Rationale |
|---|---|---|---|
| 1 | Calico (BGP) | 66.6 | Balanced latency, reliability, and acceptable overhead |
| 2 | Flannel (VXLAN) | 65.5 | Minimal resource usage despite lower performance |
| 3 | Cilium (eBPF) | 34.2 | Best throughput and latency, but highest resource cost |
| 4 | Calico (VXLAN) | 22.6 | High overhead without proportional performance gains |

This ranking differs significantly from the 128 MB tier (where Cilium ranked first with a score of 84.9), demonstrating that CNI performance profiles are workload-dependent.

---

## Scalability Observations

- **Cilium (eBPF)**: CPU scales from approximately 9 millicores (128 MB) to approximately 510 millicores (1024 MB). Throughput benefits are clear but resource growth may bottleneck larger clusters.
- **Calico (VXLAN)**: Encapsulation costs compound with traffic volume. CPU reaches approximately 321 millicores.
- **Calico (BGP)**: Avoids encapsulation overhead. Memory high (approximately 504 MiB) due to routing table management.
- **Flannel (VXLAN)**: Despite minimal overhead (approximately 28 millicores, approximately 41 MiB), consistently low throughput suggests poor scaling under heavy inter-pod traffic.

---

## Files Unique to This Branch

- `G_2_ui_common.sh` -- Shared CLI interface utility functions
- `G_2_cli_ui.sh` -- CLI user interface helpers (revised version)
- `G_2_latency_data.csv` -- Extended latency dataset
- `G_2_udp_data.csv` -- Extended UDP dataset
- `G_2_plot_hardcoded_dataset.py` -- Hardcoded snapshot data tuned for 1024 MB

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
