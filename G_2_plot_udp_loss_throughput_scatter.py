#!/usr/bin/env python3
"""Plot UDP packet loss vs throughput scatter per run and per CNI mean (hardcoded values)."""

import argparse
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

from G_2_plot_style_common import apply_plot_style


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
UDP_THR_GBPS = {
    "flannel": [0.0498, 0.0497, 0.0496],
    "calico_vxlan": [0.0491, 0.0497, 0.0497],
    "calico_bgp": [0.0498, 0.0499, 0.0499],
    "cilium": [0.0499, 0.0500, 0.0485],
}
UDP_LOSS_PCT = {
    "flannel": [0.2959, 0.2830, 0.2131],
    "calico_vxlan": [1.8015, 0.3427, 0.5350],
    "calico_bgp": [0.0397, 0.1145, 0.0420],
    "cilium": [0.0693, 0.0249, 2.3921],
}


def main() -> None:
    ap = argparse.ArgumentParser(description="Generate UDP loss-vs-throughput scatter from hardcoded values")
    ap.add_argument("--out", default=None, help="Output PNG path")
    args = ap.parse_args()

    script_dir = Path(__file__).parent
    project_root = script_dir if (script_dir / "G_2_orchestrator.sh").exists() else script_dir.parent
    out_path = Path(args.out) if args.out else project_root / "results" / "plots" / "G_2_udp_loss_vs_throughput_scatter.png"

    cnis = [c for c in CNI_ORDER if UDP_THR_GBPS.get(c) and UDP_LOSS_PCT.get(c)]

    apply_plot_style()
    fig, ax = plt.subplots(figsize=(7.4, 4.8))
    mean_points: list[tuple[float, float, str]] = []

    for cni in cnis:
        x = np.array(UDP_LOSS_PCT[cni])
        y = np.array(UDP_THR_GBPS[cni])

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
        ax.annotate(
            cni,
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

    x_all = np.concatenate([np.array(UDP_LOSS_PCT[c], dtype=float) for c in cnis])
    y_all = np.concatenate([np.array(UDP_THR_GBPS[c], dtype=float) for c in cnis])
    x_pad = max(1.8, (float(np.max(x_all)) - float(np.min(x_all))) * 0.12)
    y_pad = max(0.03, (float(np.max(y_all)) - float(np.min(y_all))) * 0.20)
    ax.set_xlim(float(np.min(x_all)) - x_pad, float(np.max(x_all)) + x_pad)
    ax.set_ylim(max(0.0, float(np.min(y_all)) - y_pad), float(np.max(y_all)) + y_pad)

    ax.set_xlabel("UDP Packet Loss (%)")
    ax.set_ylabel("UDP Throughput (Gbps)")
    ax.set_title("UDP Loss vs Throughput (Per-Run + Mean)")
    ax.legend(loc="upper left", bbox_to_anchor=(1.01, 1.0), frameon=True)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.subplots_adjust(right=0.78)
    fig.tight_layout()
    fig.savefig(out_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  ✔ Saved: {out_path}")


if __name__ == "__main__":
    main()
