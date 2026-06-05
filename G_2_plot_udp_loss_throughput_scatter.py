#!/usr/bin/env python3
"""Plot UDP packet loss vs throughput scatter per run and per CNI mean."""

import argparse
import sys
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

from G_2_cni_analysis_common import CNI_COLORS, CNI_LABELS, CNI_ORDER, collect_plot_inputs, default_project_root
from G_2_plot_hardcoded_dataset import DATASET_META
from G_2_plot_style_common import apply_plot_style


def main() -> None:
    ap = argparse.ArgumentParser(description="Generate UDP loss-vs-throughput scatter from hardcoded dataset snapshot")
    ap.add_argument("--results-dir", default=None, help="Ignored. Data is hardcoded in G_2_plot_hardcoded_dataset.py")
    ap.add_argument("--out", default=None, help="Output PNG path")
    args = ap.parse_args()

    project_root = default_project_root(Path(__file__))
    results_root = project_root / "results"
    out_path = Path(args.out) if args.out else results_root / "plots" / "udp_loss_vs_throughput_scatter.png"

    if args.results_dir:
        print("[note] --results-dir is ignored; using hardcoded dataset snapshot.")

    data = collect_plot_inputs(results_root)
    cnis = [c for c in CNI_ORDER if data["udp_thr"].get(c) and data["udp_loss"].get(c)]
    if not cnis:
        print("No hardcoded UDP data found", file=sys.stderr)
        sys.exit(1)

    apply_plot_style()
    fig, ax = plt.subplots(figsize=(7.4, 4.8))
    mean_points: list[tuple[float, float, str]] = []

    for cni in cnis:
        x = np.array(data["udp_loss"][cni])
        y = np.array(data["udp_thr"][cni])

        ax.scatter(
            x,
            y,
            s=42,
            alpha=0.80,
            color=CNI_COLORS[cni],
            label=CNI_LABELS[cni],
        )

        mean_x, mean_y = float(x.mean()), float(y.mean())
        ax.scatter([mean_x], [mean_y], s=130, marker="*", color=CNI_COLORS[cni], edgecolors="#222222", linewidths=0.8)
        mean_points.append((mean_x, mean_y, cni))

    # Spread labels for dense high-throughput cluster to avoid overlap.
    offsets: dict[str, tuple[int, int]] = {}
    if mean_points:
        y_vals = np.array([p[1] for p in mean_points], dtype=float)
        top_cut = float(np.percentile(y_vals, 60))
        top_indices = [i for i, (_, my, _) in enumerate(mean_points) if my >= top_cut]
        top_indices = sorted(top_indices, key=lambda i: mean_points[i][0])
        top_pattern = [(-28, 14), (-2, -16), (14, 12), (28, 12)]

        for rank, i in enumerate(top_indices):
            _, _, cni = mean_points[i]
            offsets[cni] = top_pattern[min(rank, len(top_pattern) - 1)]

        for _, _, cni in mean_points:
            offsets.setdefault(cni, (8, 8))

    for mean_x, mean_y, cni in mean_points:
        dx, dy = offsets.get(cni, (8, 8))
        ha = "right" if dx < 0 else "left"
        va = "top" if dy < 0 else "bottom"
        label = CNI_LABELS[cni]
        ax.annotate(
            label,
            xy=(mean_x, mean_y),
            xytext=(dx, dy),
            textcoords="offset points",
            fontsize=8,
            color="#333333",
            ha=ha,
            va=va,
            bbox={"boxstyle": "round,pad=0.18", "facecolor": "white", "alpha": 0.75, "edgecolor": "none"},
            arrowprops={"arrowstyle": "-", "color": "#666666", "lw": 0.7},
        )

    x_all = np.concatenate([np.array(data["udp_loss"][c], dtype=float) for c in cnis])
    y_all = np.concatenate([np.array(data["udp_thr"][c], dtype=float) for c in cnis])
    x_pad = max(1.8, (float(np.max(x_all)) - float(np.min(x_all))) * 0.12)
    y_pad = max(0.03, (float(np.max(y_all)) - float(np.min(y_all))) * 0.20)
    ax.set_xlim(float(np.min(x_all)) - x_pad, float(np.max(x_all)) + x_pad)
    ax.set_ylim(max(0.0, float(np.min(y_all)) - y_pad), float(np.max(y_all)) + y_pad)

    ax.set_xlabel("UDP Packet Loss (%), lower is better")
    ax.set_ylabel("UDP Throughput (Gbps), higher is better")
    ax.set_title("UDP Packet Loss vs Throughput by CNI\n"
                 f"(hardcoded snapshot from {DATASET_META['source_files']['udp']})")
    ax.legend(loc="upper left", bbox_to_anchor=(1.01, 1.0), frameon=True)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.subplots_adjust(right=0.78)
    fig.tight_layout()
    fig.savefig(out_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  ✔ Saved: {out_path}")


if __name__ == "__main__":
    main()
