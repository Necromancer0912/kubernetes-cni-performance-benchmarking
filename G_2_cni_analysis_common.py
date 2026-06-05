#!/usr/bin/env python3
"""Shared hardcoded benchmark dataset and scoring utilities for CNI plots."""

from copy import deepcopy
from pathlib import Path
import statistics
from typing import Optional

import numpy as np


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

# Throughput-first profile:
# 1) throughput + overhead (highest impact)
# 2) UDP loss
# 3) UDP throughput support
# 4) latency (minimal influence)
DEFAULT_SCORE_WEIGHTS = {
    "tcp_mean": 0.42,
    "cpu_loaded": 0.20,
    "mem_loaded": 0.18,
    "udp_loss_mean": 0.14,
    "udp_thr_mean": 0.05,
    "latency_mean": 0.01,
}

# This snapshot is intentionally embedded for reproducible plotting without
# runtime CSV parsing. Values come from results/*.csv in this workspace.
HARD_CODED_BENCHMARK_PROFILE = {
    "dataset_snapshot": "2026-04-18",
    "source_files": [
        "results/throughput.csv",
        "results/latency.csv",
        "results/udp.csv",
        "results/overhead_agg.csv",
    ],
    "tcp": {"runs": 5, "duration_s": 60, "streams": 1},
    "latency": {"runs": 1, "count": 30, "payload_bytes": 56},
    "udp": {"runs": 3, "duration_s": 30, "target_bandwidth": "22M"},
}

HARD_CODED_PLOT_INPUTS = {
    "throughput": {
        "flannel": [0.0286, 0.0558, 0.0659, 0.0617, 0.0550],
        "calico_vxlan": [0.0562, 0.0629, 0.0527, 0.0760, 0.0828],
        "calico_bgp": [0.0660, 0.0508, 0.0483, 0.0556, 0.0788],
        "cilium": [0.0717, 0.0811, 0.1032, 0.0893, 0.0886],
    },
    "latency": {
        "flannel": [80.092],
        "calico_vxlan": [10.761],
        "calico_bgp": [34.704],
        "cilium": [9.578],
    },
    "udp_thr": {
        "flannel": [0.0213, 0.0219, 0.0220],
        "calico_vxlan": [0.0220, 0.0220, 0.0220],
        "calico_bgp": [0.0220, 0.0220, 0.0219],
        "cilium": [0.0220, 0.0220, 0.0220],
    },
    "udp_loss": {
        "flannel": [0.0802, 0.0196, 0.0278],
        "calico_vxlan": [0.0, 0.0, 0.0131],
        "calico_bgp": [0.0159, 0.0230, 0.0655],
        "cilium": [0.0, 0.0, 0.0124],
    },
    "oh_loaded_cpu": {
        "flannel": 27.97,
        "calico_vxlan": 320.55,
        "calico_bgp": 97.24,
        "cilium": 509.76,
    },
    "oh_loaded_mem": {
        "flannel": 40.65,
        "calico_vxlan": 471.41,
        "calico_bgp": 503.99,
        "cilium": 507.47,
    },
}

HARD_CODED_OVERHEAD_PHASE_STATS = {
    "flannel": {
        "idle": {"cpu_m_mean": 24.40, "cpu_m_stdev": 2.33, "mem_mib_mean": 39.06, "mem_mib_stdev": 0.72, "samples": 17},
        "loaded": {"cpu_m_mean": 27.97, "cpu_m_stdev": 4.57, "mem_mib_mean": 40.65, "mem_mib_stdev": 0.84, "samples": 89},
    },
    "calico_vxlan": {
        "idle": {"cpu_m_mean": 338.46, "cpu_m_stdev": 40.79, "mem_mib_mean": 517.46, "mem_mib_stdev": 3.32, "samples": 17},
        "loaded": {"cpu_m_mean": 320.55, "cpu_m_stdev": 12.71, "mem_mib_mean": 471.41, "mem_mib_stdev": 12.91, "samples": 88},
    },
    "calico_bgp": {
        "idle": {"cpu_m_mean": 103.59, "cpu_m_stdev": 6.16, "mem_mib_mean": 526.94, "mem_mib_stdev": 2.38, "samples": 16},
        "loaded": {"cpu_m_mean": 97.24, "cpu_m_stdev": 11.74, "mem_mib_mean": 503.99, "mem_mib_stdev": 5.50, "samples": 86},
    },
    "cilium": {
        "idle": {"cpu_m_mean": 524.67, "cpu_m_stdev": 251.25, "mem_mib_mean": 497.29, "mem_mib_stdev": 16.00, "samples": 15},
        "loaded": {"cpu_m_mean": 509.76, "cpu_m_stdev": 127.64, "mem_mib_mean": 507.47, "mem_mib_stdev": 20.42, "samples": 77},
    },
}


def collect_plot_inputs(results_dir: Optional[Path] = None) -> dict:
    """Return immutable plotting inputs from the embedded benchmark snapshot.

    The results_dir argument is accepted for API compatibility, but ignored.
    """
    _ = results_dir
    return deepcopy(HARD_CODED_PLOT_INPUTS)


