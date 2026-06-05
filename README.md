# Performance Benchmarking of Kubernetes CNI Plugins Across Scaled Workloads

A systematic benchmarking framework for evaluating the network performance and resource overhead of Kubernetes Container Network Interface (CNI) plugins under controlled workload conditions. This project compares **Flannel (VXLAN)**, **Calico (BGP)**, **Calico (VXLAN)**, and **Cilium (eBPF)** across multiple workload tiers on a multi-node cluster.

---

## Project Report

The complete academic and technical report detailing the architectural design, benchmark methodology, and detailed empirical evaluation is included in this repository:

* **Research Report PDF**: [G_2_report.pdf](G_2_report.pdf)

The report contains:
* Comprehensive comparisons of TCP throughput, ICMP latency, and UDP packet loss across all four CNI configurations.
* Resource overhead analysis, including CPU and memory footprints under idle and active traffic load.
* A composite scoring model and ranking matrix used for CNI recommendation based on scaling requirements.

---

## Problem Statement

Kubernetes delegates all pod networking to CNI plugins, each of which implements the datapath differently -- overlay encapsulation (VXLAN), native routing (BGP), or kernel-level programming (eBPF). These architectural differences directly affect TCP throughput, round-trip latency, UDP reliability, and CPU/memory consumption. Despite this, most deployment decisions rely on documentation or community recommendations rather than empirical evidence.

This project provides a reproducible, end-to-end benchmarking pipeline that quantifies these differences and enables workload-aware CNI selection.

---

## Testbed Configuration

| Component | Specification |
|---|---|
| **Control-plane node** | 13th Gen Intel Core i7-13700H (20 cores), 16 GB RAM, Ubuntu 25.10, Linux 6.17 |
| **Worker node 1** | 12th Gen Intel Core i7-1255U (12 cores), 16 GB RAM, Ubuntu 24.04.4 LTS |
| **Worker node 2** | AMD Ryzen 5 5500U (6 cores), 8 GB RAM, Ubuntu 26 (beta) |
| **Kubernetes version** | v1.29 |
| **Pod CIDR** | 10.244.0.0/16 |
| **Container runtime** | containerd |

Only one CNI plugin is installed at a time. Between experiments, the cluster is fully reset and re-initialized to ensure isolation.

## CNI Configurations Under Test

| CNI Plugin | Mode | Encapsulation | Datapath Technology | NetworkPolicy Support |
|---|---|---|---|---|
| Flannel | VXLAN | Yes | Overlay | No |
| Calico | BGP | No | BGP Routing | Yes |
| Calico | VXLAN | Yes | Overlay | Yes |
| Cilium | eBPF | No | Kernel (eBPF) | Yes |

## Metrics Evaluated

- **TCP Throughput** -- measured via iperf3 (Gbps)
- **Network Latency / RTT** -- measured via ICMP ping (ms)
- **UDP Throughput and Packet Loss** -- measured via iperf3 UDP mode
- **CPU Overhead** -- CNI daemon CPU consumption (millicores), idle and under load
- **Memory Overhead** -- CNI daemon memory footprint (MiB), idle and under load
- **Composite Ranking** -- normalized aggregate score across all metrics

---

## Methodology

1. **Cluster Provisioning** -- Automated via shell scripts using kubeadm.
2. **CNI Installation** -- Dedicated installer scripts for each plugin with post-install validation.
3. **Connectivity Validation** -- 13-test baseline connectivity and health suite before benchmarking.
4. **Benchmark Execution** -- Cross-node pod-to-pod traffic using iperf3 (TCP/UDP) and ping (ICMP), repeated across multiple runs.
5. **Overhead Collection** -- CPU and memory sampling of CNI daemon pods during execution.
6. **Data Analysis** -- Python-based parsing, statistical summarization, and plot generation.

The full pipeline is orchestrated by `G_2_orchestrator.sh`, which runs all eight phases (install, validate, deploy, monitor, benchmark, collect, teardown, reset) in sequence.

---

## Branch Guide

Each branch contains its own version of the benchmarking codebase -- with different bug fixes, scaling configurations, analysis approaches, and workload-specific tuning. The scripts and data are not interchangeable across branches.

| Branch | Workload | Description |
|---|---|---|
| `main` | 128 MB | Baseline benchmark codebase at small workload tier |
| `workload-512mb` | 512 MB | Scaled benchmark with revised scripts and cluster management |
| `workload-512mb-intermediate` | 512 MB | Intermediate development iteration with hardcoded plot data |
| `workload-1024mb` | 1024 MB | Full-scale benchmark with UI utilities and extended data collection |

---

## Key Findings

### 128 MB Workload (this branch)

| Metric | Flannel (VXLAN) | Calico (VXLAN) | Calico (BGP) | Cilium (eBPF) |
|---|---|---|---|---|
| TCP Throughput (Gbps, mean) | 0.015 | 0.030 | 0.023 | 0.184 |
| Avg Latency (ms, mean) | 85.7 | 43.6 | 73.2 | 283.8 |
| UDP Packet Loss (%) | 83.5 | 61.3 | 75.3 | 8.1 |
| CPU Loaded (millicores) | 9.5 | 41.9 | 13.8 | 8.7 |
| Memory Loaded (MiB) | 16.6 | 73.0 | 85.1 | 46.7 |

**Composite Ranking**: Cilium (84.9) > Calico VXLAN (54.3) > Flannel (47.8) > Calico BGP (16.7)

