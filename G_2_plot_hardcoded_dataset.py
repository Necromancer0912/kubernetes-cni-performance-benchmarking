#!/usr/bin/env python3
"""Hardcoded plotting dataset snapshot.

All graph scripts import literal values from this module.
No CSV/JSON/TXT files are read by graph scripts at runtime.
"""

from __future__ import annotations

from copy import deepcopy


CNI_ORDER = ["flannel", "calico_vxlan", "calico_bgp", "cilium"]
CNI_LABELS = {
    "flannel": "Flannel (VXLAN)",
    "calico_vxlan": "Calico (VXLAN)",
    "calico_bgp": "Calico (BGP)",
    "cilium": "Cilium (eBPF)",
}
CNI_COLORS = {
    "flannel": "#4895EF",
    "calico_vxlan": "#F4A261",
    "calico_bgp": "#4CC9B0",
    "cilium": "#E63946",
}

DATASET_META = {
    "snapshot_date": "2026-04-18",
    "runtime_input": "hardcoded_constants_only",
    "source_files": {
        "throughput": "results/throughput.csv",
        "latency": "results/latency.csv",
        "udp": "results/udp.csv",
        "overhead": "results/overhead_agg.csv",
    },
    "raw_source_patterns": {
        "throughput": "results/throughput/*_tcp_run*.json",
        "latency": "results/latency/*_ping_run*.txt",
        "udp": "results/udp/*_udp_run*.json",
        "overhead": "results/overhead/*_overhead.csv",
    },
    "benchmark_defaults": {
        "throughput": {"runs": 5, "duration_s": 60, "streams": 1},
        "latency": {"runs": 5, "ping_count": 200, "packet_size_bytes": 56},
        "udp": {"runs": 3, "duration_s": 30, "target_bandwidth": "100M"},
        "overhead": {"phase_labels": ["idle", "loaded"]},
    },
}

SERIES = {
    "throughput_gbps": {
        "flannel": [0.0204, 0.0203, 0.0038, 0.0145, 0.0182],
        "calico_vxlan": [0.0302, 0.0331, 0.0345, 0.0277, 0.0258],
        "calico_bgp": [0.0148, 0.0114, 0.0210, 0.0315, 0.0344],
        "cilium": [0.1713, 0.1985, 0.1611, 0.2047, 0.1865],
    },
    "latency_avg_ms": {
        "flannel": [75.266, 73.665, 91.825, 104.221, 83.660],
        "calico_vxlan": [43.520, 27.910, 28.489, 55.664, 62.294],
        "calico_bgp": [43.496, 68.099, 44.541, 84.897, 124.790],
        "cilium": [251.553, 262.794, 231.903, 315.126, 357.422],
    },
    "udp_throughput_gbps": {
        "flannel": [0.0192, 0.0117, 0.0133],
        "calico_vxlan": [0.0452, 0.0375, 0.0285],
        "calico_bgp": [0.0277, 0.0222, 0.0172],
        "cilium": [0.0930, 0.0918, 0.0904],
    },
    "udp_loss_pct": {
        "flannel": [79.0090, 86.7618, 84.8367],
        "calico_vxlan": [53.0520, 60.8745, 69.9611],
        "calico_bgp": [70.3134, 74.4225, 81.1718],
        "cilium": [6.8178, 8.1002, 9.5103],
    },
}

OVERHEAD = {
    "flannel": {
        "idle": {"cpu_m_mean": 10.06, "cpu_m_stdev": 2.04, "mem_mib_mean": 16.00, "mem_mib_stdev": 4.79, "samples": 18},
        "loaded": {"cpu_m_mean": 9.47, "cpu_m_stdev": 2.04, "mem_mib_mean": 16.55, "mem_mib_stdev": 4.92, "samples": 404},
    },
    "calico_vxlan": {
        "idle": {"cpu_m_mean": 29.67, "cpu_m_stdev": 33.77, "mem_mib_mean": 72.79, "mem_mib_stdev": 56.26, "samples": 36},
        "loaded": {"cpu_m_mean": 41.91, "cpu_m_stdev": 50.04, "mem_mib_mean": 72.96, "mem_mib_stdev": 56.03, "samples": 816},
    },
    "calico_bgp": {
        "idle": {"cpu_m_mean": 10.06, "cpu_m_stdev": 9.15, "mem_mib_mean": 84.53, "mem_mib_stdev": 54.60, "samples": 36},
        "loaded": {"cpu_m_mean": 13.76, "cpu_m_stdev": 47.07, "mem_mib_mean": 85.13, "mem_mib_stdev": 55.38, "samples": 792},
    },
    "cilium": {
        "idle": {"cpu_m_mean": 8.83, "cpu_m_stdev": 11.14, "mem_mib_mean": 47.31, "mem_mib_stdev": 44.91, "samples": 48},
        "loaded": {"cpu_m_mean": 8.73, "cpu_m_stdev": 10.68, "mem_mib_mean": 46.70, "mem_mib_stdev": 43.36, "samples": 1072},
    },
}


def get_plot_inputs() -> dict:
    """Return the normalized dataset structure used by analysis plotting scripts."""
    return {
        "throughput": deepcopy(SERIES["throughput_gbps"]),
        "latency": deepcopy(SERIES["latency_avg_ms"]),
        "udp_thr": deepcopy(SERIES["udp_throughput_gbps"]),
        "udp_loss": deepcopy(SERIES["udp_loss_pct"]),
        "oh_loaded_cpu": {
            cni: OVERHEAD[cni]["loaded"]["cpu_m_mean"] for cni in CNI_ORDER
        },
        "oh_loaded_mem": {
            cni: OVERHEAD[cni]["loaded"]["mem_mib_mean"] for cni in CNI_ORDER
        },
    }


def get_overhead_stats() -> dict:
    """Return per-phase overhead mean/stdev values for each CNI."""
    return deepcopy(OVERHEAD)