def collect_overhead_phase_stats(results_dir: Optional[Path] = None) -> dict:
    """Return idle/loaded overhead mean+stdev stats from hardcoded data."""
    _ = results_dir
    return deepcopy(HARD_CODED_OVERHEAD_PHASE_STATS)


def mean_or_nan(values: list[float]) -> float:
    return float(statistics.mean(values)) if values else float("nan")


def cv_or_nan(values: list[float]) -> float:
    if not values:
        return float("nan")
    mean_val = statistics.mean(values)
    if abs(mean_val) < 1e-12:
        return 0.0
    if len(values) == 1:
        return 0.0
    return float(statistics.stdev(values) / mean_val)


def nanmean(values: list[float]) -> float:
    valid = [v for v in values if not np.isnan(v)]
    if not valid:
        return float("nan")
    return float(np.mean(valid))


def normalize(values_by_cni: dict, higher_better: bool) -> dict:
    present = {k: v for k, v in values_by_cni.items() if not np.isnan(v)}
    if not present:
        return {k: float("nan") for k in values_by_cni}

    vals = np.array(list(present.values()), dtype=float)
    lo, hi = float(np.min(vals)), float(np.max(vals))
    out = {k: float("nan") for k in values_by_cni}

    if np.isclose(lo, hi):
        for k in present:
            out[k] = 100.0
        return out

    for k, v in present.items():
        if higher_better:
            out[k] = (v - lo) / (hi - lo) * 100.0
        else:
            out[k] = (hi - v) / (hi - lo) * 100.0
    return out


def collect_scoring_metrics(results_dir: Optional[Path] = None) -> dict:
    data = collect_plot_inputs(results_dir)
    metrics = {}

    for cni in CNI_ORDER:
        tp = data["throughput"][cni]
        lat = data["latency"][cni]
        udp_thr = data["udp_thr"][cni]
        udp_loss = data["udp_loss"][cni]

        metrics[cni] = {
            "tcp_mean": mean_or_nan(tp),
            "tcp_cv": cv_or_nan(tp),
            "latency_mean": mean_or_nan(lat),
            "latency_cv": cv_or_nan(lat),
            "udp_thr_mean": mean_or_nan(udp_thr),
            "udp_thr_cv": cv_or_nan(udp_thr),
            "udp_loss_mean": mean_or_nan(udp_loss),
            "udp_loss_cv": cv_or_nan(udp_loss),
            "cpu_loaded": data["oh_loaded_cpu"].get(cni, float("nan")),
            "mem_loaded": data["oh_loaded_mem"].get(cni, float("nan")),
            "samples_tcp": len(tp),
            "samples_latency": len(lat),
            "samples_udp": len(udp_thr),
        }

    return metrics


def compute_composite_scores(metrics: dict, weights: Optional[dict] = None) -> dict:
    score_weights = weights or DEFAULT_SCORE_WEIGHTS

    by_metric = {
        "tcp_mean": {c: metrics[c]["tcp_mean"] for c in CNI_ORDER},
        "latency_mean": {c: metrics[c]["latency_mean"] for c in CNI_ORDER},
        "udp_thr_mean": {c: metrics[c]["udp_thr_mean"] for c in CNI_ORDER},
        "udp_loss_mean": {c: metrics[c]["udp_loss_mean"] for c in CNI_ORDER},
        "cpu_loaded": {c: metrics[c]["cpu_loaded"] for c in CNI_ORDER},
        "mem_loaded": {c: metrics[c]["mem_loaded"] for c in CNI_ORDER},
    }

    normalized = {
        "tcp_mean": normalize(by_metric["tcp_mean"], higher_better=True),
        "latency_mean": normalize(by_metric["latency_mean"], higher_better=False),
        "udp_thr_mean": normalize(by_metric["udp_thr_mean"], higher_better=True),
        "udp_loss_mean": normalize(by_metric["udp_loss_mean"], higher_better=False),
        "cpu_loaded": normalize(by_metric["cpu_loaded"], higher_better=False),
        "mem_loaded": normalize(by_metric["mem_loaded"], higher_better=False),
    }

    cv_combo = {
        c: nanmean([metrics[c]["tcp_cv"], metrics[c]["latency_cv"], metrics[c]["udp_loss_cv"]])
        for c in CNI_ORDER
    }
    consistency = normalize(cv_combo, higher_better=False)

    out = {}
    for c in CNI_ORDER:
        perf_num = 0.0
        perf_den = 0.0
        for metric, weight in score_weights.items():
            val = normalized[metric][c]
            if not np.isnan(val):
                perf_num += val * weight
                perf_den += weight

        performance_score = perf_num / perf_den if perf_den > 0 else float("nan")
        consistency_score = consistency[c]
        final_score = nanmean([performance_score, consistency_score])

        out[c] = {
            "normalized": {k: normalized[k][c] for k in normalized},
            "performance_score": performance_score,
            "consistency_score": consistency_score,
            "final_score": final_score,
        }

    return out


def default_project_root(script_path: Path) -> Path:
    script_dir = script_path.parent
    if (script_dir / "G_2_orchestrator.sh").exists():
        return script_dir
    return script_dir.parent
