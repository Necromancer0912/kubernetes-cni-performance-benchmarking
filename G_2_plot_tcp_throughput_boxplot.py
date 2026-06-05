#!/usr/bin/env python3
"""Plot TCP throughput distribution per CNI as a boxplot (hardcoded values)."""

import argparse
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

from G_2_plot_style_common import apply_plot_style


CNI_ORDER = ["flannel", "calico_vxlan", "calico_bgp", "cilium"]
CNI_LABELS = {
    "flannel":      "Flannel\n(VXLAN)",
    "calico_vxlan": "Calico\n(VXLAN)",
    "calico_bgp":   "Calico\n(BGP)",
    "cilium":       "Cilium\n(eBPF)",
}
CNI_COLORS = {
    "flannel":      "#4895EF",
    "calico_vxlan": "#F4A261",
    "calico_bgp":   "#4CC9B0",
    "cilium":       "#E63946",
}
THROUGHPUT_GBPS = {
    "flannel":      [0.0929, 0.0748, 0.0677, 0.0660, 0.0770],
    "calico_vxlan": [0.0910, 0.0939, 0.0817, 0.0655, 0.0831],
    "calico_bgp":   [0.0573, 0.0681, 0.0897, 0.0932, 0.0946],
    "cilium":       [0.0904, 0.0893, 0.0956, 0.0814, 0.0808],
}


def main() -> None:
    ap = argparse.ArgumentParser(description="Generate TCP throughput boxplot from hardcoded values")
    ap.add_argument("--out", default=None, help="Output PNG path")
    args = ap.parse_args()

    script_dir = Path(__file__).parent
    project_root = script_dir if (script_dir / "G_2_orchestrator.sh").exists() else script_dir.parent
    out_path = Path(args.out) if args.out else project_root / "results" / "plots" / "G_2_throughput_boxplot.png"

    data = THROUGHPUT_GBPS
    cnis = [c for c in CNI_ORDER if data.get(c)]

    values = [data[c] for c in cnis]
    labels = [CNI_LABELS[c].replace(" ", "\n") for c in cnis]
    colors = [CNI_COLORS[c] for c in cnis]

    apply_plot_style()
    fig, ax = plt.subplots(figsize=(7.2, 4.6))
    bp = ax.boxplot(values, patch_artist=True, tick_labels=labels, showmeans=True)

    for patch, color in zip(bp["boxes"], colors):
        patch.set_facecolor(color)
        patch.set_alpha(0.72)
        patch.set_edgecolor("#ffffff")
    for med in bp["medians"]:
        med.set_color("#1f1f1f")
        med.set_linewidth(1.2)

    ax.set_ylabel("TCP Throughput (Gbps)")
    ax.set_title("TCP Throughput Distribution by CNI")
    ax.text(0.02, 0.95, "Higher is better", transform=ax.transAxes, va="top", fontsize=9)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  ✔ Saved: {out_path}")


if __name__ == "__main__":
    main()
