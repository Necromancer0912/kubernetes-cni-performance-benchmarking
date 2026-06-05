# Performance Benchmarking of Kubernetes CNI Plugins -- 512 MB Workload (Intermediate)

This branch contains an intermediate development iteration of the benchmarking framework configured for the **512 MB workload tier**. It represents an earlier stage of the 512 MB experiments before the scripts were further refined in the `workload-512mb` branch.

For project overview and cross-workload conclusions, see the [main branch](../../tree/main).

---

## Branch Context

This is a development snapshot capturing the state of the codebase during the 512 MB scaling work. Key characteristics of this iteration:

- Contains `G_2_plot_data_hardcoded.py` with hardcoded dataset values for plot generation (not present in the final 512 MB branch)
- Scripts reflect an intermediate stage of bug fixes and scaling adjustments
- Benchmark data collected during initial 512 MB experiments

The final, refined version of the 512 MB experiments is on the `workload-512mb` branch.

---

## Workload Configuration

- **Transfer size**: 512 MB per iperf3 session
- **Protocol**: TCP (throughput), ICMP (latency), UDP (packet loss and throughput)
- **Topology**: Cross-node pod-to-pod traffic on a 3-node Kubernetes v1.29 cluster
- **CNI plugins tested**: Flannel (VXLAN), Calico (BGP), Calico (VXLAN), Cilium (eBPF)

---

## Results Summary

### TCP Throughput (Gbps)

| CNI | Run 1 | Run 2 | Run 3 | Run 4 | Run 5 | Mean |
|---|---|---|---|---|---|---|
| Flannel (VXLAN) | 0.0667 | 0.0513 | 0.0325 | 0.0657 | 0.0440 | 0.0520 |
| Calico (VXLAN) | 0.0263 | 0.0294 | 0.0269 | 0.0289 | 0.0376 | 0.0298 |
| Calico (BGP) | 0.0301 | 0.0332 | 0.0340 | 0.0310 | 0.0358 | 0.0328 |
| Cilium (eBPF) | 0.1360 | 0.1374 | 0.1358 | 0.1389 | 0.1434 | 0.1383 |

### Latency (ms, mean of runs)

| CNI | Avg Latency | Min | Max |
|---|---|---|---|
| Flannel (VXLAN) | 570.1 | 3.08 | 6431.89 |
| Calico (VXLAN) | 35.6 | 4.05 | 997.88 |
| Calico (BGP) | -- | -- | -- |
| Cilium (eBPF) | 89.99 | 3.50 | 2154.68 |

### UDP Performance

| CNI | Throughput (Gbps, mean) | Packet Loss (%, mean) |
|---|---|---|
| Flannel (VXLAN) | 0.0445 | 10.90 |
| Calico (VXLAN) | 0.0500 | 0.02 |
| Calico (BGP) | 0.0468 | 4.86 |
| Cilium (eBPF) | 0.0499 | 0.09 |

### Resource Overhead

| CNI | CPU Idle (millicores) | CPU Loaded (millicores) | Memory Idle (MiB) | Memory Loaded (MiB) |
|---|---|---|---|---|
| Flannel (VXLAN) | 7.2 | 7.5 | 13.5 | 15.5 |
| Calico (VXLAN) | 50.1 | 56.3 | 66.7 | 70.3 |
| Calico (BGP) | 8.3 | 12.7 | 71.6 | 87.9 |
| Cilium (eBPF) | 9.4 | 11.6 | 46.3 | 45.9 |

---

## Key Observations

1. **Cilium dominates throughput** at 0.138 Gbps mean -- approximately 2.6x higher than the next best (Flannel at 0.052 Gbps).
2. **Flannel shows extreme latency variability** (mean 570 ms, max 6431 ms), likely related to VXLAN encapsulation under sustained load.
3. **Calico VXLAN achieves near-zero UDP packet loss** (0.02%), the lowest among all CNIs.
4. **Flannel remains the most lightweight** in resource consumption (7.5 millicores CPU, 15.5 MiB memory).
5. This iteration captures Calico BGP latency data gaps (missing from the latency CSV), which were resolved in the final 512 MB branch.

---

## Files Unique to This Branch

- `G_2_plot_data_hardcoded.py` -- Hardcoded dataset for generating plots without requiring live parsed CSVs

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

This project is licensed under the MIT License.
