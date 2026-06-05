#!/usr/bin/env python3
"""Plot throughput-vs-latency trade-off with overhead-weighted bubble sizes (hardcoded values)."""

import argparse
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.lines import Line2D
import numpy as np

from G_2_plot_style_common import apply_plot_style


CNI_ORDER = ["flannel", "calico_vxlan", "calico_bgp", "cilium"]
CNI_COLORS = {
    "flannel": "#4895EF",
    "calico_vxlan": "#F4A261",
    "calico_bgp": "#4CC9B0",
    "cilium": "#E63946",
}

THROUGHPUT_GBPS = {
    "flannel":      [0.0929, 0.0748, 0.0677, 0.0660, 0.0770],
    "calico_vxlan": [0.0910, 0.0939, 0.0817, 0.0655, 0.0831],
    "calico_bgp":   [0.0573, 0.0681, 0.0897, 0.0932, 0.0946],
    "cilium":       [0.0904, 0.0893, 0.0956, 0.0814, 0.0808],
}

LATENCY_MS = {
    "flannel":      [50.470],
    "calico_vxlan": [81.945],
    "calico_bgp":   [47.083],
    "cilium":       [69.030],
}

# Loaded overhead values from results/overhead_agg.csv. Flannel overhead was unavailable.
OVERHEAD_LOADED = {
    "flannel": None,
    "calico_vxlan": (58.18, 68.96),
    "calico_bgp": (14.79, 126.20),
    "cilium": (40.38, 63.50),
}


def main() -> None:
    ap = argparse.ArgumentParser(description="Generate throughput-latency trade-off bubble plot from hardcoded values")
    ap.add_argument("--out", default=None, help="Output PNG path")
    args = ap.parse_args()

    script_dir = Path(__file__).parent
    project_root = script_dir if (script_dir / "G_2_orchestrator.sh").exists() else script_dir.parent
    out_path = Path(args.out) if args.out else project_root / "results" / "plots" / "G_2_throughput_latency_tradeoff.png"

    cnis = [c for c in CNI_ORDER if THROUGHPUT_GBPS.get(c) and LATENCY_MS.get(c)]

    x = np.array([np.mean(LATENCY_MS[c]) for c in cnis], dtype=float)
    y = np.array([np.mean(THROUGHPUT_GBPS[c]) for c in cnis], dtype=float)

    overhead_raw = []
    for cni in cnis:
        pair = OVERHEAD_LOADED.get(cni)
        if pair is None:
            overhead_raw.append(np.nan)
        else:
            cpu, mem = pair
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

    ax.set_xlabel("Latency Avg Mean (ms)  ↓")
    ax.set_ylabel("TCP Throughput Mean (Gbps)  ↑")
    ax.set_title("Throughput vs Latency Trade-off by CNI")

    x_pad = max(5.0, (float(np.max(x)) - float(np.min(x))) * 0.09)
    y_pad = max(0.01, (float(np.max(y)) - float(np.min(y))) * 0.16)
    ax.set_xlim(float(np.min(x)) - x_pad, float(np.max(x)) + x_pad)
    ax.set_ylim(max(0.0, float(np.min(y)) - y_pad), float(np.max(y)) + y_pad)

    legend_handles = [
        Line2D(
            [0], [0], marker="o", linestyle="",
            label=cni,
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
