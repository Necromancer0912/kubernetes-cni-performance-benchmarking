#!/usr/bin/env python3
"""Hardcoded benchmark dataset used by plotting and analysis scripts.

This module intentionally stores the project dataset in code so plot generation
is reproducible without re-reading CSV/JSON artifacts.
"""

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

BENCHMARK_CONTEXT = {
    "tcp_runs": 5,
    "tcp_duration_s": 60,
    "latency_runs": 5,
    "latency_ping_count": 1000,
    "udp_runs": 3,
    "udp_duration_s": 30,
    "udp_target_bandwidth_mbps": 50,
    "udp_target_bandwidth_label": "50 Mbps",
}

PLOT_DATA = {
    "throughput_gbps": {
        "flannel": [0.0667, 0.0513, 0.0325, 0.0657, 0.0440],
        "calico_vxlan": [0.0263, 0.0294, 0.0269, 0.0289, 0.0376],
        "calico_bgp": [0.0301, 0.0332, 0.0340, 0.0310, 0.0358],
        "cilium": [0.1360, 0.1374, 0.1358, 0.1389, 0.1434],
    },
    "latency_avg_ms": {
        "flannel": [380.334, 560.252, 703.231, 483.868, 722.886],
        "calico_vxlan": [34.274, 34.972, 33.723, 34.119, 40.949],
        "calico_bgp": [],
        "cilium": [35.668, 46.446, 91.476, 171.713, 104.624],
    },
    "latency_min_ms": {
        "flannel": [3.080, 4.081, 4.040, 4.362, 3.141],
        "calico_vxlan": [4.048, 4.415, 4.133, 4.506, 4.139],
        "calico_bgp": [],
        "cilium": [3.501, 4.324, 4.460, 4.473, 4.713],
    },
    "latency_max_ms": {
        "flannel": [6431.893, 5945.781, 4557.159, 4000.100, 4795.458],
        "calico_vxlan": [283.866, 268.473, 591.141, 195.170, 997.881],
        "calico_bgp": [],
        "cilium": [2065.404, 2139.249, 2120.414, 2154.675, 584.160],
    },
    "udp_throughput_gbps": {
        "flannel": [0.0400, 0.0438, 0.0497],
        "calico_vxlan": [0.0500, 0.0500, 0.0499],
        "calico_bgp": [0.0417, 0.0492, 0.0494],
        "cilium": [0.0499, 0.0499, 0.0499],
    },
    "udp_loss_pct": {
        "flannel": [19.8811, 12.2244, 0.6055],
        "calico_vxlan": [0.0072, 0.0122, 0.0374],
        "calico_bgp": [12.9403, 1.3277, 0.2975],
        "cilium": [0.1300, 0.0833, 0.0716],
    },
    "overhead": {
        "flannel": {
            "idle": {"cpu_m_mean": 7.24, "cpu_m_stdev": 2.82, "mem_mib_mean": 13.50, "mem_mib_stdev": 0.61, "samples": 51},
            "loaded": {"cpu_m_mean": 7.45, "cpu_m_stdev": 4.49, "mem_mib_mean": 15.54, "mem_mib_stdev": 3.52, "samples": 2817},
        },
        "calico_vxlan": {
            "idle": {"cpu_m_mean": 50.12, "cpu_m_stdev": 49.99, "mem_mib_mean": 66.68, "mem_mib_stdev": 48.16, "samples": 96},
            "loaded": {"cpu_m_mean": 56.25, "cpu_m_stdev": 58.63, "mem_mib_mean": 70.26, "mem_mib_stdev": 49.95, "samples": 5730},
        },
        "calico_bgp": {
            "idle": {"cpu_m_mean": 8.32, "cpu_m_stdev": 9.32, "mem_mib_mean": 71.60, "mem_mib_stdev": 50.82, "samples": 70},
            "loaded": {"cpu_m_mean": 12.73, "cpu_m_stdev": 12.14, "mem_mib_mean": 87.94, "mem_mib_stdev": 60.58, "samples": 3439},
        },
        "cilium": {
            "idle": {"cpu_m_mean": 9.38, "cpu_m_stdev": 11.64, "mem_mib_mean": 46.25, "mem_mib_stdev": 38.72, "samples": 136},
            "loaded": {"cpu_m_mean": 11.56, "cpu_m_stdev": 18.92, "mem_mib_mean": 45.88, "mem_mib_stdev": 41.30, "samples": 7614},
        },
    },
}