**Key Observations**:
- Cilium achieves the highest TCP throughput (approximately 0.18--0.20 Gbps) and the lowest UDP packet loss (8.14%), but exhibits the highest and most variable latency (230--360 ms).
- Calico (VXLAN) achieves the lowest latency (30--60 ms) with moderate throughput.
- Flannel is the most resource-efficient but records the highest packet loss (83.54%) and lowest throughput.

### 512 MB Workload

- Cilium maintains throughput leadership with moderate latency under increased load.
- Calico (BGP) achieves the lowest latency at this workload level.
- Flannel falls into the low-throughput, high-latency region.
- The overall ranking trend remains consistent with the 128 MB workload.

### 1024 MB Workload

| Metric | Flannel (VXLAN) | Calico (VXLAN) | Calico (BGP) | Cilium (eBPF) |
|---|---|---|---|---|
| TCP Throughput (Gbps, mean) | 0.053 | 0.066 | 0.060 | 0.087 |
| CPU Loaded (millicores) | 28.0 | 320.6 | 97.2 | 509.8 |
| Memory Loaded (MiB) | 40.7 | 471.4 | 504.0 | 507.5 |

**Composite Ranking**: Calico BGP (66.6) > Flannel (65.5) > Cilium (34.2) > Calico VXLAN (22.6)

**Key Observations**:
- Cilium achieves both the lowest latency (approximately 9 ms) and highest TCP throughput (approximately 0.09 Gbps) at this tier.
- UDP throughput converges across all CNIs (approximately 0.022 Gbps), indicating network saturation dominates over CNI architecture at this scale.
- Cilium incurs the highest resource overhead (approximately 500 millicores CPU, approximately 500 MiB memory), causing a composite ranking shift where Calico (BGP) ranks first.

### Overall Conclusions

- **No single CNI dominates all metrics.** Each presents a distinct trade-off profile depending on workload characteristics.
- **Cilium** is best suited for throughput-intensive workloads where resource overhead is acceptable.
- **Calico** provides a balanced solution for latency-sensitive applications. BGP mode shows improved relative performance at higher workloads.
- **Flannel** remains appropriate for lightweight or resource-constrained environments, but is performance-limited and lacks native NetworkPolicy support.
- **CNI selection should be driven by workload requirements** rather than a single performance metric.

---

## Repository Structure (this branch)

```
G_2_orchestrator.sh                  # Full experiment pipeline for one CNI profile
G_2_provision.sh                     # Cluster provisioning (kubeadm)
G_2_install_flannel.sh               # Flannel CNI installer
G_2_install_calico.sh                # Calico CNI installer (BGP/VXLAN)
G_2_install_cilium.sh                # Cilium CNI installer
G_2_reset_cni.sh                     # CNI teardown and cleanup
G_2_validate_cni.sh                  # 13-test connectivity/health suite
G_2_netpolicy_test.sh                # 16-case NetworkPolicy enforcement suite
G_2_iperf3_ds.yaml                   # iPerf3 server DaemonSet
G_2_microservice_workload.yaml       # Flask + Redis + NGINX microservice stack
G_2_bench_throughput.sh              # TCP throughput benchmark
G_2_bench_latency.sh                 # ICMP latency benchmark
G_2_bench_udp.sh                     # UDP throughput and packet loss benchmark
G_2_collect_overhead.sh              # CNI daemon overhead sampling
G_2_node_monitor.sh                  # Node and CNI telemetry
G_2_workload_stress.sh               # Background HTTP stress traffic
G_2_cli_ui.sh                        # CLI user interface helpers
G_2_parse_results.py                 # Raw results to aggregate CSV conversion
G_2_stats.py                         # Statistical summary with optional JSON export
G_2_analyze_cni_performance.py       # Composite ranking and scoring
G_2_cni_analysis_common.py           # Shared analysis utilities
G_2_plot_style_common.py             # Shared plot styling
G_2_plot_*.py                        # Visualization scripts (throughput, latency, UDP, composite)
G_2_throughput.csv                   # TCP throughput data
G_2_latency_data.csv                 # Latency measurement data
G_2_udp_data.csv                     # UDP measurement data
G_2_overhead_agg.csv                 # Aggregated overhead data
G_2_kubeconfig_cluster.yaml          # Cluster kubeconfig template
LICENSE                              # MIT License
```

## Prerequisites

### Kubernetes Cluster
- 1 control-plane node and 2 worker nodes
- Kubernetes v1.29
- SSH access with passwordless sudo to all nodes

### CLI Tools
- bash, kubectl, python3, curl, awk, sed, grep, bc
- helm (required for Cilium installation)

### Python Dependencies
```bash
python3 -m pip install --upgrade numpy matplotlib
```

## Quick Start

```bash
# Provision cluster (optional)
bash G_2_provision.sh

# Run experiments
bash G_2_orchestrator.sh flannel
bash G_2_orchestrator.sh calico bgp
bash G_2_orchestrator.sh calico vxlan
bash G_2_orchestrator.sh cilium

# Analyze
python3 G_2_parse_results.py
python3 G_2_stats.py --json
python3 G_2_analyze_cni_performance.py
```

## Team

- [Senjuti Ghosal](https://github.com/senjuti09)
- [Samanvaya Bhardwaj](https://github.com/Samanvaya-Bhardwaj)
- [Shagun Kaler](https://github.com/Shagun-Kaler)

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE).
