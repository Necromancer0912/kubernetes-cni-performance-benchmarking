#!/usr/bin/env python3
"""Shared hardcoded data access and scoring utilities for CNI analysis."""

import statistics
from pathlib import Path
from typing import Optional

import numpy as np

from G_2_plot_data_hardcoded import CNI_COLORS, CNI_LABELS, CNI_ORDER, PLOT_DATA


DEFAULT_SCORE_WEIGHTS = {
    "tcp_mean": 0.32,
    "latency_mean": 0.28,
    "udp_loss_mean": 0.20,
    "udp_thr_mean": 0.10,
    "cpu_loaded": 0.05,
    "mem_loaded": 0.05,
}


def collect_plot_inputs() -> dict:
    """Return plotting inputs from the in-repo hardcoded dataset."""
    data = {
        "throughput": {c: list(PLOT_DATA["throughput_gbps"].get(c, [])) for c in CNI_ORDER},
        "latency": {c: list(PLOT_DATA["latency_avg_ms"].get(c, [])) for c in CNI_ORDER},
        "udp_thr": {c: list(PLOT_DATA["udp_throughput_gbps"].get(c, [])) for c in CNI_ORDER},
        "udp_loss": {c: list(PLOT_DATA["udp_loss_pct"].get(c, [])) for c in CNI_ORDER},
        "oh_loaded_cpu": {c: float("nan") for c in CNI_ORDER},
        "oh_loaded_mem": {c: float("nan") for c in CNI_ORDER},
    }

    for cni in CNI_ORDER:
        loaded = PLOT_DATA["overhead"].get(cni, {}).get("loaded", {})
        if loaded:
            data["oh_loaded_cpu"][cni] = float(loaded.get("cpu_m_mean", float("nan")))
            data["oh_loaded_mem"][cni] = float(loaded.get("mem_mib_mean", float("nan")))

    return data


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


def collect_scoring_metrics() -> dict:
    data = collect_plot_inputs()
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
