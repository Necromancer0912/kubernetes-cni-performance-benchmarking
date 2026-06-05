#!/usr/bin/env python3
"""Plot TCP throughput distribution per CNI as a boxplot from hardcoded data."""

import argparse
import sys
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

from G_2_cni_analysis_common import CNI_COLORS, CNI_LABELS, CNI_ORDER, collect_plot_inputs, default_project_root
from G_2_plot_data_hardcoded import BENCHMARK_CONTEXT
from G_2_plot_style_common import apply_plot_style


def main() -> None:
    ap = argparse.ArgumentParser(description="Generate TCP throughput boxplot from hardcoded project dataset")
    ap.add_argument("--out", default=None, help="Output PNG path")
    args = ap.parse_args()

    project_root = default_project_root(Path(__file__))
    out_path = Path(args.out) if args.out else project_root / "results" / "plots" / "throughput_boxplot.png"

    data = collect_plot_inputs()["throughput"]
    cnis = [c for c in CNI_ORDER if data.get(c)]
    if not cnis:
        print("No throughput data found in embedded dataset", file=sys.stderr)
        sys.exit(1)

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
    ax.set_title(
        "TCP Throughput Distribution by CNI\n"
        f"(cross-node, iPerf3 {BENCHMARK_CONTEXT['tcp_duration_s']} s × {BENCHMARK_CONTEXT['tcp_runs']} runs)"
    )
    ax.text(0.02, 0.95, "Higher is better", transform=ax.transAxes, va="top", fontsize=9)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  ✔ Saved: {out_path}")


if __name__ == "__main__":
    main()
