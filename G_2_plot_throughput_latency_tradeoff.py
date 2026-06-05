#!/usr/bin/env python3
"""Plot throughput-vs-latency trade-off with overhead-weighted bubble sizes."""

import argparse
import sys
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.lines import Line2D
import numpy as np

from G_2_cni_analysis_common import CNI_COLORS, CNI_LABELS, CNI_ORDER, collect_plot_inputs, default_project_root
from G_2_plot_hardcoded_dataset import DATASET_META
from G_2_plot_style_common import apply_plot_style


def main() -> None:
    ap = argparse.ArgumentParser(description="Generate throughput-latency trade-off bubble plot from hardcoded dataset snapshot")
    ap.add_argument("--results-dir", default=None, help="Ignored. Data is hardcoded in G_2_plot_hardcoded_dataset.py")
    ap.add_argument("--out", default=None, help="Output PNG path")
    args = ap.parse_args()

    project_root = default_project_root(Path(__file__))
    results_root = project_root / "results"
    out_path = Path(args.out) if args.out else results_root / "plots" / "throughput_latency_tradeoff.png"

    if args.results_dir:
        print("[note] --results-dir is ignored; using hardcoded dataset snapshot.")

    data = collect_plot_inputs(results_root)
    cnis = [c for c in CNI_ORDER if data["throughput"].get(c) and data["latency"].get(c)]
    if not cnis:
        print("Missing throughput/latency data for trade-off plot", file=sys.stderr)
        sys.exit(1)

    x = np.array([np.mean(data["latency"][c]) for c in cnis], dtype=float)
    y = np.array([np.mean(data["throughput"][c]) for c in cnis], dtype=float)

    overhead_raw = []
    for cni in cnis:
        cpu = data["oh_loaded_cpu"].get(cni, float("nan"))
        mem = data["oh_loaded_mem"].get(cni, float("nan"))
        if np.isnan(cpu) or np.isnan(mem):
            overhead_raw.append(np.nan)
        else:
            overhead_raw.append(cpu + mem / 10.0)
    overhead_raw = np.array(overhead_raw, dtype=float)

    if np.all(np.isnan(overhead_raw)):
        sizes = np.full_like(x, 260.0)
        size_note = "bubble size fixed (overhead data unavailable)"
    else:
        valid = overhead_raw[~np.isnan(overhead_raw)]
        low, high = float(np.min(valid)), float(np.max(valid))
        if np.isclose(low, high):
            sizes = np.full_like(x, 260.0)
        else:
            inv = (high - np.where(np.isnan(overhead_raw), high, overhead_raw)) / (high - low)
            sizes = 170 + inv * 240
        size_note = "bubble size indicates lower loaded overhead"

    apply_plot_style()
    fig, ax = plt.subplots(figsize=(7.4, 4.8))

    for i, cni in enumerate(cnis):
        ax.scatter(
            x[i],
            y[i],
            s=float(sizes[i]),
            color=CNI_COLORS[cni],
            alpha=0.76,
            edgecolors="#222222",
            linewidths=0.8,
        )

    ax.set_xlabel("Mean ICMP RTT (ms, lower is better)")
    ax.set_ylabel("Mean TCP Throughput (Gbps, higher is better)")
    ax.set_title("Throughput vs Latency Trade-off by CNI\n"
                 f"(hardcoded snapshot from {DATASET_META['source_files']['latency']} and {DATASET_META['source_files']['throughput']})")

    x_pad = max(5.0, (float(np.max(x)) - float(np.min(x))) * 0.09)
    y_pad = max(0.01, (float(np.max(y)) - float(np.min(y))) * 0.16)
    ax.set_xlim(float(np.min(x)) - x_pad, float(np.max(x)) + x_pad)
    ax.set_ylim(max(0.0, float(np.min(y)) - y_pad), float(np.max(y)) + y_pad)

    legend_handles = [
        Line2D(
            [0], [0], marker="o", linestyle="",
            label=CNI_LABELS[cni],
            markerfacecolor=CNI_COLORS[cni],
            markeredgecolor="#222222",
            markeredgewidth=0.8,
            markersize=8,
            alpha=0.9,
        )
        for cni in cnis
    ]
    ax.legend(handles=legend_handles, title="CNI", loc="upper left", bbox_to_anchor=(1.01, 1.0), frameon=True)

    ax.text(
        0.02,
        0.03,
        size_note,
        transform=ax.transAxes,
        fontsize=8.5,
        color="#444444",
        bbox={"boxstyle": "round,pad=0.2", "facecolor": "white", "alpha": 0.72, "edgecolor": "none"},
    )

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.subplots_adjust(right=0.78)
    fig.tight_layout()
    fig.savefig(out_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  ✔ Saved: {out_path}")


if __name__ == "__main__":
    main()
