#!/usr/bin/env python3
"""Plot ICMP latency distribution per CNI as a boxplot."""

import argparse
import sys
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

from G_2_cni_analysis_common import (
    CNI_COLORS,
    CNI_LABELS,
    CNI_ORDER,
    HARD_CODED_BENCHMARK_PROFILE,
    collect_plot_inputs,
    default_project_root,
)
from G_2_plot_style_common import apply_plot_style


def main() -> None:
    ap = argparse.ArgumentParser(description="Generate ICMP latency boxplot from embedded benchmark data")
    ap.add_argument("--results-dir", default=None, help="Ignored (kept for CLI compatibility)")
    ap.add_argument("--out", default=None, help="Output PNG path")
    args = ap.parse_args()

    project_root = default_project_root(Path(__file__))
    results_dir = Path(args.results_dir) if args.results_dir else project_root / "results"
    out_path = Path(args.out) if args.out else results_dir / "plots" / "latency_boxplot.png"
    profile = HARD_CODED_BENCHMARK_PROFILE["latency"]

    data = collect_plot_inputs(results_dir)["latency"]
    cnis = [c for c in CNI_ORDER if data.get(c)]
    if not cnis:
        print("No hardcoded ICMP latency data found", file=sys.stderr)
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

    ax.set_ylabel("Average RTT (ms)")
    ax.set_title(
        "ICMP Average RTT by CNI "
        f"({profile['runs']} run per CNI, {profile['count']} pings/run, payload {profile['payload_bytes']}B)"
    )
    ax.text(0.02, 0.95, "Lower is better; each point is one run mean", transform=ax.transAxes, va="top", fontsize=9)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  ✔ Saved: {out_path}")


if __name__ == "__main__":
    main()
