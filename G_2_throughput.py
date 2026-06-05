#!/usr/bin/env python3
"""
G_2_throughput.py — TCP Throughput Comparison Plot
Group 2 | Part 3.7

Usage:
    python3 G_2_throughput.py [--out <path>]

Data source: hardcoded snapshot from results/throughput.csv
Produces: results/plots/throughput_comparison.png
"""

import argparse
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager
import numpy as np

from G_2_plot_hardcoded_dataset import CNI_COLORS, CNI_LABELS, CNI_ORDER, DATASET_META, SERIES


def pick_font_family() -> str:
    preferred = (
        "Iosevka",
        "Iosevka NFP",
        "Iosevka Nerd Font",
        "DejaVu Sans Mono",
        "DejaVu Sans",
    )
    installed = {f.name for f in font_manager.fontManager.ttflist}
    for family in preferred:
        if family in installed:
            return family
    return "DejaVu Sans"


FONT_FAMILY = pick_font_family()

# ── Style ─────────────────────────────────────────────────────────────────────
plt.rcParams.update({
    "font.family":       FONT_FAMILY,
    "font.size":         11,
    "axes.titlesize":    13,
    "axes.labelsize":    12,
    "xtick.labelsize":   10,
    "ytick.labelsize":   10,
    "legend.fontsize":   10,
    "figure.dpi":        150,
    "axes.spines.top":   False,
    "axes.spines.right": False,
    "axes.grid":         True,
    "grid.color":        "#e0e0e0",
    "grid.linewidth":    0.6,
    "axes.axisbelow":    True,
})

def collect_data() -> dict:
    return {
        cni: np.array(SERIES["throughput_gbps"][cni], dtype=float)
        for cni in CNI_ORDER
        if SERIES["throughput_gbps"].get(cni)
    }


def plot(data: dict, out_path: Path) -> None:
    cnis    = [c for c in CNI_ORDER if c in data]
    means   = [data[c].mean() for c in cnis]
    stds    = [data[c].std(ddof=1) if len(data[c]) > 1 else 0.0 for c in cnis]
    colors  = [CNI_COLORS[c] for c in cnis]
    xlabels = [CNI_LABELS[c].replace(" ", "\n") for c in cnis]

    x = np.arange(len(cnis))
    bar_w = 0.52

    fig, ax = plt.subplots(figsize=(7, 4.5))

    bars = ax.bar(x, means, width=bar_w, color=colors,
                  edgecolor="white", linewidth=0.8,
                  yerr=stds, capsize=4,
                  error_kw=dict(elinewidth=1.2, ecolor="#555555", capthick=1.2),
                  zorder=3)

    # Scatter individual run points
    rng = np.random.default_rng(42)
    for i, cni in enumerate(cnis):
        jitter = rng.uniform(-0.08, 0.08, len(data[cni]))
        ax.scatter(x[i] + jitter, data[cni],
                   color="white", edgecolors=colors[i],
                   s=22, linewidths=1.2, zorder=4, alpha=0.9)

    # Annotate mean value above each bar
    for bar, mean in zip(bars, means):
        ax.text(bar.get_x() + bar.get_width() / 2,
                bar.get_height() + max(stds or [0]) * 0.15 + 0.02,
                f"{mean:.3f} Gbps",
                ha="center", va="bottom", fontsize=9.5, color="#333333")

    ax.set_xticks(x)
    ax.set_xticklabels(xlabels)
    ax.set_ylabel("TCP Throughput (Gbps)")
    ax.set_title("Pod-to-Pod TCP Throughput by CNI Plugin\n"
                 "(hardcoded snapshot: 5 runs from results/throughput.csv)",
                 pad=12)
    ax.set_xlim(-0.55, len(cnis) - 0.45)
    ax.set_ylim(0, max(means + [0.1]) * 1.30)

    fig.tight_layout()
    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  ✔ Saved: {out_path}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--results-dir", default=None,
                    help="Ignored. Data is hardcoded from the CSV snapshot.")
    ap.add_argument("--out", default=None)
    args = ap.parse_args()

    script_dir = Path(__file__).parent
    project_root = script_dir if (script_dir / "G_2_orchestrator.sh").exists() else script_dir.parent
    out_path = Path(args.out) if args.out else \
               project_root / "results" / "plots" / "throughput_comparison.png"

    if args.results_dir:
        print("[note] --results-dir is ignored; using hardcoded dataset snapshot.")

    source_file = DATASET_META["source_files"]["throughput"]
    print(f"Using hardcoded data snapshot from: {source_file}")
    data = collect_data()
    print(f"CNIs in plot: {list(data.keys())}")
    plot(data, out_path)


if __name__ == "__main__":
    main()
